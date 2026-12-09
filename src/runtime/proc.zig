//! Short commands whose caller only needs "did it work" or stdout (`gh`, `git`, `kubectl`). A
//! failure is logged with the command and the end of its stderr, since the caller sees only null.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const utf8 = @import("../core/utf8.zig");

const log = std.log.scoped(.proc);

/// stdout of `argv` run in `cwd` (null: this process's), owned by the caller; null unless it
/// exits 0.
pub fn capture(gpa: Allocator, io: Io, cwd: ?[]const u8, argv: []const []const u8) ?[]u8 {
    limits.assert(argv.len > 0);
    const sub = if (argv.len > 1) argv[1] else "";
    const res = std.process.run(gpa, io, .{ .argv = argv, .cwd = if (cwd) |d| .{ .path = d } else .inherit }) catch |err| {
        log.warn("{s} {s}: {t}", .{ argv[0], sub, err });
        return null;
    };
    defer gpa.free(res.stderr);
    const exited_ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (exited_ok) return res.stdout;
    gpa.free(res.stdout);
    log.warn("{s} {s} failed: {s}", .{ argv[0], sub, utf8.tail(std.mem.trim(u8, res.stderr, " \r\n\t"), 400) });
    return null;
}

/// True when `argv` run in `cwd` exits 0; its output is dropped.
pub fn ok(gpa: Allocator, io: Io, cwd: ?[]const u8, argv: []const []const u8) bool {
    const out = capture(gpa, io, cwd, argv) orelse return false;
    gpa.free(out);
    return true;
}

/// `gh <args>` in `cwd`, against `slug` (`-R owner/name`) when one is given.
pub fn gh(gpa: Allocator, io: Io, cwd: ?[]const u8, slug: ?[]const u8, args: []const []const u8) ?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.append(gpa, "gh") catch return null;
    argv.appendSlice(gpa, args) catch return null;
    if (slug) |s| if (s.len > 0) argv.appendSlice(gpa, &.{ "-R", s }) catch return null;
    return capture(gpa, io, cwd, argv.items);
}

/// True when `gh <args>` (see `gh`) exits 0.
pub fn ghOk(gpa: Allocator, io: Io, cwd: ?[]const u8, slug: ?[]const u8, args: []const []const u8) bool {
    const out = gh(gpa, io, cwd, slug, args) orelse return false;
    gpa.free(out);
    return true;
}

test "capture returns stdout on success and null on a failed or missing command" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const out = capture(gpa, io, null, &.{ "/bin/sh", "-c", "printf hi" }).?;
    defer gpa.free(out);
    try std.testing.expectEqualStrings("hi", out);
    try std.testing.expect(capture(gpa, io, null, &.{ "/bin/sh", "-c", "echo nope >&2; exit 3" }) == null);
    try std.testing.expect(!ok(gpa, io, null, &.{"/nonexistent/kobo-proc-test"}));
}
