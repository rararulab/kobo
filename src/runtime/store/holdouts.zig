const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const db_mod = @import("db.zig");

/// SQL for the `holdouts` table: a project's black-box acceptance scripts. They live only in the
/// database, which no sandbox can reach, and are written to disk just for the run that executes
/// them (`holdout_io.zig`). Only `store.zig` calls these.
pub const Holdout = struct {
    /// "<scenario>.sh" (`suite.sh`, `<ticket_id>.sh`, `reg-<incident>.sh`).
    name: []u8,
    script: []u8,
};

pub const HoldoutList = struct {
    items: []Holdout,

    pub fn deinit(self: HoldoutList, gpa: Allocator) void {
        for (self.items) |h| {
            gpa.free(h.name);
            gpa.free(h.script);
        }
        gpa.free(self.items);
    }

    pub fn find(self: HoldoutList, name: []const u8) ?Holdout {
        for (self.items) |h| if (std.mem.eql(u8, h.name, name)) return h;
        return null;
    }
};

/// Insert or replace one scenario.
pub fn put(db: *db_mod.Db, project_id: []const u8, name: []const u8, script: []const u8, now: i64) !void {
    limits.assert(project_id.len > 0 and std.mem.endsWith(u8, name, ".sh"));
    limits.assert(script.len <= limits.max_holdout_script_bytes);
    _ = try db.run(
        \\INSERT INTO holdouts(project_id, name, script, created_at) VALUES(?1, ?2, ?3, ?4)
        \\ON CONFLICT(project_id, name) DO UPDATE SET script = excluded.script
    , .{ project_id, name, script, now });
}

/// A project's scenarios ordered by name. Caller frees with `deinit`.
pub fn list(db: *db_mod.Db, gpa: Allocator, project_id: []const u8) !HoldoutList {
    var out: std.ArrayList(Holdout) = .empty;
    errdefer {
        for (out.items) |h| {
            gpa.free(h.name);
            gpa.free(h.script);
        }
        out.deinit(gpa);
    }
    var q = try db.query(struct { name: []const u8, script: []const u8 }, "SELECT name, script FROM holdouts WHERE project_id = ?1 ORDER BY name", .{project_id});
    defer q.deinit();
    var n: u32 = 0;
    while (try q.next()) |row| : (n += 1) {
        limits.assert(n < limits.max_holdouts_per_project);
        const name = try gpa.dupe(u8, row.name);
        errdefer gpa.free(name);
        try out.append(gpa, .{ .name = name, .script = try gpa.dupe(u8, row.script) });
    }
    return .{ .items = try out.toOwnedSlice(gpa) };
}

/// Import of the legacy file layout `<state_dir>/holdouts/<project>/*.sh`, run by every store
/// open; the directory then becomes `holdouts.imported`. With no `holdouts` directory it is a
/// no-op that takes no lock. Rows already in the table win, so a rerun after a crash between
/// commit and rename changes nothing, and two processes opening the store together import once.
pub fn importLegacyDir(db: *db_mod.Db, gpa: Allocator, io: Io, state_dir: []const u8, now: i64) !u32 {
    const root_path = try std.fmt.allocPrint(gpa, "{s}/holdouts", .{state_dir});
    defer gpa.free(root_path);
    Io.Dir.cwd().access(io, root_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => |e| return e,
    };
    var imported: u32 = 0;
    {
        try db.begin();
        errdefer db.rollback() catch {};
        // Opened under the writer lock: a concurrent opener may have imported and renamed it.
        var root = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => {
                try db.rollback();
                return 0;
            },
            else => |e| return e,
        };
        defer root.close(io);
        var it = root.iterate();
        var p: u32 = 0;
        while (try it.next(io)) |entry| : (p += 1) {
            limits.assert(p < limits.max_projects);
            if (entry.kind != .directory) continue;
            var proj = try root.openDir(io, entry.name, .{ .iterate = true });
            defer proj.close(io);
            imported += try importProject(db, gpa, io, proj, entry.name, now);
        }
        try db.commit();
    }
    const dest = try std.fmt.allocPrint(gpa, "{s}/holdouts.imported", .{state_dir});
    defer gpa.free(dest);
    Io.Dir.cwd().rename(root_path, Io.Dir.cwd(), dest, io) catch |err| switch (err) {
        error.FileNotFound => {}, // a concurrent opener renamed it first
        // An older binary (mid rolling deploy) recreated the tree after an earlier import.
        error.DirNotEmpty => {
            const dest_n = try std.fmt.allocPrint(gpa, "{s}.{d}", .{ dest, now });
            defer gpa.free(dest_n);
            try Io.Dir.cwd().rename(root_path, Io.Dir.cwd(), dest_n, io);
        },
        else => |e| return e,
    };
    return imported;
}

