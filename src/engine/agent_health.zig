//! Pure Sans-I/O agent health classifier: separates "agent unusable" (quota exhausted,
//! auth expired, binary missing) from ordinary task failure, so the factory pauses
//! instead of burning ticket retries/budget against dead agents.
const std = @import("std");
const limits = @import("../core/limits.zig");

const quota_markers = [_][]const u8{ "quota", "Quota", "usage limit", "Usage limit", "insufficient_quota", "payment is past due", "billing" };
const auth_markers = [_][]const u8{ "Please set an Auth method", "GEMINI_API_KEY", "Unauthorized", "authentication", "API key", "access token", "sign in again", "Not logged in" };
const missing_markers = [_][]const u8{ "No such file or directory", "command not found" };
/// The CLI rejected Kobo's own argv (it changed flags under us): no ticket can succeed until the
/// adapter in `runtime/agent_cli.zig` is updated, so it must not burn ticket retries.
const misconfigured_markers = [_][]const u8{ "unexpected argument", "unrecognized argument", "unknown option", "Unknown argument", "unknown flag" };
/// Transient provider throttling (HTTP 429 / 529), matched case-insensitively. The account is fine:
/// a short cooldown, never a ticket failure.
const rate_limit_markers = [_][]const u8{ "http 429", "api error: 429", "status 429", "status: 429", "status code 429", "error 429", "too many requests", "resource_exhausted", "rate limit", "rate_limit", "rate-limit", "ratelimit", "overloaded" };
/// Rate-limit markers are only trusted in the last bytes of a stream, where a CLI prints its fatal
/// error; earlier they may be the task's own text (a ticket that implements a rate limiter).
const rate_limit_tail_bytes: usize = 2048;

pub const FailureKind = enum { task, quota, auth, missing, misconfigured };
pub const AgentHealth = struct { kind: FailureKind, cooldown_secs: i64 = 0, evidence: []const u8 = "" };

const default_unavailable_cooldown_secs: i64 = 60 * 60;
const max_unavailable_cooldown_secs: i64 = 7 * 24 * 60 * 60;
pub const rate_limit_cooldown_secs: i64 = 10 * 60;
/// Auth/missing/misconfigured agents need a human: back off 1h, 4h, then 12h per repeated strike
/// instead of re-trying (and re-failing) every hour.
const escalating_cooldown_secs = [_]i64{ 60 * 60, 4 * 60 * 60, 12 * 60 * 60 };

/// Pure classifier: separates "agent unusable" (needs quota reset or human login) from ordinary task failure.
pub fn classifyFailure(exit_code: u8, stdout: []const u8, stderr: []const u8) AgentHealth {
    if (exit_code == 127 or (exit_code != 0 and stdout.len == 0 and findLine(stderr, &missing_markers) != null)) {
        return .{ .kind = .missing, .cooldown_secs = default_unavailable_cooldown_secs, .evidence = findLine(stderr, &missing_markers) orelse "agent binary not found" };
    }
    // Requires the CLI's usage dump too, so a test failure that merely says "unexpected argument"
    // stays a task failure.
    const usage_dump = std.mem.indexOf(u8, stderr, "Usage:") != null or std.mem.indexOf(u8, stderr, "usage:") != null;
    if (exit_code != 0 and usage_dump) if (findLine(stderr, &misconfigured_markers)) |line| {
        return .{ .kind = .misconfigured, .cooldown_secs = default_unavailable_cooldown_secs, .evidence = line };
    };
    if (findLine(stderr, &quota_markers) orelse findLine(stdout, &quota_markers)) |line| {
        const reset = parseResetSecs(stderr) orelse parseResetSecs(stdout) orelse default_unavailable_cooldown_secs;
        limits.assert(reset > 0);
        return .{ .kind = .quota, .cooldown_secs = @min(reset, max_unavailable_cooldown_secs), .evidence = line };
    }
    if (exit_code != 0) if (findLineIgnoreCase(tail(stderr), &rate_limit_markers) orelse findLineIgnoreCase(tail(stdout), &rate_limit_markers)) |line| {
        return .{ .kind = .quota, .cooldown_secs = rate_limit_cooldown_secs, .evidence = line };
    };
    if (findLine(stderr, &auth_markers) orelse findLine(stdout, &auth_markers)) |line| {
        return .{ .kind = .auth, .cooldown_secs = default_unavailable_cooldown_secs, .evidence = line };
    }
    return .{ .kind = .task };
}

