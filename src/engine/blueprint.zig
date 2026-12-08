const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const agent_context = @import("agent_context.zig");
const review = @import("review.zig");
const research = @import("research.zig");
const budget = @import("budget.zig");
const delivery = @import("delivery.zig");
const ci_outage = @import("ci_outage.zig");

/// 100% Sans-I/O Blueprint Orchestration State Machine.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO `std.process`, ZERO file paths.
/// Emits typed `StepAction` commands executed by `src/runtime/driver.zig` (or simulated in `src/sim_test.zig`).
pub const TransitionDecision = struct {
    next_stage: model.Stage,
    reset_verify_retries: bool = false,
    increment_verify_retries: bool = false,
    open_gate: ?model.GateCategory = null,
    note: []const u8,
};

pub const TickResult = struct {
    ticket_id: []const u8,
    previous_stage: model.Stage,
    new_stage: model.Stage,
    note: []const u8,
};

pub const StepAction = union(enum) {
    completed: TickResult,
    run_research: struct {
        project_id: []const u8,
        ticket_id: []const u8,
        question: []u8,
        hypothesis: []const u8,
        prompt: []u8,
        seq: u64,
    },
    run_implement: struct {
        project_id: []const u8,
        ticket_id: []const u8,
        title: []const u8,
        prompt: []u8,
        seq: u64,
    },
    run_verify: struct {
        project_id: []const u8,
        ticket_id: []const u8,
        verify_cmd: []const u8,
        seq: u64,
    },
    run_review: struct {
        project_id: []const u8,
        ticket_id: []const u8,
        kind: model.TicketKind,
        candidate_sha: []const u8,
        prompt: []u8,
        seq: u64,
    },
    run_holdout: struct {
        project_id: []const u8,
        ticket_id: []const u8,
        kind: model.TicketKind,
        holdout_cmd: []const u8,
        seq: u64,
    },
    run_release: struct {
        project_id: []const u8,
        ticket_id: []const u8,
        candidate_sha: []const u8,
        /// Empty when the project has none: the driver reports `release.no_command`.
        deploy_cmd: []const u8,
        seq: u64,
    },

    pub fn deinit(self: *StepAction, gpa: Allocator) void {
        switch (self.*) {
            .run_research => |r| {
                gpa.free(r.question);
                gpa.free(r.prompt);
            },
            .run_implement => |i| gpa.free(i.prompt),
            .run_review => |r| gpa.free(r.prompt),
            else => {},
        }
    }
};

pub const StepOutcome = union(enum) {
    research: struct {
        record_id: []const u8,
        poc_passed: bool,
        adr_path: []const u8,
        decision: []const u8,
    },
    implement: struct {
        passed: bool,
        candidate_sha: []const u8 = "",
        exit_code: i32 = 0,
        run_ref: []const u8 = "",
        cost_cents: u64 = 10,
    },
    verify: struct {
        passed: bool,
        exit_code: i32 = 0,
        run_ref: []const u8 = "",
        cost_cents: u64 = 0,
    },
    review: struct {
        passed: bool,
        /// The reviewer's stated reason when it rejected (see `review.parseVerdict`).
        reason: []const u8 = "",
        tamper_violation: ?[]const u8 = null,
        run_ref: []const u8 = "",
        cost_cents: u64 = 10,
    },
    holdout: struct {
        passed: bool,
        failure_summary: []const u8 = "",
        run_ref: []const u8 = "",
        cost_cents: u64 = 0,
    },
    release: struct {
        passed: bool,
        exit_code: i32 = 0,
        failure_summary: []const u8 = "",
        /// Nothing ran: the project has no release command, so the ticket cannot go live.
        no_command: bool = false,
        cost_cents: u64 = 0,
        /// The release command's whole output: the PR URL in it goes on the ticket (`delivery.zig`).
        log: []const u8 = "",
    },
};

pub fn isLegalTransition(from: model.Stage, to: model.Stage) bool {
    if (from == to) return true;
    return switch (from) {
        .queued => to == .researching or to == .implementing or to == .waiting_human or to == .cancelled,
        .researching => to == .implementing or to == .waiting_human or to == .failed,
        .implementing => to == .verifying or to == .researching or to == .waiting_human or to == .failed,
        .verifying => to == .reviewing or to == .implementing or to == .researching or to == .waiting_human or to == .failed,
        .reviewing => to == .holdout or to == .implementing or to == .waiting_human or to == .failed,
        .holdout => to == .releasing or to == .implementing or to == .researching or to == .waiting_human or to == .failed,
        .releasing => to == .live or to == .implementing or to == .researching or to == .waiting_human or to == .failed,
        .waiting_human => to == .implementing or to == .researching or to == .cancelled,
        .live, .failed, .cancelled => false,
    };
}

