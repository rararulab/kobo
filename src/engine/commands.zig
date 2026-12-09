const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const feedback = @import("github/feedback.zig");
const github = @import("github.zig");

/// Console/API commands as pure ledger transitions: parse, validate, mutate. Persistence and
/// retries live in `runtime/platform_ops.zig`.
pub const CreateTicketReq = struct {
    project_id: []const u8,
    title: []const u8,
    brief: []const u8 = "",
    kind: []const u8 = "feature",
    priority: u8 = 2,
    budget_cents: ?u64 = null,
    blocked_by: []const []const u8 = &.{},
};
pub const ResolveGateReq = struct { gate_id: []const u8, approve: bool, note: []const u8 = "Resolved via platform", extra_budget_cents: u64 = 0 };
/// Only Kobo opens `promote_live` (from paper evidence) and `plan_approval` (from planner intake).
pub const OpenGateReq = struct { project_id: []const u8, ticket_id: []const u8, category: model.GateCategory = .strategic_decision, prompt: []const u8 };
pub const CommentReq = struct { ticket_id: []const u8, body: []const u8, actor: []const u8 = "platform" };
pub const DescribeProjectReq = struct { project_id: []const u8, description: []const u8, actor: []const u8 = "platform" };
pub const IntakeReq = struct { project_id: []const u8, requirement: []const u8, actor: []const u8 = "" };

/// `POST /api/v1/tickets/actions` body. Each action reads only its own optional fields.
pub const TicketActionReq = struct {
    ticket_id: []const u8,
    action: []const u8 = "",
    actor: []const u8 = "platform",
    note: []const u8 = "",
    priority: ?u8 = null,
    title: ?[]const u8 = null,
    brief: ?[]const u8 = null,
    budget_cents: ?u64 = null,
};

pub const Op = enum {
    create_ticket,
    resolve_gate,
    comment,
    describe_project,
    // Founder steering of one ticket (`ticket_actions`).
    cancel_ticket,
    retry_ticket,
    hold_ticket,
    resume_ticket,
    set_priority,
    edit_ticket,
    set_budget,
};

/// `action` field of a steering request -> its command.
pub const ticket_actions = std.StaticStringMap(Op).initComptime(.{
    .{ "cancel", .cancel_ticket },
    .{ "retry", .retry_ticket },
    .{ "hold", .hold_ticket },
    .{ "resume", .resume_ticket },
    .{ "set_priority", .set_priority },
    .{ "edit", .edit_ticket },
    .{ "set_budget", .set_budget },
});

/// The command a steering request names, or `error.UnknownAction`.
pub fn ticketActionOp(gpa: Allocator, body: []const u8) !Op {
    var p = try std.json.parseFromSlice(struct { action: []const u8 = "" }, gpa, body, parse_opts);
    defer p.deinit();
    return ticket_actions.get(p.value.action) orelse error.UnknownAction;
}

const parse_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// The typed commands that callers with structs (CLI, MCP) apply without a JSON body.
pub fn createTicket(l: *ledger_mod.Ledger, v: CreateTicketReq) ![]const u8 {
    if (v.title.len == 0 or v.blocked_by.len > limits.max_ticket_deps) return error.InvalidRequest;
    const kind = std.meta.stringToEnum(model.TicketKind, v.kind) orelse .feature;
    const t = try l.createTicket(v.project_id, v.title, if (v.brief.len > 0) v.brief else v.title, kind, @min(@as(u8, 3), v.priority), v.budget_cents);
    if (v.blocked_by.len > 0) try l.setBlockedBy(t.id, v.blocked_by);
    return t.id;
}

pub fn resolveGate(l: *ledger_mod.Ledger, v: ResolveGateReq) ![]const u8 {
    return (try l.resolveHumanGate(v.gate_id, v.approve, v.note, v.extra_budget_cents)).id;
}

pub fn openGate(l: *ledger_mod.Ledger, v: OpenGateReq) ![]const u8 {
    if (v.category == .promote_live or v.category == .plan_approval) return error.GateIsKoboOnly;
    if (v.prompt.len == 0) return error.InvalidRequest;
    return (try l.openHumanGate(v.project_id, v.ticket_id, v.category, v.prompt)).id;
}

