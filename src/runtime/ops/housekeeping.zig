const std = @import("std");
const limits = @import("../../core/limits.zig");
const db_mod = @import("../store/db.zig");

/// Loop bookkeeping kept in `kv`: the daily retention sweep of the append-only tables (`events`,
/// `usage`, `audits`; `runs` prunes itself in `run_log.zig`) and the time of the last completed
/// loop cycle (`/metrics`). Values are the unix second as a JSON number.
pub const sweep_key = "retention_sweep";
pub const loop_cycle_key = "loop_last_cycle";

pub const Swept = struct { events: u32 = 0, usage: u32 = 0, audits: u32 = 0 };

/// Deletes rows past retention when no sweep ran in the last `retention_sweep_interval_s`;
/// null when one did. The claim is one conditional upsert, so of several processes only one sweeps
/// per day. Each table is best-effort: a failed delete is logged and retried tomorrow.
pub fn sweepIfDue(db: *db_mod.Db, now: i64) !?Swept {
    limits.assert(now > limits.usage_retention_s);
    if (!try claimSweep(db, now)) return null;
    const swept: Swept = .{
        .events = deleteOlder(db, "events", db.pick(
            "DELETE FROM events WHERE json_extract(doc, '$.timestamp') < ?1",
            "DELETE FROM events WHERE (doc::jsonb->>'timestamp')::bigint < ?1",
        ), now - limits.events_retention_s),
        .usage = deleteOlder(db, "usage", db.pick(
            "DELETE FROM usage WHERE json_extract(doc, '$.timestamp') < ?1",
            "DELETE FROM usage WHERE (doc::jsonb->>'timestamp')::bigint < ?1",
        ), now - limits.usage_retention_s),
        .audits = deleteOlder(db, "audits", "DELETE FROM audits WHERE created_at < ?1", now - limits.audits_retention_s),
    };
    return swept;
}

fn claimSweep(db: *db_mod.Db, now: i64) !bool {
    var buf: [24]u8 = undefined;
    const value = std.fmt.bufPrint(&buf, "{d}", .{now}) catch unreachable;
    const n = try db.run(
        \\INSERT INTO kv(key, value, updated_at) VALUES(?1, ?2, ?3)
        \\ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
        \\WHERE kv.updated_at <= ?4
    , .{ sweep_key, value, now, now - limits.retention_sweep_interval_s });
    limits.assert(n == 0 or n == 1);
    return n == 1;
}

fn deleteOlder(db: *db_mod.Db, table: []const u8, sql: [:0]const u8, cutoff: i64) u32 {
    limits.assert(cutoff > 0);
    const n = db.run(sql, .{cutoff}) catch |err| {
        std.log.warn("retention: sweep {s}: {s}", .{ table, @errorName(err) });
        return 0;
    };
    limits.assert(n >= 0);
    return @intCast(@min(n, std.math.maxInt(u32)));
}

/// Records that a `kobo loop` cycle ran to its end.
pub fn recordLoopCycle(db: *db_mod.Db, now: i64) !void {
    limits.assert(now > 0);
    var buf: [24]u8 = undefined;
    const value = std.fmt.bufPrint(&buf, "{d}", .{now}) catch unreachable;
    _ = try db.run(
        \\INSERT INTO kv(key, value, updated_at) VALUES(?1, ?2, ?3)
        \\ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
    , .{ loop_cycle_key, value, now });
}

/// When the last loop cycle finished (unix seconds); 0 when none has.
pub fn lastLoopCycleAt(db: *db_mod.Db) !i64 {
    return db.scalarInt("SELECT coalesce(max(updated_at), 0) FROM kv WHERE key = ?1", .{loop_cycle_key});
}

test "retention sweeps old events, usage and audits at most once a day" {
    const store_mod = @import("../store.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-housekeeping";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    try expectSweep(&s.db);
}

/// Shared with the Postgres store test: the sweep's SQL differs per dialect.
pub fn expectSweep(db: *db_mod.Db) !void {
    const day: i64 = 24 * 3600;
    const now: i64 = 1_800_000_000;
    try db.exec("DELETE FROM kv; DELETE FROM events; DELETE FROM usage; DELETE FROM audits;");
    inline for (.{ "events", "usage" }) |table| {
        for ([_]i64{ now - 200 * day, now - 100 * day, now - day }) |ts| {
            var buf: [64]u8 = undefined;
            const doc = try std.fmt.bufPrint(&buf, "{{\"timestamp\":{d},\"kind\":\"k\"}}", .{ts});
            _ = try db.run("INSERT INTO " ++ table ++ "(doc) VALUES(?1)", .{doc});
        }
    }
    _ = try db.run("INSERT INTO audits(seq, created_at, markdown) VALUES(1, ?1, 'old'), (2, ?2, 'new')", .{ now - 91 * day, now - day });

    const swept = (try sweepIfDue(db, now)).?;
    try std.testing.expectEqual(Swept{ .events = 2, .usage = 1, .audits = 1 }, swept);
    try std.testing.expectEqual(@as(i64, 1), try db.scalarInt("SELECT count(*) FROM events", .{}));
    try std.testing.expectEqual(@as(i64, 2), try db.scalarInt("SELECT count(*) FROM usage", .{}));
    try std.testing.expectEqual(@as(i64, 1), try db.scalarInt("SELECT count(*) FROM audits", .{}));

    // Within the day another process (or cycle) finds the sweep already claimed.
    try std.testing.expect(try sweepIfDue(db, now + day - 1) == null);
    try std.testing.expect(try sweepIfDue(db, now + day) != null);

    try std.testing.expectEqual(@as(i64, 0), try lastLoopCycleAt(db));
    try recordLoopCycle(db, now);
    try recordLoopCycle(db, now + 60);
    try std.testing.expectEqual(now + 60, try lastLoopCycleAt(db));
}