pub fn isBudgetExhausted(ticket: *const model.Ticket, project: *const model.Project) bool {
    // Explicit 0-cent ticket budget means pre-approval is required before spending anything.
    if (ticket.budget_cents == 0) return true;
    if (project.blueprint.soft_budget) return false;
    return ticket.spent_cents >= ticket.budget_cents or project.spent_cents >= project.budget_cents;
}

pub fn isSoftBudgetExceeded(ticket: *const model.Ticket, project: *const model.Project) bool {
    if (ticket.budget_cents == 0) return false;
    return ticket.spent_cents >= ticket.budget_cents or project.spent_cents >= project.budget_cents;
}

pub fn isShaMatch(expected: []const u8, actual: []const u8) bool {
    return expected.len > 0 and actual.len > 0 and std.mem.eql(u8, expected, actual);
}

pub fn isShaPinnedForRelease(ticket: *const model.Ticket) bool {
    return ticket.candidate_sha.len > 0 and
        isShaMatch(ticket.candidate_sha, ticket.verified_sha) and
        isShaMatch(ticket.candidate_sha, ticket.reviewed_sha) and
        isShaMatch(ticket.candidate_sha, ticket.holdout_sha);
}

pub fn pickNextRunnable(l: *ledger_mod.Ledger, project_filter: ?[]const u8) ?*model.Ticket {
    var best: ?*model.Ticket = null;
    for (l.tickets.items) |*t| {
        if (!t.stage.isRunnable()) continue;
        if (project_filter) |pf| if (!std.mem.eql(u8, t.project_id, pf)) continue;
        if (best == null or t.priority < best.?.priority) best = t;
    }
    return best;
}

pub fn onQueued(kind: model.TicketKind) TransitionDecision {
    const next: model.Stage = if (kind == .research) .researching else .implementing;
    limits.assert(isLegalTransition(.queued, next));
    return .{ .next_stage = next, .note = "Dequeued into active blueprint stage" };
}

pub fn onResearch(poc_passed: bool, rounds: u32, max_rounds: u32) TransitionDecision {
    // A passing PoC only resets retries while rounds remain: a ticket that keeps bouncing back to research
    // is not converging (META-T3 looped 336 "passed" rounds), so it escalates like a failed round.
    if (poc_passed and rounds <= max_rounds) return .{ .next_stage = .implementing, .reset_verify_retries = true, .note = "Research PoC passed; unblocked implementation" };
    if (rounds >= max_rounds) return .{ .next_stage = .waiting_human, .open_gate = .strategic_decision, .note = "Research breaker tripped; escalated to Human Gate" };
    return .{ .next_stage = .researching, .note = "Research PoC failed; will retry research round" };
}

pub fn onImplement(passed: bool, budget_exceeded: bool, retries: u32, max_retries: u32) TransitionDecision {
    if (budget_exceeded) return .{ .next_stage = .waiting_human, .open_gate = .billing_budget, .note = "Budget exceeded after implementation pass" };
    if (!passed) return .{ .next_stage = if (retries + 1 >= max_retries) .researching else .implementing, .increment_verify_retries = true, .note = "Implementation failed" };
    return .{ .next_stage = .verifying, .note = "Candidate produced; advancing to deterministic verification" };
}

pub fn onVerify(passed: bool, retries: u32, max_retries: u32) TransitionDecision {
    if (passed) return .{ .next_stage = .reviewing, .reset_verify_retries = true, .note = "Deterministic verification passed; advancing to independent review" };
    if (retries + 1 >= max_retries) return .{ .next_stage = .researching, .increment_verify_retries = true, .note = "Verify retry breaker tripped -> Research-to-Unblock" };
    return .{ .next_stage = .implementing, .increment_verify_retries = true, .note = "Verification failed; returning to implementation" };
}

pub fn onReview(passed: bool) TransitionDecision {
    if (passed) return .{ .next_stage = .holdout, .note = "Independent review approved; advancing to holdout gate" };
    return .{ .next_stage = .implementing, .note = "Review rejected; returning to implementation" };
}

