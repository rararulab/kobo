const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const gateway_mod = @import("../runtime/gateway.zig");
const acceptance = @import("acceptance.zig");

pub const PlannedTicket = struct {
    title: []const u8,
    brief: []const u8 = "",
    kind: []const u8 = "feature",
    priority: u8 = 2,
    budget_cents: u64 = 300,
    /// Hidden black-box acceptance shell script locked outside the repo (never shown to Implementer).
    acceptance_script: []const u8 = "",
};

pub const DecompositionPlan = struct {
    rationale: []const u8 = "",
    tickets: []const PlannedTicket = &.{},
};

pub const IntakeResult = struct {
    project_id: []const u8,
    winner_profile: []const u8,
    receipt_path: []u8,
    rationale: []u8,
    holdouts_locked: u32 = 0,
    created_ticket_ids: std.ArrayList([]const u8),

    pub fn deinit(self: *IntakeResult, gpa: Allocator) void {
        gpa.free(self.receipt_path);
        gpa.free(self.rationale);
        self.created_ticket_ids.deinit(gpa);
    }
};

pub fn intakeRequirement(l: *ledger_mod.Ledger, project_id: []const u8, requirement: []const u8, override_json: ?[]const u8) !IntakeResult {
    const proj = l.findProjectConst(project_id) orelse return error.ProjectNotFound;
    const agent_out = try runPlannerOrOverride(l, proj, requirement, override_json);
    defer l.gpa.free(agent_out.raw);
    errdefer l.gpa.free(agent_out.receipt);

    const json_slice = extractJsonObject(agent_out.raw) orelse return error.InvalidPlannerJson;
    var parsed = std.json.parseFromSlice(DecompositionPlan, l.gpa, json_slice, .{ .ignore_unknown_fields = true }) catch return error.InvalidPlannerJson;
    defer parsed.deinit();

    var created: std.ArrayList([]const u8) = .empty;
    errdefer created.deinit(l.gpa);
    var holdouts_locked: u32 = 0;

    if (parsed.value.tickets.len == 0) {
        const t = try l.createTicket(project_id, requirement, requirement, .feature, 1, null);
        try created.append(l.gpa, t.id);
    } else {
        for (parsed.value.tickets) |pt| {
            const kind = model.ticketKindFromString(pt.kind) orelse .feature;
            const brief = if (pt.brief.len > 0) pt.brief else pt.title;
            const t = try l.createTicket(project_id, pt.title, brief, kind, @min(@as(u8, 3), pt.priority), if (pt.budget_cents > 0) pt.budget_cents else null);
            try created.append(l.gpa, t.id);
            if (std.mem.trim(u8, pt.acceptance_script, " \t\r\n").len > 0) {
                const hp = try acceptance.writeHoldoutScript(l.gpa, l.io, l.state_dir, project_id, t.id, pt.acceptance_script);
                defer l.gpa.free(hp);
                holdouts_locked += 1;
                try l.appendEvent("acceptance.holdout_locked", agent_out.winner, project_id, t.id, hp);
            }
        }
    }

    const rationale = try l.gpa.dupe(u8, if (parsed.value.rationale.len > 0) parsed.value.rationale else "Decomposed founder requirement");
    errdefer l.gpa.free(rationale);
    try l.appendEvent("planner.decomposed", agent_out.winner, project_id, project_id, rationale);
    try l.save();

    return .{
        .project_id = proj.id,
        .winner_profile = agent_out.winner,
        .receipt_path = agent_out.receipt,
        .rationale = rationale,
        .holdouts_locked = holdouts_locked,
        .created_ticket_ids = created,
    };
}

fn runPlannerOrOverride(l: *ledger_mod.Ledger, proj: *const model.Project, requirement: []const u8, override_json: ?[]const u8) !struct { raw: []u8, receipt: []u8, winner: []const u8 } {
    if (override_json) |fixed| {
        return .{ .raw = try l.gpa.dupe(u8, fixed), .receipt = try l.gpa.dupe(u8, "inline"), .winner = "deterministic-override" };
    }
    const prompt = try std.fmt.allocPrint(l.gpa,
        \\You are the Meta-Factory Planner & QA Architect for project "{s}" ({s}).
        \\Read SPEC.md, INVARIANTS.md, and AGENTS.md and decompose the requirement into 1 to 3 small, independent, verifiable tickets. Do NOT edit any files.
        \\For each ticket, also write a concise POSIX `sh` black-box `acceptance_script` that verifies real behavior (it will be stored OUTSIDE the repo as a hidden Holdout scenario, invisible to the implementing agent).
        \\
        \\Requirement:
        \\{s}
        \\
        \\Respond with ONLY raw JSON:
        \\{{"rationale":"...","tickets":[{{"title":"...","brief":"...","kind":"feature|bug|research|maintenance","priority":1,"budget_cents":300,"acceptance_script":"test -f ..."}}]}}
        \\
    , .{ proj.id, proj.name, requirement });
    defer l.gpa.free(prompt);

    var gw = try gateway_mod.Gateway.init(l.gpa, l.io, l.state_dir);
    defer gw.deinit();
    const run_id = try std.fmt.allocPrint(l.gpa, "plan-{s}-{d}", .{ proj.id, l.next_seq });
    defer l.gpa.free(run_id);

    var disp = try gw.dispatch("research", proj.repo_path, prompt, run_id);
    defer disp.deinit(l.gpa);
    if (!disp.outcome.passed) return error.PlannerAgentFailed;
    return .{
        .raw = try l.gpa.dupe(u8, disp.outcome.stdout),
        .receipt = try l.gpa.dupe(u8, disp.outcome.receipt_path),
        .winner = try l.dupeStr(disp.selected_profile_id),
    };
}

pub fn extractJsonObject(text: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, text, "```json")) |fence_start| {
        const after = text[fence_start + 7 ..];
        if (std.mem.indexOf(u8, after, "```")) |fence_end| {
            const inner = std.mem.trim(u8, after[0..fence_end], " \r\n\t");
            if (inner.len >= 2 and inner[0] == '{' and inner[inner.len - 1] == '}') return inner;
        }
    }
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, text, '}') orelse return null;
    if (end <= start) return null;
    return text[start .. end + 1];
}

test "planner extracts fenced JSON and decomposes requirement into multiple tickets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-planner";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Meta", .repo_path = "." });

    const sample =
        \\```json
        \\{"rationale":"Split into two tickets","tickets":[
        \\  {"title":"Complete SPEC","brief":"Docs","kind":"maintenance","priority":1,"budget_cents":200,"acceptance_script":"test -f SPEC.md"},
        \\  {"title":"Add Auth","brief":"Bearer token","kind":"feature","priority":1,"budget_cents":300,"acceptance_script":"grep -q FACTORY_API_TOKEN src/interface/http_server.zig"}
        \\]}
        \\```
    ;
    var res = try intakeRequirement(&l, "META", "Harden spec and auth", sample);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), res.created_ticket_ids.items.len);
    try std.testing.expectEqual(@as(u32, 2), res.holdouts_locked);
    try Io.Dir.cwd().access(io, ".factory/test-planner/holdouts/META/META-T1.sh", .{});
    try Io.Dir.cwd().access(io, ".factory/test-planner/holdouts/META/META-T2.sh", .{});
}
