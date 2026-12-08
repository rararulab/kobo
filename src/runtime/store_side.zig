const std = @import("std");
const db_mod = @import("db.zig");
const run_log = @import("run_log.zig");
const state_db = @import("state_db.zig");

/// The store's one side connection (`db.SideDb`) and the two stores that write through it from
/// pool worker threads: the `RunLog` (`runs` table) and the `StateDb` (`kv`, `usage`, `audits`).
pub const Side = struct {
    db: *db_mod.SideDb,
    runs: *run_log.RunLog,
    state: state_db.StateDb,

    /// The SQLite file at `sqlite_path`, or `database_url` (Postgres) when set.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, sqlite_path: [:0]const u8, database_url: ?[]const u8) !Side {
        const side = try db_mod.SideDb.open(gpa, io, sqlite_path, database_url);
        errdefer side.close();
        return .{ .db = side, .runs = try run_log.RunLog.init(gpa, side), .state = .{ .side = side } };
    }

    pub fn close(self: Side) void {
        self.runs.deinit();
        self.db.close();
    }
};
