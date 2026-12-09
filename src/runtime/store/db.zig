const std = @import("std");
const limits = @import("../../core/limits.zig");
const c = @import("sqlite_c");
const pg_db = @import("pg_db.zig");

/// The store's database: SQLite (`<state_dir>/kobo.db`, the default) or Postgres (`KOBO_DATABASE_URL`,
/// for workers on several hosts). Both take the same `?N` SQL; `pick` selects the few statements
/// whose dialects differ.
///
/// Typed surface (TigerBeetle-style: the Zig type is the contract, comptime does the plumbing):
/// arguments are a tuple bound to `?1..?N` by position (strings as text, integers as i64), and
/// rows decode into a struct whose fields map to the selected columns in order (`[]const u8` or
/// `i64`). Borrowed text in a row is valid until the next `next`/`deinit`.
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

    /// Runs one statement that returns no rows; returns the number of rows it changed.
    pub fn run(self: *Db, sql: [:0]const u8, args: anytype) !i64 {
        if (self.isPg()) return self.pg.run(sql, args);
        var st = try self.prepare(sql);
        defer st.deinit();
        try st.run(args);
        return self.sqlite.changes();
    }

    /// Rows of `sql` decoded as `Row`; iterate with `next`, then `deinit`.
    pub fn query(self: *Db, comptime Row: type, sql: [:0]const u8, args: anytype) !Query(Row) {
        var st = try self.prepare(sql);
        errdefer st.deinit();
        try st.bindAll(args);
        return .{ .stmt = st };
    }

    /// The single integer `sql` selects (`count(*)`, `max(id)`, ...).
    pub fn scalarInt(self: *Db, sql: [:0]const u8, args: anytype) !i64 {
        var q = try self.query(struct { v: i64 }, sql, args);
        defer q.deinit();
        const row = try q.next() orelse return error.NoRow;
        return row.v;
    }

    /// The single text value `sql` selects (an aggregated JSON array, ...), owned by the caller.
    pub fn scalarTextAlloc(self: *Db, gpa: std.mem.Allocator, sql: [:0]const u8, args: anytype) ![]u8 {
        var q = try self.query(struct { v: []const u8 }, sql, args);
        defer q.deinit();
        const row = try q.next() orelse return error.NoRow;
        return gpa.dupe(u8, row.v);
    }

    /// The first `max` rows of `sql` as a JSON array of objects, keyed by `Row`'s field names.
    /// Serialized here, not by the database, so SQLite and Postgres return the same bytes.
    pub fn rowsJsonAlloc(self: *Db, gpa: std.mem.Allocator, comptime Row: type, sql: [:0]const u8, args: anytype, max: u32) ![]u8 {
        var q = try self.query(Row, sql, args);
        defer q.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginArray();
        for (0..max) |_| try jw.write(try q.next() orelse break);
        try jw.endArray();
        return out.toOwnedSlice();
    }

    /// The first `max` values of the `doc` column `sql` selects (stored JSON), joined: `opener`,
    /// the docs separated by `sep`, then `closer`. With no `opener` (JSONL), no rows give "".
    pub fn docsJoinedAlloc(self: *Db, gpa: std.mem.Allocator, sql: [:0]const u8, args: anytype, max: u32, opener: []const u8, sep: []const u8, closer: []const u8) ![]u8 {
        var q = try self.query(struct { doc: []const u8 }, sql, args);
        defer q.deinit();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, opener);
        var n: u32 = 0;
        while (n < max) : (n += 1) {
            const row = try q.next() orelse break;
            if (n > 0) try out.appendSlice(gpa, sep);
            try out.appendSlice(gpa, row.doc);
        }
        if (n > 0 or opener.len > 0) try out.appendSlice(gpa, closer);
        return out.toOwnedSlice(gpa);
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) !Stmt {
        return switch (self.*) {
            .sqlite => |*d| .{ .sqlite = try d.prepare(sql) },
            .pg => |d| .{ .pg = try d.prepare(sql) },
        };
    }
};

