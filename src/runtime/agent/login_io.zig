//! Signs an agent in from the console (`POST /api/v1/agents/login`): runs the CLI's own login in
//! the API container with an empty home on the shared volume, relays its link and code, and moves
//! the finished login into the profile's home. Until then the profile's old login stays in use.
//! Kobo never reads the login file. Pure parts: `engine/agent/login.zig`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const agent_connect = @import("../../engine/agent/connect.zig");
const agent_credentials = @import("../../engine/agent/credentials.zig");
const agent_login = @import("../../engine/agent/login.zig");
const k8s_sandbox = @import("../../engine/sandbox/k8s.zig");
const agent_connect_io = @import("connect_io.zig");
const credentials_io = @import("credentials_io.zig");
const gateway_mod = @import("../gateway.zig");
const store_mod = @import("../store.zig");

pub const Action = enum { start, status, submit, cancel };

pub const Request = struct {
    profile_id: []const u8,
    action: Action,
    /// `submit`: the code the sign-in page showed.
    code: []const u8 = "",
    actor: []const u8 = "console",
};

pub const State = enum { starting, waiting, done, failed, cancelled };

/// Strings live in the caller's arena.
pub const Status = struct {
    state: State,
    url: []const u8 = "",
    /// To enter on the page.
    code: []const u8 = "",
    /// The page shows a code to `submit`.
    paste_back: bool = false,
    @"error": []const u8 = "",
};

const Session = struct {
    child: std.process.Child,
    profile_buf: [64]u8,
    profile_len: usize,

    fn profile(self: *const Session) []const u8 {
        return self.profile_buf[0..self.profile_len];
    }
};

/// The sign-in under way; one at a time, a new one ends the last. Only the API process uses it, and
/// every route handler runs under the server's store mutex.
var session: ?Session = null;

/// The CLI gets a clean environment (none of Kobo's own secrets) and at most 15 minutes, as long as
/// a device code lives. Its exit code lands in `exit`, so a status request never has to wait for it.
const script =
    \\t=$(command -v timeout) && t="$t --foreground 900"
    \\env -i PATH="$PATH" HOME="$PWD/home" TERM=dumb BROWSER=true $t "$@" >out 2>&1
    \\echo $? >exit.tmp; mv exit.tmp exit
;

pub fn handle(s: *store_mod.Store, arena: Allocator, req: Request) !Status {
    const root = s.state.agent_homes_root orelse return error.NotInCluster;
    const dir = try std.fmt.allocPrint(arena, "{s}/agent-homes/.login", .{std.mem.trimEnd(u8, root, "/")});
    var gw = try gateway_mod.Gateway.init(s.gpa, s.io, s.state_dir, &s.state);
    defer gw.deinit();
    const prof = gw.findProfile(req.profile_id) orelse return error.UnknownProfile;
    const kind = std.meta.stringToEnum(agent_connect.Kind, @tagName(prof.kind)).?;
    const how = agent_login.method(kind) orelse return error.LoginUnsupported;

    if (req.action == .start) {
        try start(s.io, arena, dir, prof.id, how.argv);
        return .{ .state = .starting, .paste_back = how.paste_back };
    }
    const cur = if (session) |*c| c else return error.NoLogin;
    if (!std.mem.eql(u8, cur.profile(), prof.id)) return error.NoLogin;
    if (req.action == .cancel) {
        stop(s.io, dir);
        return .{ .state = .cancelled };
    }
    if (req.action == .submit) {
        try agent_credentials.validateValue(req.code);
        const line = try std.fmt.allocPrint(arena, "{s}\n", .{req.code});
        // A CLI that already gave up says why in its output.
        cur.child.stdin.?.writeStreamingAll(s.io, line) catch {};
    }

    const raw = try readAlloc(s.io, arena, dir, "out") orelse "";
    const plain = try agent_login.plainAlloc(arena, raw);
    const prompt = agent_login.parsePrompt(plain);
    const exit = try readAlloc(s.io, arena, dir, "exit") orelse return .{
        .state = if (prompt.url.len > 0) .waiting else .starting,
        .url = prompt.url,
        .code = prompt.code,
        .paste_back = how.paste_back,
    };
    defer stop(s.io, dir);
    if (!std.mem.eql(u8, std.mem.trim(u8, exit, " \n"), "0")) {
        return .{ .state = .failed, .@"error" = agent_login.failureLine(plain) };
    }
    const home = try keep(s.io, arena, dir, kind, prof);
    try agent_connect_io.applyRecord(s.gpa, &s.state, prof.id, try agent_connect_io.loadRecord(arena, &s.state, prof.id), home);
    try credentials_io.clearHealth(s, arena, &gw, prof);
    s.syncClock();
    try s.ledger.appendEvent("agent.login", credentials_io.actorName(req.actor), "", prof.id, "");
    try s.save();
    return .{ .state = .done };
}

