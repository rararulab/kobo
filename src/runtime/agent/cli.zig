const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sandbox_mod = @import("../sandbox.zig");
const limits = @import("../../core/limits.zig");
const usage = @import("../../engine/agent/usage.zig");

/// Per-CLI agent protocol: profile shape, argv adapters, and per-ticket session continuity.
pub const AgentKind = enum {
    agy,
    gemini,
    codex,
    claude,
    goose,
    shell,
};

pub const ApprovalMode = enum {
    default,
    plan,
    auto_edit,
    yolo,
};

pub const AgentProfile = struct {
    id: []const u8,
    kind: AgentKind,
    bin: []const u8 = "",
    model: []const u8 = "",
    approval_mode: ApprovalMode = .default,
    print_timeout: []const u8 = "5m",
    /// Account pool: the agent's config dir (absolute, under ~/.kobo/accounts/ so the sandbox can write
    /// refreshed tokens). Injected as the adapter's account_env_key; "" uses the CLI's default login.
    /// Profiles sharing (kind, account_dir) share quota/auth health.
    account_dir: []const u8 = "",
    shell_cmd: []const u8 = "",
    cooldown_secs: i64 = 120,
    cooldown_until: i64 = 0,
    /// Non-empty while the agent itself is unusable (quota/auth/missing binary); skipped until cooldown_until.
    unavailable_reason: []const u8 = "",
    /// Consecutive unavailable failures since the last success; escalates auth/missing cooldowns.
    unavailable_strikes: u32 = 0,
    enabled: bool = true,
    /// Estimated price of a minute of this agent when its CLI reports no cost; null uses the
    /// CLI family's default (`engine/billing/cost.zig`).
    cents_per_minute: ?u32 = null,
};

/// Declarative per-CLI adapter contract (replaces inline switch monoliths).
pub const AgentAdapter = struct {
    default_bin: []const u8,
    account_env_key: []const u8 = "",
    /// Inserted right after the binary to continue the newest session in the cwd. Each ticket has
    /// its own sandbox workspace, so "newest in cwd" is that ticket's previous implement session.
    resume_flags: []const []const u8 = &.{},
    /// `--resume <id>` continues one exact session; the envelope names it.
    resume_by_id: bool = false,
    /// stdout ends up as a JSON envelope with the final text and the billed cost (`agent_usage`);
    /// the runner has already turned the stream before it into steps (`engine/agent/steps.zig`).
    cost_envelope: bool = false,
    appendArgsFn: *const fn (gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void,
};

pub fn adapterFor(kind: AgentKind) AgentAdapter {
    return switch (kind) {
        .agy => .{ .default_bin = "agy", .appendArgsFn = appendAgyArgs },
        .gemini => .{ .default_bin = "gemini", .resume_flags = &.{ "--resume", "latest" }, .appendArgsFn = appendGeminiArgs },
        .codex => .{ .default_bin = "codex", .account_env_key = "CODEX_HOME", .appendArgsFn = appendCodexArgs },
        // ponytail: codex `exec resume` may not take --sandbox and agy's --continue scope is unclear; both start fresh.
        .claude => .{ .default_bin = "claude", .account_env_key = "CLAUDE_CONFIG_DIR", .resume_by_id = true, .cost_envelope = true, .appendArgsFn = appendClaudeArgs },
        .goose => .{ .default_bin = "goose", .appendArgsFn = appendGooseArgs },
        .shell => .{ .default_bin = "/bin/sh", .appendArgsFn = appendShellArgs },
    };
}

/// The wall-clock limit of one run of `prof`: the runner's ceiling, or agy's shorter `--print-timeout`.
pub fn timeLimitMinutes(prof: *const AgentProfile) i64 {
    const ceiling = @divTrunc(limits.max_subprocess_seconds, 60);
    if (prof.kind != .agy or prof.print_timeout.len < 2) return ceiling;
    const t = prof.print_timeout;
    const n = std.fmt.parseInt(i64, t[0 .. t.len - 1], 10) catch return ceiling;
    const minutes = switch (t[t.len - 1]) {
        's' => @divTrunc(n, 60),
        'm' => n,
        'h' => n * 60,
        else => return ceiling,
    };
    return std.math.clamp(minutes, 1, ceiling);
}

test "time limit: the runner ceiling, or agy's print timeout when shorter" {
    try std.testing.expectEqual(@as(i64, 45), timeLimitMinutes(&.{ .id = "c", .kind = .claude }));
    try std.testing.expectEqual(@as(i64, 10), timeLimitMinutes(&.{ .id = "a", .kind = .agy, .print_timeout = "10m" }));
    try std.testing.expectEqual(@as(i64, 45), timeLimitMinutes(&.{ .id = "a", .kind = .agy, .print_timeout = "2h" }));
    try std.testing.expectEqual(@as(i64, 5), timeLimitMinutes(&.{ .id = "a", .kind = .agy, .print_timeout = "300s" }));
    try std.testing.expectEqual(@as(i64, 45), timeLimitMinutes(&.{ .id = "a", .kind = .agy, .print_timeout = "soon" }));
}

fn appendAgyArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "-p", prompt, "--output-format", "text" });
    if (prof.print_timeout.len > 0) try argv.appendSlice(gpa, &.{ "--print-timeout", prof.print_timeout });
    switch (prof.approval_mode) {
        .plan => try argv.appendSlice(gpa, &.{ "--mode", "plan", "--dangerously-skip-permissions" }),
        .yolo => try argv.appendSlice(gpa, &.{ "--mode", "auto", "--dangerously-skip-permissions" }),
        .auto_edit, .default => try argv.appendSlice(gpa, &.{ "--mode", "accept-edits" }),
    }
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "--model", prof.model });
}

