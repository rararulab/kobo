const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../../core/model.zig");
const ledger_mod = @import("../../core/ledger.zig");
const limits = @import("../../core/limits.zig");

/// 100% Sans-I/O Requirement Decomposer & Hidden Holdout Plan Builder.
/// ZERO `std.Io`, ZERO agent CLI invocations, ZERO file writes.
pub const PlannedTicket = struct {
    title: []const u8,
    brief: []const u8 = "",
    kind: []const u8 = "feature",
    priority: u8 = 2,
    budget_cents: u64 = 300,
    acceptance_script: []const u8 = "",
    /// 0-based indices of EARLIER tickets in the same plan that must ship first.
    depends_on: []const u32 = &.{},
};

pub const DecompositionPlan = struct {
    rationale: []const u8 = "",
    tickets: []const PlannedTicket = &.{},
};

pub const LockedHoldoutSpec = struct {
    ticket_id: []const u8,
    script_body: []u8,
};

pub const AppliedPlan = struct {
    project_id: []const u8,
    rationale: []u8,
    created_ticket_ids: std.ArrayList([]const u8),
    holdouts: std.ArrayList(LockedHoldoutSpec),

    pub fn deinit(self: *AppliedPlan, gpa: Allocator) void {
        gpa.free(self.rationale);
        self.created_ticket_ids.deinit(gpa);
        for (self.holdouts.items) |h| gpa.free(h.script_body);
        self.holdouts.deinit(gpa);
    }
};

pub fn buildPlannerPrompt(gpa: Allocator, proj: *const model.Project, requirement: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa,
        \\You are the Kobo Planner & QA Architect for project "{s}" ({s}).
        \\Read SPEC.md, INVARIANTS.md, and AGENTS.md and decompose the requirement into 1 to 5 small, verifiable tickets. Do NOT edit any files.
        \\Tickets run in parallel unless ordered: give a ticket `depends_on` (0-based indices of earlier tickets) only when it truly needs their code merged first; leave independent tickets with `[]`.
        \\For each ticket, also write a concise POSIX `sh` black-box `acceptance_script` that verifies real behavior (it will be stored OUTSIDE the repo as a hidden Holdout scenario, invisible to the implementing agent).
        \\
        \\Requirement:
        \\{s}
        \\
        \\Respond with ONLY raw JSON:
        \\{{"rationale":"...","tickets":[{{"title":"...","brief":"...","kind":"feature|bug|research|maintenance","priority":1,"budget_cents":300,"acceptance_script":"test -f ...","depends_on":[]}}]}}
        \\
    , .{ proj.id, proj.name, requirement });
}

pub fn applyDecomposition(
    l: *ledger_mod.Ledger,
    project_id: []const u8,
    requirement: []const u8,
    raw_output: []const u8,
    winner_profile: []const u8,
) !AppliedPlan {
    const proj = l.findProjectConst(project_id) orelse return error.ProjectNotFound;
    const json_slice = extractJsonObject(raw_output) orelse return error.InvalidPlannerJson;
    var parsed = std.json.parseFromSlice(DecompositionPlan, l.gpa, json_slice, .{ .ignore_unknown_fields = true }) catch return error.InvalidPlannerJson;
    defer parsed.deinit();

    var created: std.ArrayList([]const u8) = .empty;
    errdefer created.deinit(l.gpa);
    var holdouts: std.ArrayList(LockedHoldoutSpec) = .empty;
    errdefer {
        for (holdouts.items) |h| l.gpa.free(h.script_body);
        holdouts.deinit(l.gpa);
    }

    if (parsed.value.tickets.len == 0) {
        const t = try l.createTicket(project_id, requirement, requirement, .feature, 1, null);
        try created.append(l.gpa, t.id);
    } else {
        for (parsed.value.tickets, 0..) |pt, i| {
            const kind = std.meta.stringToEnum(model.TicketKind, pt.kind) orelse .feature;
            const brief = if (pt.brief.len > 0) pt.brief else pt.title;
            const t = try l.createTicket(project_id, pt.title, brief, kind, @min(@as(u8, 3), pt.priority), clampBudget(pt.budget_cents, proj.blueprint.default_ticket_budget_cents));
            try created.append(l.gpa, t.id);
            try applyPlannedDeps(l, t.id, pt.depends_on, created.items[0..i]);
            const trimmed = std.mem.trim(u8, pt.acceptance_script, " \t\r\n");
            if (trimmed.len > 0) {
                try holdouts.append(l.gpa, .{ .ticket_id = t.id, .script_body = try l.gpa.dupe(u8, trimmed) });
            }
        }
    }

    const rationale = try l.gpa.dupe(u8, if (parsed.value.rationale.len > 0) parsed.value.rationale else "Decomposed founder requirement");
    errdefer l.gpa.free(rationale);
    try l.appendEvent("planner.decomposed", winner_profile, project_id, project_id, rationale);

    return .{ .project_id = proj.id, .rationale = rationale, .created_ticket_ids = created, .holdouts = holdouts };
}