/// Applies one command to the ledger. Returns the affected entity id (owned by the ledger).
pub fn apply(gpa: Allocator, l: *ledger_mod.Ledger, op: Op, body: []const u8) ![]const u8 {
    switch (op) {
        .create_ticket => {
            var p = try std.json.parseFromSlice(CreateTicketReq, gpa, body, parse_opts);
            defer p.deinit();
            return createTicket(l, p.value);
        },
        .resolve_gate => {
            var p = try std.json.parseFromSlice(ResolveGateReq, gpa, body, parse_opts);
            defer p.deinit();
            return resolveGate(l, p.value);
        },
        .comment => {
            var p = try std.json.parseFromSlice(CommentReq, gpa, body, parse_opts);
            defer p.deinit();
            if (std.mem.trim(u8, p.value.body, " \t\r\n").len == 0) return error.InvalidRequest;
            try feedback.applyPlatformComment(l, p.value.ticket_id, p.value.actor, p.value.body);
            return l.findTicket(p.value.ticket_id).?.id;
        },
        .describe_project => {
            var p = try std.json.parseFromSlice(DescribeProjectReq, gpa, body, parse_opts);
            defer p.deinit();
            const proj = l.findProject(p.value.project_id) orelse return error.ProjectNotFound;
            const text = std.mem.trim(u8, p.value.description, " \t\r\n");
            if (!model.validDescription(text)) return error.InvalidRequest;
            proj.description = try l.dupeStr(text);
            try l.appendEvent("project.updated", p.value.actor, proj.id, proj.id, try l.fmtStr("description: {s}", .{text}));
            return proj.id;
        },
        .cancel_ticket, .retry_ticket, .hold_ticket, .resume_ticket, .set_priority, .edit_ticket, .set_budget => {
            var p = try std.json.parseFromSlice(TicketActionReq, gpa, body, parse_opts);
            defer p.deinit();
            const t = l.findTicket(p.value.ticket_id) orelse return error.TicketNotFound;
            // Finished tickets are history: only `retry` may bring a failed one back.
            if (t.stage.isTerminal() and !(op == .retry_ticket and t.stage == .failed)) return error.InvalidTransition;
            try applyTicketAction(l, t.id, op, p.value);
            const after = l.findTicket(p.value.ticket_id).?;
            after.updated_at = l.clock_unix;
            return after.id;
        },
    }
}

fn applyTicketAction(l: *ledger_mod.Ledger, ticket_id: []const u8, op: Op, req: TicketActionReq) !void {
    const t = l.findTicket(ticket_id).?;
    limits.assert(!t.stage.isTerminal() or (op == .retry_ticket and t.stage == .failed));
    const actor = if (req.actor.len > 0) req.actor else "platform";
    const note = try l.fmtStr("by @{s}{s}{s}", .{ actor, if (req.note.len > 0) ": " else "", req.note });
    switch (op) {
        .cancel_ticket => {
            // A pending gate would linger in the inbox; rejecting it also cancels the ticket.
            if (pendingGateFor(l, ticket_id)) |g| _ = try l.resolveHumanGate(g.id, false, note, 0);
            t.stage = .cancelled;
            t.next_step = try l.fmtStr("Cancelled {s}", .{note});
            limits.assert(t.stage.isTerminal());
            try l.appendEvent("ticket.cancelled", actor, t.project_id, ticket_id, note);
        },
        .retry_ticket => try retry(l, ticket_id, actor, note),
        .hold_ticket => {
            if (t.stage == .waiting_human) return error.InvalidTransition;
            _ = try l.openHumanGate(t.project_id, ticket_id, .strategic_decision, try l.fmtStr("On hold {s}", .{note}));
            limits.assert(t.stage == .waiting_human);
            try l.appendEvent("ticket.held", actor, t.project_id, ticket_id, note);
        },
        .resume_ticket => {
            const g = pendingGateFor(l, ticket_id) orelse return error.InvalidTransition;
            _ = try l.resolveHumanGate(g.id, true, note, 0);
            limits.assert(t.stage == .implementing);
            try l.appendEvent("ticket.resumed", actor, t.project_id, ticket_id, note);
        },
        .set_priority => {
            const pr = req.priority orelse return error.InvalidRequest;
            if (pr > 3) return error.InvalidRequest;
            const msg = try l.fmtStr("P{d} -> P{d} {s}", .{ t.priority, pr, note });
            t.priority = pr;
            try l.appendEvent("ticket.priority_changed", actor, t.project_id, ticket_id, msg);
        },
        .edit_ticket => try edit(l, t, actor, note, req),
        .set_budget => {
            const b = req.budget_cents orelse return error.InvalidRequest;
            // Below what is already spent the ticket would trip its budget gate on the next step.
            if (b < t.spent_cents or b > limits.max_budget_cents) return error.InvalidRequest;
            const msg = try l.fmtStr("{d}c -> {d}c {s}", .{ t.budget_cents, b, note });
            t.budget_cents = b;
            try l.appendEvent("ticket.budget_changed", actor, t.project_id, ticket_id, msg);
        },
        .create_ticket, .resolve_gate, .comment, .describe_project => unreachable,
    }
}

