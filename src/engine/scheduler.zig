const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const budget = @import("budget.zig");
const plan_approval = @import("plan_approval.zig");
const ci_outage = @import("ci_outage.zig");

/// 100% Sans-I/O Scheduler Queue & Verify-Slot State Machine.
/// ZERO threads, ZERO mutexes, ZERO `std.Io`.
/// Concrete worker threads & mutexes live in `src/runtime/pool.zig`.
pub const ScheduleQueue = struct {
    gpa: Allocator,
    in_flight: std.StringHashMapUnmanaged(void) = .empty,
    active_verify_slots: u32 = 0,
    max_verify_slots: u32 = 1,
    /// Stages whose next step needs an agent group that is entirely cooling down (quota/auth).
    /// Tickets there are left untouched this cycle instead of failing with AllAgentsUnavailable.
    skip_stages: std.EnumSet(model.Stage) = .initEmpty(),
    /// Claims made so far, and the number of each project's latest claim (owned keys). Within a
    /// priority the project claimed longest ago goes first, so one project's backlog cannot
    /// starve another's.
    claims: u64 = 0,
    last_claim: std.StringHashMapUnmanaged(u64) = .empty,

    pub fn init(gpa: Allocator, max_verify_slots: u32) ScheduleQueue {
        limits.assert(max_verify_slots >= 1);
        return .{ .gpa = gpa, .max_verify_slots = max_verify_slots };
    }

    pub fn deinit(self: *ScheduleQueue) void {
        var it = self.in_flight.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.in_flight.deinit(self.gpa);
        var pit = self.last_claim.keyIterator();
        while (pit.next()) |k| self.gpa.free(k.*);
        self.last_claim.deinit(self.gpa);
    }

    pub fn claimNext(self: *ScheduleQueue, l: *ledger_mod.Ledger, project_filter: ?[]const u8) !?[]u8 {
        var best: ?*model.Ticket = null;
        for (l.tickets.items) |*t| {
            if (!self.isClaimable(l, t, project_filter)) continue;
            if (self.in_flight.contains(t.id)) continue;
            if (best == null or self.claimsBefore(t, best.?)) best = t;
        }
        const b = best orelse return null;
        try self.in_flight.put(self.gpa, try self.gpa.dupe(u8, b.id), {});
        try self.noteClaim(b.project_id);
        return try self.gpa.dupe(u8, b.id);
    }

    /// Priority first; on a tie, the project claimed longest ago (never claimed counts as 0);
    /// then ledger order, since a strict `before` keeps the earlier ticket.
    fn claimsBefore(self: *const ScheduleQueue, a: *const model.Ticket, b: *const model.Ticket) bool {
        if (a.priority != b.priority) return a.priority < b.priority;
        return (self.last_claim.get(a.project_id) orelse 0) < (self.last_claim.get(b.project_id) orelse 0);
    }

    fn noteClaim(self: *ScheduleQueue, project_id: []const u8) !void {
        limits.assert(project_id.len > 0);
        self.claims += 1;
        const gop = try self.last_claim.getOrPut(self.gpa, project_id);
        if (!gop.found_existing) {
            errdefer _ = self.last_claim.remove(project_id);
            gop.key_ptr.* = try self.gpa.dupe(u8, project_id);
        }
        gop.value_ptr.* = self.claims;
        limits.assert(self.last_claim.count() <= limits.max_projects);
    }

    pub fn isClaimable(self: *const ScheduleQueue, l: *const ledger_mod.Ledger, t: *const model.Ticket, project_filter: ?[]const u8) bool {
        if (!t.stage.isRunnable()) return false;
        if (self.skip_stages.contains(t.stage)) return false;
        if (project_filter) |pf| if (!std.mem.eql(u8, t.project_id, pf)) return false;
        // A project at its daily cap gets no new steps until the next UTC day.
        if (budget.capBlocksTicket(l, t.id)) return false;
        // A planned ticket waits for its `plan_approval` gate.
        if (plan_approval.blocksTicket(l, t)) return false;
        if (ci_outage.holdsTicket(l, t)) return false;
        return depsSatisfied(l, t);
    }

    pub fn countClaimable(self: *const ScheduleQueue, l: *const ledger_mod.Ledger, project_filter: ?[]const u8) usize {
        var n: usize = 0;
        for (l.tickets.items) |*t| {
            if (self.isClaimable(l, t, project_filter)) n += 1;
        }
        return n;
    }

    pub fn releaseTicket(self: *ScheduleQueue, ticket_id: []const u8) void {
        if (self.in_flight.fetchRemove(ticket_id)) |kv| self.gpa.free(kv.key);
    }

    pub fn tryAcquireVerifySlot(self: *ScheduleQueue) bool {
        if (self.active_verify_slots >= self.max_verify_slots) return false;
        self.active_verify_slots += 1;
        limits.assert(self.active_verify_slots <= self.max_verify_slots);
        return true;
    }

    pub fn releaseVerifySlot(self: *ScheduleQueue) void {
        limits.assert(self.active_verify_slots > 0);
        self.active_verify_slots -= 1;
    }
};

