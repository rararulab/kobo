const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const state_db = @import("state_db.zig");

/// Moves the state files older Kobo versions kept in the state dir into the database, renaming
/// each to `<name>.imported` once its rows are committed. `Store.initWith` runs it on every
/// open, so it is cheap when nothing is there and idempotent: a rerun finds nothing left. A crash
/// (or a concurrent start) between commit and rename imports the same content again, which
/// rewrites keys and audits with themselves and is skipped for usage (digest marker).
pub const Summary = struct { keys: u32 = 0, usage_rows: u32 = 0, audits: u32 = 0 };

const usage_file = "gateway.usage.jsonl";
const max_file_bytes = 512 * 1024 * 1024;
const max_audit_files = 100_000;

const kv_files = [_]struct { file: []const u8, key: []const u8 }{
    .{ .file = "gateway.json", .key = state_db.StateDb.gateway_key },
    .{ .file = "self_upgrade.state.json", .key = state_db.StateDb.upgrade_key },
};

pub fn importFiles(gpa: Allocator, io: Io, state_dir: []const u8, state: *state_db.StateDb) !Summary {
    limits.assert(state_dir.len > 0);
    var dir = Io.Dir.cwd().openDir(io, state_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => |e| return e,
    };
    defer dir.close(io);

    var sum: Summary = .{};
    for (kv_files) |f| {
        const raw = try readLegacy(gpa, io, dir, f.file) orelse continue;
        defer gpa.free(raw);
        const json = std.mem.trim(u8, raw, " \r\n\t");
        // An empty file meant "nothing saved yet" to the old loaders.
        if (json.len > 0) try state.put(f.key, json);
        try markImported(gpa, io, dir, f.file);
        sum.keys += 1;
    }
    if (try readLegacy(gpa, io, dir, usage_file)) |raw| {
        defer gpa.free(raw);
        var buf: [16]u8 = undefined;
        const digest = std.fmt.bufPrint(&buf, "{x:0>16}", .{std.hash.Wyhash.hash(0, raw)}) catch unreachable;
        sum.usage_rows = try state.importUsageJsonl(raw, "imported:" ++ usage_file, digest);
        try markImported(gpa, io, dir, usage_file);
    }
    var audits = dir.openDir(io, "audits", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return sum,
        else => |e| return e,
    };
    defer audits.close(io);
    sum.audits = try importAudits(gpa, io, audits, state);
    return sum;
}

/// `audits/audit-<seq>.md` -> `audits` rows, dated by the file's mtime.
fn importAudits(gpa: Allocator, io: Io, dir: Io.Dir, state: *state_db.StateDb) !u32 {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    // Collected first: renaming while iterating may revisit entries.
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        limits.assert(names.items.len < max_audit_files);
        if (entry.kind != .file or auditSeq(entry.name) == null) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    var n: u32 = 0;
    for (names.items) |name| {
        const md = try readLegacy(gpa, io, dir, name) orelse continue;
        defer gpa.free(md);
        const st = dir.statFile(io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        const created_at: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_s));
        try state.putAudit(auditSeq(name).?, created_at, md);
        try markImported(gpa, io, dir, name);
        n += 1;
    }
    return n;
}

/// The `<seq>` of `audit-<seq>.md`, or null for any other name.
fn auditSeq(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, "audit-") or !std.mem.endsWith(u8, name, ".md")) return null;
    return std.fmt.parseInt(u64, name["audit-".len .. name.len - ".md".len], 10) catch null;
}

fn readLegacy(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) !?[]u8 {
    return dir.readFileAlloc(io, name, gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| e,
    };
}

fn markImported(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) !void {
    const new_name = try std.fmt.allocPrint(gpa, "{s}.imported", .{name});
    defer gpa.free(new_name);
    // Gone already: another process starting at the same time imported and renamed it.
    dir.rename(name, dir, new_name, io) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

test "opening a store imports legacy state files once and renames them" {
    const store_mod = @import("../store.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-state-import";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir ++ "/audits");
    const usage_jsonl = "{\"run_id\":\"a\"}\n{\"run_id\":\"b\"}\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/gateway.json", .data = "{\"version\":1,\"profiles\":[],\"groups\":[]}\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/self_upgrade.state.json", .data = "{\"frozen\":true}\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/" ++ usage_file, .data = usage_jsonl });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/audits/audit-12.md", .data = "# Nightly" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/audits/notes.txt", .data = "keep" });

    // Opening the store imports them; a second pass finds nothing.
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    try std.testing.expectEqual(Summary{}, try importFiles(gpa, io, dir, &s.state));

    const gw = (try s.state.getAlloc(gpa, state_db.StateDb.gateway_key)).?;
    defer gpa.free(gw);
    try std.testing.expectEqualStrings("{\"version\":1,\"profiles\":[],\"groups\":[]}", gw);
    try Io.Dir.cwd().access(io, dir ++ "/audits/audit-12.md.imported", .{});
    try Io.Dir.cwd().access(io, dir ++ "/audits/notes.txt", .{});
    try std.testing.expect(try s.state.lastAuditAt() > 0);

    // A crash after commit but before the rename leaves the file behind: no duplicate rows.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/" ++ usage_file, .data = usage_jsonl });
    try std.testing.expectEqual(@as(u32, 0), (try importFiles(gpa, io, dir, &s.state)).usage_rows);
    const tail = try s.state.usageTailJsonAlloc(gpa, 10);
    defer gpa.free(tail);
    try std.testing.expectEqualStrings("[{\"run_id\":\"a\"},{\"run_id\":\"b\"}]", tail);
}
