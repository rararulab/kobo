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

pub const FailureKind = enum { task, quota, auth, missing, misconfigured };
pub const AgentHealth = struct { kind: FailureKind, cooldown_secs: i64 = 0, evidence: []const u8 = "" };

const default_unavailable_cooldown_secs: i64 = 60 * 60;
const max_unavailable_cooldown_secs: i64 = 7 * 24 * 60 * 60;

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
    if (findLine(stderr, &auth_markers) orelse findLine(stdout, &auth_markers)) |line| {
        return .{ .kind = .auth, .cooldown_secs = default_unavailable_cooldown_secs, .evidence = line };
    }
    return .{ .kind = .task };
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
    try std.testing.expectEqual(FailureKind.task, classifyFailure(1, "", "HTTP 429 RESOURCE_EXHAUSTED\n").kind);
}

test "a CLI that rejects Kobo's flags is an unusable agent, not a failed ticket" {
    const h = classifyFailure(2, "Implement ticket META-T1 ...", "error: unexpected argument '--full-auto' found\n\nUsage: codex exec [OPTIONS] [PROMPT]\n");
    try std.testing.expectEqual(FailureKind.misconfigured, h.kind);
    try std.testing.expect(std.mem.indexOf(u8, h.evidence, "--full-auto") != null);
    try std.testing.expectEqual(FailureKind.task, classifyFailure(1, "", "test failed: unexpected argument in parser").kind);
}
