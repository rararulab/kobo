const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const feedback = @import("feedback.zig");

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
pub const CommentReq = struct { ticket_id: []const u8, body: []const u8, actor: []const u8 = "platform" };
pub const IntakeReq = struct { project_id: []const u8, requirement: []const u8, actor: []const u8 = "" };

pub const Op = enum { create_ticket, resolve_gate, comment };

const parse_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Applies one command to the ledger. Returns the affected entity id (owned by the ledger).
pub fn apply(gpa: Allocator, l: *ledger_mod.Ledger, op: Op, body: []const u8) ![]const u8 {
    switch (op) {
        .create_ticket => {
            var p = try std.json.parseFromSlice(CreateTicketReq, gpa, body, parse_opts);
            defer p.deinit();
            const v = p.value;
            if (v.title.len == 0 or v.blocked_by.len > limits.max_ticket_deps) return error.InvalidRequest;
            const kind = model.ticketKindFromString(v.kind) orelse .feature;
            const t = try l.createTicket(v.project_id, v.title, if (v.brief.len > 0) v.brief else v.title, kind, @min(@as(u8, 3), v.priority), v.budget_cents);
            if (v.blocked_by.len > 0) try l.setBlockedBy(t.id, v.blocked_by);
            return t.id;
        },
        .resolve_gate => {
            var p = try std.json.parseFromSlice(ResolveGateReq, gpa, body, parse_opts);
            defer p.deinit();
            const g = try l.resolveHumanGate(p.value.gate_id, p.value.approve, p.value.note, p.value.extra_budget_cents);
            return g.id;
        },
        .comment => {
            var p = try std.json.parseFromSlice(CommentReq, gpa, body, parse_opts);
            defer p.deinit();
            if (std.mem.trim(u8, p.value.body, " \t\r\n").len == 0) return error.InvalidRequest;
            try feedback.applyPlatformComment(l, p.value.ticket_id, p.value.actor, p.value.body);
            return l.findTicket(p.value.ticket_id).?.id;
        },
    }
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
