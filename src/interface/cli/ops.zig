const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const store_side = @import("../../runtime/store/side.zig");
const sandbox_mod = @import("../../runtime/sandbox.zig");
const k8s_gc = @import("../../runtime/sandbox/k8s_gc.zig");
const cli = @import("../cli.zig");
const args = @import("args.zig");

// Loop plumbing for Kubernetes: wake requests between pods and sandbox pod GC.

/// `wake request` asks idle loop processes for a cycle now; `wake check` prints "wake" (and clears
/// the request) or "idle". Only the side connection: no ledger load, no schema work.
pub fn cmdWake(gpa: Allocator, io: Io, state_dir: []const u8, env: ?*const std.process.Environ.Map, argv: []const []const u8, out: *Io.Writer) !void {
    const sub = if (argv.len > 0) argv[0] else "";
    const check = std.mem.eql(u8, sub, "check");
    if (!check and !std.mem.eql(u8, sub, "request")) {
        try out.writeAll("Usage: kobo wake check|request\n");
        return error.Usage;
    }
    try Io.Dir.cwd().createDirPath(io, state_dir);
    const db_path = try std.fmt.allocPrintSentinel(gpa, "{s}/kobo.db", .{state_dir}, 0);
    defer gpa.free(db_path);
    const side = try store_side.Side.open(gpa, io, db_path, if (env) |m| m.get("KOBO_DATABASE_URL") else null);
    defer side.close();
    var state = side.state;
    if (!check) {
        try state.requestWake("cli");
        return out.writeAll("wake requested\n");
    }
    return out.writeAll(if (try state.takeWake()) "wake\n" else "idle\n");
}

pub fn cmdSandbox(ctx: *cli.Context, argv: []const []const u8) !void {
    if (argv.len > 0) return args.dispatch(ctx, "sandbox", .{.{ "gc-pods", cmdGcPods }}, argv);
    const resolved = sandbox_mod.resolveBackend(ctx.gpa, ctx.io, .auto);
    try ctx.out.print("Kobo Sandbox Status\n  Auto-resolved backend: {s}\n  Supported backends:    auto | docker | k8s | seatbelt | ssh | none\n", .{@tagName(resolved)});
}

fn cmdGcPods(ctx: *cli.Context, argv: []const []const u8) !void {
    _ = try ctx.parse("sandbox gc-pods", "", argv);
    const policy = (sandbox_mod.SandboxPolicy{ .backend = .k8s }).withK8sEnv(ctx.env);
    const n = try k8s_gc.deleteOrphanPods(ctx.store, policy.k8s_namespace);
    try ctx.out.print("sandbox gc-pods: deleted {d} orphaned pod(s)\n", .{n});
}