fn appendGeminiArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "--skip-trust", "-p", prompt, "--approval-mode", @tagName(prof.approval_mode), "-o", "text" });
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "-m", prof.model });
}

fn appendCodexArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "exec" });
    // `exec` never prompts, so the sandbox mode is the whole policy. yolo runs inside Kobo's own
    // sandbox (a pod or container), so codex's own one would only take away network and files.
    switch (prof.approval_mode) {
        .yolo => try argv.append(gpa, "--dangerously-bypass-approvals-and-sandbox"),
        .auto_edit => try argv.appendSlice(gpa, &.{ "--sandbox", "workspace-write" }),
        .plan, .default => {},
    }
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "-m", prof.model });
    try argv.append(gpa, prompt);
}

fn appendClaudeArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "-p", prompt, "--output-format", "stream-json", "--verbose" });
    // Nobody can answer a permission prompt in `-p`: without a mode, every tool it would ask about
    // is refused.
    switch (prof.approval_mode) {
        .yolo => try argv.append(gpa, "--dangerously-skip-permissions"),
        .auto_edit => try argv.appendSlice(gpa, &.{ "--permission-mode", "acceptEdits" }),
        .plan => try argv.appendSlice(gpa, &.{ "--permission-mode", "plan" }),
        .default => {},
    }
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "--model", prof.model });
}

fn appendGooseArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), _: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "run", "-t", prompt });
}

fn appendShellArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, _: []const u8, prompt: []const u8) Allocator.Error!void {
    const cmd = if (prof.shell_cmd.len > 0) prof.shell_cmd else prompt;
    try argv.appendSlice(gpa, &.{ "/bin/sh", "-c", cmd });
}

/// Which conversation the next run continues.
pub const Resume = union(enum) { fresh, latest, id: usage.SessionId };

/// Resume only an implement session by the same profile that last implemented in this ticket's
/// sandbox. A session known by its id is found again whatever ran in between; "latest" is not, so
/// a review (or another agent) resets it. Reviewers never resume, so they stay independent.
pub fn sessionToResume(gpa: Allocator, io: Io, sb_handle: ?*const sandbox_mod.SandboxHandle, group: []const u8, prof: *const AgentProfile) !Resume {
    const h = sb_handle orelse return .fresh;
    const adapter = adapterFor(prof.kind);
    if (!std.mem.eql(u8, group, "implement")) return .fresh;
    var buf: [256]u8 = undefined;
    const last = try readLast(gpa, io, h, &buf);
    const want = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ group, prof.id });
    defer gpa.free(want);
    if (!std.mem.eql(u8, last.owner, want)) return .fresh;
    if (adapter.resume_by_id) return if (last.session) |id| .{ .id = id } else .fresh;
    return if (adapter.resume_flags.len > 0) .latest else .fresh;
}

pub fn markSession(gpa: Allocator, io: Io, sb_handle: ?*const sandbox_mod.SandboxHandle, group: []const u8, prof: *const AgentProfile, session: ?usage.SessionId) !void {
    const h = sb_handle orelse return;
    var buf: [256]u8 = undefined;
    if (!std.mem.eql(u8, group, "implement") and (try readLast(gpa, io, h, &buf)).session != null) return;
    const path = try std.fmt.allocPrint(gpa, "{s}/session.last", .{h.root_dir});
    defer gpa.free(path);
    const id: []const u8 = if (session) |*s| s else "";
    const body = try std.fmt.allocPrint(gpa, "{s}:{s}\n{s}", .{ group, prof.id, id });
    defer gpa.free(body);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body });
}