/// Cooldown for the `strikes`-th consecutive unavailable failure (1-based) of an account.
/// Quota hints are exact (the provider says when it resets); auth, missing binary and
/// misconfigured CLIs escalate, since retrying them on a fixed short timer only re-fails.
pub fn cooldownFor(health: AgentHealth, strikes: u32) i64 {
    limits.assert(health.kind != .task);
    limits.assert(strikes >= 1);
    if (health.kind == .quota) return health.cooldown_secs;
    const secs = escalating_cooldown_secs[@min(strikes - 1, escalating_cooldown_secs.len - 1)];
    limits.assert(secs > 0 and secs <= max_unavailable_cooldown_secs);
    return secs;
}

/// One agent profile's persisted health. Each profile has its own stored row, so a worker that
/// updates one profile never rewrites another's.
pub const Health = struct {
    cooldown_until: i64 = 0,
    unavailable_reason: []const u8 = "",
    unavailable_strikes: u32 = 0,
    /// When a run last passed (unix s; 0 = never): proof the login works, see `agent_connect.zig`.
    last_ok_at: i64 = 0,
};

/// What to store when this worker recorded `mine` and another worker may have stored `stored`
/// meanwhile. A success (`cleared`) proves the agent works, so it wins. A failure never shortens
/// a cooldown that is still running: a concurrent task failure must not lift a quota cooldown.
pub fn mergeHealth(stored: Health, mine: Health, cleared: bool, now: i64) Health {
    limits.assert(!cleared or (mine.cooldown_until == 0 and mine.unavailable_strikes == 0));
    const keep_stored = !cleared and stored.cooldown_until > now and stored.cooldown_until > mine.cooldown_until;
    var merged = if (keep_stored) stored else mine;
    merged.last_ok_at = @max(stored.last_ok_at, mine.last_ok_at);
    return merged;
}

fn tail(text: []const u8) []const u8 {
    return text[text.len - @min(text.len, rate_limit_tail_bytes) ..];
}

fn findLineIgnoreCase(text: []const u8, needles: []const []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        for (needles) |n| {
            if (std.ascii.indexOfIgnoreCase(line, n) != null) {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                return trimmed[0..@min(trimmed.len, 200)];
            }
        }
    }
    return null;
}

/// First line containing any needle, trimmed to 200 bytes.
fn findLine(text: []const u8, needles: []const []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        for (needles) |n| {
            if (std.mem.indexOf(u8, line, n) != null) {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                return trimmed[0..@min(trimmed.len, 200)];
            }
        }
    }
    return null;
}

/// Parses "Resets in 85h27m9s" style hints into seconds.
fn parseResetSecs(text: []const u8) ?i64 {
    const key = "Resets in ";
    const start = (std.mem.indexOf(u8, text, key) orelse return null) + key.len;
    var total: i64 = 0;
    var num: i64 = 0;
    var saw_unit = false;
    for (text[start..@min(text.len, start + 32)]) |c| {
        switch (c) {
            '0'...'9' => num = num * 10 + (c - '0'),
            'd' => total += num * 86400,
            'h' => total += num * 3600,
            'm' => total += num * 60,
            's' => total += num,
            else => break,
        }
        if (c < '0' or c > '9') {
            num = 0;
            saw_unit = true;
        }
    }
    return if (saw_unit and total > 0) total else null;
}

test "classifyFailure separates quota/auth/missing agents from ordinary task failures (real CLI errors)" {
    const agy = classifyFailure(3, "", "error: Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 85h27m9s.\n");
    try std.testing.expectEqual(FailureKind.quota, agy.kind);
    try std.testing.expectEqual(@as(i64, 85 * 3600 + 27 * 60 + 9), agy.cooldown_secs);

    const codex = classifyFailure(1, "", "ERROR: Your access token could not be refreshed. Please log out and sign in again.\n");
    try std.testing.expectEqual(FailureKind.auth, codex.kind);
    const claude = classifyFailure(1, "Failed to authenticate. API Error: 401 {\"type\":\"authentication_error\"}\n", "");
    try std.testing.expectEqual(FailureKind.auth, claude.kind);
    const gemini = classifyFailure(71, "", "sandbox-exec: execvp() of 'gemini' failed: No such file or directory\n");
    try std.testing.expectEqual(FailureKind.missing, gemini.kind);

    try std.testing.expectEqual(FailureKind.task, classifyFailure(1, "", "error: zig build check failed\n").kind);
}

