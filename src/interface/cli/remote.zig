const remote_mod = @import("../../runtime/sandbox/remote.zig");
const runner = @import("../../runtime/runner.zig");
const cli = @import("../cli.zig");
const args = @import("args.zig");

/// `kobo remote status|bootstrap|exec <host>`: run Kobo on another machine over ssh.
pub fn cmdRemote(ctx: *cli.Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "remote", .{ .{ "status", cmdStatus }, .{ "bootstrap", cmdBootstrap }, .{ "exec", cmdExec } }, argv);
}

fn cmdStatus(ctx: *cli.Context, argv: []const []const u8) !void {
    const p = try ctx.parse("remote status", "<host>\n", argv);
    var st = try remote_mod.probeHost(ctx.gpa, ctx.io, p.positionals[0].?);
    defer st.deinit(ctx.gpa);
    try ctx.out.print("Remote host {s}: reachable={} host={s} arch={s} zig={s} gh_auth={} codex={} agy={} claude={} docker={}\n", .{
        st.host, st.reachable, st.hostname, st.arch, st.zig_version, st.gh_authed, st.codex_available, st.agy_available, st.claude_available, st.docker_available,
    });
}

fn cmdBootstrap(ctx: *cli.Context, argv: []const []const u8) !void {
    const p = try ctx.parse("remote bootstrap", "--repo-url <url>\n--dir <path>\n<host>\n", argv);
    const host = p.positionals[0].?;
    var out = try remote_mod.bootstrapRemote(ctx.gpa, ctx.io, host, p.args.@"repo-url" orelse "https://github.com/rararulab/kobo.git", p.args.dir orelse "~/code/rararulab/kobo", ctx.store.runs);
    defer out.deinit(ctx.gpa);
    try report(ctx, "bootstrap", host, &out);
}

fn cmdExec(ctx: *cli.Context, argv: []const []const u8) !void {
    const p = try ctx.parse("remote exec", "--dir <path>\n<host>\n<cmd>\n", argv);
    const host = p.positionals[0].?;
    var out = try remote_mod.execRemote(ctx.gpa, ctx.io, host, p.args.dir, p.positionals[1].?, ctx.store.runs, "remote-exec");
    defer out.deinit(ctx.gpa);
    try report(ctx, "exec", host, &out);
}

fn report(ctx: *cli.Context, what: []const u8, host: []const u8, o: *const runner.RunOutcome) !void {
    try ctx.out.print("Remote {s} ({s}): passed={} exit={d}\n{s}{s}\n", .{ what, host, o.passed, o.exit_code, o.stdout, o.stderr });
}
