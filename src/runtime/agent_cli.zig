const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sandbox_mod = @import("sandbox.zig");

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
    last_ok_at: i64 = 0,
    enabled: bool = true,
    /// Estimated price of a minute of this agent when its CLI reports no cost; null uses the
    /// CLI family's default (`engine/cost.zig`).
    cents_per_minute: ?u32 = null,
};

/// Declarative per-CLI adapter contract (replaces inline switch monoliths).
pub const AgentAdapter = struct {
    default_bin: []const u8,
    account_env_key: []const u8 = "",
    /// Inserted right after the binary to continue the newest session in the cwd. Each ticket has
    /// its own sandbox workspace, so "newest in cwd" is that ticket's previous implement session.
    resume_flags: []const []const u8 = &.{},
    /// stdout is a JSON envelope with the final text and the billed cost (`agent_usage`).
    cost_envelope: bool = false,
    appendArgsFn: *const fn (gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void,
};

pub fn adapterFor(kind: AgentKind) AgentAdapter {
    return switch (kind) {
        .agy => .{ .default_bin = "agy", .appendArgsFn = appendAgyArgs },
        .gemini => .{ .default_bin = "gemini", .resume_flags = &.{ "--resume", "latest" }, .appendArgsFn = appendGeminiArgs },
        .codex => .{ .default_bin = "codex", .account_env_key = "CODEX_HOME", .appendArgsFn = appendCodexArgs },
        // ponytail: codex `exec resume` may not take --sandbox and agy's --continue scope is unclear; both start fresh.
        .claude => .{ .default_bin = "claude", .account_env_key = "CLAUDE_CONFIG_DIR", .resume_flags = &.{"-c"}, .cost_envelope = true, .appendArgsFn = appendClaudeArgs },
        .goose => .{ .default_bin = "goose", .appendArgsFn = appendGooseArgs },
        .shell => .{ .default_bin = "/bin/sh", .appendArgsFn = appendShellArgs },
    };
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
    // `--full-auto` is gone from codex (0.139+); `exec` never prompts, so the sandbox mode is the
    // whole policy. Present in every codex version Kobo has run.
    if (prof.approval_mode == .yolo or prof.approval_mode == .auto_edit) try argv.appendSlice(gpa, &.{ "--sandbox", "workspace-write" });
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "-m", prof.model });
    try argv.append(gpa, prompt);
}

fn appendClaudeArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "-p", prompt, "--output-format", "json" });
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "--model", prof.model });
}

fn appendGooseArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), _: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "run", "-t", prompt });
}

fn appendShellArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, _: []const u8, prompt: []const u8) Allocator.Error!void {
    const cmd = if (prof.shell_cmd.len > 0) prof.shell_cmd else prompt;
    try argv.appendSlice(gpa, &.{ "/bin/sh", "-c", cmd });
}

/// Resume only an implement session by the same profile that last ran in this ticket's sandbox.
/// A review (or another agent) in between resets it, so reviewers stay independent.
pub fn canResume(gpa: Allocator, io: Io, sb_handle: ?*const sandbox_mod.SandboxHandle, group: []const u8, prof: *const AgentProfile) !bool {
    const h = sb_handle orelse return false;
    if (adapterFor(prof.kind).resume_flags.len == 0) return false;
    if (!std.mem.eql(u8, group, "implement")) return false;
    const path = try std.fmt.allocPrint(gpa, "{s}/session.last", .{h.root_dir});
    defer gpa.free(path);
    var buf: [256]u8 = undefined;
    const got = Io.Dir.cwd().readFile(io, path, &buf) catch return false;
    const want = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ group, prof.id });
    defer gpa.free(want);
    return std.mem.eql(u8, got, want);
}

pub fn markSession(gpa: Allocator, io: Io, sb_handle: ?*const sandbox_mod.SandboxHandle, group: []const u8, prof: *const AgentProfile) !void {
    const h = sb_handle orelse return;
    const path = try std.fmt.allocPrint(gpa, "{s}/session.last", .{h.root_dir});
    defer gpa.free(path);
    const body = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ group, prof.id });
    defer gpa.free(body);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body });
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

    try std.testing.expect(!try canResume(gpa, io, &h, "implement", &gem)); // first attempt: fresh
    try markSession(gpa, io, &h, "implement", &gem);
    try std.testing.expect(try canResume(gpa, io, &h, "implement", &gem));
    try std.testing.expect(!try canResume(gpa, io, &h, "implement", &other)); // failover: fresh
    try std.testing.expect(!try canResume(gpa, io, &h, "review", &gem)); // reviewers never resume
    try std.testing.expect(!try canResume(gpa, io, null, "implement", &gem)); // no sandbox, no cwd scope
    try markSession(gpa, io, &h, "implement", &sh);
    try std.testing.expect(!try canResume(gpa, io, &h, "implement", &sh)); // no resume flags
    try markSession(gpa, io, &h, "review", &gem);
    try std.testing.expect(!try canResume(gpa, io, &h, "implement", &gem)); // review in between resets
}