/// Failed, parked or in-flight tickets go back to implementing with fresh retry counters: for a
/// ticket past implementing this is "rework" (the founder saw something wrong in its candidate).
/// A parked ticket's gate is approved, which is exactly that transition (`Ledger.resolveHumanGate`).
fn retry(l: *ledger_mod.Ledger, ticket_id: []const u8, actor: []const u8, note: []const u8) !void {
    const t = l.findTicket(ticket_id).?;
    switch (t.stage) {
        .failed, .researching, .verifying, .reviewing, .holdout, .releasing => {
            t.stage = .implementing;
            t.verify_retries = 0;
            t.research_rounds = 0;
            t.release_retries = 0;
            t.next_step = try l.fmtStr("Retry {s}", .{note});
        },
        .waiting_human => {
            const g = pendingGateFor(l, ticket_id) orelse return error.InvalidTransition;
            _ = try l.resolveHumanGate(g.id, true, note, 0);
        },
        else => return error.InvalidTransition,
    }
    limits.assert(t.stage == .implementing and t.verify_retries == 0 and t.research_rounds == 0);
    try l.appendEvent("ticket.retried", actor, t.project_id, ticket_id, note);
}

/// A `[GH#N]` title keeps its prefix: issue sync and lifecycle labels find the issue through it.
fn edit(l: *ledger_mod.Ledger, t: *model.Ticket, actor: []const u8, note: []const u8, req: TicketActionReq) !void {
    const title = std.mem.trim(u8, req.title orelse "", " \t\r\n");
    const brief = std.mem.trim(u8, req.brief orelse "", " \t\r\n");
    if (title.len == 0 and brief.len == 0) return error.InvalidRequest;
    if (title.len > 0) {
        const issue = github.extractIssueNumber(t.title);
        t.title = if (issue != null and github.extractIssueNumber(title) == null)
            try l.fmtStr("[GH#{d}] {s}", .{ issue.?, title })
        else
            try l.dupeStr(title);
    }
    if (brief.len > 0) t.brief = try l.dupeStr(brief);
    limits.assert(t.title.len > 0);
    try l.appendEvent("ticket.edited", actor, t.project_id, t.id, note);
}

fn pendingGateFor(l: *ledger_mod.Ledger, ticket_id: []const u8) ?*model.HumanGate {
    for (l.gates.items) |*g| {
        if (g.status == .pending and std.mem.eql(u8, g.ticket_id, ticket_id)) return g;
    }
    return null;
}

/// Parses and validates a planner request against the ledger. Caller owns the result.
pub fn parseIntake(gpa: Allocator, l: *const ledger_mod.Ledger, body: []const u8) !std.json.Parsed(IntakeReq) {
    var p = try std.json.parseFromSlice(IntakeReq, gpa, body, parse_opts);
    errdefer p.deinit();
    if (p.value.requirement.len == 0 or l.findProjectConst(p.value.project_id) == null) return error.InvalidRequest;
    return p;
}

test "commands create, comment, and reject invalid input without I/O" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    const id = try apply(gpa, &l, .create_ticket, "{\"project_id\":\"P\",\"title\":\"A\",\"priority\":9}");
    try std.testing.expectEqualStrings("P-T1", id);
    try std.testing.expectEqual(@as(u8, 3), l.findTicket("P-T1").?.priority);
    try std.testing.expectError(error.InvalidRequest, apply(gpa, &l, .create_ticket, "{\"project_id\":\"P\",\"title\":\"\"}"));
    _ = try apply(gpa, &l, .comment, "{\"ticket_id\":\"P-T1\",\"body\":\"hi\",\"actor\":\"boss\"}");
    try std.testing.expectEqualStrings("- @boss: hi", l.findTicket("P-T1").?.human_feedback);
    try std.testing.expectError(error.InvalidRequest, apply(gpa, &l, .comment, "{\"ticket_id\":\"P-T1\",\"body\":\" \"}"));
    try std.testing.expectError(error.InvalidRequest, parseIntake(gpa, &l, "{\"project_id\":\"NOPE\",\"requirement\":\"x\"}"));
    var ok = try parseIntake(gpa, &l, "{\"project_id\":\"P\",\"requirement\":\"x\"}");
    ok.deinit();
}

