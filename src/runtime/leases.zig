const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const store_mod = @import("store.zig");

/// Worker leases (`leases` table): a worker owns a ticket while its lease is unexpired, so several
/// worker processes never run the same ticket, and a crashed worker's tickets free up on expiry.
/// Renewed after every step; released when the worker is done with the ticket for this cycle.
pub const default_ttl_s: i64 = 30 * 60;

pub const Lease = struct { ticket_id: []const u8, owner: []const u8, expires_at: i64 };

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
    limits.assert(ttl_s > 0);
    store.syncClock();
    const now = store.ledger.clock_unix;
    var st = try store.db.prepare(
        \\INSERT INTO leases(ticket_id, owner, expires_at) VALUES(?1, ?2, ?3)
        \\ON CONFLICT(ticket_id) DO UPDATE SET owner = excluded.owner, expires_at = excluded.expires_at
        \\WHERE leases.owner = excluded.owner OR leases.expires_at <= ?4
    );
    defer st.deinit();
    try st.bindText(1, ticket_id);
    try st.bindText(2, owner);
    try st.bindInt(3, now + ttl_s);
    try st.bindInt(4, now);
    _ = try st.step();
    return store.db.changes() == 1;
}

pub fn release(store: *store_mod.Store, ticket_id: []const u8, owner: []const u8) !void {
    var st = try store.db.prepare("DELETE FROM leases WHERE ticket_id = ?1 AND owner = ?2");
    defer st.deinit();
    try st.bindText(1, ticket_id);
    try st.bindText(2, owner);
    _ = try st.step();
}

/// Unexpired leases as a JSON array for telemetry/console.
pub fn activeJsonAlloc(store: *store_mod.Store, gpa: Allocator) ![]u8 {
    store.syncClock();
    var st = try store.db.prepare("SELECT ticket_id, owner, expires_at FROM leases WHERE expires_at > ?1 ORDER BY ticket_id");
    defer st.deinit();
    try st.bindInt(1, store.ledger.clock_unix);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '[');
    var n: usize = 0;
    while (try st.step()) : (n += 1) {
        if (n > 0) try out.append(gpa, ',');
        const l: Lease = .{ .ticket_id = st.columnText(0), .owner = st.columnText(1), .expires_at = st.columnInt(2) };
        const j = try std.json.Stringify.valueAlloc(gpa, l, .{});
        defer gpa.free(j);
        try out.appendSlice(gpa, j);
    }
    try out.append(gpa, ']');
    return out.toOwnedSlice(gpa);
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
    const pool = @import("pool.zig");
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
