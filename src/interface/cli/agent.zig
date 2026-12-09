const std = @import("std");
const gateway_mod = @import("../../runtime/gateway.zig");
const agent_connect_io = @import("../../runtime/agent/connect_io.zig");
const cli = @import("../cli.zig");
const args = @import("args.zig");

/// `kobo agent status|login`: how each agent profile connects on k8s (deploy/README.md
/// "在 k8s 上接入智能体").
pub fn cmdAgent(ctx: *cli.Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "agent", .{ .{ "status", cmdStatus }, .{ "login", cmdLogin } }, argv);
}

fn cmdStatus(ctx: *cli.Context, argv: []const []const u8) !void {
    const a = (try ctx.parse("agent status", "--json\n--save\n", argv)).args;
    var gw = try gateway_mod.Gateway.init(ctx.gpa, ctx.io, ctx.state_dir, &ctx.store.state);
    defer gw.deinit();
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const report = try agent_connect_io.collect(arena.allocator(), ctx.io, ctx.env, &gw);
    if (a.save != 0) try agent_connect_io.save(ctx.gpa, &ctx.store.state, report);
    if (a.json != 0) {
        try std.json.Stringify.value(report, .{}, ctx.out);
        return ctx.out.writeByte('\n');
    }
    for (report.profiles) |p| {
        const login: []const u8 = if (p.home_login) |l| (if (l) "yes" else "no") else "?";
        try ctx.out.print("{s:<14} {s:<7} state={s:<11} binary={s} credentials={s} (secret {s}: {s}, home {s} login: {s})\n", .{
            p.id, p.kind, @tagName(p.state), if (p.binary) "yes" else "no", @tagName(p.credentials), p.secret_name, @tagName(p.secret), p.home, login,
        });
        if (p.unavailable_reason.len > 0) try ctx.out.print("{s:<14} unavailable: {s}\n", .{ "", p.unavailable_reason });
    }
    if (!report.in_cluster) try ctx.out.writeAll("(not in a cluster: secrets and agent homes were not checked)\n");
}

fn cmdLogin(ctx: *cli.Context, argv: []const []const u8) !void {
    const id = (try ctx.parse("agent login", "<id>\n", argv)).positionals[0].?;
    var gw = try gateway_mod.Gateway.init(ctx.gpa, ctx.io, ctx.state_dir, &ctx.store.state);
    defer gw.deinit();
    const code = agent_connect_io.login(ctx.gpa, ctx.io, ctx.env, &gw, id, ctx.out) catch |err| switch (err) {
        error.UnknownProfile => {
            try ctx.out.print("No agent profile {s}. Profiles:", .{id});
            for (gw.profiles.items) |p| try ctx.out.print(" {s}", .{p.id});
            return ctx.out.writeByte('\n');
        },
        error.MissingSandboxImage => return ctx.out.writeAll("No sandbox image: set KOBO_SANDBOX_IMAGE (or run inside a kobo pod, which sets KOBO_IMAGE_SHA)\n"),
        else => return err,
    };
    try ctx.out.print("login pod exited with {d}\n", .{code});
}