pub fn onHoldout(passed: bool, retries: u32, max_retries: u32) TransitionDecision {
    if (passed) return .{ .next_stage = .releasing, .note = "External holdout gate passed; advancing to GitOps release" };
    return .{ .next_stage = if (retries + 1 >= max_retries) .researching else .implementing, .increment_verify_retries = true, .note = "Holdout failed; routed back for fix/research" };
}

pub fn onRelease(passed: bool, retries: u32, max_retries: u32) TransitionDecision {
    if (passed) return .{ .next_stage = .live, .note = "Released via GitOps and verified live" };
    // Separate counter: verify/holdout success resets verify_retries, so release failures would loop forever.
    if (retries + 1 >= max_retries) return .{ .next_stage = .researching, .note = "Release retry breaker tripped -> Research-to-Unblock" };
    return .{ .next_stage = .implementing, .note = "Release rejected; returned to implementation" };
}

/// Pure Sans-I/O step planner: inspects ticket state & emits either an immediate transition or an Effect command.
pub fn beginStep(l: *ledger_mod.Ledger, ticket_id: []const u8) !StepAction {
    const t = l.findTicket(ticket_id) orelse return error.TicketNotFound;
    const p = l.findProject(t.project_id) orelse return error.ProjectNotFound;
    const prev = t.stage;

    if (!prev.isRunnable()) {
        return .{ .completed = .{ .ticket_id = t.id, .previous_stage = prev, .new_stage = prev, .note = "Ticket is not in a runnable stage" } };
    }
    if (isBudgetExhausted(t, p)) return .{ .completed = try tripBudgetGate(l, t, p, prev) };
    if (prev == .queued) return .{ .completed = try completeQueued(l, t, p) };
    if (prev == .releasing and !isShaPinnedForRelease(t)) return .{ .completed = try blockShaDrift(l, t, p) };

    const seq = l.next_seq;
    l.next_seq += 1;
    return buildActionForStage(l.gpa, t, p, seq);
}

fn buildActionForStage(gpa: Allocator, t: *model.Ticket, p: *const model.Project, seq: u64) !StepAction {
    return switch (t.stage) {
        .researching => blk: {
            t.research_rounds += 1;
            const q = if (t.last_error.len > 0)
                try std.fmt.allocPrint(gpa, "Unblock repeated verification failure: {s}", .{t.last_error})
            else
                try std.fmt.allocPrint(gpa, "Validate technical approach for: {s}", .{t.title});
            errdefer gpa.free(q);
            const prompt = try research.buildPrompt(gpa, t, p);
            break :blk .{ .run_research = .{ .project_id = p.id, .ticket_id = t.id, .question = q, .hypothesis = "Agent investigation resolves blocker and yields a path forward", .prompt = prompt, .seq = seq } };
        },
        .implementing => .{ .run_implement = .{ .project_id = p.id, .ticket_id = t.id, .title = t.title, .prompt = try buildImplementPrompt(gpa, t, p), .seq = seq } },
        .verifying => .{ .run_verify = .{ .project_id = p.id, .ticket_id = t.id, .verify_cmd = p.verify_cmd, .seq = seq } },
        .reviewing => .{ .run_review = .{
            .project_id = p.id,
            .ticket_id = t.id,
            .kind = t.kind,
            .candidate_sha = t.candidate_sha,
            .prompt = try review.buildPrompt(gpa, t, p),
            .seq = seq,
        } },
        .holdout => .{ .run_holdout = .{ .project_id = p.id, .ticket_id = t.id, .kind = t.kind, .holdout_cmd = p.holdout_cmd, .seq = seq } },
        .releasing => .{ .run_release = .{ .project_id = p.id, .ticket_id = t.id, .candidate_sha = if (t.candidate_sha.len > 0) t.candidate_sha else "HEAD", .deploy_cmd = p.gitops_deploy_cmd, .seq = seq } },
        else => unreachable,
    };
}

