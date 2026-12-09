const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const planner_mod = @import("../engine/intake/planner.zig");
const plan_approval = @import("../engine/intake/plan_approval.zig");
const budget = @import("../engine/billing/budget.zig");
const store_mod = @import("store.zig");
const gateway_mod = @import("gateway.zig");
const sandbox_mod = @import("sandbox.zig");
const holdout_io = @import("holdout_io.zig");

/// Planner intake: decomposes a requirement into tickets. The planner group includes
/// full-permission (yolo) profiles, so it runs like implement does: in a throwaway clone of the
/// project, through the step sandbox (`policy`), never on the project checkout. The clone is
/// deleted afterwards. An unparseable reply gets one corrective retry before the job fails.
pub const IntakeResult = struct {
    project_id: []const u8,
    winner_profile: []const u8,
    /// The planner's run ("run:<id>"), or "inline" for a deterministic override.
    run_ref: []u8,
    rationale: []u8,
    holdouts_locked: u32 = 0,
    created_ticket_ids: std.ArrayList([]const u8),
    /// The `plan_approval` gate the tickets wait behind (owned by the ledger), or null.
    plan_gate_id: ?[]const u8 = null,

    pub fn deinit(self: *IntakeResult, gpa: Allocator) void {
        gpa.free(self.run_ref);
        gpa.free(self.rationale);
        self.created_ticket_ids.deinit(gpa);
    }
};

pub fn intakeRequirement(store: *store_mod.Store, project_id: []const u8, requirement: []const u8, override_json: ?[]const u8, policy: sandbox_mod.SandboxPolicy) !IntakeResult {
    const proj = store.ledger.findProjectConst(project_id) orelse return error.ProjectNotFound;
    const agent_out = try runPlannerOrOverride(store, proj, requirement, override_json, policy);
    defer store.gpa.free(agent_out.raw);
    errdefer store.gpa.free(agent_out.run_ref);

    var applied = try planner_mod.applyDecomposition(&store.ledger, project_id, requirement, agent_out.raw, agent_out.winner);
    errdefer applied.deinit(store.gpa);
    const gate_id = try plan_approval.holdForApproval(&store.ledger, project_id, applied.created_ticket_ids.items);

    var locked: u32 = 0;
    for (applied.holdouts.items) |h| {
        const hp = try holdout_io.lockHoldout(store, project_id, h.ticket_id, h.script_body);
        defer store.gpa.free(hp);
        locked += 1;
        try store.ledger.appendEvent("acceptance.holdout_locked", agent_out.winner, project_id, h.ticket_id, hp);
    }
    for (applied.holdouts.items) |h| store.gpa.free(h.script_body);
    applied.holdouts.deinit(store.gpa);
    try store.save();

    return .{
        .project_id = applied.project_id,
        .winner_profile = agent_out.winner,
        .run_ref = agent_out.run_ref,
        .rationale = applied.rationale,
        .holdouts_locked = locked,
        .created_ticket_ids = applied.created_ticket_ids,
        .plan_gate_id = gate_id,
    };
}

const PlannerOut = struct { raw: []u8, run_ref: []u8, winner: []const u8 };

fn runPlannerOrOverride(store: *store_mod.Store, proj: *const model.Project, requirement: []const u8, override_json: ?[]const u8, policy: sandbox_mod.SandboxPolicy) !PlannerOut {
    if (override_json) |fixed| {
        return .{ .raw = try store.gpa.dupe(u8, fixed), .run_ref = try store.gpa.dupe(u8, "inline"), .winner = "deterministic-override" };
    }
    const gpa = store.gpa;
    const prompt = try planner_mod.buildPlannerPrompt(gpa, proj, requirement);
    defer gpa.free(prompt);
    const run_id = try std.fmt.allocPrint(gpa, "plan-{s}-{d}", .{ proj.id, store.ledger.next_seq });
    defer gpa.free(run_id);

    var sb = try sandbox_mod.provision(gpa, store.io, proj.repo_path, store.state_dir, run_id, policy);
    defer sb.deinit(gpa);
    defer Io.Dir.cwd().deleteTree(store.io, sb.root_dir) catch {};
    const hidden = try holdout_io.hiddenReadPaths(gpa, store.io, store.state_dir);
    defer for (hidden) |p| gpa.free(p);
    var sb_policy = policy;
    sb_policy.hidden_read_paths = &hidden;

    var gw = try gateway_mod.Gateway.init(gpa, store.io, store.state_dir, &store.state);
    defer gw.deinit();
    gw.project_id = proj.id;

    var retry_prompt: ?[]u8 = null;
    defer if (retry_prompt) |p| gpa.free(p);
    for (0..2) |attempt| {
        const attempt_prompt = if (attempt == 0) prompt else retry_prompt.?;
        const attempt_id = try std.fmt.allocPrint(gpa, "{s}-{d}", .{ run_id, attempt + 1 });
        defer gpa.free(attempt_id);
        var disp = try gw.dispatchWithSandbox(store.runs, "research", sb.workspace_dir, attempt_prompt, attempt_id, &sb, sb_policy);
        defer disp.deinit(gpa);
        // A planner job has no ticket: the project pays, for the retry too.
        _ = try budget.charge(&store.ledger, proj.id, "", disp.outcome.cost_cents.?);
        if (!disp.outcome.passed) return error.PlannerAgentFailed;
        if (planner_mod.isValidPlan(gpa, disp.outcome.stdout)) {
            const raw = try gpa.dupe(u8, disp.outcome.stdout);
            errdefer gpa.free(raw);
            return .{ .raw = raw, .run_ref = try gpa.dupe(u8, disp.outcome.run_ref), .winner = try store.ledger.dupeStr(disp.selected_profile_id) };
        }
        try store.ledger.appendEvent("planner.invalid_json", disp.selected_profile_id, proj.id, proj.id, if (attempt == 0) "retrying once with a corrective prompt" else "giving up");
        if (attempt == 0) retry_prompt = try planner_mod.correctivePromptAlloc(gpa, prompt);
    }
    limits.assert(retry_prompt != null);
    return error.InvalidPlannerJson;
}

test "intake parks planner tickets behind one plan gate unless the project opts out" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp = ".factory/test-intake-gate";
    Io.Dir.cwd().deleteTree(io, tmp) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};
    var store = try store_mod.Store.init(gpa, io, tmp);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "V", .name = "v", .repo_path = "." });
    _ = try store.ledger.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = ".", .blueprint = .{ .auto_approve_plans = true } });
    const plan = "{\"rationale\":\"r\",\"tickets\":[{\"title\":\"A\",\"budget_cents\":100},{\"title\":\"B\",\"budget_cents\":200}]}";

    var held = try intakeRequirement(&store, "V", "Do it", plan, .{ .backend = .none });
    defer held.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), held.created_ticket_ids.items.len);
    const gate = store.ledger.findGate(held.plan_gate_id.?).?;
    try std.testing.expectEqual(model.GateCategory.plan_approval, gate.category);
    for (held.created_ticket_ids.items) |id| try std.testing.expectEqualStrings(gate.id, store.ledger.findTicket(id).?.plan_gate_id);

    var free_run = try intakeRequirement(&store, "META", "Do it", plan, .{ .backend = .none });
    defer free_run.deinit(gpa);
    try std.testing.expect(free_run.plan_gate_id == null);
    try std.testing.expectEqual(@as(usize, 1), store.ledger.gates.items.len);
}
