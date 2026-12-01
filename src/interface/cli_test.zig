const std = @import("std");
const Io = std.Io;
const cli = @import("cli.zig");
const lifecycle = @import("../runtime/lifecycle.zig");

test "cmdSelfUpgrade fails closed on malformed or conflicting --unfreeze args without unfreezing state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const state_dir = ".factory/test-cli-self-upgrade-failclosed";
    Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, state_dir) catch {};

    try lifecycle.saveUpgradeState(gpa, io, state_dir, .{
        .frozen = true,
        .consecutive_failures = 2,
    });

    var sink: Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    const bad_cases = [_][]const []const u8{
        &.{ "kobo", "--state-dir", state_dir, "self-upgrade", "--run", "--api-service", "--unfreeze" },
        &.{ "kobo", "--state-dir", state_dir, "self-upgrade", "--api-service", "--unfreeze" },
        &.{ "kobo", "--state-dir", state_dir, "self-upgrade", "--healthz-url", "--unfreeze" },
        &.{ "kobo", "--state-dir", state_dir, "self-upgrade", "--canary-cmd", "--unfreeze" },
        &.{ "kobo", "--state-dir", state_dir, "loop", "--once", "--self-upgrade", "--no-api-restar" },
        &.{ "kobo", "--state-dir", state_dir, "loop", "--once", "--no-api-restart" },
    };
    for (bad_cases) |args| {
        try std.testing.expectError(
            error.InvalidFlagValue,
            cli.execute(gpa, io, args, &sink.writer),
        );
    }

    var loaded = try lifecycle.loadUpgradeState(gpa, io, state_dir);
    defer loaded.deinit();
    try std.testing.expect(loaded.state.frozen);
    try std.testing.expectEqual(@as(u32, 2), loaded.state.consecutive_failures);
}
