const std = @import("std");
const holdout_io = @import("../../runtime/holdout_io.zig");
const cli = @import("../cli.zig");
const args = @import("args.zig");

/// `kobo holdout list|add`: a project's black-box scripts, kept in the store's `holdouts` table
/// where no implementer can read them (a legacy `holdouts/` tree is imported on store open).
pub fn cmdHoldout(ctx: *cli.Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "holdout", .{ .{ "list", cmdList }, .{ "add", cmdAdd } }, argv);
}

fn cmdList(ctx: *cli.Context, argv: []const []const u8) !void {
    const pid = (try ctx.parse("holdout list", "<id>\n", argv)).positionals[0].?;
    const list = try ctx.store.holdoutsLoad(ctx.gpa, pid);
    defer list.deinit(ctx.gpa);
    try ctx.out.print("External isolated holdouts for {s} ({d}):\n", .{ pid, list.items.len });
    for (list.items) |h| try ctx.out.print("  - {s}\n", .{h.name});
}

fn cmdAdd(ctx: *cli.Context, argv: []const []const u8) !void {
    const p = (try ctx.parse("holdout add", "<id>\n<text>\n<cmd>\n", argv)).positionals;
    const name = try holdout_io.lockHoldout(ctx.store, p[0].?, p[1].?, p[2].?);
    defer ctx.gpa.free(name);
    try ctx.out.print("Locked external holdout scenario {s} for {s}\n", .{ name, p[0].? });
}

test "kobo holdout add/list go through the store, which imports a legacy tree on open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-cli-holdout";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir ++ "/holdouts/P9");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/holdouts/P9/legacy.sh", .data = "echo legacy\n" });

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    inline for (.{
        &.{ "kobo", "--state-dir", dir, "holdout", "add", "P9", "smoke test", "true" },
        &.{ "kobo", "--state-dir", dir, "holdout", "list", "P9" },
    }) |argv| try cli.execute(gpa, io, argv, &aw.writer);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "Locked external holdout scenario smoke-test.sh for P9") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, dir ++ "/holdouts", .{}));
    try std.testing.expect(std.mem.indexOf(u8, out, "(2):\n  - legacy.sh\n  - smoke-test.sh\n") != null);
}
