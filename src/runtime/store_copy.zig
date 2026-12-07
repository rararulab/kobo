const std = @import("std");
const limits = @import("../core/limits.zig");
const db_mod = @import("db.zig");
const entity_tables = @import("store_schema.zig").entity_tables;

/// One-shot copy of a whole store (`kobo db copy-to <postgres-url>`): entity rows with their
/// versions, counters, events in order, and intake jobs. Leases are transient and skipped. The
/// destination must be empty, so a rerun cannot duplicate events. One destination transaction.
pub fn copyAll(src: *db_mod.Db, dst: *db_mod.Db) !u64 {
    {
        var probe = try dst.prepare("SELECT 1 FROM meta LIMIT 1");
        defer probe.deinit();
        if (try probe.step()) return error.DestinationNotEmpty;
    }
    try dst.begin();
    errdefer dst.rollback() catch {};
    var rows: u64 = 0;
    rows += try copyRows(src, dst, "SELECT key, value FROM meta", "INSERT INTO meta(key, value) VALUES(?1, ?2)", "ti");
    inline for (entity_tables) |et| {
        rows += try copyRows(src, dst, "SELECT id, doc, version FROM " ++ et[0] ++ " ORDER BY rowid", "INSERT INTO " ++ et[0] ++ "(id, doc, version) VALUES(?1, ?2, ?3)", "tti");
    }
    rows += try copyRows(src, dst, "SELECT doc FROM events ORDER BY id", "INSERT INTO events(doc) VALUES(?1)", "t");
    rows += try copyRows(src, dst,
        \\SELECT project_id, requirement, actor, status, result, created_at, updated_at FROM intake_jobs ORDER BY id
    ,
        \\INSERT INTO intake_jobs(project_id, requirement, actor, status, result, created_at, updated_at) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)
    , "tttttii");
    try dst.commit();
    return rows;
}

/// `kinds`: one letter per column, `t` text or `i` integer.
fn copyRows(src: *db_mod.Db, dst: *db_mod.Db, comptime select: [:0]const u8, comptime insert: [:0]const u8, comptime kinds: []const u8) !u64 {
    var q = try src.prepare(select);
    defer q.deinit();
    var ins = try dst.prepare(insert);
    defer ins.deinit();
    var n: u64 = 0;
    while (try q.step()) : (n += 1) {
        limits.assert(n < 100_000_000);
        inline for (kinds, 0..) |k, i| {
            const col: c_int = @intCast(i);
            if (k == 't') try ins.bindText(col + 1, q.columnText(col)) else try ins.bindInt(col + 1, q.columnInt(col));
        }
        _ = try ins.step();
        ins.reset();
    }
    return n;
}

test "copyAll moves a store into an empty one and refuses a second time" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const store_mod = @import("store.zig");
    const dir = ".factory/test-store-copy";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var a = try store_mod.Store.init(gpa, io, dir ++ "/a");
    defer a.deinit();
    _ = try a.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    try a.save();
    var b = try store_mod.Store.init(gpa, io, dir ++ "/b");
    defer b.deinit();
    const rows = try copyAll(&a.db, &b.db);
    try std.testing.expect(rows > 2);
    try b.reload();
    try std.testing.expectEqual(@as(usize, 1), b.ledger.projects.items.len);
    try std.testing.expectError(error.DestinationNotEmpty, copyAll(&a.db, &b.db));
}
