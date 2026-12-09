const std = @import("std");
const Io = std.Io;
const factory = @import("factory");

/// Thin entry point — all CLI routing, domain logic, and runtime abstractions live in layered modules.
pub fn main(init: std.process.Init) !void {
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buf: [8192]u8 = undefined;
    // Streaming (append) mode: positional writes would overwrite launchd log files from offset 0 each run.
    var stdout_fw: Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buf);
    const out = &stdout_fw.interface;
    defer out.flush() catch {};

    factory.interface.cli.executeWithEnv(init.gpa, init.io, raw_args, init.environ_map, out) catch |err| {
        if (err != error.Usage) return err;
        try out.flush(); // the reason and the usage line
        std.process.exit(2);
    };
}
