//! Pure Sans-I/O bookkeeping for one worker's ticket lease while a step runs. A step can outlast
//! the lease TTL, so the runtime renews it in the background (`runtime/leases.Keeper`); this
//! decides, from the renewal results alone, whether the step's outcome may still be saved.
const std = @import("std");
const limits = @import("../core/limits.zig");

pub const Renewal = enum {
    /// The lease is ours for another TTL.
    renewed,
    /// Another worker holds it: it may be running this ticket right now.
    taken,
    /// The renewal itself failed (database unreachable); proves nothing either way.
    failed,
};

pub const LeaseState = struct {
    /// Last time the lease was confirmed ours (unix seconds).
    renewed_at: i64 = 0,
    /// Sticky: once another holder took the lease, this worker's step is void even if it later
    /// wins the lease back.
    lost: bool = false,
};

pub const Verdict = enum { save, discard };

pub fn acquired(now: i64) LeaseState {
    limits.assert(now > 0);
    return .{ .renewed_at = now };
}

pub fn renewDue(state: LeaseState, now: i64, interval_s: i64) bool {
    limits.assert(interval_s > 0);
    return !state.lost and now - state.renewed_at >= interval_s;
}

pub fn afterRenewal(state: LeaseState, renewal: Renewal, now: i64, ttl_s: i64) LeaseState {
    limits.assert(ttl_s > 0);
    if (state.lost) return state;
    return switch (renewal) {
        .renewed => .{ .renewed_at = now },
        .taken => .{ .renewed_at = state.renewed_at, .lost = true },
        // Once the last confirmed renewal is a full TTL old, the lease has expired and another
        // worker may hold the ticket.
        .failed => .{ .renewed_at = state.renewed_at, .lost = now - state.renewed_at >= ttl_s },
    };
}

/// Whether a finished step's outcome may be applied and saved. Discarded when the lease was lost,
/// or when it was not confirmed for a full TTL (the keeper stalled): another worker may have run
/// the same step, and two outcomes must never both land.
pub fn stepVerdict(state: LeaseState, now: i64, ttl_s: i64) Verdict {
    limits.assert(ttl_s > 0);
    if (state.lost) return .discard;
    if (now - state.renewed_at >= ttl_s) return .discard;
    return .save;
}

test "a step outcome is saved only while the lease stayed ours" {
    const ttl: i64 = 1800;
    var s = acquired(1000);
    try std.testing.expectEqual(Verdict.save, stepVerdict(s, 1001, ttl));
    try std.testing.expect(!renewDue(s, 1299, 300));
    try std.testing.expect(renewDue(s, 1300, 300));

    // Renewed every 5 minutes through a 45-minute step: still ours.
    var now: i64 = 1000;
    for (0..9) |_| {
        now += 300;
        s = afterRenewal(s, .renewed, now, ttl);
    }
    try std.testing.expectEqual(Verdict.save, stepVerdict(s, now + 1, ttl));

    // Another worker took it: discard, and stay discarded even if we win it back.
    s = afterRenewal(s, .taken, now + 300, ttl);
    try std.testing.expectEqual(Verdict.discard, stepVerdict(s, now + 301, ttl));
    s = afterRenewal(s, .renewed, now + 600, ttl);
    try std.testing.expect(s.lost);
    try std.testing.expect(!renewDue(s, now + 10_000, 300));
    try std.testing.expectEqual(Verdict.discard, stepVerdict(s, now + 601, ttl));
}

test "failed renewals only void the step once the lease could have expired" {
    const ttl: i64 = 1800;
    var s = acquired(1000);
    s = afterRenewal(s, .failed, 1300, ttl);
    s = afterRenewal(s, .failed, 1600, ttl);
    try std.testing.expect(!s.lost);
    try std.testing.expectEqual(Verdict.save, stepVerdict(s, 1700, ttl));
    s = afterRenewal(s, .failed, 2800, ttl);
    try std.testing.expect(s.lost);
    try std.testing.expectEqual(Verdict.discard, stepVerdict(s, 2801, ttl));

    // A keeper that never ran (no renewals at all) is caught by the verdict itself.
    try std.testing.expectEqual(Verdict.discard, stepVerdict(acquired(1000), 2800, ttl));
}