/// A dependency blocks until it is `.live`. A failed/cancelled dependency keeps blocking: a human
/// re-plans or removes it. An unknown id (deleted, typo) does not block, so bad data cannot deadlock.
pub fn depsSatisfied(l: *const ledger_mod.Ledger, t: *const model.Ticket) bool {
    limits.assert(t.blocked_by.len <= limits.max_ticket_deps);
    for (t.blocked_by) |dep_id| {
        const dep = l.findTicketConst(dep_id) orelse continue;
        if (dep.stage != .live) return false;
    }
    return true;
}

pub fn countRunnable(l: *const ledger_mod.Ledger, project_filter: ?[]const u8) usize {
    var n: usize = 0;
    for (l.tickets.items) |t| {
        if (!t.stage.isRunnable()) continue;
        if (project_filter) |pf| if (!std.mem.eql(u8, t.project_id, pf)) continue;
        n += 1;
    }
    return n;
}

pub fn countStage(l: *const ledger_mod.Ledger, stage: model.Stage) usize {
    var n: usize = 0;
    for (l.tickets.items) |t| if (t.stage == stage) {
        n += 1;
    };
    return n;
}

test "Sans-I/O ScheduleQueue claims priority order without overlap and bounds verify slots" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P1", .name = "P1", .repo_path = "." });
    _ = try l.createTicket("P1", "Low", "L", .feature, 2, null);
    _ = try l.createTicket("P1", "High", "H", .feature, 0, null);

    var q = ScheduleQueue.init(gpa, 1);
    defer q.deinit();

    const first = (try q.claimNext(&l, "P1")).?;
    defer gpa.free(first);
    try std.testing.expectEqualStrings("P1-T2", first);

    const second = (try q.claimNext(&l, "P1")).?;
    defer gpa.free(second);
    try std.testing.expectEqualStrings("P1-T1", second);
    try std.testing.expect((try q.claimNext(&l, "P1")) == null);

    try std.testing.expect(q.tryAcquireVerifySlot());
    try std.testing.expect(!q.tryAcquireVerifySlot());
    q.releaseVerifySlot();
    try std.testing.expect(q.tryAcquireVerifySlot());
}

test "Sans-I/O ScheduleQueue alternates projects within a priority instead of draining one" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });
    _ = try l.registerProject(.{ .id = "V", .name = "Venture", .repo_path = "." });
    // META's backlog comes first in the ledger; a P0 must still win outright.
    for (0..3) |_| _ = try l.createTicket("META", "m", "m", .feature, 2, null);
    for (0..2) |_| _ = try l.createTicket("V", "v", "v", .feature, 2, null);
    _ = try l.createTicket("V", "urgent", "u", .feature, 0, null);

    var q = ScheduleQueue.init(gpa, 1);
    defer q.deinit();
    const want = [_][]const u8{ "V-T6", "META-T1", "V-T4", "META-T2", "V-T5", "META-T3" };
    for (want) |id| {
        const got = (try q.claimNext(&l, null)).?;
        defer gpa.free(got);
        try std.testing.expectEqualStrings(id, got);
    }
    try std.testing.expect((try q.claimNext(&l, null)) == null);
}