fn buildImplementPrompt(gpa: Allocator, t: *const model.Ticket, p: *const model.Project) ![]u8 {
    const ctx = try agent_context.clause(gpa, p);
    defer gpa.free(ctx);
    const base = "Implement ticket {s} ({s}): {s}. {s} Keep changes minimal, layered, and tested.";
    const fb = "\n\n## Human feedback (newest last; follow it over the brief)\n";
    const err = "\n\n## Previous attempt failed — fix this first\n";
    return std.fmt.allocPrint(gpa, base ++ "{s}{s}{s}{s}", .{
        t.id,                                     t.title,          t.brief,                               ctx,
        if (t.human_feedback.len > 0) fb else "", t.human_feedback, if (t.last_error.len > 0) err else "", t.last_error,
    });
}

/// Pure Sans-I/O outcome reducer: applies external execution result to in-memory Ledger with paired assertions.
pub fn applyStepOutcome(l: *ledger_mod.Ledger, ticket_id: []const u8, outcome: StepOutcome) !TickResult {
    const t = l.findTicket(ticket_id) orelse return error.TicketNotFound;
    const p = l.findProject(t.project_id) orelse return error.ProjectNotFound;
    const prev = t.stage;
    // Every step is charged (research is charged where its outcome is recorded, `research.zig`).
    const cost = switch (outcome) {
        .research => 0,
        inline else => |o| o.cost_cents,
    };
    const exceeded = try budget.charge(l, p.id, t.id, cost);

    const res = switch (outcome) {
        .research => |o| try applyResearch(l, t, p, o.record_id, o.poc_passed, o.adr_path, o.decision),
        .implement => |o| try applyImplement(l, t, p, o.passed, o.candidate_sha, o.exit_code, o.run_ref, exceeded),
        .verify => |o| try applyVerify(l, t, p, o.passed, o.exit_code, o.run_ref),
        .review => |o| try applyReview(l, t, p, o.passed, o.reason, o.tamper_violation, o.run_ref),
        .holdout => |o| try applyHoldout(l, t, p, o.passed, o.failure_summary, o.run_ref),
        .release => |o| if (o.no_command) try blockNoReleaseCommand(l, t, p) else try applyRelease(l, t, p, o.passed, o.exit_code, o.failure_summary, o.log),
    };
    limits.assert(isLegalTransition(prev, res.new_stage));
    return res;
}

fn tripBudgetGate(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project, prev: model.Stage) !TickResult {
    const msg = try std.fmt.allocPrint(l.gpa, "Budget cap reached for {s} (ticket {d}/{d}c, project {d}/{d}c). Approve extra budget to continue.", .{ t.id, t.spent_cents, t.budget_cents, p.spent_cents, p.budget_cents });
    defer l.gpa.free(msg);
    _ = try l.openHumanGate(p.id, t.id, .billing_budget, msg);
    return .{ .ticket_id = t.id, .previous_stage = prev, .new_stage = .waiting_human, .note = "Budget circuit breaker tripped; Human Gate opened" };
}

fn completeQueued(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project) !TickResult {
    const dec = onQueued(t.kind);
    t.stage = dec.next_stage;
    t.next_step = try l.dupeStr(if (dec.next_stage == .researching) "Run Research-to-Unblock PoC" else "Execute implementation pass");
    t.updated_at = l.nowUnix();
    try l.appendEvent("blueprint.transition", "orchestrator", p.id, t.id, @tagName(dec.next_stage));
    return .{ .ticket_id = t.id, .previous_stage = .queued, .new_stage = dec.next_stage, .note = dec.note };
}

fn blockShaDrift(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project) !TickResult {
    t.stage = .implementing;
    t.last_error = try l.dupeStr("SHA drift blocked release: verified/reviewed/holdout SHA must match candidate_sha");
    t.updated_at = l.nowUnix();
    try l.appendEvent("blueprint.sha_drift_blocked", "release-guard", p.id, t.id, t.candidate_sha);
    return .{ .ticket_id = t.id, .previous_stage = .releasing, .new_stage = .implementing, .note = "SHA drift detected; returned to implementation" };
}

