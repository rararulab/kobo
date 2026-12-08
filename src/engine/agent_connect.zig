//! Pure Sans-I/O view of whether an agent profile is connected on k8s: its CLI is in the image
//! and it has credentials, either as keys in a `kobo-agent-*` secret (token path) or as a login
//! on its home volume (login-dir path). The probes themselves live in `runtime/agent_connect_io.zig`.
const std = @import("std");
const limits = @import("../core/limits.zig");

/// Agent CLI family; mirrors `runtime/agent_cli.zig` `AgentKind` by tag name.
pub const Kind = enum { agy, gemini, codex, claude, goose, shell };

/// Env keys a CLI reads as its credential when set in the pod (from `envFrom` secrets).
/// codex: `codex exec` reads CODEX_API_KEY; a bare OPENAI_API_KEY is not used without a login.
/// agy reads no key: login only.
pub fn credentialKeys(kind: Kind) []const []const u8 {
    return switch (kind) {
        .claude => &.{ "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY" },
        .codex => &.{"CODEX_API_KEY"},
        .gemini => &.{ "GEMINI_API_KEY", "GOOGLE_API_KEY" },
        .agy, .goose, .shell => &.{},
    };
}

/// What to run inside `kobo agent login`'s pod (no browser there: each prints a URL or code).
pub fn loginHint(kind: Kind) []const u8 {
    return switch (kind) {
        .claude => "run `claude`, then `/login` (or `claude setup-token` for a long-lived token: put it in the profile's secret as CLAUDE_CODE_OAUTH_TOKEN)",
        .codex => "run `codex login --device-auth`",
        .gemini => "run `gemini` and choose \"Login with Google\" (or put GEMINI_API_KEY in the profile's secret)",
        .agy => "agy is not in the image (not on npm): nothing to log in to",
        .goose => "run `goose configure`",
        .shell => "nothing to do: the shell adapter needs no login",
    };
}

/// The CLI's login file relative to its config dir, and that dir's default relative to $HOME.
const LoginFile = struct { default_dir: []const u8, file: []const u8 };

fn loginFile(kind: Kind) ?LoginFile {
    return switch (kind) {
        .claude => .{ .default_dir = ".claude", .file = ".credentials.json" },
        .codex => .{ .default_dir = ".codex", .file = "auth.json" },
        .gemini => .{ .default_dir = ".gemini", .file = "oauth_creds.json" },
        // agy keeps its login somewhere undocumented on Linux; goose varies by provider.
        .agy, .goose, .shell => null,
    };
}

pub const max_login_rel_len = 256;

/// Path of the profile's login file relative to its home (the volume dir mounted at `home`).
/// `account_dir` (absolute in the pod, e.g. "/home/kobo/.kobo/accounts/claude-a") replaces the
/// CLI's default config dir. Null when the kind has no known login file, or `account_dir` lies
/// outside `home` (the volume cannot be checked).
pub fn loginFileRel(buf: *[max_login_rel_len]u8, kind: Kind, account_dir: []const u8, home: []const u8) ?[]const u8 {
    limits.assert(home.len > 0 and home[0] == '/');
    const lf = loginFile(kind) orelse return null;
    const dir = if (account_dir.len == 0) lf.default_dir else blk: {
        const h = std.mem.trimEnd(u8, home, "/");
        if (!std.mem.startsWith(u8, account_dir, h) or account_dir.len <= h.len + 1 or account_dir[h.len] != '/') return null;
        break :blk std.mem.trim(u8, account_dir[h.len + 1 ..], "/");
    };
    if (dir.len == 0 or std.mem.indexOf(u8, dir, "..") != null) return null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, lf.file }) catch null;
}

pub const SecretState = enum { absent, present, unknown };

/// Whether a secret probed as `keys` (its data keys, space separated; null = it does not exist)
/// holds a key `kind` reads. `readable` false: the probe could not tell (no RBAC, no cluster).
pub fn secretState(kind: Kind, readable: bool, keys: ?[]const u8) SecretState {
    if (!readable) return .unknown;
    const ks = keys orelse return .absent;
    var it = std.mem.tokenizeAny(u8, ks, " \n\t");
    for (0..64) |_| {
        const k = it.next() orelse break;
        for (credentialKeys(kind)) |want| if (std.mem.eql(u8, k, want)) return .present;
    }
    return .absent;
}

/// A probe that could not read the profile's secret defers to the key names the API recorded
/// writing to it (`agent_credentials.Record`): present when one is a key `kind` reads.
pub fn withRecorded(kind: Kind, probed: SecretState, recorded: []const []const u8) SecretState {
    if (probed != .unknown) return probed;
    for (recorded) |k| {
        for (credentialKeys(kind)) |want| if (std.mem.eql(u8, k, want)) return .present;
    }
    return .unknown;
}