const Last = struct { owner: []const u8 = "", session: ?usage.SessionId = null };

/// `<sandbox>/session.last`: "<group>:<profile>", then the session id if the CLI named one.
fn readLast(gpa: Allocator, io: Io, h: *const sandbox_mod.SandboxHandle, buf: *[256]u8) !Last {
    const path = try std.fmt.allocPrint(gpa, "{s}/session.last", .{h.root_dir});
    defer gpa.free(path);
    const got = Io.Dir.cwd().readFile(io, path, buf) catch return .{};
    const end = std.mem.indexOfScalar(u8, got, '\n') orelse return .{ .owner = got };
    return .{ .owner = got[0..end], .session = usage.parseSessionId(got[end + 1 ..]) };
}

test "agent_cli resumes only the same profile's implement session in a ticket sandbox" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = ".factory/test-agent-cli-resume";
    Io.Dir.cwd().deleteTree(io, root) catch {};
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    try Io.Dir.cwd().createDirPath(io, root);

    var h: sandbox_mod.SandboxHandle = .{
        .ticket_id = try gpa.dupe(u8, "T1"),
        .root_dir = try gpa.dupe(u8, root),
        .workspace_dir = try gpa.dupe(u8, root),
        .effective_backend = .none,
        .isolated_clone = false,
    };
    defer h.deinit(gpa);
    const gem: AgentProfile = .{ .id = "gem", .kind = .gemini };
    const other: AgentProfile = .{ .id = "gem2", .kind = .gemini };
    const sh: AgentProfile = .{ .id = "sh", .kind = .shell };

    try std.testing.expect(try sessionToResume(gpa, io, &h, "implement", &gem) == .fresh); // first attempt: fresh
    try markSession(gpa, io, &h, "implement", &gem, null);
    try std.testing.expect(try sessionToResume(gpa, io, &h, "implement", &gem) == .latest);
    try std.testing.expect(try sessionToResume(gpa, io, &h, "implement", &other) == .fresh); // failover: fresh
    try std.testing.expect(try sessionToResume(gpa, io, &h, "review", &gem) == .fresh); // reviewers never resume
    try std.testing.expect(try sessionToResume(gpa, io, null, "implement", &gem) == .fresh); // no sandbox, no cwd scope
    try markSession(gpa, io, &h, "implement", &sh, null);
    try std.testing.expect(try sessionToResume(gpa, io, &h, "implement", &sh) == .fresh); // no resume flags
    try markSession(gpa, io, &h, "review", &gem, null);
    try std.testing.expect(try sessionToResume(gpa, io, &h, "implement", &gem) == .fresh); // review in between resets

    // claude names its session, so the implementer gets it back after a review.
    const cl: AgentProfile = .{ .id = "cl", .kind = .claude };
    const id: usage.SessionId = "7d943f4f-3ff2-4a0b-b675-845be8568ff1".*;
    try markSession(gpa, io, &h, "implement", &cl, id);
    try markSession(gpa, io, &h, "review", &cl, "00000000-3ff2-4a0b-b675-845be8568ff1".*);
    try std.testing.expectEqualStrings(&id, &(try sessionToResume(gpa, io, &h, "implement", &cl)).id);
    try std.testing.expect(try sessionToResume(gpa, io, &h, "review", &cl) == .fresh);
    try markSession(gpa, io, &h, "implement", &cl, null); // crashed before naming one
    try std.testing.expect(try sessionToResume(gpa, io, &h, "implement", &cl) == .fresh);
}

test "agent cli: yolo profiles run with every permission" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { kind: AgentKind, mode: @TypeOf(@as(AgentProfile, undefined).approval_mode), flag: []const u8 }{
        .{ .kind = .claude, .mode = .yolo, .flag = "--dangerously-skip-permissions" },
        .{ .kind = .claude, .mode = .auto_edit, .flag = "acceptEdits" },
        .{ .kind = .codex, .mode = .yolo, .flag = "--dangerously-bypass-approvals-and-sandbox" },
        .{ .kind = .codex, .mode = .auto_edit, .flag = "workspace-write" },
    };
    for (cases) |c| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        const prof: AgentProfile = .{ .id = "p", .kind = c.kind, .approval_mode = c.mode };
        try adapterFor(c.kind).appendArgsFn(gpa, &argv, &prof, "x", "do it");
        for (argv.items) |a| {
            if (std.mem.eql(u8, a, c.flag)) break;
        } else return error.TestUnexpectedResult;
    }
}