fn applyResearch(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project, rec_id: []const u8, passed: bool, adr: []const u8, decision: []const u8) !TickResult {
    const dec = onResearch(passed, t.research_rounds, p.blueprint.max_research_rounds);
    if (dec.open_gate) |cat| {
        const msg = try std.fmt.allocPrint(l.gpa, "Research exhausted {d} rounds for {s}. Review ADR {s}.", .{ t.research_rounds, t.id, adr });
        defer l.gpa.free(msg);
        _ = try l.openHumanGate(p.id, t.id, cat, msg);
        return .{ .ticket_id = t.id, .previous_stage = .researching, .new_stage = .waiting_human, .note = dec.note };
    }
    t.stage = dec.next_stage;
    if (dec.reset_verify_retries) {
        t.verify_retries = 0;
        t.release_retries = 0;
    }
    t.last_error = try l.dupeStr(if (passed) "" else decision);
    t.evidence_url = try l.dupeStr(adr);
    if (passed) t.next_step = try l.fmtStr("Research {s} succeeded; resume implementation", .{rec_id});
    t.updated_at = l.nowUnix();
    if (passed) try l.appendEvent("blueprint.research_unblocked", "researcher", p.id, t.id, adr);
    return .{ .ticket_id = t.id, .previous_stage = .researching, .new_stage = dec.next_stage, .note = dec.note };
}

fn applyImplement(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project, passed: bool, sha: []const u8, exit_code: i32, receipt: []const u8, exceeded: bool) !TickResult {
    if (exceeded and p.blueprint.soft_budget) {
        const adv = try std.fmt.allocPrint(
            l.gpa,
            "Soft budget threshold reached for {s} (ticket {d}/{d}c, project {d}/{d}c); notifying human and continuing autonomously",
            .{ t.id, t.spent_cents, t.budget_cents, p.spent_cents, p.budget_cents },
        );
        defer l.gpa.free(adv);
        try l.appendEvent("budget.threshold_advisory", "budget-monitor", p.id, t.id, adv);
    }
    const hard_exceeded = exceeded and !p.blueprint.soft_budget;
    const dec = onImplement(passed, hard_exceeded, t.verify_retries, p.blueprint.max_verify_retries);
    if (dec.open_gate) |cat| {
        const msg = try std.fmt.allocPrint(l.gpa, "{s} ({s}, receipt: {s})", .{ dec.note, t.id, receipt });
        defer l.gpa.free(msg);
        _ = try l.openHumanGate(p.id, t.id, cat, msg);
        return .{ .ticket_id = t.id, .previous_stage = .implementing, .new_stage = .waiting_human, .note = dec.note };
    }
    t.stage = dec.next_stage;
    t.evidence_url = try l.dupeStr(receipt);
    if (dec.increment_verify_retries) {
        t.verify_retries += 1;
        t.last_error = try l.fmtStr("Implementer failed (exit={d}): {s}", .{ exit_code, receipt });
    } else {
        t.candidate_sha = try l.dupeStr(sha);
        t.verified_sha = try l.dupeStr("");
        t.reviewed_sha = try l.dupeStr("");
        t.holdout_sha = try l.dupeStr("");
        t.next_step = try l.dupeStr("Run deterministic verification suite inside sandbox");
        try delivery.recordBranch(l, t);
    }
    t.updated_at = l.nowUnix();
    try l.appendEvent(if (passed) "blueprint.implemented" else "blueprint.implement_failed", "implementer", p.id, t.id, if (passed) t.candidate_sha else t.last_error);
    return .{ .ticket_id = t.id, .previous_stage = .implementing, .new_stage = dec.next_stage, .note = dec.note };
}

fn applyVerify(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project, passed: bool, exit_code: i32, receipt: []const u8) !TickResult {
    const dec = onVerify(passed, t.verify_retries, p.blueprint.max_verify_retries);
    t.stage = dec.next_stage;
    t.evidence_url = try l.dupeStr(receipt);
    if (dec.reset_verify_retries) {
        t.verify_retries = 0;
        t.verified_sha = try l.dupeStr(t.candidate_sha);
        t.last_error = try l.dupeStr("");
    }
    if (dec.increment_verify_retries) {
        t.verify_retries += 1;
        t.last_error = try l.fmtStr("Verification failed ({d}/{d}, exit={d})", .{ t.verify_retries, p.blueprint.max_verify_retries, exit_code });
    }
    t.next_step = try l.dupeStr(dec.note);
    t.updated_at = l.nowUnix();
    try l.appendEvent(if (passed) "blueprint.verified" else "blueprint.verify_failed", "verifier", p.id, t.id, receipt);
    return .{ .ticket_id = t.id, .previous_stage = .verifying, .new_stage = dec.next_stage, .note = dec.note };
}