/// A model-chosen ticket budget, capped at twice the project's default; 0 means the default.
pub fn clampBudget(requested: u64, default_cents: u64) ?u64 {
    if (requested == 0) return null;
    const cap = default_cents *| 2;
    const out = @min(requested, cap);
    limits.assert(out <= requested and out <= cap);
    return if (out == 0) null else out;
}

/// True when `raw_output` holds a plan `applyDecomposition` can parse.
pub fn isValidPlan(gpa: Allocator, raw_output: []const u8) bool {
    const json_slice = extractJsonObject(raw_output) orelse return false;
    var parsed = std.json.parseFromSlice(DecompositionPlan, gpa, json_slice, .{ .ignore_unknown_fields = true }) catch return false;
    parsed.deinit();
    return true;
}

/// The one retry after an unparseable reply: the original prompt behind a short correction.
pub fn correctivePromptAlloc(gpa: Allocator, prompt: []const u8) ![]u8 {
    limits.assert(prompt.len > 0);
    return std.fmt.allocPrint(gpa,
        \\Your previous reply could not be parsed as the JSON plan below. Reply again with ONLY the raw JSON object: no prose, no markdown fence, no comments.
        \\
        \\{s}
    , .{prompt});
}

/// Only backward references survive, so a model-written plan cannot form a cycle.
fn applyPlannedDeps(l: *ledger_mod.Ledger, ticket_id: []const u8, depends_on: []const u32, earlier: []const []const u8) !void {
    var buf: [limits.max_ticket_deps][]const u8 = undefined;
    var n: usize = 0;
    for (depends_on) |idx| {
        if (idx >= earlier.len or n == buf.len) continue;
        buf[n] = earlier[idx];
        n += 1;
    }
    if (n > 0) try l.setBlockedBy(ticket_id, buf[0..n]);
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

test "Sans-I/O planner extracts fenced JSON and emits hidden holdout specs without disk I/O" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const sample =
        \\```json
        \\{"rationale":"Split into two tickets","tickets":[
        \\  {"title":"Complete SPEC","brief":"Docs","kind":"maintenance","priority":1,"budget_cents":200,"acceptance_script":"test -f SPEC.md"},
        \\  {"title":"Add Auth","brief":"Bearer","kind":"feature","priority":1,"budget_cents":300,"acceptance_script":"grep -q token src/main.zig","depends_on":[0,1,7]}
        \\]}
        \\```
    ;
    var res = try applyDecomposition(&l, "META", "Harden spec and auth", sample, "test");
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), res.created_ticket_ids.items.len);
    try std.testing.expectEqual(@as(usize, 2), res.holdouts.items.len);
    // Self (1) and out-of-range (7) references are dropped; only the earlier ticket remains.
    const deps = l.findTicket(res.created_ticket_ids.items[1]).?.blocked_by;
    try std.testing.expectEqual(@as(usize, 1), deps.len);
    try std.testing.expectEqualStrings(res.created_ticket_ids.items[0], deps[0]);
    try std.testing.expectEqual(@as(usize, 0), l.findTicket(res.created_ticket_ids.items[0]).?.blocked_by.len);
}

test "model-chosen budgets are capped at twice the project default; bad JSON is detected for the retry" {
    try std.testing.expectEqual(@as(?u64, null), clampBudget(0, 5000));
    try std.testing.expectEqual(@as(?u64, 300), clampBudget(300, 5000));
    try std.testing.expectEqual(@as(?u64, 10_000), clampBudget(999_999, 5000));

    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = ".", .blueprint = .{ .default_ticket_budget_cents = 400 } });
    var res = try applyDecomposition(&l, "P", "r", "{\"tickets\":[{\"title\":\"Huge\",\"budget_cents\":90000}]}", "t");
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 800), l.findTicket(res.created_ticket_ids.items[0]).?.budget_cents);

    try std.testing.expect(isValidPlan(gpa, "sure: {\"rationale\":\"x\",\"tickets\":[]}"));
    try std.testing.expect(!isValidPlan(gpa, "I could not finish the plan"));
    try std.testing.expect(!isValidPlan(gpa, "{\"tickets\": [ {\"title\": }"));
    const retry = try correctivePromptAlloc(gpa, "PLAN PROMPT");
    defer gpa.free(retry);
    try std.testing.expect(std.mem.startsWith(u8, retry, "Your previous reply could not be parsed"));
    try std.testing.expect(std.mem.endsWith(u8, retry, "PLAN PROMPT"));
}