test "Sans-I/O ScheduleQueue leaves tickets alone when their stage's agent group is cooling down" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P1", .name = "P1", .repo_path = "." });
    _ = try l.createTicket("P1", "Impl", "I", .feature, 0, null);
    _ = try l.createTicket("P1", "Verify", "V", .feature, 1, null);
    l.findTicket("P1-T1").?.stage = .implementing;
    l.findTicket("P1-T2").?.stage = .verifying;

    var q = ScheduleQueue.init(gpa, 1);
    defer q.deinit();
    q.skip_stages.insert(.implementing);
    try std.testing.expectEqual(@as(usize, 1), q.countClaimable(&l, null));
    const only = (try q.claimNext(&l, null)).?;
    defer gpa.free(only);
    try std.testing.expectEqualStrings("P1-T2", only);
    try std.testing.expect((try q.claimNext(&l, null)) == null);
}

test "Sans-I/O ScheduleQueue holds a ticket until every dependency is live" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P1", .name = "P1", .repo_path = "." });
    _ = try l.createTicket("P1", "Schema", "S", .feature, 2, null);
    _ = try l.createTicket("P1", "API", "A", .feature, 0, null);
    try l.setBlockedBy("P1-T2", &.{ "P1-T1", "P1-T404" });

    var q = ScheduleQueue.init(gpa, 1);
    defer q.deinit();
    // T2 has higher priority but waits on T1; the unknown T404 never blocks.
    const first = (try q.claimNext(&l, null)).?;
    defer gpa.free(first);
    try std.testing.expectEqualStrings("P1-T1", first);
    try std.testing.expect((try q.claimNext(&l, null)) == null);

    l.findTicket("P1-T1").?.stage = .live;
    const second = (try q.claimNext(&l, null)).?;
    defer gpa.free(second);
    try std.testing.expectEqualStrings("P1-T2", second);
}

test "Sans-I/O ScheduleQueue stops claiming a project at its daily cap until the next UTC day" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    const day0: i64 = 20_000 * std.time.s_per_day;
    l.setClock(day0 + 60);
    _ = try l.registerProject(.{ .id = "V", .name = "V", .repo_path = ".", .daily_cap_cents = 50 });
    _ = try l.registerProject(.{ .id = "META", .name = "K", .repo_path = "." });
    _ = try l.createTicket("V", "Capped", "C", .feature, 0, null);
    _ = try l.createTicket("META", "Uncapped", "U", .feature, 1, null);
    _ = try budget.charge(&l, "V", "V-T1", 50);
    _ = try budget.charge(&l, "META", "META-T2", 5000);

    var q = ScheduleQueue.init(gpa, 1);
    defer q.deinit();
    const only = (try q.claimNext(&l, null)).?;
    defer gpa.free(only);
    try std.testing.expectEqualStrings("META-T2", only);
    try std.testing.expect((try q.claimNext(&l, null)) == null);

    l.setClock(day0 + std.time.s_per_day);
    const next_day = (try q.claimNext(&l, null)).?;
    defer gpa.free(next_day);
    try std.testing.expectEqualStrings("V-T1", next_day);
}

test "the scheduler claims no planned ticket while its plan_approval gate is pending" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "V", .name = "V", .repo_path = "." });
    const tid = (try l.createTicket("V", "Planned", "P", .feature, 1, null)).id;
    const gate_id = (try plan_approval.holdForApproval(&l, "V", &.{tid})).?;
    var q = ScheduleQueue.init(gpa, 1);
    defer q.deinit();
    try std.testing.expect((try q.claimNext(&l, null)) == null);
    _ = try l.resolveHumanGate(gate_id, true, "go", 0);
    const claimed = (try q.claimNext(&l, null)).?;
    defer gpa.free(claimed);
    try std.testing.expectEqualStrings(tid, claimed);
}
