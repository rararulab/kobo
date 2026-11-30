const std = @import("std");
const limits = @import("limits.zig");
const model = @import("model.zig");

/// Pure Push-I/O Blueprint State Machine Rules (matklad / TigerStyle):
/// Zero filesystem, network, or subprocess dependencies.
/// Every transition decision is a pure function of ticket + blueprint config + outcome,
/// enabling exhaustive deterministic testing without spawning a single process.
pub const TransitionDecision = struct {
    next_stage: model.Stage,
    reset_verify_retries: bool = false,
    increment_verify_retries: bool = false,
    open_gate: ?model.GateCategory = null,
    note: []const u8,
};

/// Enforces mechanical invariant #2: no skipping verification/review/holdout gates.
pub fn isLegalTransition(from: model.Stage, to: model.Stage) bool {
    if (from == to) return true;
    return switch (from) {
        .queued => to == .researching or to == .implementing or to == .waiting_human or to == .cancelled,
        .researching => to == .implementing or to == .waiting_human or to == .failed,
        .implementing => to == .verifying or to == .researching or to == .waiting_human or to == .failed,
        .verifying => to == .reviewing or to == .implementing or to == .researching or to == .waiting_human or to == .failed,
        .reviewing => to == .holdout or to == .implementing or to == .waiting_human or to == .failed,
        .holdout => to == .releasing or to == .implementing or to == .researching or to == .waiting_human or to == .failed,
        .releasing => to == .live or to == .implementing or to == .waiting_human or to == .failed,
        .waiting_human => to == .implementing or to == .researching or to == .cancelled,
        .live, .failed, .cancelled => false,
    };
}

pub fn isBudgetExhausted(ticket: *const model.Ticket, project: *const model.Project) bool {
    return ticket.spent_cents >= ticket.budget_cents or project.spent_cents >= project.budget_cents;
}

/// Magpie `--match-head-commit` guarantee: exact candidate SHA must match across every completed gate.
pub fn isShaMatch(expected: []const u8, actual: []const u8) bool {
    if (expected.len == 0 or actual.len == 0) return false;
    return std.mem.eql(u8, expected, actual);
}

pub fn isShaPinnedForRelease(ticket: *const model.Ticket) bool {
    if (ticket.candidate_sha.len == 0) return false;
    return isShaMatch(ticket.candidate_sha, ticket.verified_sha) and
        isShaMatch(ticket.candidate_sha, ticket.reviewed_sha) and
        isShaMatch(ticket.candidate_sha, ticket.holdout_sha);
}

pub fn onQueued(kind: model.TicketKind) TransitionDecision {
    const next: model.Stage = if (kind == .research) .researching else .implementing;
    limits.assert(isLegalTransition(.queued, next));
    return .{
        .next_stage = next,
        .note = "Dequeued into active blueprint stage",
    };
}

pub fn onResearch(poc_passed: bool, rounds: u32, max_rounds: u32) TransitionDecision {
    if (poc_passed) {
        return .{
            .next_stage = .implementing,
            .reset_verify_retries = true,
            .note = "Research PoC passed; unblocked implementation",
        };
    }
    if (rounds >= max_rounds) {
        return .{
            .next_stage = .waiting_human,
            .open_gate = .strategic_decision,
            .note = "Research breaker tripped; escalated to Human Gate",
        };
    }
    return .{
        .next_stage = .researching,
        .note = "Research PoC failed; will retry research round",
    };
}

pub fn onImplement(
    passed: bool,
    all_auth_billing_failed: bool,
    budget_exceeded: bool,
    current_retries: u32,
    max_retries: u32,
) TransitionDecision {
    if (!passed and all_auth_billing_failed) {
        return .{
            .next_stage = .waiting_human,
            .open_gate = .external_auth_domain,
            .note = "All gateway profiles failed auth/billing; escalated to Human Gate",
        };
    }
    if (budget_exceeded) {
        return .{
            .next_stage = .waiting_human,
            .open_gate = .billing_budget,
            .note = "Budget exceeded after implementation pass",
        };
    }
    if (!passed) {
        const next_retries = current_retries + 1;
        return .{
            .next_stage = if (next_retries >= max_retries) .researching else .implementing,
            .increment_verify_retries = true,
            .note = "Implementation failed",
        };
    }
    return .{
        .next_stage = .verifying,
        .note = "Candidate produced; advancing to deterministic verification",
    };
}

pub fn onVerify(passed: bool, current_retries: u32, max_retries: u32) TransitionDecision {
    if (passed) {
        return .{
            .next_stage = .reviewing,
            .reset_verify_retries = true,
            .note = "Deterministic verification passed; advancing to independent review",
        };
    }
    const next_retries = current_retries + 1;
    if (next_retries >= max_retries) {
        return .{
            .next_stage = .researching,
            .increment_verify_retries = true,
            .note = "Verify retry breaker tripped -> Research-to-Unblock",
        };
    }
    return .{
        .next_stage = .implementing,
        .increment_verify_retries = true,
        .note = "Verification failed; returning to implementation",
    };
}

pub fn onReview(passed: bool) TransitionDecision {
    if (passed) {
        return .{
            .next_stage = .holdout,
            .note = "Independent review approved; advancing to holdout gate",
        };
    }
    return .{
        .next_stage = .implementing,
        .note = "Review rejected; returning to implementation",
    };
}

pub fn onHoldout(passed: bool, current_retries: u32, max_retries: u32) TransitionDecision {
    if (passed) {
        return .{
            .next_stage = .releasing,
            .note = "External holdout gate passed; advancing to GitOps release",
        };
    }
    const next_retries = current_retries + 1;
    return .{
        .next_stage = if (next_retries >= max_retries) .researching else .implementing,
        .increment_verify_retries = true,
        .note = "Holdout failed; routed back for fix/research",
    };
}

pub fn onRelease(passed: bool) TransitionDecision {
    if (passed) {
        return .{
            .next_stage = .live,
            .note = "Released via GitOps and verified live",
        };
    }
    return .{
        .next_stage = .implementing,
        .note = "Release rejected; returned to implementation",
    };
}

test "pure state machine transitions enforce circuit breakers without I/O" {
    try std.testing.expect(!isLegalTransition(.implementing, .live));
    try std.testing.expect(!isLegalTransition(.implementing, .releasing));
    try std.testing.expect(isLegalTransition(.holdout, .releasing));

    const v1 = onVerify(false, 0, 2);
    try std.testing.expectEqual(model.Stage.implementing, v1.next_stage);
    const v2 = onVerify(false, 1, 2);
    try std.testing.expectEqual(model.Stage.researching, v2.next_stage);

    const r_trip = onResearch(false, 2, 2);
    try std.testing.expectEqual(model.Stage.waiting_human, r_trip.next_stage);
    try std.testing.expectEqual(model.GateCategory.strategic_decision, r_trip.open_gate.?);

    const auth_trip = onImplement(false, true, false, 0, 2);
    try std.testing.expectEqual(model.Stage.waiting_human, auth_trip.next_stage);
    try std.testing.expectEqual(model.GateCategory.external_auth_domain, auth_trip.open_gate.?);

    var t: model.Ticket = .{ .id = "T1", .project_id = "P1", .title = "Fix", .brief = "Fix", .candidate_sha = "sha-2", .verified_sha = "sha-2", .reviewed_sha = "sha-1", .holdout_sha = "sha-2" };
    try std.testing.expect(!isShaPinnedForRelease(&t));
    t.reviewed_sha = "sha-2";
    try std.testing.expect(isShaPinnedForRelease(&t));
}
