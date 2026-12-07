const std = @import("std");
const limits = @import("../core/limits.zig");
const c = @import("sqlite_c");

/// Thin SQLite handle for the runtime shell (vendored amalgamation, see build.zig).
/// Bound text must outlive `step`: callers bind, step, then `reset` before freeing buffers.
pub const Db = struct {
    handle: *c.sqlite3,

    pub fn open(path: [:0]const u8) !Db {
        var h: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX;
        if (c.sqlite3_open_v2(path.ptr, &h, flags, null) != c.SQLITE_OK) {
            if (h) |hh| _ = c.sqlite3_close(hh);
            return error.SqliteOpenFailed;
        }
        var db: Db = .{ .handle = h.? };
        errdefer db.close();
        _ = c.sqlite3_busy_timeout(db.handle, 10_000);
        try db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;");
        return db;
    }

    pub fn close(self: *Db) void {
        _ = c.sqlite3_close_v2(self.handle);
    }

    pub fn exec(self: *Db, sql: [:0]const u8) !void {
        if (c.sqlite3_exec(self.handle, sql.ptr, null, null, null) != c.SQLITE_OK) {
            std.log.err("sqlite: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
            return error.SqliteExecFailed;
        }
    }

    /// Rows changed by the most recent INSERT/UPDATE/DELETE on this connection.
    pub fn changes(self: *Db) i64 {
        return c.sqlite3_changes64(self.handle);
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) !Stmt {
        var s: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &s, null) != c.SQLITE_OK) {
            std.log.err("sqlite: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
            return error.SqlitePrepareFailed;
        }
        return .{ .handle = s.? };
    }
};

pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn deinit(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
    }

    pub fn bindText(self: *Stmt, idx: c_int, text: []const u8) !void {
        limits.assert(idx >= 1);
        if (c.sqlite3_bind_text(self.handle, idx, text.ptr, @intCast(text.len), null) != c.SQLITE_OK) return error.SqliteBindFailed;
    }

    pub fn bindInt(self: *Stmt, idx: c_int, v: i64) !void {
        limits.assert(idx >= 1);
        if (c.sqlite3_bind_int64(self.handle, idx, v) != c.SQLITE_OK) return error.SqliteBindFailed;
    }

    /// True while a row is available; false once the statement is done.
    pub fn step(self: *Stmt) !bool {
        return switch (c.sqlite3_step(self.handle)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.SqliteStepFailed,
        };
    }

    pub fn reset(self: *Stmt) void {
        _ = c.sqlite3_reset(self.handle);
        _ = c.sqlite3_clear_bindings(self.handle);
    }

    /// Borrowed until the next step/reset.
    pub fn columnText(self: *Stmt, col: c_int) []const u8 {
        const p = c.sqlite3_column_text(self.handle, col) orelse return "";
        const n: usize = @intCast(c.sqlite3_column_bytes(self.handle, col));
        return p[0..n];
    }

    pub fn columnInt(self: *Stmt, col: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, col);
    }
};

test "db opens, writes in a transaction, and reads back" {
    const io = std.testing.io;
    const dir = ".factory/test-db";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);

    var db = try Db.open(dir ++ "/t.db");
    defer db.close();
    try db.exec("CREATE TABLE kv(k TEXT PRIMARY KEY, v INTEGER); BEGIN;");
    var ins = try db.prepare("INSERT INTO kv(k, v) VALUES(?1, ?2)");
    defer ins.deinit();
    try ins.bindText(1, "a");
    try ins.bindInt(2, 42);
    try std.testing.expect(!try ins.step());
    ins.reset();
    try db.exec("COMMIT;");

    var q = try db.prepare("SELECT k, v FROM kv");
    defer q.deinit();
    try std.testing.expect(try q.step());
    try std.testing.expectEqualStrings("a", q.columnText(0));
    try std.testing.expectEqual(@as(i64, 42), q.columnInt(1));
    try std.testing.expect(!try q.step());
}
