const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const lease_policy = @import("../../engine/lease_policy.zig");
const store_mod = @import("../store.zig");

/// Worker leases (`leases` table): a worker owns a ticket while its lease is unexpired, so several
/// worker processes never run the same ticket, and a crashed worker's tickets free up on expiry.
/// Renewed before every step and, by the pool's `Keeper`, every `renew_interval_s` during one (a
/// step can run `limits.max_subprocess_seconds`, longer than the TTL); released when the worker
/// is done with the ticket for this cycle.
pub const default_ttl_s: i64 = 30 * 60;
pub const renew_interval_s: i64 = 5 * 60;
/// The keeper wakes once a second (so `stop` is prompt) for at most a week of pool run time.
const keeper_max_ticks: u32 = 7 * 24 * 3600;

comptime {
    if (renew_interval_s * 3 > default_ttl_s) @compileError("a lease must survive a few missed renewals");
}

/// Renews the leases a pool's workers hold while their steps run, from its own thread. Slot `i`
/// belongs to worker `i`. Every field but `stop` is guarded by the pool's ledger mutex, the same
/// one that guards the store; `driver.applyAndSave` reads a slot's `lease` under it to decide
/// whether a step outcome may be saved.
pub const Keeper = struct {
    store: *store_mod.Store,
    owner: []const u8,
    slots: [limits.max_workers]Slot = @splat(.{}),
    stop: std.atomic.Value(bool) = .init(false),

    pub const Slot = struct {
        ticket_id: ?[]const u8 = null,
        lease: lease_policy.LeaseState = .{},
    };

    /// Worker `slot` just acquired `ticket_id`'s lease. Caller holds the mutex.
    pub fn hold(self: *Keeper, slot: usize, ticket_id: []const u8) *const lease_policy.LeaseState {
        limits.assert(slot < self.slots.len and self.slots[slot].ticket_id == null);
        self.store.syncClock();
        self.slots[slot] = .{ .ticket_id = ticket_id, .lease = lease_policy.acquired(self.store.ledger.clock_unix) };
        return &self.slots[slot].lease;
    }

    /// Renews worker `slot`'s lease now (before each step). Caller holds the mutex. False when the
    /// lease is, or was at some point during this claim, another worker's.
    pub fn renewNow(self: *Keeper, slot: usize) bool {
        limits.assert(slot < self.slots.len and self.slots[slot].ticket_id != null);
        self.renewSlot(&self.slots[slot]);
        return !self.slots[slot].lease.lost;
    }

    /// Worker `slot` is done with its ticket. Caller holds the mutex.
    pub fn drop(self: *Keeper, slot: usize) void {
        limits.assert(slot < self.slots.len);
        self.slots[slot] = .{};
    }

    fn renewSlot(self: *Keeper, s: *Slot) void {
        const result: lease_policy.Renewal = if (tryAcquire(self.store, s.ticket_id.?, self.owner, default_ttl_s)) |held|
            (if (held) .renewed else .taken)
        else |_|
            .failed;
        s.lease = lease_policy.afterRenewal(s.lease, result, self.store.ledger.clock_unix, default_ttl_s);
    }

    /// Thread body: renews every held lease that is due until `stop` is set.
    pub fn run(self: *Keeper, mutex: *Io.Mutex) void {
        const io = self.store.io;
        for (0..keeper_max_ticks) |_| {
            if (self.stop.load(.acquire)) return;
            Io.sleep(io, .fromSeconds(1), .awake) catch return;
            mutex.lockUncancelable(io);
            defer mutex.unlock(io);
            self.store.syncClock();
            const now = self.store.ledger.clock_unix;
            for (&self.slots) |*s| {
                if (s.ticket_id == null or !lease_policy.renewDue(s.lease, now, renew_interval_s)) continue;
                self.renewSlot(s);
            }
        }
    }
};

/// "<host>:<random>" — unique per process, readable in the console.
pub fn newOwnerId(gpa: Allocator, io: Io) ![]u8 {
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = std.posix.gethostname(&host_buf) catch "worker";
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    return std.fmt.allocPrint(gpa, "{s}:{x}", .{ host, std.mem.readInt(u32, &rnd, .little) });
}

/// Takes or renews the lease. False when another live owner holds it.
pub fn tryAcquire(store: *store_mod.Store, ticket_id: []const u8, owner: []const u8, ttl_s: i64) !bool {
    return store.leaseAcquire(ticket_id, owner, ttl_s);
}

pub fn release(store: *store_mod.Store, ticket_id: []const u8, owner: []const u8) !void {
    return store.leaseRelease(ticket_id, owner);
}

