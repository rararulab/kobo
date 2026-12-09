const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const store_mod = @import("../../runtime/store.zig");

/// Gets new or unblocked work started now. Under Kubernetes (`StateDb.wake_only`) it only records
/// a wake request, which an idle worker or the coordinator takes within seconds: the API pod holds
/// secrets and has no sandbox, so it never runs a loop itself. Locally it starts one background
/// cycle (never `--self-upgrade`); the wrapper's loop.lock makes that a no-op while a cycle runs
/// (its successor picks the work up within one launchd interval).
pub fn kickLoop(s: *store_mod.Store, gpa: Allocator) bool {
    limits.assert(s.state_dir.len > 0);
    if (s.state.wake_only) {
        s.state.requestWake("api") catch |err| {
            std.debug.print("loop wake request failed: {s}\n", .{@errorName(err)});
            return false;
        };
        return true;
    }
    if (builtin.is_test) return false;
    const exe_owned = std.process.executablePathAlloc(s.io, gpa) catch null;
    defer if (exe_owned) |p| gpa.free(p);
    const kobo_bin: []const u8 = if (exe_owned) |p| p else "kobo";

    // Detach via a short-lived /bin/sh wrapper with ignored stdio so the HTTP
    // thread never blocks and waiting on sh prevents zombie processes.
    const script =
        "if [ -f tools/kobo_loop_wrapper.sh ]; then " ++
        "KOBO_LOOP_SELF_UPGRADE=0 /bin/sh tools/kobo_loop_wrapper.sh \"$1\" \"$2\" >> \"$1/kobo-loop.out.log\" 2>&1 & " ++
        "else " ++
        "\"$2\" --state-dir \"$1\" loop --once >> \"$1/kobo-loop.out.log\" 2>&1 & " ++
        "fi";
    var child = std.process.spawn(s.io, .{
        .argv = &.{ "/bin/sh", "-c", script, "kobo-trigger", s.state_dir, kobo_bin },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    if (child.wait(s.io)) |_| {} else |err| {
        std.debug.print("loop trigger wait error: {s}\n", .{@errorName(err)});
    }
    return true;
}