fn applyReview(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project, passed: bool, reason: []const u8, tamper: ?[]const u8, receipt: []const u8) !TickResult {
    if (tamper) |msg| {
        t.last_error = try l.dupeStr(msg);
        try l.appendEvent("blueprint.tamper_blocked", "tamper-guard", p.id, t.id, msg);
        _ = try l.openHumanGate(p.id, t.id, .compliance_security, msg);
        return .{ .ticket_id = t.id, .previous_stage = .reviewing, .new_stage = .waiting_human, .note = "Tamper guard blocked protected-path edit; Human Gate opened" };
    }
    const dec = onReview(passed);
    t.stage = dec.next_stage;
    t.evidence_url = try l.dupeStr(receipt);
    if (passed) t.reviewed_sha = try l.dupeStr(t.candidate_sha) else t.last_error = try l.fmtStr("Independent review rejected: {s}", .{if (reason.len > 0) reason else review.no_verdict});
    t.next_step = try l.dupeStr(dec.note);
    t.updated_at = l.nowUnix();
    try l.appendEvent(if (passed) "blueprint.reviewed" else "blueprint.review_rejected", "reviewer", p.id, t.id, t.candidate_sha);
    return .{ .ticket_id = t.id, .previous_stage = .reviewing, .new_stage = dec.next_stage, .note = dec.note };
}

fn applyHoldout(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project, passed: bool, err_msg: []const u8, receipt: []const u8) !TickResult {
    const dec = onHoldout(passed, t.verify_retries, p.blueprint.max_verify_retries);
    t.stage = dec.next_stage;
    if (passed) t.holdout_sha = try l.dupeStr(t.candidate_sha);
    t.evidence_url = try l.dupeStr(receipt);
    if (dec.increment_verify_retries) {
        t.verify_retries += 1;
        t.last_error = try l.dupeStr(if (err_msg.len > 0) err_msg else "Holdout scenario failed");
    }
    t.next_step = try l.dupeStr(dec.note);
    t.updated_at = l.nowUnix();
    try l.appendEvent(if (passed) "blueprint.holdout_passed" else "blueprint.holdout_failed", "holdout", p.id, t.id, receipt);
    return .{ .ticket_id = t.id, .previous_stage = .holdout, .new_stage = dec.next_stage, .note = dec.note };
}

/// A release with no command proves nothing, so the ticket waits for a human to configure one
/// (approving the gate sends it back through the pipeline) instead of going live.
fn blockNoReleaseCommand(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project) !TickResult {
    limits.assert(t.stage == .releasing);
    const msg = try std.fmt.allocPrint(l.gpa, "project {s} has no release command configured; set its deploy command (gitops_deploy_cmd) before {s} can go live", .{ p.id, t.id });
    defer l.gpa.free(msg);
    t.last_error = try l.dupeStr(msg);
    try l.appendEvent("blueprint.release_unconfigured", "gitops", p.id, t.id, msg);
    _ = try l.openHumanGate(p.id, t.id, .strategic_decision, msg);
    limits.assert(t.stage == .waiting_human);
    return .{ .ticket_id = t.id, .previous_stage = .releasing, .new_stage = .waiting_human, .note = "No release command configured; Human Gate opened" };
}

fn applyRelease(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project, passed: bool, exit_code: i32, failure_summary: []const u8, log: []const u8) !TickResult {
    try delivery.recordPr(l, t, log);
    try delivery.recordIssueFromTitle(l, t, p.repo_slug);
    if (exit_code == ci_outage.release_deferred_exit) return .{ .ticket_id = t.id, .previous_stage = .releasing, .new_stage = .releasing, .note = try ci_outage.deferRelease(l, t) };
    t.release_hold_until = 0;
    const sha = if (t.candidate_sha.len > 0) t.candidate_sha else "HEAD";
    const dec = onRelease(passed, t.release_retries, p.blueprint.max_verify_retries);
    if (!passed) {
        _ = try l.recordRelease(p.id, t.id, sha, p.active_sha, .rejected, "GitOps deployment failed");
        const t3 = l.findTicket(t.id).?;
        t3.stage = dec.next_stage;
        t3.release_retries += 1;
        t3.last_error = try l.fmtStr("GitOps release failed (exit={d}). Release log tail:\n{s}", .{ exit_code, failure_summary });
        t3.updated_at = l.nowUnix();
        return .{ .ticket_id = t3.id, .previous_stage = .releasing, .new_stage = dec.next_stage, .note = dec.note };
    }
    if (p.active_sha.len > 0 and !std.mem.eql(u8, p.active_sha, sha)) p.previous_good_sha = p.active_sha;
    p.active_sha = sha;
    const rel = try l.recordRelease(p.id, t.id, sha, sha, .released, "GitOps reconciliation verified");
    const t3 = l.findTicket(t.id).?;
    t3.stage = dec.next_stage;
    t3.next_step = try l.fmtStr("Live in production ({s})", .{rel.release_id});
    try delivery.recordLive(l, t3, rel);
    t3.updated_at = l.nowUnix();
    try l.appendEvent("blueprint.live", "gitops", p.id, t3.id, rel.release_id);
    return .{ .ticket_id = t3.id, .previous_stage = .releasing, .new_stage = dec.next_stage, .note = dec.note };
}

