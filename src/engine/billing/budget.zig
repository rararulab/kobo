//! Spend accounting and the project daily cap: pure decisions over the ledger.
//! Every charge goes through `charge`, so the per-day counter and its once-a-day ledger event
//! stay in step with `spent_cents`.

const std = @import("std");
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const ledger_mod = @import("../../core/ledger.zig");
const agent_context = @import("../agent/context.zig");

/// A venture's daily cap when it sets none: $20 a UTC day.
pub const default_venture_daily_cap_cents: u64 = 2000;

pub fn utcDay(unix: i64) i64 {
    return @divFloor(unix, std.time.s_per_day);
}

/// The project's daily cap in cents, null when uncapped. Unset means the default: Kobo itself
/// (META) is uncapped, every venture gets `default_venture_daily_cap_cents`. 0 opts out.
pub fn dailyCap(p: *const model.Project) ?u64 {
    const cap = p.daily_cap_cents orelse {
        if (std.mem.eql(u8, p.id, agent_context.kobo_project_id)) return null;
        return default_venture_daily_cap_cents;
    };
    return if (cap == 0) null else cap;
}

pub fn spentOn(p: *const model.Project, day: i64) u64 {
    return if (p.spend_day == day) p.day_spent_cents else 0;
}

/// True when the scheduler must stop claiming the project's tickets until the next UTC day.
pub fn dailyCapReached(p: *const model.Project, day: i64) bool {
    const cap = dailyCap(p) orelse return false;
    return spentOn(p, day) >= cap;
}

/// True when the ticket's project is at its daily cap now (ledger clock): no new steps today.
pub fn capBlocksTicket(l: *const ledger_mod.Ledger, ticket_id: []const u8) bool {
    const t = l.findTicketConst(ticket_id) orelse return false;
    const p = l.findProjectConst(t.project_id) orelse return false;
    return dailyCapReached(p, utcDay(l.clock_unix));
}

/// Charges a step to the project (and ticket, when `ticket_id` names one; planner jobs pass "").
/// Returns true when the ticket or project is now over its total budget.
pub fn charge(l: *ledger_mod.Ledger, project_id: []const u8, ticket_id: []const u8, cents: u64) !bool {
    limits.assert(cents <= limits.max_budget_cents);
    const exceeded = try l.chargeCost(project_id, ticket_id, cents);
    const p = l.findProject(project_id) orelse return exceeded;
    const today = utcDay(l.clock_unix);
    if (p.spend_day != today) {
        p.spend_day = today;
        p.day_spent_cents = 0;
    }
    p.day_spent_cents += cents;
    limits.assert(spentOn(p, today) == p.day_spent_cents);
    if (dailyCapReached(p, today) and p.cap_event_day != today) {
        p.cap_event_day = today;
        const msg = try std.fmt.allocPrint(l.gpa, "Daily cap reached for {s}: {d}/{d}c today (UTC); no new steps until tomorrow", .{ p.id, p.day_spent_cents, dailyCap(p).? });
        defer l.gpa.free(msg);
        try l.appendEvent("budget.daily_cap_reached", "budget-monitor", p.id, ticket_id, msg);
    }
    return exceeded;
}

test "daily cap defaults: ventures $20, META uncapped, 0 opts out" {
    try std.testing.expectEqual(@as(?u64, 2000), dailyCap(&.{ .id = "V", .name = "v", .repo_path = "." }));
    try std.testing.expectEqual(@as(?u64, null), dailyCap(&.{ .id = "META", .name = "k", .repo_path = "." }));
    try std.testing.expectEqual(@as(?u64, 500), dailyCap(&.{ .id = "META", .name = "k", .repo_path = ".", .daily_cap_cents = 500 }));
    try std.testing.expectEqual(@as(?u64, null), dailyCap(&.{ .id = "V", .name = "v", .repo_path = ".", .daily_cap_cents = 0 }));
}

test "charging past the daily cap records one event per day and resets the next UTC day" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    const day0: i64 = 20_000 * std.time.s_per_day;
    l.setClock(day0 + 3600);
    _ = try l.registerProject(.{ .id = "V", .name = "v", .repo_path = ".", .daily_cap_cents = 100 });
    const tid = (try l.createTicket("V", "T", "b", .feature, 1, 10_000)).id;
    const drained = try l.drainPendingEventsJsonlAlloc(gpa);
    gpa.free(drained);

    _ = try charge(&l, "V", tid, 60);
    try std.testing.expect(!dailyCapReached(l.findProjectConst("V").?, utcDay(l.clock_unix)));
    for (0..3) |_| _ = try charge(&l, "V", tid, 60);
    const p = l.findProjectConst("V").?;
    try std.testing.expect(dailyCapReached(p, utcDay(l.clock_unix)));
    try std.testing.expectEqual(@as(u64, 240), p.spent_cents);
    const evs = try l.drainPendingEventsJsonlAlloc(gpa);
    defer gpa.free(evs);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, evs, "budget.daily_cap_reached"));

    // Next UTC day: the counter restarts and the project is claimable again.
    l.setClock(day0 + std.time.s_per_day + 60);
    try std.testing.expect(!dailyCapReached(p, utcDay(l.clock_unix)));
    _ = try charge(&l, "V", "", 5); // a planner job: project only
    try std.testing.expectEqual(@as(u64, 5), p.day_spent_cents);
    try std.testing.expectEqual(@as(u64, 245), p.spent_cents);
}

test "hard cap is the default: a ticket over budget stops at a billing_budget gate" {
    const blueprint = @import("../blueprint.zig");
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "p", .repo_path = ".", .budget_cents = 10_000 });
    const tid = (try l.createTicket("P", "T", "b", .feature, 1, 100)).id;
    var a0 = try blueprint.beginStep(&l, tid);
    defer a0.deinit(gpa);
    // Verify steps are charged too: one pushes the ticket over without another implement.
    _ = try blueprint.applyStepOutcome(&l, tid, .{ .implement = .{ .passed = true, .candidate_sha = "s", .cost_cents = 60 } });
    _ = try blueprint.applyStepOutcome(&l, tid, .{ .verify = .{ .passed = true, .cost_cents = 50 } });
    try std.testing.expectEqual(@as(u64, 110), l.findTicketConst(tid).?.spent_cents);
    var a1 = try blueprint.beginStep(&l, tid);
    defer a1.deinit(gpa);
    try std.testing.expectEqual(model.Stage.waiting_human, a1.completed.new_stage);
    try std.testing.expectEqual(model.GateCategory.billing_budget, l.gates.items[0].category);
}
