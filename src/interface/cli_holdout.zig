const std = @import("std");
const holdout_io = @import("../runtime/holdout_io.zig");
const cli = @import("cli.zig");
const args_mod = @import("args.zig");

/// `kobo holdout list|add` and `kobo db import-holdouts`: a project's black-box scripts, kept in
/// the store's `holdouts` table where no implementer can read them.
pub fn cmdHoldout(ctx: *cli.Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 2 and std.mem.eql(u8, argv.items[0], "list")) {
        const list = try ctx.store.holdoutsLoad(ctx.gpa, argv.items[1]);
        defer list.deinit(ctx.gpa);
        try ctx.out.print("External isolated holdouts for {s} ({d}):\n", .{ argv.items[1], list.items.len });
        for (list.items) |h| try ctx.out.print("  - {s}\n", .{h.name});
        return;
    }
    if (argv.items.len >= 4 and std.mem.eql(u8, argv.items[0], "add")) {
        const name = try holdout_io.lockHoldout(ctx.store, argv.items[1], argv.items[2], argv.items[3]);
        defer ctx.gpa.free(name);
        return ctx.out.print("Locked external holdout scenario {s} for {s}\n", .{ name, argv.items[1] });
    }
    try ctx.out.writeAll("Usage: kobo holdout list <project_id> | kobo holdout add <project_id> <name> <script_cmd>\n");
}

/// One-shot: `<state_dir>/holdouts/<project>/*.sh` into the table, then the directory is renamed
/// `holdouts.imported`. Rerunning is a no-op.
pub fn importHoldouts(ctx: *cli.Context) !void {
    const n = try ctx.store.importLegacyHoldouts();
    try ctx.out.print("Imported {d} holdout script(s) from {s}/holdouts\n", .{ n, ctx.state_dir });
}

test "kobo holdout add/list and db import-holdouts go through the store" {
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
        &.{ "kobo", "--state-dir", dir, "db", "import-holdouts" },
        &.{ "kobo", "--state-dir", dir, "db", "import-holdouts" },
        &.{ "kobo", "--state-dir", dir, "holdout", "list", "P9" },
    }) |argv| try cli.execute(gpa, io, argv, &aw.writer);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "Locked external holdout scenario smoke-test.sh for P9") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Imported 1 holdout") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Imported 0 holdout") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "(2):\n  - legacy.sh\n  - smoke-test.sh\n") != null);
}