/// The store's second connection, for work done off the main thread: pool workers record runs
/// (`run_log.zig`) and gateway state (`state_db.zig`) while the store's main connection is busy
/// or inside a transaction on another thread. Every statement runs under `mutex`. Heap-allocated
/// so its address survives `Store` being moved.
pub const SideDb = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    db: Db,
    mutex: std.Io.Mutex = .init,

    /// The SQLite file at `sqlite_path`, or `database_url` (Postgres) when set.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, sqlite_path: [:0]const u8, database_url: ?[]const u8) !*SideDb {
        const self = try gpa.create(SideDb);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .db = if (database_url) |u| try Db.openPg(io, gpa, u) else try Db.open(sqlite_path),
        };
        return self;
    }

    pub fn close(self: *SideDb) void {
        self.db.close();
        self.gpa.destroy(self);
    }

    pub fn lock(self: *SideDb) void {
        self.mutex.lockUncancelable(self.io);
    }

    pub fn unlock(self: *SideDb) void {
        self.mutex.unlock(self.io);
    }
};

pub fn Query(comptime Row: type) type {
    return struct {
        stmt: Stmt,

        pub fn next(self: *@This()) !?Row {
            if (!try self.stmt.step()) return null;
            return self.stmt.row(Row);
        }

        pub fn deinit(self: *@This()) void {
            self.stmt.deinit();
        }
    };
}

pub const Stmt = union(enum) {
    sqlite: SqliteStmt,
    pg: pg_db.PgStmt,

    /// Binds a tuple (or a row struct) to `?1..?N` by field order: integers as i64, the rest as text.
    pub fn bindAll(self: *Stmt, args: anytype) !void {
        inline for (std.meta.fields(@TypeOf(args)), 1..) |f, i| {
            const a = @field(args, f.name);
            switch (@typeInfo(f.type)) {
                .int, .comptime_int => try self.bindInt(i, @intCast(a)),
                else => try self.bindText(i, a),
            }
        }
    }

    /// Rebinds `args` and runs to completion: reuse one prepared write across many rows.
    pub fn run(self: *Stmt, args: anytype) !void {
        self.reset();
        try self.bindAll(args);
        if (try self.step()) return error.UnexpectedRow;
    }

    /// The current row as `Row`: field i <- column i.
    pub fn row(self: *Stmt, comptime Row: type) Row {
        var r: Row = undefined;
        inline for (std.meta.fields(Row), 0..) |f, i| {
            @field(r, f.name) = switch (f.type) {
                []const u8 => self.columnText(i),
                i64 => self.columnInt(i),
                else => @compileError("row field " ++ f.name ++ ": use []const u8 or i64"),
            };
        }
        return r;
    }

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

/// Thin SQLite handle (amalgamation, see build.zig).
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

test "typed queries bind tuples and decode rows by field order" {
    const io = std.testing.io;
    const dir = ".factory/test-db";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);

    var db = try Db.open(dir ++ "/t.db");
    defer db.close();
    try db.exec("CREATE TABLE kv(k TEXT PRIMARY KEY, v INTEGER);");
    try db.begin();
    var ins = try db.prepare("INSERT INTO kv(k, v) VALUES(?1, ?2)");
    defer ins.deinit();
    try ins.run(.{ "a", 42 });
    try ins.run(.{ "b", @as(u32, 7) });
    try db.commit();
    try std.testing.expectEqual(@as(i64, 1), try db.run("UPDATE kv SET v = v + 1 WHERE k = ?1", .{"b"}));

    var q = try db.query(struct { k: []const u8, v: i64 }, "SELECT k, v FROM kv ORDER BY k", .{});
    defer q.deinit();
    const a = (try q.next()).?;
    try std.testing.expectEqualStrings("a", a.k);
    try std.testing.expectEqual(@as(i64, 42), a.v);
    try std.testing.expectEqual(@as(i64, 8), (try q.next()).?.v);
    try std.testing.expect(try q.next() == null);
    try std.testing.expectEqual(@as(i64, 2), try db.scalarInt("SELECT count(*) FROM kv", .{}));
}