fn start(io: Io, arena: Allocator, dir: []const u8, profile_id: []const u8, cli: []const []const u8) !void {
    stop(io, dir);
    const home = try std.fmt.allocPrint(arena, "{s}/home", .{dir});
    try Io.Dir.cwd().createDirPath(io, home);
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{ "/bin/sh", "-c", script, "kobo-login" }, cli });
    var next: Session = .{
        .child = undefined,
        .profile_buf = undefined,
        .profile_len = profile_id.len,
    };
    if (profile_id.len > next.profile_buf.len) return error.UnsafeProfileId;
    @memcpy(next.profile_buf[0..profile_id.len], profile_id);
    // Its own process group, so that `stop` reaches the CLI and not just the shell.
    next.child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .path = dir }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
    session = next;
}

/// Ends the sign-in under way, if any, and removes what it left.
fn stop(io: Io, dir: []const u8) void {
    if (session) |*cur| {
        if (cur.child.id) |pid| std.posix.kill(-pid, .KILL) catch {};
        cur.child.kill(io);
        session = null;
    }
    Io.Dir.cwd().deleteTree(io, dir) catch |err| std.log.warn("agent login: clean up: {s}", .{@errorName(err)});
}

/// Moves the finished login file into the profile's own home; returns the home's volume subPath.
fn keep(io: Io, arena: Allocator, dir: []const u8, kind: agent_connect.Kind, prof: *const @import("cli.zig").AgentProfile) ![]const u8 {
    var from_buf: [agent_connect.max_login_rel_len]u8 = undefined;
    var to_buf: [agent_connect.max_login_rel_len]u8 = undefined;
    var home_buf: [k8s_sandbox.max_home_sub_path_len]u8 = undefined;
    const from = agent_connect.loginFileRel(&from_buf, kind, "", "/home/kobo") orelse return error.LoginUnsupported;
    const to = agent_connect.loginFileRel(&to_buf, kind, prof.account_dir, "/home/kobo") orelse return error.LoginUnsupported;
    const sub = k8s_sandbox.profileHomeSubPath(&home_buf, prof.id) orelse return error.UnsafeProfileId;
    const src = try std.fmt.allocPrint(arena, "{s}/home/{s}", .{ dir, from });
    const dst = try std.fmt.allocPrint(arena, "{s}/../../{s}/{s}", .{ dir, sub, to });
    Io.Dir.cwd().access(io, src, .{}) catch return error.LoginMissing;
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(dst).?);
    try Io.Dir.cwd().rename(src, Io.Dir.cwd(), dst, io);
    return arena.dupe(u8, sub);
}

fn readAlloc(io: Io, arena: Allocator, dir: []const u8, name: []const u8) !?[]const u8 {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(limits.max_agent_login_output_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| e,
    };
}

test "agent login: relays the prompt, takes the code and keeps the login file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = ".factory/test-agent-login";
    Io.Dir.cwd().deleteTree(io, root) catch {};
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const dir = root ++ "/agent-homes/.login";
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = try store_mod.Store.init(gpa, io, root ++ "/state");
    defer s.deinit();
    try std.testing.expectError(error.NotInCluster, handle(&s, arena, .{ .profile_id = "claude-impl", .action = .start }));
    s.state.agent_homes_root = root;
    defer stop(io, dir);
    try std.testing.expectError(error.LoginUnsupported, handle(&s, arena, .{ .profile_id = "gemini-impl", .action = .start }));
    try std.testing.expectError(error.NoLogin, handle(&s, arena, .{ .profile_id = "claude-impl", .action = .status }));

    const fake =
        \\echo "visit: https://claude.ai/oauth/authorize?x=1"; read code
        \\[ "$code" = "good#1" ] || { echo "Couldn't log in"; exit 1; }
        \\mkdir -p "$HOME/.claude"; echo "{}" > "$HOME/.claude/.credentials.json"
    ;
    const cases = [_]struct { code: []const u8, want: State }{ .{ .code = "bad", .want = .failed }, .{ .code = "good#1", .want = .done } };
    for (cases) |c| {
        try start(io, arena, dir, "claude-impl", &.{ "sh", "-c", fake });
        const waiting = try pollUntil(&s, arena, .waiting);
        try std.testing.expectEqualStrings("https://claude.ai/oauth/authorize?x=1", waiting.url);
        try std.testing.expectError(error.NoLogin, handle(&s, arena, .{ .profile_id = "codex-impl", .action = .status }));
        const first = try handle(&s, arena, .{ .profile_id = "claude-impl", .action = .submit, .code = c.code });
        const last = if (first.state == c.want) first else try pollUntil(&s, arena, c.want);
        if (c.want == .failed) try std.testing.expectEqualStrings("Couldn't log in", last.@"error");
        try std.testing.expect(session == null);
        try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, dir, .{}));
    }
    try Io.Dir.cwd().access(io, root ++ "/agent-homes/claude-impl/.claude/.credentials.json", .{});

    try start(io, arena, dir, "claude-impl", &.{ "sleep", "60" });
    try std.testing.expectEqual(State.cancelled, (try handle(&s, arena, .{ .profile_id = "claude-impl", .action = .cancel })).state);
    try std.testing.expect(session == null);
}

fn pollUntil(s: *store_mod.Store, arena: Allocator, want: State) !Status {
    for (0..200) |_| {
        const st = try handle(s, arena, .{ .profile_id = "claude-impl", .action = .status });
        if (st.state == want) return st;
        try s.io.sleep(.fromMilliseconds(25), .awake);
    }
    return error.TestTimedOut;
}