test "describe_project sets, clears and validates the description; registering again keeps it" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = ".", .description = "from the CLI" });
    const p = l.findProject("P").?;
    try std.testing.expectEqualStrings("from the CLI", p.description);
    _ = try apply(gpa, &l, .describe_project, "{\"project_id\":\"P\",\"description\":\" 记账小工具 \",\"actor\":\"boss\"}");
    try std.testing.expectEqualStrings("记账小工具", p.description);
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." }); // what a re-adopt does
    try std.testing.expectEqualStrings("记账小工具", p.description);

    try std.testing.expectError(error.InvalidRequest, apply(gpa, &l, .describe_project, "{\"project_id\":\"P\",\"description\":\"a\\nb\"}"));
    const long = "{\"project_id\":\"P\",\"description\":\"" ++ "x" ** (limits.max_project_description_bytes + 1) ++ "\"}";
    try std.testing.expectError(error.InvalidRequest, apply(gpa, &l, .describe_project, long));
    try std.testing.expectError(error.ProjectNotFound, apply(gpa, &l, .describe_project, "{\"project_id\":\"NOPE\",\"description\":\"x\"}"));
    _ = try apply(gpa, &l, .describe_project, "{\"project_id\":\"P\",\"description\":\"\"}");
    try std.testing.expectEqualStrings("", p.description);

    // A row stored before the field existed.
    const old = try std.json.parseFromSlice(model.Project, gpa, "{\"id\":\"O\",\"name\":\"O\",\"repo_path\":\".\"}", .{});
    defer old.deinit();
    try std.testing.expectEqualStrings("", old.value.description);
}

fn testLedger(gpa: Allocator) !ledger_mod.Ledger {
    var l = ledger_mod.Ledger.init(gpa);
    errdefer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    _ = try l.createTicket("P", "[GH#4] Old title", "old brief", .feature, 2, 500);
    return l;
}

fn act(gpa: Allocator, l: *ledger_mod.Ledger, body: []const u8) ![]const u8 {
    return apply(gpa, l, try ticketActionOp(gpa, body), body);
}

fn lastEventKind(l: *const ledger_mod.Ledger) []const u8 {
    return l.pending_events.items[l.pending_events.items.len - 1].kind;
}

test "ticket actions: cancel rejects a pending gate and finished tickets refuse every action" {
    const gpa = std.testing.allocator;
    var l = try testLedger(gpa);
    defer l.deinit();
    _ = try l.openHumanGate("P", "P-T1", .billing_budget, "over budget");
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"cancel\",\"actor\":\"boss\"}");
    try std.testing.expectEqual(model.Stage.cancelled, l.findTicket("P-T1").?.stage);
    try std.testing.expectEqual(model.GateStatus.rejected, l.gates.items[0].status);
    try std.testing.expectEqualStrings("ticket.cancelled", lastEventKind(&l));
    for (ticket_actions.keys()) |a| {
        const body = try std.fmt.allocPrint(gpa, "{{\"ticket_id\":\"P-T1\",\"action\":\"{s}\",\"priority\":1,\"title\":\"x\",\"budget_cents\":900}}", .{a});
        defer gpa.free(body);
        try std.testing.expectError(error.InvalidTransition, act(gpa, &l, body));
    }
    try std.testing.expectError(error.UnknownAction, ticketActionOp(gpa, "{\"ticket_id\":\"P-T1\",\"action\":\"explode\"}"));
    try std.testing.expectError(error.TicketNotFound, act(gpa, &l, "{\"ticket_id\":\"NOPE\",\"action\":\"cancel\"}"));
}

test "ticket actions: retry restarts a failed or parked ticket with fresh counters" {
    const gpa = std.testing.allocator;
    var l = try testLedger(gpa);
    defer l.deinit();
    try std.testing.expectError(error.InvalidTransition, act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"retry\"}"));
    const t = l.findTicket("P-T1").?;
    t.stage = .failed;
    t.verify_retries = 2;
    t.research_rounds = 2;
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"retry\"}");
    try std.testing.expectEqual(model.Stage.implementing, t.stage);
    try std.testing.expectEqual(@as(u32, 0), t.verify_retries + t.research_rounds);
    try std.testing.expectEqualStrings("ticket.retried", lastEventKind(&l));

    _ = try l.openHumanGate("P", "P-T1", .strategic_decision, "stuck");
    t.verify_retries = 1;
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"retry\"}");
    try std.testing.expectEqual(model.Stage.implementing, t.stage);
    try std.testing.expectEqual(model.GateStatus.approved, l.gates.items[0].status);

    // In flight past implementing: retry is rework, back to implementing with fresh counters.
    t.stage = .reviewing;
    t.verify_retries = 1;
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"retry\"}");
    try std.testing.expectEqual(model.Stage.implementing, t.stage);
    try std.testing.expectEqual(@as(u32, 0), t.verify_retries);
    // Already implementing: nothing to retry.
    try std.testing.expectError(error.InvalidTransition, act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"retry\"}"));
}

