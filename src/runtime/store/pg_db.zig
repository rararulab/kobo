const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pg = @import("pg");
const limits = @import("../../core/limits.zig");

/// Postgres handle with the SQLite `Db` surface (`db.zig` dispatches here). Store SQL keeps SQLite's
/// `?N` placeholders; `prepare` rewrites them to `$N`. One connection, used serially (the store is
/// single-threaded per process, like its SQLite connection).
///
/// SQLite lets several statements be open at once; one Postgres connection streams one result at a
/// time. So starting a statement first drains the open one (`active`), which then reports done:
/// callers only ever leave a statement open after reading what they need (`mergeRow` reads one row,
/// then writes).
pub const PgDb = struct {
    gpa: Allocator,
    conn: pg.Conn,
    active: ?*PgStmt = null,

    pub fn open(io: Io, gpa: Allocator, url: []const u8) !*PgDb {
        const uri = try std.Uri.parse(url);
        const self = try gpa.create(PgDb);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .conn = pg.Conn.openAndAuthUri(io, gpa, uri) catch |err| {
            std.log.err("postgres: connect failed: {s}", .{@errorName(err)});
            return err;
        } };
        return self;
    }

    pub fn close(self: *PgDb) void {
        self.conn.deinit();
        self.gpa.destroy(self);
    }

    /// Simple-query protocol: may hold several `;`-separated statements, no parameters.
    pub fn exec(self: *PgDb, sql: []const u8) !void {
        if (self.active) |a| a.finish();
        _ = self.conn.exec(sql, .{}) catch |err| return self.fail(err);
    }

    /// Runs one statement that returns no rows; returns the number of rows it changed. `args` as
    /// in `Stmt.bindAll`.
    pub fn run(self: *PgDb, sql: []const u8, args: anytype) !i64 {
        if (self.active) |a| a.finish();
        const numbered = try placeholdersAlloc(self.gpa, sql);
        defer self.gpa.free(numbered);
        const changed = self.conn.exec(numbered, bindable(args)) catch |err| return self.fail(err);
        return changed orelse 0;
    }

    /// Writers take one transaction-scoped advisory lock: the same single-writer order SQLite's
    /// `BEGIN IMMEDIATE` gives, so optimistic row versions and counters behave identically.
    pub fn begin(self: *PgDb) !void {
        try self.exec("BEGIN; SELECT pg_advisory_xact_lock(7001);");
    }

    pub fn prepare(self: *PgDb, sql: []const u8) !PgStmt {
        return .{ .db = self, .sql = try placeholdersAlloc(self.gpa, sql) };
    }

    fn fail(self: *PgDb, err: anyerror) anyerror {
        if (self.conn.err) |e| std.log.err("postgres: {s}", .{e.message}) else std.log.err("postgres: {s}", .{@errorName(err)});
        return err;
    }
};

const Param = union(enum) { text: []const u8, int: i64 };

pub const PgStmt = struct {
    db: *PgDb,
    sql: []u8,
    params: [max_params]Param = undefined,
    n_params: u8 = 0,
    result: ?*pg.Result = null,
    row: ?pg.Row = null,
    /// Ran to completion, or was drained because another statement started.
    done: bool = false,

    const max_params = 8;

    pub fn deinit(self: *PgStmt) void {
        self.finish();
        self.db.gpa.free(self.sql);
    }

    pub fn bindText(self: *PgStmt, idx: c_int, text: []const u8) !void {
        self.put(idx, .{ .text = text });
    }

    pub fn bindInt(self: *PgStmt, idx: c_int, v: i64) !void {
        self.put(idx, .{ .int = v });
    }

    fn put(self: *PgStmt, idx: c_int, p: Param) void {
        limits.assert(idx >= 1 and idx <= max_params);
        limits.assert(self.result == null);
        const i: u8 = @intCast(idx);
        self.params[i - 1] = p;
        self.n_params = @max(self.n_params, i);
    }

    /// The first step sends the statement; each step reads one row.
    pub fn step(self: *PgStmt) !bool {
        if (self.done) return false;
        if (self.result == null) try self.run();
        self.row = self.result.?.next() catch |err| return self.db.fail(err);
        if (self.row == null) self.finish();
        return self.row != null;
    }

    fn run(self: *PgStmt) !void {
        if (self.db.active) |a| a.finish();
        var st = try pg.Stmt.init(&self.db.conn, .{});
        st.prepare(self.sql, null) catch |err| {
            st.deinit();
            return self.db.fail(err);
        };
        if (st.param_count != self.n_params) {
            st.deinit();
            std.log.err("postgres: {d} params bound, statement takes {d}: {s}", .{ self.n_params, st.param_count, self.sql });
            return error.WrongNumberOfParameters;
        }
        for (self.params[0..self.n_params]) |p| switch (p) {
            .text => |t| try st.bind(t),
            .int => |v| try st.bind(v),
        };
        self.result = st.execute() catch |err| {
            st.deinit();
            return self.db.fail(err);
        };
        self.db.active = self;
    }

    pub fn reset(self: *PgStmt) void {
        self.finish();
        self.n_params = 0;
        self.done = false;
    }

    fn finish(self: *PgStmt) void {
        if (self.db.active == self) self.db.active = null;
        const r = self.result orelse return;
        r.drain() catch {};
        r.deinit();
        self.result = null;
        self.row = null;
        self.done = true;
    }

    /// Borrowed until the next step/reset. NULL reads as "".
    pub fn columnText(self: *PgStmt, col: c_int) []const u8 {
        const v = self.row.?.get(?[]const u8, @intCast(col)) catch null;
        return v orelse "";
    }

    /// BIGINT, or INTEGER (e.g. `SELECT 1`); NULL reads as 0.
    pub fn columnInt(self: *PgStmt, col: c_int) i64 {
        const c: usize = @intCast(col);
        if (self.row.?.get(?i64, c)) |v| return v orelse 0 else |_| {}
        const v32 = self.row.?.get(?i32, c) catch null;
        return v32 orelse 0;
    }
};

/// `args` as a tuple of `i64` (integers) and `[]const u8` (the rest), the two types the store binds.
fn bindable(args: anytype) Bindable(@TypeOf(args)) {
    var out: Bindable(@TypeOf(args)) = undefined;
    inline for (std.meta.fields(@TypeOf(args)), 0..) |f, i| {
        const a = @field(args, f.name);
        out[i] = if (@TypeOf(out[i]) == i64) @intCast(a) else a;
    }
    return out;
}

fn Bindable(comptime Args: type) type {
    const fields = std.meta.fields(Args);
    var types: [fields.len]type = undefined;
    for (fields, &types) |f, *t| t.* = switch (@typeInfo(f.type)) {
        .int, .comptime_int => i64,
        else => []const u8,
    };
    return @Tuple(&types);
}

/// `?N` -> `$N`. Store SQL only ever uses numbered placeholders and no `?` in literals.
fn placeholdersAlloc(gpa: Allocator, sql: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, sql);
    std.mem.replaceScalar(u8, out, '?', '$');
    return out;
}

test "placeholders are rewritten for postgres" {
    const gpa = std.testing.allocator;
    const out = try placeholdersAlloc(gpa, "UPDATE t SET doc = ?1 WHERE id = ?2 AND v = ?3");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("UPDATE t SET doc = $1 WHERE id = $2 AND v = $3", out);
}