/// Unexpired leases as a JSON array for telemetry/console.
pub fn activeJsonAlloc(store: *store_mod.Store, gpa: Allocator) ![]u8 {
    return store.leasesActiveJsonAlloc(gpa);
}

test "leases are exclusive per ticket, renewable by the owner, and free on release or expiry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-leases";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var a = try store_mod.Store.init(gpa, io, tmp_dir);
    defer a.deinit();
    var b = try store_mod.Store.init(gpa, io, tmp_dir);
    defer b.deinit();

    try std.testing.expect(try tryAcquire(&a, "T1", "host:a", 60));
    try std.testing.expect(!try tryAcquire(&b, "T1", "host:b", 60));
    try std.testing.expect(try tryAcquire(&a, "T1", "host:a", 60)); // renew
    try std.testing.expect(try tryAcquire(&b, "T2", "host:b", 60));
    const active = try activeJsonAlloc(&a, gpa);
    defer gpa.free(active);
    try std.testing.expect(std.mem.indexOf(u8, active, "\"owner\":\"host:a\"") != null);

    try release(&a, "T1", "host:a");
    try std.testing.expect(try tryAcquire(&b, "T1", "host:b", 60));

    // An expired lease is up for grabs.
    try b.db.exec("UPDATE leases SET expires_at = 0 WHERE ticket_id = 'T2';");
    try std.testing.expect(try tryAcquire(&a, "T2", "host:a", 60));
    const owner = try newOwnerId(gpa, io);
    defer gpa.free(owner);
    try std.testing.expect(std.mem.indexOfScalar(u8, owner, ':') != null);
}

test "worker pool skips a ticket another worker process holds and releases its own leases" {
    const pool = @import("../pool.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-leases-pool";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "L", .name = "L", .repo_path = ".", .budget_cents = 5000 });
    _ = try store.ledger.createTicket("L", "Theirs", "T", .feature, 0, 300);
    _ = try store.ledger.createTicket("L", "Mine", "M", .feature, 1, 300);
    try store.save();
    try std.testing.expect(try tryAcquire(&store, "L-T1", "other-host:1", 600));

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const sum = try pool.runParallelPool(&store, .{ .project_filter = "L", .concurrency = 2, .max_steps_per_ticket = 1, .hooks = .{
        .implement_cmd = "true",
        .verify_cmd = "true",
        .review_cmd = "true",
        .holdout_cmd = "true",
        .release_cmd = "true",
        .adr_dir = tmp_dir ++ "/adr",
        .candidate_sha_override = "sha-l",
    } }, &out.writer);
    try std.testing.expectEqual(@as(usize, 1), sum.tickets_processed);
    try std.testing.expect(store.ledger.findTicket("L-T1").?.stage == .queued);
    try std.testing.expect(store.ledger.findTicket("L-T2").?.stage != .queued);
    const active = try activeJsonAlloc(&store, gpa);
    defer gpa.free(active);
    try std.testing.expect(std.mem.indexOf(u8, active, "L-T1") != null);
    try std.testing.expect(std.mem.indexOf(u8, active, "L-T2") == null);
}

test "a step that finishes after its lease was taken is discarded, not saved" {
    const driver = @import("../driver.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-leases-keeper";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "K", .name = "K", .repo_path = ".", .budget_cents = 5000 });
    _ = try store.ledger.createTicket("K", "Long step", "L", .feature, 0, 300);
    try store.save();

    var keeper: Keeper = .{ .store = &store, .owner = "host:mine" };
    const lease = keeper.hold(0, "K-T1");
    try std.testing.expect(try tryAcquire(&store, "K-T1", "host:mine", default_ttl_s));
    const hooks: driver.StepHooks = .{ .implement_cmd = "true", .candidate_sha_override = "sha-k", .lease = lease };
    _ = try driver.tickTicket(&store, "K-T1", hooks); // queued -> implementing
    try std.testing.expect(keeper.renewNow(0));

    // Mid-step the lease expires and another worker takes it; the keeper's next renewal sees that.
    try store.db.exec("UPDATE leases SET expires_at = 0 WHERE ticket_id = 'K-T1';");
    try std.testing.expect(try tryAcquire(&store, "K-T1", "host:theirs", default_ttl_s));
    try std.testing.expect(!keeper.renewNow(0));
    try std.testing.expectError(error.LeaseLost, driver.tickTicket(&store, "K-T1", hooks));

    try store.reload();
    try std.testing.expectEqual(.implementing, store.ledger.findTicket("K-T1").?.stage);
    keeper.drop(0);
}