test "ticket actions: hold parks behind a gate and resume approves it" {
    const gpa = std.testing.allocator;
    var l = try testLedger(gpa);
    defer l.deinit();
    try std.testing.expectError(error.InvalidTransition, act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"resume\"}"));
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"hold\",\"note\":\"wait for design\"}");
    try std.testing.expectEqual(model.Stage.waiting_human, l.findTicket("P-T1").?.stage);
    try std.testing.expectEqualStrings("ticket.held", lastEventKind(&l));
    try std.testing.expectError(error.InvalidTransition, act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"hold\"}"));
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"resume\"}");
    try std.testing.expectEqual(model.Stage.implementing, l.findTicket("P-T1").?.stage);
    try std.testing.expectEqual(model.GateStatus.approved, l.gates.items[0].status);
    try std.testing.expectEqualStrings("ticket.resumed", lastEventKind(&l));
}

test "ticket actions: priority, budget and edit validate their fields" {
    const gpa = std.testing.allocator;
    var l = try testLedger(gpa);
    defer l.deinit();
    const t = l.findTicket("P-T1").?;
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"set_priority\",\"priority\":0}");
    try std.testing.expectEqual(@as(u8, 0), t.priority);
    try std.testing.expectEqualStrings("ticket.priority_changed", lastEventKind(&l));
    try std.testing.expectError(error.InvalidRequest, act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"set_priority\",\"priority\":4}"));
    try std.testing.expectError(error.InvalidRequest, act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"set_priority\"}"));

    t.spent_cents = 300;
    try std.testing.expectError(error.InvalidRequest, act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"set_budget\",\"budget_cents\":200}"));
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"set_budget\",\"budget_cents\":2000}");
    try std.testing.expectEqual(@as(u64, 2000), t.budget_cents);
    try std.testing.expectEqualStrings("ticket.budget_changed", lastEventKind(&l));

    try std.testing.expectError(error.InvalidRequest, act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"edit\",\"title\":\" \"}"));
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"edit\",\"title\":\"New title\"}");
    try std.testing.expectEqualStrings("[GH#4] New title", t.title);
    try std.testing.expectEqualStrings("old brief", t.brief);
    _ = try act(gpa, &l, "{\"ticket_id\":\"P-T1\",\"action\":\"edit\",\"brief\":\"new brief\"}");
    try std.testing.expectEqualStrings("new brief", t.brief);
    try std.testing.expectEqualStrings("ticket.edited", lastEventKind(&l));
}

test "create_ticket refuses bad input instead of tripping an assertion" {
    const gpa = std.testing.allocator;
    var l = try testLedger(gpa);
    defer l.deinit();
    try std.testing.expectError(error.ProjectNotFound, apply(gpa, &l, .create_ticket, "{\"project_id\":\"\",\"title\":\"x\"}"));
    try std.testing.expectError(error.InvalidRequest, apply(gpa, &l, .create_ticket, "{\"project_id\":\"P\",\"title\":\"x\",\"blocked_by\":[\"P-T2\"]}"));
    try std.testing.expectError(error.InvalidRequest, l.createTicket("P", "", "b", .feature, 1, null));
}

test "only Kobo opens promote_live and plan_approval gates" {
    const gpa = std.testing.allocator;
    var l = try testLedger(gpa);
    defer l.deinit();
    for ([_]model.GateCategory{ .promote_live, .plan_approval }) |c| {
        try std.testing.expectError(error.GateIsKoboOnly, openGate(&l, .{ .project_id = "P", .ticket_id = "P-T1", .category = c, .prompt = "ship?" }));
    }
    const id = try openGate(&l, .{ .project_id = "P", .ticket_id = "P-T1", .prompt = "which db?" });
    try std.testing.expectEqual(model.GateStatus.pending, l.findGate(id).?.status);
}