fn importProject(db: *db_mod.Db, gpa: Allocator, io: Io, dir: Io.Dir, project_id: []const u8, now: i64) !u32 {
    var it = dir.iterate();
    var n: u32 = 0;
    var seen: u32 = 0;
    while (try it.next(io)) |entry| : (seen += 1) {
        limits.assert(seen < limits.max_holdouts_per_project);
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".sh")) continue;
        const script = try dir.readFileAlloc(io, entry.name, gpa, .limited(limits.max_holdout_script_bytes));
        defer gpa.free(script);
        n += @intCast(try db.run(
            \\INSERT INTO holdouts(project_id, name, script, created_at) VALUES(?1, ?2, ?3, ?4)
            \\ON CONFLICT(project_id, name) DO NOTHING
        , .{ project_id, entry.name, script, now }));
    }
    return n;
}

test "holdouts: put replaces, list orders, legacy files import once (and on every store open)" {
    const store_mod = @import("../store.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-store-holdouts";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();

    try s.holdoutPut("P1", "suite.sh", "echo old\n");
    try s.holdoutPut("P1", "suite.sh", "echo new\n");
    try Io.Dir.cwd().createDirPath(io, dir ++ "/holdouts/P1");
    try Io.Dir.cwd().createDirPath(io, dir ++ "/holdouts/P2");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/holdouts/P1/suite.sh", .data = "echo file\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/holdouts/P1/P1-T1.sh", .data = "echo t1\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/holdouts/P1/notes.txt", .data = "skip\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/holdouts/P2/reg-INC-1.sh", .data = "echo reg\n" });

    try std.testing.expectEqual(@as(u32, 2), try s.importLegacyHoldouts());
    try std.testing.expectEqual(@as(u32, 0), try s.importLegacyHoldouts());
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, dir ++ "/holdouts", .{}));
    try Io.Dir.cwd().access(io, dir ++ "/holdouts.imported/P1/P1-T1.sh", .{});

    const p1 = try s.holdoutsLoad(gpa, "P1");
    defer p1.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), p1.items.len);
    try std.testing.expectEqualStrings("P1-T1.sh", p1.items[0].name);
    try std.testing.expectEqualStrings("echo new\n", p1.find("suite.sh").?.script); // the table wins
    const p2 = try s.holdoutsLoad(gpa, "P2");
    defer p2.deinit(gpa);
    try std.testing.expectEqualStrings("echo reg\n", p2.find("reg-INC-1.sh").?.script);

    // A deploy over an old state dir: opening the store imports without being asked.
    try Io.Dir.cwd().createDirPath(io, dir ++ "/holdouts/P3");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/holdouts/P3/suite.sh", .data = "echo p3\n" });
    var reopened = try store_mod.Store.init(gpa, io, dir);
    defer reopened.deinit();
    const p3 = try reopened.holdoutsLoad(gpa, "P3");
    defer p3.deinit(gpa);
    try std.testing.expectEqualStrings("echo p3\n", p3.find("suite.sh").?.script);
}
