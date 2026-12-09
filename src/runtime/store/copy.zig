const std = @import("std");
const limits = @import("../../core/limits.zig");
const db_mod = @import("db.zig");
const schema = @import("schema.zig");

/// One-shot copy of a whole store (`kobo db copy-to <postgres-url>`): entity rows with their
/// versions, counters, events in order, intake jobs, holdouts, and the state tables (`kv`,
/// `usage`, `audits`). Leases are transient and skipped. The
/// destination must be empty, so a rerun cannot duplicate events. One destination transaction.
pub fn copyAll(src: *db_mod.Db, dst: *db_mod.Db) !u64 {
    if (try dst.scalarInt("SELECT count(*) FROM meta", .{}) > 0) return error.DestinationNotEmpty;
    try dst.begin();
    errdefer dst.rollback() catch {};
    var rows: u64 = 0;
    rows += try copyRows(src, dst, struct { key: []const u8, value: i64 }, "SELECT key, value FROM meta", "INSERT INTO meta(key, value) VALUES(?1, ?2)");
    inline for (schema.entity_tables) |t| {
        rows += try copyRows(src, dst, struct { id: []const u8, doc: []const u8, version: i64 }, "SELECT id, doc, version FROM " ++ t.name ++ " ORDER BY rowid", "INSERT INTO " ++ t.name ++ "(id, doc, version) VALUES(?1, ?2, ?3)");
    }
    rows += try copyRows(src, dst, struct { doc: []const u8 }, "SELECT doc FROM events ORDER BY id", "INSERT INTO events(doc) VALUES(?1)");
    rows += try copyRows(src, dst, struct { project_id: []const u8, requirement: []const u8, actor: []const u8, status: []const u8, result: []const u8, created_at: i64, updated_at: i64 },
        \\SELECT project_id, requirement, actor, status, result, created_at, updated_at FROM intake_jobs ORDER BY id
    ,
        \\INSERT INTO intake_jobs(project_id, requirement, actor, status, result, created_at, updated_at) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)
    );
    rows += try copyRows(src, dst, struct { project_id: []const u8, name: []const u8, script: []const u8, created_at: i64 },
        \\SELECT project_id, name, script, created_at FROM holdouts ORDER BY project_id, name
    ,
        \\INSERT INTO holdouts(project_id, name, script, created_at) VALUES(?1, ?2, ?3, ?4)
    );
    rows += try copyRows(src, dst, struct { key: []const u8, value: []const u8, updated_at: i64 }, "SELECT key, value, updated_at FROM kv", "INSERT INTO kv(key, value, updated_at) VALUES(?1, ?2, ?3)");
    rows += try copyRows(src, dst, struct { doc: []const u8 }, "SELECT doc FROM usage ORDER BY id", "INSERT INTO usage(doc) VALUES(?1)");
    rows += try copyRows(src, dst, struct { seq: i64, created_at: i64, markdown: []const u8 }, "SELECT seq, created_at, markdown FROM audits ORDER BY seq", "INSERT INTO audits(seq, created_at, markdown) VALUES(?1, ?2, ?3)");
    try dst.commit();
    return rows;
}

/// Every `select` row is bound, field by field, to `insert`.
fn copyRows(src: *db_mod.Db, dst: *db_mod.Db, comptime Row: type, comptime select: [:0]const u8, comptime insert: [:0]const u8) !u64 {
    var q = try src.query(Row, select, .{});
    defer q.deinit();
    var ins = try dst.prepare(insert);
    defer ins.deinit();
    var n: u64 = 0;
    while (try q.next()) |row| : (n += 1) {
        limits.assert(n < 100_000_000);
        try ins.run(row);
    }
    return n;
}

test "copyAll moves a store into an empty one and refuses a second time" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const store_mod = @import("../store.zig");
    const dir = ".factory/test-store-copy";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var a = try store_mod.Store.init(gpa, io, dir ++ "/a");
    defer a.deinit();
    _ = try a.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    try a.save();
    try a.holdoutPut("P", "suite.sh", "echo ok\n");
    try a.state.put("gateway", "{\"version\":1}");
    try a.state.appendUsage("{\"run_id\":\"r1\"}");
    try a.state.putAudit(3, 100, "# audit");
    var b = try store_mod.Store.init(gpa, io, dir ++ "/b");
    defer b.deinit();
    const rows = try copyAll(&a.db, &b.db);
    try std.testing.expect(rows > 5);
    try b.reload();
    try std.testing.expectEqual(@as(usize, 1), b.ledger.projects.items.len);
    const hs = try b.holdoutsLoad(gpa, "P");
    defer hs.deinit(gpa);
    try std.testing.expectEqualStrings("echo ok\n", hs.find("suite.sh").?.script);
    const usage = try b.state.usageTailJsonAlloc(gpa, 10);
    defer gpa.free(usage);
    try std.testing.expectEqualStrings("[{\"run_id\":\"r1\"}]", usage);
    try std.testing.expectEqual(@as(i64, 100), try b.state.lastAuditAt());
    try std.testing.expectError(error.DestinationNotEmpty, copyAll(&a.db, &b.db));
}