/// Where a profile's credentials come from. `not_needed`: the shell adapter.
pub const Credentials = enum { secret, home, none, unknown, not_needed };
/// unconnected: binary missing or no credentials; unknown: cannot tell (no probe access).
pub const State = enum { connected, unconnected, unknown };

pub const Verdict = struct { credentials: Credentials, state: State };

/// `home_login` null: the kind's login file is unknown, so the home cannot be checked.
pub fn verdict(kind: Kind, binary: bool, secret: SecretState, shared: SecretState, home_login: ?bool) Verdict {
    const creds = credentialsOf(kind, secret, shared, home_login);
    const state: State = if (!binary) .unconnected else switch (creds) {
        .secret, .home, .not_needed => .connected,
        .none => .unconnected,
        .unknown => .unknown,
    };
    limits.assert(binary or state == .unconnected);
    return .{ .credentials = creds, .state = state };
}

fn credentialsOf(kind: Kind, secret: SecretState, shared: SecretState, home_login: ?bool) Credentials {
    if (kind == .shell) return .not_needed;
    if (secret == .present or shared == .present) return .secret;
    if (home_login == true) return .home;
    if (secret == .unknown or shared == .unknown or home_login == null) return .unknown;
    return .none;
}

test "agent connect: login files follow account dirs inside the home only" {
    var buf: [max_login_rel_len]u8 = undefined;
    try std.testing.expectEqualStrings(".claude/.credentials.json", loginFileRel(&buf, .claude, "", "/home/kobo").?);
    try std.testing.expectEqualStrings(".kobo/accounts/a/.credentials.json", loginFileRel(&buf, .claude, "/home/kobo/.kobo/accounts/a/", "/home/kobo").?);
    try std.testing.expectEqualStrings(".codex/auth.json", loginFileRel(&buf, .codex, "", "/home/kobo/").?);
    try std.testing.expectEqualStrings(".gemini/oauth_creds.json", loginFileRel(&buf, .gemini, "", "/home/kobo").?);
    try std.testing.expect(loginFileRel(&buf, .codex, "/Users/x/.codex", "/home/kobo") == null);
    try std.testing.expect(loginFileRel(&buf, .codex, "/home/kobo2/x", "/home/kobo") == null);
    try std.testing.expect(loginFileRel(&buf, .codex, "/home/kobo/../etc", "/home/kobo") == null);
    try std.testing.expect(loginFileRel(&buf, .agy, "", "/home/kobo") == null);
}

test "agent connect: a secret counts only with a key the kind reads" {
    try std.testing.expectEqual(SecretState.present, secretState(.claude, true, "FOO CLAUDE_CODE_OAUTH_TOKEN"));
    try std.testing.expectEqual(SecretState.absent, secretState(.codex, true, "OPENAI_API_KEY"));
    try std.testing.expectEqual(SecretState.present, secretState(.codex, true, "CODEX_API_KEY"));
    try std.testing.expectEqual(SecretState.absent, secretState(.gemini, true, null));
    try std.testing.expectEqual(SecretState.absent, secretState(.agy, true, "GEMINI_API_KEY"));
    try std.testing.expectEqual(SecretState.unknown, secretState(.claude, false, null));
}

test "agent connect: verdict needs the binary and one credential source" {
    try std.testing.expectEqual(Verdict{ .credentials = .secret, .state = .connected }, verdict(.claude, true, .present, .absent, false));
    try std.testing.expectEqual(Verdict{ .credentials = .secret, .state = .connected }, verdict(.claude, true, .absent, .present, null));
    try std.testing.expectEqual(Verdict{ .credentials = .home, .state = .connected }, verdict(.codex, true, .unknown, .unknown, true));
    try std.testing.expectEqual(Verdict{ .credentials = .none, .state = .unconnected }, verdict(.codex, true, .absent, .absent, false));
    try std.testing.expectEqual(Verdict{ .credentials = .unknown, .state = .unknown }, verdict(.agy, true, .absent, .absent, null));
    try std.testing.expectEqual(Verdict{ .credentials = .secret, .state = .unconnected }, verdict(.gemini, false, .present, .absent, false));
    try std.testing.expectEqual(Verdict{ .credentials = .not_needed, .state = .connected }, verdict(.shell, true, .absent, .absent, null));
}

test "agent connect: recorded key names stand in only for an unreadable secret" {
    const rec: []const []const u8 = &.{"CODEX_API_KEY"};
    try std.testing.expectEqual(SecretState.present, withRecorded(.codex, .unknown, rec));
    try std.testing.expectEqual(SecretState.unknown, withRecorded(.claude, .unknown, rec));
    try std.testing.expectEqual(SecretState.unknown, withRecorded(.codex, .unknown, &.{}));
    try std.testing.expectEqual(SecretState.absent, withRecorded(.codex, .absent, rec));
}
