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

/// Whether an enabled profile can take work. `/metrics` counts these; the console applies the same
/// rule (`agentState` in `web/packages/sdk/src/agent-connect.ts`), so change both together.
/// cooling: it has a login, but cannot run until its cooldown ends or the login is fixed.
pub const Availability = enum { available, cooling, not_connected };

/// What the last saved status report says about a profile.
pub const Saved = struct {
    binary: bool,
    state: State,
    has_set_keys: bool,
    /// When the console last set or cleared a key (unix s; 0 = never).
    set_at: i64 = 0,
};

pub const Health = struct {
    /// The profile's `unavailable_reason`: "<auth|quota|missing|misconfigured>: <detail>".
    reason: []const u8,
    /// The reason of another enabled profile on the same CLI; only used without a saved report.
    cli_reason: []const u8 = "",
    /// `cooldown_until` is in the future.
    cooling: bool,
    /// `agent_health.Health.last_ok_at`.
    last_ok_at: i64 = 0,
};

/// `saved` is null before the first report. Returns null for agy: it is not on npm, so never in
/// the image, and does not count at all.
pub fn availability(kind: Kind, saved: ?Saved, h: Health) ?Availability {
    if (kind == .agy) return null;
    const own_only = saved != null or h.reason.len > 0;
    const reason = liveReason(saved, if (own_only) h.reason else h.cli_reason);
    if (saved) |s| switch (s.state) {
        .connected => {},
        .unconnected => return .not_connected,
        .unknown => if (!s.has_set_keys and !provenByRun(s, h)) return .not_connected,
    } else if (isAuthReason(reason) or std.mem.startsWith(u8, reason, "missing")) return .not_connected;
    // Like the gateway: a cooldown without a reason (a failed task) does not stop dispatches. A
    // quota heals by itself when its cooldown ends; anything else stays until a run passes.
    const heals = std.mem.startsWith(u8, reason, "quota") and !isAuthReason(reason);
    return if (reason.len > 0 and (h.cooling or !heals)) .cooling else .available;
}

/// A run passed since the last key change and the last failure. Running out of quota afterwards
/// is not such a failure: the login still works.
fn provenByRun(s: Saved, h: Health) bool {
    if (h.last_ok_at <= s.set_at) return false;
    return h.reason.len == 0 or (std.mem.startsWith(u8, h.reason, "quota") and !isAuthReason(h.reason));
}

/// A "missing" reason is stale once the report says the image has the binary.
fn liveReason(saved: ?Saved, reason: []const u8) []const u8 {
    const has_binary = if (saved) |s| s.binary else false;
    return if (has_binary and std.mem.startsWith(u8, reason, "missing")) "" else reason;
}

/// Mirrors `isAuthReason` in `web/packages/sdk/src/agent-connect.ts`.
fn isAuthReason(reason: []const u8) bool {
    if (std.mem.startsWith(u8, reason, "auth")) return true;
    for ([_][]const u8{ "unauthorized", "unauthorised", "not logged in" }) |m| {
        if (std.ascii.indexOfIgnoreCase(reason, m) != null) return true;
    }
    var words = std.mem.tokenizeAny(u8, reason, " \t\r\n:;,.()[]{}\"'/=-");
    while (words.next()) |w| if (std.mem.eql(u8, w, "401")) return true;
    return false;
}

test "agent connect: availability follows the saved report, and an unknown login needs proof" {
    const unknown: Saved = .{ .binary = true, .state = .unknown, .has_set_keys = false };
    const cleared: Saved = .{ .binary = true, .state = .unknown, .has_set_keys = false, .set_at = 60 };
    const connected: Saved = .{ .binary = true, .state = .connected, .has_set_keys = true };
    const missing = "missing: agent binary not found";
    const cases = [_]struct { kind: Kind = .claude, saved: ?Saved = null, h: Health, want: ?Availability }{
        .{ .h = .{ .reason = "", .cooling = false }, .want = .available },
        .{ .h = .{ .reason = "", .cooling = true }, .want = .available },
        .{ .h = .{ .reason = "auth: Not logged in", .cooling = false }, .want = .not_connected },
        .{ .h = .{ .reason = missing, .cooling = false }, .want = .not_connected },
        .{ .h = .{ .reason = "", .cli_reason = "auth: Not logged in", .cooling = false }, .want = .not_connected },
        .{ .kind = .agy, .h = .{ .reason = "", .cooling = false }, .want = null },
        // Production: no RBAC to read secrets. Nothing proves a login, with or without a failure.
        .{ .saved = unknown, .h = .{ .reason = "auth: Not logged in", .cooling = true }, .want = .not_connected },
        .{ .kind = .gemini, .saved = unknown, .h = .{ .reason = "", .cooling = false }, .want = .not_connected },
        .{ .kind = .gemini, .saved = unknown, .h = .{ .reason = missing, .cooling = false }, .want = .not_connected },
        // A run that passed proves it, until a key change or a newer failure.
        .{ .saved = unknown, .h = .{ .reason = "", .cooling = false, .last_ok_at = 50 }, .want = .available },
        .{ .saved = unknown, .h = .{ .reason = "quota: id 14012", .cooling = true, .last_ok_at = 50 }, .want = .cooling },
        .{ .saved = unknown, .h = .{ .reason = "quota: API Error: 401 x", .cooling = true, .last_ok_at = 50 }, .want = .not_connected },
        .{ .saved = unknown, .h = .{ .reason = missing, .cooling = false, .last_ok_at = 50 }, .want = .not_connected },
        .{ .saved = cleared, .h = .{ .reason = "", .cooling = false, .last_ok_at = 50 }, .want = .not_connected },
        .{ .saved = .{ .binary = false, .state = .unconnected, .has_set_keys = false }, .h = .{ .reason = "", .cooling = false }, .want = .not_connected },
        .{ .saved = connected, .h = .{ .reason = missing, .cooling = false }, .want = .available },
        .{ .saved = connected, .h = .{ .reason = "quota: Resets in 2h", .cooling = true }, .want = .cooling },
        .{ .saved = connected, .h = .{ .reason = "quota: Resets in 2h", .cooling = false }, .want = .available },
        .{ .saved = connected, .h = .{ .reason = "auth: token revoked", .cooling = false }, .want = .cooling },
        // Another account's failure says nothing about a profile with its own report.
        .{ .saved = connected, .h = .{ .reason = "", .cli_reason = "auth: Not logged in", .cooling = false }, .want = .available },
    };
    for (cases) |c| try std.testing.expectEqual(c.want, availability(c.kind, c.saved, c.h));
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
