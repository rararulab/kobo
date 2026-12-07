const std = @import("std");
const limits = @import("../core/limits.zig");
const c = @import("sqlite_c");
const pg_db = @import("pg_db.zig");

/// The store's database: SQLite (`<state_dir>/kobo.db`, the default) or Postgres (`KOBO_DATABASE_URL`,
/// for workers on several hosts). Both take the same `?N` SQL; `pick` selects the few statements
/// whose dialects differ. Bound text must outlive `step`: bind, step, then `reset` before freeing.
pub const Db = union(enum) {
    sqlite: Sqlite,
    pg: *pg_db.PgDb,

    pub fn open(path: [:0]const u8) !Db {
        return .{ .sqlite = try Sqlite.open(path) };
    }

    pub fn openPg(io: std.Io, gpa: std.mem.Allocator, url: []const u8) !Db {
        return .{ .pg = try pg_db.PgDb.open(io, gpa, url) };
    }

    pub fn isPg(self: *const Db) bool {
        return self.* == .pg;
    }

    /// The statement for this backend's dialect.
    pub fn pick(self: *const Db, sqlite_sql: [:0]const u8, pg_sql: [:0]const u8) [:0]const u8 {
        return if (self.isPg()) pg_sql else sqlite_sql;
    }

    pub fn close(self: *Db) void {
        switch (self.*) {
            .sqlite => |*d| d.close(),
            .pg => |d| d.close(),
        }
    }

    pub fn exec(self: *Db, sql: [:0]const u8) !void {
        return switch (self.*) {
            .sqlite => |*d| d.exec(sql),
            .pg => |d| d.exec(sql),
        };
    }

    /// Rows changed by the most recent INSERT/UPDATE/DELETE.
    pub fn changes(self: *Db) i64 {
        return switch (self.*) {
            .sqlite => |*d| d.changes(),
            .pg => |d| d.changes(),
        };
    }

    /// A write transaction that excludes other writers (SQLite `BEGIN IMMEDIATE`).
    pub fn begin(self: *Db) !void {
        return switch (self.*) {
            .sqlite => |*d| d.exec("BEGIN IMMEDIATE;"),
            .pg => |d| d.begin(),
        };
    }

    pub fn commit(self: *Db) !void {
        return self.exec("COMMIT;");
    }

    pub fn rollback(self: *Db) !void {
        return self.exec("ROLLBACK;");
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) !Stmt {
        return switch (self.*) {
            .sqlite => |*d| .{ .sqlite = try d.prepare(sql) },
            .pg => |d| .{ .pg = try d.prepare(sql) },
        };
    }
};

pub const Stmt = union(enum) {
    sqlite: SqliteStmt,
    pg: pg_db.PgStmt,

    pub fn deinit(self: *Stmt) void {
        switch (self.*) {
            inline else => |*s| s.deinit(),
        }
    }
    pub fn bindText(self: *Stmt, idx: c_int, text: []const u8) !void {
        return switch (self.*) {
            inline else => |*s| s.bindText(idx, text),
        };
    }
    pub fn bindInt(self: *Stmt, idx: c_int, v: i64) !void {
        return switch (self.*) {
            inline else => |*s| s.bindInt(idx, v),
        };
    }
    /// True while a row is available; false once the statement is done.
    pub fn step(self: *Stmt) !bool {
        return switch (self.*) {
            inline else => |*s| s.step(),
        };
    }
    pub fn reset(self: *Stmt) void {
        switch (self.*) {
            inline else => |*s| s.reset(),
        }
    }
    /// Borrowed until the next step/reset.
    pub fn columnText(self: *Stmt, col: c_int) []const u8 {
        return switch (self.*) {
            inline else => |*s| s.columnText(col),
        };
    }
    pub fn columnInt(self: *Stmt, col: c_int) i64 {
        return switch (self.*) {
            inline else => |*s| s.columnInt(col),
        };
    }
};

/// Thin SQLite handle (vendored amalgamation, see build.zig).
const Sqlite = struct {
    handle: *c.sqlite3,

    pub fn open(path: [:0]const u8) !Sqlite {
        var h: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX;
        if (c.sqlite3_open_v2(path.ptr, &h, flags, null) != c.SQLITE_OK) {
            if (h) |hh| _ = c.sqlite3_close(hh);
            return error.SqliteOpenFailed;
        }
        var db: Sqlite = .{ .handle = h.? };
        errdefer db.close();
        _ = c.sqlite3_busy_timeout(db.handle, 10_000);
        try db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;");
        return db;
    }

    pub fn close(self: *Sqlite) void {
        _ = c.sqlite3_close_v2(self.handle);
    }

    pub fn exec(self: *Sqlite, sql: [:0]const u8) !void {
        if (c.sqlite3_exec(self.handle, sql.ptr, null, null, null) != c.SQLITE_OK) {
            std.log.err("sqlite: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
            return error.SqliteExecFailed;
        }
    }

    /// Rows changed by the most recent INSERT/UPDATE/DELETE on this connection.
    pub fn changes(self: *Sqlite) i64 {
        return c.sqlite3_changes64(self.handle);
    }

    pub fn prepare(self: *Sqlite, sql: [:0]const u8) !SqliteStmt {
        var s: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &s, null) != c.SQLITE_OK) {
            std.log.err("sqlite: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
            return error.SqlitePrepareFailed;
        }
        return .{ .handle = s.? };
    }
};

const SqliteStmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn deinit(self: *SqliteStmt) void {
        _ = c.sqlite3_finalize(self.handle);
    }

    pub fn bindText(self: *SqliteStmt, idx: c_int, text: []const u8) !void {
        limits.assert(idx >= 1);
        if (c.sqlite3_bind_text(self.handle, idx, text.ptr, @intCast(text.len), null) != c.SQLITE_OK) return error.SqliteBindFailed;
    }

    pub fn bindInt(self: *SqliteStmt, idx: c_int, v: i64) !void {
        limits.assert(idx >= 1);
        if (c.sqlite3_bind_int64(self.handle, idx, v) != c.SQLITE_OK) return error.SqliteBindFailed;
    }

    /// True while a row is available; false once the statement is done.
    pub fn step(self: *SqliteStmt) !bool {
        return switch (c.sqlite3_step(self.handle)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.SqliteStepFailed,
        };
    }

    pub fn reset(self: *SqliteStmt) void {
        _ = c.sqlite3_reset(self.handle);
        _ = c.sqlite3_clear_bindings(self.handle);
    }

    /// Borrowed until the next step/reset.
    pub fn columnText(self: *SqliteStmt, col: c_int) []const u8 {
        const p = c.sqlite3_column_text(self.handle, col) orelse return "";
        const n: usize = @intCast(c.sqlite3_column_bytes(self.handle, col));
        return p[0..n];
    }

    pub fn columnInt(self: *SqliteStmt, col: c_int) i64 {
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
