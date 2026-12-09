const std = @import("std");
const gateway_mod = @import("../../runtime/gateway.zig");
const agent_connect_io = @import("../../runtime/agent/connect_io.zig");
const cli = @import("../cli.zig");
const args_mod = @import("args.zig");

const usage = "Usage: kobo agent status [--json] [--save] | login <profile_id>\n";

const SubFn = *const fn (ctx: *cli.Context, gw: *gateway_mod.Gateway, argv: args_mod.ArgView) anyerror!void;
const sub_table = std.StaticStringMap(SubFn).initComptime(.{
    .{ "status", cmdStatus },
    .{ "login", cmdLogin },
});

/// `kobo agent status|login`: how each agent profile connects on k8s (deploy/README.md
/// "在 k8s 上接入智能体").
pub fn cmdAgent(ctx: *cli.Context, argv: args_mod.ArgView) !void {
    const sub = if (argv.items.len > 0) sub_table.get(argv.items[0]) else null;
    const f = sub orelse return ctx.out.writeAll(usage);
    var gw = try gateway_mod.Gateway.init(ctx.gpa, ctx.io, ctx.state_dir, &ctx.store.state);
    defer gw.deinit();
    try f(ctx, &gw, args_mod.ArgView.init(argv.items[1..]));
}

fn cmdStatus(ctx: *cli.Context, gw: *gateway_mod.Gateway, argv: args_mod.ArgView) !void {
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const report = try agent_connect_io.collect(arena.allocator(), ctx.io, ctx.env, gw);
    if (argv.has("--save")) try agent_connect_io.save(ctx.gpa, &ctx.store.state, report);
    if (argv.has("--json")) {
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

fn cmdLogin(ctx: *cli.Context, gw: *gateway_mod.Gateway, argv: args_mod.ArgView) !void {
    if (argv.items.len == 0) return ctx.out.writeAll(usage);
    const id = argv.items[0];
    const code = agent_connect_io.login(ctx.gpa, ctx.io, ctx.env, gw, id, ctx.out) catch |err| switch (err) {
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