test "Sans-I/O blueprint engine drives retry breaker, SHA pinning, and live release with zero I/O" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P1", .name = "Demo", .repo_path = ".", .budget_cents = 500 });
    const tid = (try l.createTicket("P1", "Add endpoint", "Implement /healthz", .feature, 1, 200)).id;

    var a0 = try beginStep(&l, tid);
    defer a0.deinit(gpa);
    try std.testing.expectEqual(model.Stage.implementing, a0.completed.new_stage);

    _ = try applyStepOutcome(&l, tid, .{ .implement = .{ .passed = true, .candidate_sha = "sha-1" } });
    _ = try applyStepOutcome(&l, tid, .{ .verify = .{ .passed = false, .exit_code = 1 } });
    _ = try applyStepOutcome(&l, tid, .{ .implement = .{ .passed = true, .candidate_sha = "sha-2" } });
    _ = try applyStepOutcome(&l, tid, .{ .verify = .{ .passed = false, .exit_code = 1 } });
    try std.testing.expectEqual(model.Stage.researching, l.findTicket(tid).?.stage);

    _ = try applyStepOutcome(&l, tid, .{ .research = .{ .record_id = "R-1", .poc_passed = true, .adr_path = "adr.md", .decision = "ok" } });
    _ = try applyStepOutcome(&l, tid, .{ .implement = .{ .passed = true, .candidate_sha = "sha-3" } });
    _ = try applyStepOutcome(&l, tid, .{ .verify = .{ .passed = true } });
    _ = try applyStepOutcome(&l, tid, .{ .review = .{ .passed = true } });
    _ = try applyStepOutcome(&l, tid, .{ .holdout = .{ .passed = true } });
    try std.testing.expect(isShaPinnedForRelease(l.findTicket(tid).?));
    _ = try applyStepOutcome(&l, tid, .{ .release = .{ .passed = true, .log = "[pr-release] PR: https://github.com/o/r/pull/5" } });
    try std.testing.expectEqual(model.Stage.live, l.findTicket(tid).?.stage);
    try std.testing.expectEqualStrings("sha-3", l.findProject("P1").?.active_sha);
    const done = l.findTicket(tid).?;
    try std.testing.expect(done.pr_number == 5 and std.mem.eql(u8, done.deployed_version, "sha-3"));
    try std.testing.expectEqualStrings(l.releases.items[l.releases.items.len - 1].release_id, done.release_id);
}

test "Soft budget (opt-out) notifies via advisory event without blocking autonomous progress" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P1", .name = "Demo", .repo_path = ".", .budget_cents = 500, .blueprint = .{ .soft_budget = true } });
    const tid = (try l.createTicket("P1", "Large feature", "Needs many steps", .feature, 1, 20)).id;

    var a0 = try beginStep(&l, tid);
    defer a0.deinit(gpa);
    _ = try applyStepOutcome(&l, tid, .{ .implement = .{ .passed = true, .candidate_sha = "sha-soft", .cost_cents = 30 } });
    try std.testing.expectEqual(model.Stage.verifying, l.findTicket(tid).?.stage);
    try std.testing.expectEqual(@as(usize, 0), l.gates.items.len);

    const evs = try l.drainPendingEventsJsonlAlloc(gpa);
    defer gpa.free(evs);
    try std.testing.expect(std.mem.indexOf(u8, evs, "budget.threshold_advisory") != null);

    // Explicit 0-cent budget still requires founder pre-approval.
    const gated_tid = (try l.createTicket("P1", "Paid GPU", "Pre-approve", .feature, 1, 0)).id;
    var g0 = try beginStep(&l, gated_tid);
    defer g0.deinit(gpa);
    try std.testing.expectEqual(model.Stage.waiting_human, g0.completed.new_stage);
}

