const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const ledger_mod = @import("../../core/ledger.zig");

/// 100% Sans-I/O plan approval: the tickets one planner intake creates wait in `queued` behind a
/// single `plan_approval` gate until a human approves the plan (rejecting cancels them, in
/// `Ledger.resolveHumanGate`). A project with `blueprint.auto_approve_plans` skips the gate.
pub fn needsApproval(p: *const model.Project) bool {
    return !p.blueprint.auto_approve_plans;
}

/// True while the ticket's plan gate is pending. An unknown gate id does not block, so bad data
/// cannot park a ticket forever.
pub fn blocksTicket(l: *const ledger_mod.Ledger, t: *const model.Ticket) bool {
    if (t.plan_gate_id.len == 0) return false;
    for (l.gates.items) |g| {
        if (std.mem.eql(u8, g.id, t.plan_gate_id)) return g.status == .pending;
    }
    return false;
}

/// The gate prompt: the planned tickets with their titles and budgets, in Chinese.
pub fn promptAlloc(gpa: Allocator, l: *const ledger_mod.Ledger, project_id: []const u8, ticket_ids: []const []const u8) ![]u8 {
    limits.assert(ticket_ids.len > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "规划器为项目 {s} 拆出 {d} 个工单，批准后开始执行，拒绝则全部取消：", .{ project_id, ticket_ids.len });
    for (ticket_ids) |id| {
        const t = l.findTicketConst(id) orelse continue;
        try out.print(gpa, "\n- {s}「{s}」预算 ${d}.{d:0>2}", .{ t.id, t.title, t.budget_cents / 100, t.budget_cents % 100 });
    }
    return out.toOwnedSlice(gpa);
}

/// Parks a fresh plan behind one `plan_approval` gate when the project requires it. Returns the
/// gate id (owned by the ledger), or null when the plan may start at once.
pub fn holdForApproval(l: *ledger_mod.Ledger, project_id: []const u8, ticket_ids: []const []const u8) !?[]const u8 {
    const p = l.findProjectConst(project_id) orelse return error.ProjectNotFound;
    if (!needsApproval(p) or ticket_ids.len == 0) return null;
    const prompt = try promptAlloc(l.gpa, l, project_id, ticket_ids);
    defer l.gpa.free(prompt);
    const gate = try l.openHumanGate(project_id, "", .plan_approval, prompt);
    const gate_id = gate.id;
    for (ticket_ids) |id| {
        const t = l.findTicket(id) orelse continue;
        limits.assert(t.stage == .queued and t.plan_gate_id.len == 0);
        t.plan_gate_id = gate_id;
        t.next_step = try l.fmtStr("Waiting on plan approval {s}", .{gate_id});
    }
    return gate_id;
}

test "a plan waits behind one gate: approval releases its tickets, rejection cancels them" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    const a = (try l.createTicket("P", "Schema", "S", .feature, 1, 300)).id;
    const b = (try l.createTicket("P", "API", "A", .feature, 1, 1250)).id;
    const ids = [_][]const u8{ a, b };

    const gate_id = (try holdForApproval(&l, "P", &ids)).?;
    try std.testing.expectEqual(@as(usize, 1), l.gates.items.len);
    const g = l.gates.items[0];
    try std.testing.expectEqual(model.GateCategory.plan_approval, g.category);
    try std.testing.expectEqualStrings("", g.ticket_id);
    try std.testing.expect(std.mem.indexOf(u8, g.prompt, "P-T1「Schema」预算 $3.00") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.prompt, "P-T2「API」预算 $12.50") != null);
    for (ids) |id| {
        const t = l.findTicketConst(id).?;
        try std.testing.expectEqual(model.Stage.queued, t.stage);
        try std.testing.expect(blocksTicket(&l, t));
    }

    _ = try l.resolveHumanGate(gate_id, true, "ok", 0);
    for (ids) |id| {
        const t = l.findTicketConst(id).?;
        try std.testing.expectEqual(model.Stage.queued, t.stage);
        try std.testing.expect(!blocksTicket(&l, t));
    }

    const c = (try l.createTicket("P", "Later", "L", .feature, 1, null)).id;
    const second = (try holdForApproval(&l, "P", &.{c})).?;
    _ = try l.resolveHumanGate(second, false, "not now", 0);
    try std.testing.expectEqual(model.Stage.cancelled, l.findTicketConst(c).?.stage);
    try std.testing.expectEqual(model.Stage.queued, l.findTicketConst(a).?.stage); // other plans untouched
}

test "a project that opts out starts its plans at once" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = ".", .blueprint = .{ .auto_approve_plans = true } });
    const t = (try l.createTicket("META", "Self", "S", .feature, 1, null)).id;
    try std.testing.expect((try holdForApproval(&l, "META", &.{t})) == null);
    try std.testing.expectEqual(@as(usize, 0), l.gates.items.len);
    try std.testing.expect(!blocksTicket(&l, l.findTicketConst(t).?));
}