test "rate limits and overload are a short agent cooldown, not a ticket failure" {
    const cases = [_][]const u8{
        "HTTP 429 RESOURCE_EXHAUSTED\n",
        "API Error: 429 {\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\"}}\n",
        "error: Rate Limit exceeded, retry later\n",
        "API Error: 529 {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}\n",
        "Status: resource_exhausted\n",
    };
    for (cases) |stderr| {
        const h = classifyFailure(1, "", stderr);
        try std.testing.expectEqual(FailureKind.quota, h.kind);
        try std.testing.expectEqual(rate_limit_cooldown_secs, h.cooldown_secs);
        try std.testing.expectEqual(rate_limit_cooldown_secs, cooldownFor(h, 5));
    }
    // Only near the end of the output: a ticket's own test log may talk about rate limits.
    var long: [rate_limit_tail_bytes + 64]u8 = undefined;
    @memset(&long, 'x');
    @memcpy(long[0..11], "rate limit\n");
    try std.testing.expectEqual(FailureKind.task, classifyFailure(1, "", &long).kind);
    try std.testing.expectEqual(FailureKind.task, classifyFailure(0, "", "rate limit").kind);
}

test "auth and missing-binary cooldowns escalate 1h, 4h, 12h and stay capped" {
    const auth = classifyFailure(1, "", "ERROR: Your access token could not be refreshed. Please log out and sign in again.\n");
    try std.testing.expectEqual(@as(i64, 3600), cooldownFor(auth, 1));
    try std.testing.expectEqual(@as(i64, 4 * 3600), cooldownFor(auth, 2));
    try std.testing.expectEqual(@as(i64, 12 * 3600), cooldownFor(auth, 3));
    try std.testing.expectEqual(@as(i64, 12 * 3600), cooldownFor(auth, 40));
    try std.testing.expectEqual(@as(i64, 4 * 3600), cooldownFor(classifyFailure(127, "", ""), 2));
    const quota = classifyFailure(3, "", "Individual quota reached. Resets in 2h\n");
    try std.testing.expectEqual(@as(i64, 2 * 3600), cooldownFor(quota, 3));
}

test "a CLI that rejects Kobo's flags is an unusable agent, not a failed ticket" {
    const h = classifyFailure(2, "Implement ticket META-T1 ...", "error: unexpected argument '--full-auto' found\n\nUsage: codex exec [OPTIONS] [PROMPT]\n");
    try std.testing.expectEqual(FailureKind.misconfigured, h.kind);
    try std.testing.expect(std.mem.indexOf(u8, h.evidence, "--full-auto") != null);
    try std.testing.expectEqual(FailureKind.task, classifyFailure(1, "", "test failed: unexpected argument in parser").kind);
}

test "a merged health keeps the longest running cooldown, and a success clears it" {
    const now: i64 = 1000;
    const quota: Health = .{ .cooldown_until = now + 5 * 3600, .unavailable_reason = "quota: Resets in 5h", .unavailable_strikes = 1 };
    const task: Health = .{ .cooldown_until = now + 120 };
    // A concurrent task failure does not lift another worker's quota cooldown.
    try std.testing.expectEqualStrings(quota.unavailable_reason, mergeHealth(quota, task, false, now).unavailable_reason);
    try std.testing.expectEqual(quota.cooldown_until, mergeHealth(quota, task, false, now).cooldown_until);
    // A longer cooldown of mine replaces a shorter stored one.
    try std.testing.expectEqual(quota.cooldown_until, mergeHealth(task, quota, false, now).cooldown_until);
    // An expired stored cooldown does not compete, whatever its length was.
    const expired: Health = .{ .cooldown_until = now - 1, .unavailable_reason = "auth: x", .unavailable_strikes = 3 };
    try std.testing.expectEqual(@as(u32, 0), mergeHealth(expired, task, false, now).unavailable_strikes);
    // A success clears even a running cooldown.
    try std.testing.expectEqual(@as(i64, 0), mergeHealth(quota, .{}, true, now).cooldown_until);
    // The newest success survives a worker that did not see it, whichever side wins.
    try std.testing.expectEqual(@as(i64, 900), mergeHealth(.{ .last_ok_at = 900 }, task, false, now).last_ok_at);
    try std.testing.expectEqual(@as(i64, 900), mergeHealth(quota, .{ .last_ok_at = 900 }, false, now).last_ok_at);
}