test "Release failures feed the CI log back to the implementer and trip a breaker despite verify resets" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P1", .name = "Demo", .repo_path = ".", .budget_cents = 5000 });
    const tid = (try l.createTicket("P1", "Add endpoint", "Implement /healthz", .feature, 1, 2000)).id;
    var a0 = try beginStep(&l, tid);
    defer a0.deinit(gpa);

    for (0..2) |i| {
        _ = try applyStepOutcome(&l, tid, .{ .implement = .{ .passed = true, .candidate_sha = "sha-r" } });
        _ = try applyStepOutcome(&l, tid, .{ .verify = .{ .passed = true } });
        _ = try applyStepOutcome(&l, tid, .{ .review = .{ .passed = true } });
        _ = try applyStepOutcome(&l, tid, .{ .holdout = .{ .passed = true } });
        // Checks GitHub never started spend no retry: the ticket stays in `releasing`.
        for (0..3) |_| try std.testing.expectEqual(model.Stage.releasing, (try applyStepOutcome(&l, tid, .{ .release = .{ .passed = false, .exit_code = 75 } })).new_stage);
        _ = try applyStepOutcome(&l, tid, .{ .release = .{ .passed = false, .exit_code = 4, .failure_summary = "error: remote zig build check failed" } });
        if (i == 0) {
            try std.testing.expectEqual(model.Stage.implementing, l.findTicket(tid).?.stage);
            var a1 = try beginStep(&l, tid);
            defer a1.deinit(gpa);
            try std.testing.expect(std.mem.indexOf(u8, a1.run_implement.prompt, "remote zig build check failed") != null);
        }
    }
    try std.testing.expectEqual(model.Stage.researching, l.findTicket(tid).?.stage);
}

test "research breaker trips on non-converging tickets even when every PoC passes" {
    try std.testing.expectEqual(model.Stage.implementing, onResearch(true, 1, 2).next_stage);
    try std.testing.expectEqual(model.Stage.implementing, onResearch(true, 2, 2).next_stage);
    const tripped = onResearch(true, 3, 2);
    try std.testing.expectEqual(model.Stage.waiting_human, tripped.next_stage);
    try std.testing.expect(tripped.open_gate != null);
}

test "a project without a release command never reaches live: the release step opens a Human Gate" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "V", .name = "Venture", .repo_path = "/v", .budget_cents = 5000 });
    const tid = (try l.createTicket("V", "Ship it", "S", .feature, 1, 2000)).id;
    var a0 = try beginStep(&l, tid);
    defer a0.deinit(gpa);
    _ = try applyStepOutcome(&l, tid, .{ .implement = .{ .passed = true, .candidate_sha = "sha-v" } });
    _ = try applyStepOutcome(&l, tid, .{ .verify = .{ .passed = true } });
    _ = try applyStepOutcome(&l, tid, .{ .review = .{ .passed = false, .reason = "missing tests" } });
    try std.testing.expectEqualStrings("Independent review rejected: missing tests", l.findTicket(tid).?.last_error);
    _ = try applyStepOutcome(&l, tid, .{ .implement = .{ .passed = true, .candidate_sha = "sha-v" } });
    _ = try applyStepOutcome(&l, tid, .{ .verify = .{ .passed = true } });
    _ = try applyStepOutcome(&l, tid, .{ .review = .{ .passed = true } });
    _ = try applyStepOutcome(&l, tid, .{ .holdout = .{ .passed = true } });

    var rel = try beginStep(&l, tid);
    defer rel.deinit(gpa);
    try std.testing.expectEqualStrings("", rel.run_release.deploy_cmd);
    const res = try applyStepOutcome(&l, tid, .{ .release = .{ .passed = false, .no_command = true } });
    try std.testing.expectEqual(model.Stage.waiting_human, res.new_stage);
    try std.testing.expectEqual(@as(usize, 0), l.releases.items.len);
    try std.testing.expectEqual(model.GateCategory.strategic_decision, l.gates.items[0].category);
    try std.testing.expect(std.mem.indexOf(u8, l.gates.items[0].prompt, "project V has no release command configured") != null);
}
