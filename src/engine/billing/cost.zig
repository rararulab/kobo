//! Honest step cost when a CLI reports none: wall-clock minutes times a per-CLI rate.
//! Rates are hundredths of a cent per minute so shell steps can cost half a cent a minute.
//! A reported cost always wins over an estimate.

const std = @import("std");
const limits = @import("../../core/limits.zig");

pub const Charge = struct {
    cents: u64,
    /// True when `cents` is a duration estimate, not the CLI's billed cost.
    estimated: bool,
};

/// Shell steps (verify, holdout, release, shell overrides): 0.5c per minute of machine time.
pub const shell_rate: u32 = 50;
/// An agent CLI we have no rate for.
pub const unknown_agent_rate: u32 = 400;

const agent_rates = std.StaticStringMap(u32).initComptime(.{
    .{ "claude", 600 },
    .{ "codex", 400 },
    .{ "gemini", 200 },
    .{ "agy", 200 },
});

/// The profile's own `cents_per_minute` when set, else the default for its CLI family.
pub fn agentRate(kind_name: []const u8, cents_per_minute: ?u32) u32 {
    // Profiles are edited config: a typo above $100 a minute is capped there, never a crash.
    if (cents_per_minute) |c| return @as(u32, @min(c, 10_000)) * 100;
    return agent_rates.get(kind_name) orelse unknown_agent_rate;
}

/// Cents for `duration_ms` at `rate` (hundredths of a cent per minute), rounded up: any step
/// that ran for a moment costs at least a cent.
pub fn estimateCents(duration_ms: i64, rate: u32) u64 {
    limits.assert(duration_ms >= 0);
    const ms: u64 = @intCast(duration_ms);
    const per_cent_ms: u64 = 60_000 * 100;
    const cents = (ms * rate + per_cent_ms - 1) / per_cent_ms;
    limits.assert(cents <= 1_000_000); // $10k for one step means a clock bug, not a bill.
    return cents;
}

pub fn charge(reported: ?u64, duration_ms: i64, rate: u32) Charge {
    if (reported) |c| return .{ .cents = c, .estimated = false };
    return .{ .cents = estimateCents(@max(duration_ms, 0), rate), .estimated = true };
}

test "reported cost wins; otherwise minutes times the family rate, rounded up" {
    try std.testing.expectEqual(Charge{ .cents = 43, .estimated = false }, charge(43, 3_600_000, agentRate("claude", null)));
    // 30 minutes of claude at 6c/min.
    try std.testing.expectEqual(Charge{ .cents = 180, .estimated = true }, charge(null, 30 * 60_000, agentRate("claude", null)));
    try std.testing.expectEqual(@as(u64, 40), estimateCents(10 * 60_000, agentRate("codex", null)));
    try std.testing.expectEqual(@as(u64, 20), estimateCents(10 * 60_000, agentRate("gemini", null)));
    try std.testing.expectEqual(@as(u64, 20), estimateCents(10 * 60_000, agentRate("agy", null)));
    try std.testing.expectEqual(@as(u64, 40), estimateCents(10 * 60_000, agentRate("goose", null)));
    // A profile override beats the family default.
    try std.testing.expectEqual(@as(u64, 100), estimateCents(10 * 60_000, agentRate("claude", 10)));
    try std.testing.expectEqual(agentRate("claude", 10_000), agentRate("claude", 20_000));
    // Shell: 20 minutes is 10c; a 2s verify still costs a cent; nothing ran, nothing charged.
    try std.testing.expectEqual(@as(u64, 10), estimateCents(20 * 60_000, shell_rate));
    try std.testing.expectEqual(@as(u64, 1), estimateCents(2_000, shell_rate));
    try std.testing.expectEqual(@as(u64, 0), estimateCents(0, shell_rate));
}
