const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const planner_mod = @import("../engine/planner.zig");
const budget = @import("../engine/budget.zig");
const store_mod = @import("store.zig");
const gateway_mod = @import("gateway.zig");
const holdout_io = @import("holdout_io.zig");

/// Planner intake: decomposes a requirement into tickets and locks their hidden holdouts.
pub const IntakeResult = struct {
    project_id: []const u8,
    winner_profile: []const u8,
    /// The planner's run ("run:<id>"), or "inline" for a deterministic override.
    run_ref: []u8,
    rationale: []u8,
    holdouts_locked: u32 = 0,
    created_ticket_ids: std.ArrayList([]const u8),

    pub fn deinit(self: *IntakeResult, gpa: Allocator) void {
        gpa.free(self.run_ref);
        gpa.free(self.rationale);
        self.created_ticket_ids.deinit(gpa);
    }
};

pub fn intakeRequirement(store: *store_mod.Store, project_id: []const u8, requirement: []const u8, override_json: ?[]const u8) !IntakeResult {
    const proj = store.ledger.findProjectConst(project_id) orelse return error.ProjectNotFound;
    const agent_out = try runPlannerOrOverride(store, proj, requirement, override_json);
    defer store.gpa.free(agent_out.raw);
    errdefer store.gpa.free(agent_out.run_ref);

    var applied = try planner_mod.applyDecomposition(&store.ledger, project_id, requirement, agent_out.raw, agent_out.winner);
    errdefer applied.deinit(store.gpa);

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
    };
}

fn runPlannerOrOverride(store: *store_mod.Store, proj: *const model.Project, requirement: []const u8, override_json: ?[]const u8) !struct { raw: []u8, run_ref: []u8, winner: []const u8 } {
    if (override_json) |fixed| {
        return .{ .raw = try store.gpa.dupe(u8, fixed), .run_ref = try store.gpa.dupe(u8, "inline"), .winner = "deterministic-override" };
    }
    const prompt = try planner_mod.buildPlannerPrompt(store.gpa, proj, requirement);
    defer store.gpa.free(prompt);
    var gw = try gateway_mod.Gateway.init(store.gpa, store.io, store.state_dir, &store.state);
    defer gw.deinit();
    gw.project_id = proj.id;
    const run_id = try std.fmt.allocPrint(store.gpa, "plan-{s}-{d}", .{ proj.id, store.ledger.next_seq });
    defer store.gpa.free(run_id);
    var disp = try gw.dispatch(store.runs, "research", proj.repo_path, prompt, run_id);
    defer disp.deinit(store.gpa);
    // A planner job has no ticket: the project pays.
    _ = try budget.charge(&store.ledger, proj.id, "", disp.outcome.cost_cents.?);
    if (!disp.outcome.passed) return error.PlannerAgentFailed;
    return .{ .raw = try store.gpa.dupe(u8, disp.outcome.stdout), .run_ref = try store.gpa.dupe(u8, disp.outcome.run_ref), .winner = try store.ledger.dupeStr(disp.selected_profile_id) };
}
