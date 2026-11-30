const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const ledger_mod = @import("ledger.zig");
const gateway_mod = @import("gateway.zig");

/// Factory-as-an-Agent Intake & Decomposition Engine:
/// Accepts a single natural-language founder requirement / product idea,
/// dispatches the `research` (read-only plan) routing group via Unified Agent Gateway,
/// parses structured JSON task decomposition, and populates atomic prioritized tickets in the Ledger.

pub const PlannedTicket = struct {
    title: []const u8,
    brief: []const u8 = "",
    kind: []const u8 = "feature",
    priority: u8 = 2,
    budget_cents: u64 = 300,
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
    created_ticket_ids: std.ArrayList([]const u8),

    pub fn deinit(self: *IntakeResult, gpa: Allocator) void {
        gpa.free(self.receipt_path);
        gpa.free(self.rationale);
        self.created_ticket_ids.deinit(gpa);
    }
};

/// Decomposes a raw natural-language requirement into atomic Ledger tickets via the Unified Agent Gateway.
/// If `override_json` is provided (for deterministic unit tests), skips spawning an external agent.
pub fn intakeRequirement(
    l: *ledger_mod.Ledger,
    project_id: []const u8,
    requirement: []const u8,
    override_json: ?[]const u8,
) !IntakeResult {
    const proj = l.findProjectConst(project_id) orelse return error.ProjectNotFound;

    var raw_output: []u8 = undefined;
    var receipt_path: []u8 = undefined;
    var winner_profile: []const u8 = "deterministic-override";

    if (override_json) |fixed| {
        raw_output = try l.gpa.dupe(u8, fixed);
        receipt_path = try l.gpa.dupe(u8, "inline");
    } else {
        const prompt = try std.fmt.allocPrint(
            l.gpa,
            \\You are the Meta-Factory Planner Agent for project "{s}" ({s}).
            \\Read SPEC.md and INVARIANTS.md (if present) and decompose the founder's requirement into 1 to 3 small, independent, verifiable engineering tickets.
            \\Do NOT edit any files.
            \\
            \\Founder Requirement:
            \\{s}
            \\
            \\Respond with ONLY a single raw JSON object (no surrounding commentary) matching this exact schema:
            \\{{
            \\  "rationale": "one-sentence summary of decomposition strategy",
            \\  "tickets": [
            \\    {{
            \\      "title": "concise imperative ticket title",
            \\      "brief": "concrete acceptance criteria and files to touch",
            \\      "kind": "feature|bug|research|maintenance",
            \\      "priority": 1,
            \\      "budget_cents": 300
            \\    }}
            \\  ]
            \\}}
            \\
        , .{ proj.id, proj.name, requirement });
        defer l.gpa.free(prompt);

        var gw = try gateway_mod.Gateway.init(l.gpa, l.io, l.state_dir);
        defer gw.deinit();

        const run_id = try std.fmt.allocPrint(l.gpa, "plan-{s}-{d}", .{ proj.id, l.next_seq });
        defer l.gpa.free(run_id);

        var disp = try gw.dispatch("research", proj.repo_path, prompt, run_id);
        defer disp.deinit(l.gpa);

        if (!disp.outcome.passed) {
            return error.PlannerAgentFailed;
        }
        raw_output = try l.gpa.dupe(u8, disp.outcome.stdout);
        receipt_path = try l.gpa.dupe(u8, disp.outcome.receipt_path);
        winner_profile = try l.dupeStr(disp.selected_profile_id);
    }
    defer l.gpa.free(raw_output);
    errdefer l.gpa.free(receipt_path);

    const json_slice = extractJsonObject(raw_output) orelse return error.InvalidPlannerJson;

    var parsed = std.json.parseFromSlice(
        DecompositionPlan,
        l.gpa,
        json_slice,
        .{ .ignore_unknown_fields = true },
    ) catch return error.InvalidPlannerJson;
    defer parsed.deinit();

    var created: std.ArrayList([]const u8) = .empty;
    errdefer created.deinit(l.gpa);

    const plan = parsed.value;
    if (plan.tickets.len == 0) {
        // Fallback: create a single ticket so the founder's requirement is never silently dropped.
        const t = try l.createTicket(project_id, requirement, requirement, .feature, 1, null);
        try created.append(l.gpa, t.id);
    } else {
        for (plan.tickets) |pt| {
            const kind = model.ticketKindFromString(pt.kind) orelse .feature;
            const brief = if (pt.brief.len > 0) pt.brief else pt.title;
            const prio: u8 = @min(@as(u8, 3), pt.priority);
            const budget: ?u64 = if (pt.budget_cents > 0) pt.budget_cents else null;
            const t = try l.createTicket(project_id, pt.title, brief, kind, prio, budget);
            try created.append(l.gpa, t.id);
        }
    }

    const rationale_copy = try l.gpa.dupe(u8, if (plan.rationale.len > 0) plan.rationale else "Decomposed founder requirement into atomic tickets");
    errdefer l.gpa.free(rationale_copy);

    try l.appendEvent("planner.decomposed", winner_profile, project_id, project_id, rationale_copy);
    try l.save();

    return .{
        .project_id = proj.id,
        .winner_profile = winner_profile,
        .receipt_path = receipt_path,
        .rationale = rationale_copy,
        .created_ticket_ids = created,
    };
}

/// Robustly extracts the outermost `{ ... }` JSON object from agent stdout (handles markdown fences or preamble).
pub fn extractJsonObject(text: []const u8) ?[]const u8 {
    // Prefer a ```json ... ``` fenced block if present.
    if (std.mem.indexOf(u8, text, "```json")) |fence_start| {
        const after = text[fence_start + 7 ..];
        if (std.mem.indexOf(u8, after, "```")) |fence_end| {
            const inner = std.mem.trim(u8, after[0..fence_end], " \r\n\t");
            if (inner.len >= 2 and inner[0] == '{' and inner[inner.len - 1] == '}') {
                return inner;
            }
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
        \\Here is the decomposition:
        \\```json
        \\{
        \\  "rationale": "Split spec hardening and HTTP auth into two atomic tickets",
        \\  "tickets": [
        \\    {"title": "Complete SPEC and INVARIANTS", "brief": "Document recovery paths", "kind": "maintenance", "priority": 1, "budget_cents": 200},
        \\    {"title": "Add HTTP Bearer auth", "brief": "Protect POST routes", "kind": "feature", "priority": 1, "budget_cents": 300}
        \\  ]
        \\}
        \\```
    ;

    var res = try intakeRequirement(&l, "META", "Harden spec and HTTP auth", sample);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), res.created_ticket_ids.items.len);
    try std.testing.expectEqual(@as(usize, 2), l.tickets.items.len);
    try std.testing.expectEqual(model.TicketKind.maintenance, l.tickets.items[0].kind);
    try std.testing.expectEqual(model.TicketKind.feature, l.tickets.items[1].kind);
}
