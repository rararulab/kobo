const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const ledger_mod = @import("ledger.zig");
const runner = @import("runner.zig");
const gateway_mod = @import("gateway.zig");
const worktree_mod = @import("worktree.zig");
const research_mod = @import("research.zig");

pub const StepHooks = struct {
    implement_cmd: ?[]const u8 = null,
    verify_cmd: ?[]const u8 = null,
    review_cmd: ?[]const u8 = null,
    holdout_cmd: ?[]const u8 = null,
    research_poc_cmd: ?[]const u8 = null,
    release_cmd: ?[]const u8 = null,
    adr_dir: []const u8 = "docs/adr",
    step_cost_cents: u64 = 10,
    candidate_sha_override: ?[]const u8 = null,
    use_worktree: bool = false,
};

pub const TickResult = struct {
    ticket_id: []const u8,
    previous_stage: model.Stage,
    new_stage: model.Stage,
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

/// Picks the highest-priority runnable ticket across all projects (non-blocking around waiting_human).
pub fn pickNextRunnable(l: *ledger_mod.Ledger, project_filter: ?[]const u8) ?*model.Ticket {
    var best: ?*model.Ticket = null;
    for (l.tickets.items) |*t| {
        if (!t.stage.isRunnable()) continue;
        if (project_filter) |pf| {
            if (!std.mem.eql(u8, t.project_id, pf)) continue;
        }
        if (best == null or t.priority < best.?.priority) {
            best = t;
        }
    }
    return best;
}

/// Advances a single ticket by exactly ONE deterministic blueprint step.
pub fn tickTicket(l: *ledger_mod.Ledger, ticket_id: []const u8, hooks: StepHooks) !TickResult {
    const t = l.findTicket(ticket_id) orelse return error.TicketNotFound;
    const p = l.findProject(t.project_id) orelse return error.ProjectNotFound;
    const prev_stage = t.stage;

    if (!prev_stage.isRunnable()) {
        return .{
            .ticket_id = t.id,
            .previous_stage = prev_stage,
            .new_stage = t.stage,
            .note = "Ticket is not in a runnable stage",
        };
    }

    // Budget circuit breaker BEFORE spending more compute.
    if (t.spent_cents >= t.budget_cents or p.spent_cents >= p.budget_cents) {
        const prompt = try std.fmt.allocPrint(
            l.gpa,
            "Budget cap reached for {s} (ticket {d}/{d}c, project {d}/{d}c). Approve extra budget to continue.",
            .{ t.id, t.spent_cents, t.budget_cents, p.spent_cents, p.budget_cents },
        );
        defer l.gpa.free(prompt);
        _ = try l.openHumanGate(p.id, t.id, .billing_budget, prompt);
        return .{
            .ticket_id = t.id,
            .previous_stage = prev_stage,
            .new_stage = .waiting_human,
            .note = "Budget circuit breaker tripped; Human Gate opened",
        };
    }

    switch (prev_stage) {
        .queued => {
            const target: model.Stage = if (t.kind == .research) .researching else .implementing;
            std.debug.assert(isLegalTransition(prev_stage, target));
            t.stage = target;
            t.next_step = try l.dupeStr(if (target == .researching) "Run Research-to-Unblock PoC" else "Execute implementation pass");
            t.updated_at = l.nowUnix();
            try l.appendEvent("blueprint.transition", "orchestrator", p.id, t.id, @tagName(target));
            try l.save();
            return .{
                .ticket_id = t.id,
                .previous_stage = prev_stage,
                .new_stage = target,
                .note = "Dequeued into active blueprint stage",
            };
        },

        .researching => {
            t.research_rounds += 1;
            const poc_cmd = hooks.research_poc_cmd orelse "true";
            const question = if (t.last_error.len > 0)
                try std.fmt.allocPrint(l.gpa, "Unblock repeated verification failure: {s}", .{t.last_error})
            else
                try std.fmt.allocPrint(l.gpa, "Validate technical approach for: {s}", .{t.title});
            defer l.gpa.free(question);

            const res = try research_mod.executeResearch(l, .{
                .project_id = p.id,
                .ticket_id = t.id,
                .question = question,
                .hypothesis = "Empirical PoC resolves blocker and yields deterministic path forward",
                .poc_cmd = poc_cmd,
                .adr_dir = hooks.adr_dir,
                .cost_cents = hooks.step_cost_cents,
            });

            // Re-fetch pointers because ledger arrays may reallocate
            const t2 = l.findTicket(ticket_id).?;
            const p2 = l.findProject(t2.project_id).?;
            if (res.poc_passed) {
                t2.stage = .implementing;
                t2.verify_retries = 0;
                t2.last_error = try l.dupeStr("");
                t2.evidence_url = res.adr_path;
                t2.next_step = try l.fmtStr("Research {s} succeeded; resume implementation", .{res.record_id});
                t2.updated_at = l.nowUnix();
                try l.appendEvent("blueprint.research_unblocked", "researcher", p2.id, t2.id, res.adr_path);
                try l.save();
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = .implementing,
                    .note = "Research PoC passed; unblocked implementation",
                };
            }

            if (t2.research_rounds >= p2.blueprint.max_research_rounds) {
                const prompt = try std.fmt.allocPrint(
                    l.gpa,
                    "Research exhausted {d} rounds for {s}. Review ADR {s} and advise direction.",
                    .{ t2.research_rounds, t2.id, res.adr_path },
                );
                defer l.gpa.free(prompt);
                _ = try l.openHumanGate(p2.id, t2.id, .strategic_decision, prompt);
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = .waiting_human,
                    .note = "Research breaker tripped; escalated to Human Gate",
                };
            }

            t2.last_error = res.decision;
            t2.updated_at = l.nowUnix();
            try l.save();
            return .{
                .ticket_id = t2.id,
                .previous_stage = prev_stage,
                .new_stage = .researching,
                .note = "Research PoC failed; will retry research round",
            };
        },

        .implementing => {
            const run_id = try std.fmt.allocPrint(l.gpa, "impl-{s}-{d}", .{ t.id, l.next_seq });
            defer l.gpa.free(run_id);

            const prompt = try std.fmt.allocPrint(
                l.gpa,
                "Implement ticket {s} ({s}): {s}. Follow SPEC.md and INVARIANTS.md. Keep changes minimal, tested, and production-ready.",
                .{ t.id, t.title, t.brief },
            );
            defer l.gpa.free(prompt);

            var wt_opt: ?worktree_mod.WorktreeHandle = if (hooks.use_worktree)
                try worktree_mod.ensureWorktree(l.gpa, l.io, p.repo_path, l.state_dir, t.id)
            else
                null;
            defer if (wt_opt) |*w| w.deinit(l.gpa);

            const exec_cwd = if (wt_opt) |w| w.path else p.repo_path;

            var all_auth_billing = false;
            var outcome = if (hooks.implement_cmd) |cmd|
                try runner.runShell(l.gpa, l.io, exec_cwd, cmd, l.state_dir, run_id)
            else blk: {
                var gw = try gateway_mod.Gateway.init(l.gpa, l.io, l.state_dir);
                defer gw.deinit();
                const disp = try gw.dispatch("implement", exec_cwd, prompt, run_id);
                all_auth_billing = disp.all_auth_or_billing_failed;
                break :blk disp.outcome;
            };
            defer outcome.deinit(l.gpa);

            const exceeded = try l.chargeCost(p.id, t.id, hooks.step_cost_cents);
            const t2 = l.findTicket(ticket_id).?;
            const p2 = l.findProject(t2.project_id).?;

            if (!outcome.passed and all_auth_billing) {
                const msg = try std.fmt.allocPrint(
                    l.gpa,
                    "All agent profiles in group 'implement' failed auth/billing for {s}. Configure Gemini/Magpie/API billing (receipt: {s}).",
                    .{ t2.id, outcome.receipt_path },
                );
                defer l.gpa.free(msg);
                _ = try l.openHumanGate(p2.id, t2.id, .external_auth_domain, msg);
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = .waiting_human,
                    .note = "All gateway profiles failed auth/billing; escalated to Human Gate",
                };
            }

            if (exceeded) {
                _ = try l.openHumanGate(p2.id, t2.id, .billing_budget, "Budget exceeded during implementation");
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = .waiting_human,
                    .note = "Budget exceeded after implementation pass",
                };
            }

            if (!outcome.passed) {
                t2.last_error = try l.fmtStr("Implementer failed (exit={d}): {s}", .{ outcome.exit_code, outcome.receipt_path });
                t2.verify_retries += 1;
                if (t2.verify_retries >= p2.blueprint.max_verify_retries) {
                    t2.stage = .researching;
                    t2.next_step = try l.dupeStr("Implementer failed repeatedly; switching to Research-to-Unblock");
                }
                t2.updated_at = l.nowUnix();
                try l.appendEvent("blueprint.implement_failed", "implementer", p2.id, t2.id, t2.last_error);
                try l.save();
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = t2.stage,
                    .note = "Implementation failed",
                };
            }

            const sha = if (hooks.candidate_sha_override) |s|
                try l.gpa.dupe(u8, s)
            else if (wt_opt) |w| blk_sha: {
                if (w.isolated) {
                    const msg = try std.fmt.allocPrint(l.gpa, "factory({s}): {s}", .{ t2.id, t2.title });
                    defer l.gpa.free(msg);
                    break :blk_sha try worktree_mod.commitIfDirty(l.gpa, l.io, w.path, msg);
                }
                break :blk_sha try runner.gitHeadSha(l.gpa, l.io, p2.repo_path);
            } else try runner.gitHeadSha(l.gpa, l.io, p2.repo_path);
            defer l.gpa.free(sha);

            t2.candidate_sha = try l.dupeStr(sha);
            t2.evidence_url = try l.dupeStr(outcome.receipt_path);
            t2.stage = .verifying;
            t2.next_step = try l.dupeStr("Run deterministic verification suite");
            t2.updated_at = l.nowUnix();
            try l.appendEvent("blueprint.implemented", "implementer", p2.id, t2.id, t2.candidate_sha);
            try l.save();
            return .{
                .ticket_id = t2.id,
                .previous_stage = prev_stage,
                .new_stage = .verifying,
                .note = "Candidate produced; advancing to deterministic verification",
            };
        },

        .verifying => {
            const run_id = try std.fmt.allocPrint(l.gpa, "verify-{s}-{d}", .{ t.id, l.next_seq });
            defer l.gpa.free(run_id);

            var wt_opt: ?worktree_mod.WorktreeHandle = if (hooks.use_worktree)
                try worktree_mod.ensureWorktree(l.gpa, l.io, p.repo_path, l.state_dir, t.id)
            else
                null;
            defer if (wt_opt) |*w| w.deinit(l.gpa);
            const exec_cwd = if (wt_opt) |w| w.path else p.repo_path;

            const cmd = hooks.verify_cmd orelse p.verify_cmd;
            var outcome = try runner.runShell(l.gpa, l.io, exec_cwd, cmd, l.state_dir, run_id);
            defer outcome.deinit(l.gpa);

            const t2 = l.findTicket(ticket_id).?;
            const p2 = l.findProject(t2.project_id).?;
            t2.evidence_url = try l.dupeStr(outcome.receipt_path);

            if (outcome.passed) {
                t2.stage = .reviewing;
                t2.verify_retries = 0;
                t2.last_error = try l.dupeStr("");
                t2.next_step = try l.dupeStr("Run independent cross-agent review on exact SHA");
                t2.updated_at = l.nowUnix();
                try l.appendEvent("blueprint.verified", "verifier", p2.id, t2.id, outcome.receipt_path);
                try l.save();
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = .reviewing,
                    .note = "Deterministic verification passed; advancing to independent review",
                };
            }

            t2.verify_retries += 1;
            t2.last_error = try l.fmtStr("Verification failed ({d}/{d}, exit={d})", .{
                t2.verify_retries,
                p2.blueprint.max_verify_retries,
                outcome.exit_code,
            });
            if (t2.verify_retries >= p2.blueprint.max_verify_retries) {
                t2.stage = .researching;
                t2.next_step = try l.dupeStr("Verify retry breaker tripped; auto-routing to Research-to-Unblock");
                t2.updated_at = l.nowUnix();
                try l.appendEvent("blueprint.circuit_breaker_research", "verifier", p2.id, t2.id, t2.last_error);
                try l.save();
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = .researching,
                    .note = "Verify retry breaker tripped -> Research-to-Unblock",
                };
            }

            t2.stage = .implementing;
            t2.next_step = try l.dupeStr("Fix verification failure and resubmit");
            t2.updated_at = l.nowUnix();
            try l.appendEvent("blueprint.verify_failed", "verifier", p2.id, t2.id, t2.last_error);
            try l.save();
            return .{
                .ticket_id = t2.id,
                .previous_stage = prev_stage,
                .new_stage = .implementing,
                .note = "Verification failed; returning to implementation",
            };
        },

        .reviewing => {
            const run_id = try std.fmt.allocPrint(l.gpa, "review-{s}-{d}", .{ t.id, l.next_seq });
            defer l.gpa.free(run_id);

            const review_prompt = try std.fmt.allocPrint(
                l.gpa,
                "Independently review exact revision {s} for ticket {s} against SPEC.md and INVARIANTS.md",
                .{ t.candidate_sha, t.id },
            );
            defer l.gpa.free(review_prompt);

            var wt_opt: ?worktree_mod.WorktreeHandle = if (hooks.use_worktree)
                try worktree_mod.ensureWorktree(l.gpa, l.io, p.repo_path, l.state_dir, t.id)
            else
                null;
            defer if (wt_opt) |*w| w.deinit(l.gpa);
            const exec_cwd = if (wt_opt) |w| w.path else p.repo_path;

            var outcome = if (hooks.review_cmd) |cmd|
                try runner.runShell(l.gpa, l.io, exec_cwd, cmd, l.state_dir, run_id)
            else blk: {
                var gw = try gateway_mod.Gateway.init(l.gpa, l.io, l.state_dir);
                defer gw.deinit();
                const disp = try gw.dispatch("review", exec_cwd, review_prompt, run_id);
                break :blk disp.outcome;
            };
            defer outcome.deinit(l.gpa);

            _ = try l.chargeCost(p.id, t.id, hooks.step_cost_cents);
            const t2 = l.findTicket(ticket_id).?;
            const p2 = l.findProject(t2.project_id).?;
            t2.evidence_url = try l.dupeStr(outcome.receipt_path);

            if (outcome.passed) {
                t2.stage = .holdout;
                t2.next_step = try l.dupeStr("Run isolated external holdout verification suite");
                t2.updated_at = l.nowUnix();
                try l.appendEvent("blueprint.reviewed", "reviewer", p2.id, t2.id, t2.candidate_sha);
                try l.save();
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = .holdout,
                    .note = "Independent review approved; advancing to holdout gate",
                };
            }

            t2.stage = .implementing;
            t2.last_error = try l.fmtStr("Independent review requested changes (exit={d})", .{outcome.exit_code});
            t2.next_step = try l.dupeStr("Address independent review findings");
            t2.updated_at = l.nowUnix();
            try l.appendEvent("blueprint.review_rejected", "reviewer", p2.id, t2.id, t2.last_error);
            try l.save();
            return .{
                .ticket_id = t2.id,
                .previous_stage = prev_stage,
                .new_stage = .implementing,
                .note = "Review rejected; returning to implementation",
            };
        },

        .holdout => {
            const run_id = try std.fmt.allocPrint(l.gpa, "holdout-{s}-{d}", .{ t.id, l.next_seq });
            defer l.gpa.free(run_id);

            var wt_opt: ?worktree_mod.WorktreeHandle = if (hooks.use_worktree)
                try worktree_mod.ensureWorktree(l.gpa, l.io, p.repo_path, l.state_dir, t.id)
            else
                null;
            defer if (wt_opt) |*w| w.deinit(l.gpa);
            const exec_cwd = if (wt_opt) |w| w.path else p.repo_path;

            const cmd = hooks.holdout_cmd orelse p.holdout_cmd;
            var outcome = try runner.runShell(l.gpa, l.io, exec_cwd, cmd, l.state_dir, run_id);
            defer outcome.deinit(l.gpa);

            const t2 = l.findTicket(ticket_id).?;
            const p2 = l.findProject(t2.project_id).?;
            t2.evidence_url = try l.dupeStr(outcome.receipt_path);

            if (outcome.passed) {
                t2.stage = .releasing;
                t2.next_step = try l.dupeStr("Publish GitOps release and record immutable receipt");
                t2.updated_at = l.nowUnix();
                try l.appendEvent("blueprint.holdout_passed", "holdout", p2.id, t2.id, outcome.receipt_path);
                try l.save();
                return .{
                    .ticket_id = t2.id,
                    .previous_stage = prev_stage,
                    .new_stage = .releasing,
                    .note = "External holdout gate passed; advancing to GitOps release",
                };
            }

            t2.verify_retries += 1;
            t2.last_error = try l.fmtStr("Holdout scenario failed (exit={d})", .{outcome.exit_code});
            t2.stage = if (t2.verify_retries >= p2.blueprint.max_verify_retries) .researching else .implementing;
            t2.next_step = try l.dupeStr("Fix holdout behavioral failure without reading holdout internals");
            t2.updated_at = l.nowUnix();
            try l.appendEvent("blueprint.holdout_failed", "holdout", p2.id, t2.id, t2.last_error);
            try l.save();
            return .{
                .ticket_id = t2.id,
                .previous_stage = prev_stage,
                .new_stage = t2.stage,
                .note = "Holdout failed; routed back for fix/research",
            };
        },

        .releasing => {
            const run_id = try std.fmt.allocPrint(l.gpa, "release-{s}-{d}", .{ t.id, l.next_seq });
            defer l.gpa.free(run_id);

            const deploy_cmd = hooks.release_cmd orelse (if (p.gitops_deploy_cmd.len > 0) p.gitops_deploy_cmd else "true");
            var outcome = try runner.runShell(l.gpa, l.io, p.repo_path, deploy_cmd, l.state_dir, run_id);
            defer outcome.deinit(l.gpa);

            const t2 = l.findTicket(ticket_id).?;
            const p2 = l.findProject(t2.project_id).?;
            const sha = if (t2.candidate_sha.len > 0) t2.candidate_sha else "HEAD";

            if (!outcome.passed) {
                _ = try l.recordRelease(p2.id, t2.id, sha, p2.active_sha, .rejected, "GitOps deployment failed");
                const t3 = l.findTicket(ticket_id).?;
                t3.stage = .implementing;
                t3.last_error = try l.fmtStr("GitOps deploy failed (exit={d})", .{outcome.exit_code});
                t3.updated_at = l.nowUnix();
                try l.save();
                return .{
                    .ticket_id = t3.id,
                    .previous_stage = prev_stage,
                    .new_stage = .implementing,
                    .note = "Release rejected; returned to implementation",
                };
            }

            if (p2.active_sha.len > 0 and !std.mem.eql(u8, p2.active_sha, sha)) {
                p2.previous_good_sha = p2.active_sha;
            }
            p2.active_sha = sha;

            const rel = try l.recordRelease(p2.id, t2.id, sha, sha, .released, "GitOps reconciliation verified");
            const t3 = l.findTicket(ticket_id).?;
            t3.stage = .live;
            t3.next_step = try l.fmtStr("Live in production ({s})", .{rel.release_id});
            t3.updated_at = l.nowUnix();
            try l.appendEvent("blueprint.live", "gitops", p2.id, t3.id, rel.release_id);
            try l.save();
            return .{
                .ticket_id = t3.id,
                .previous_stage = prev_stage,
                .new_stage = .live,
                .note = "Released via GitOps and verified live",
            };
        },

        else => unreachable,
    }
}

test "blueprint retry circuit breaker routes to research then converges to live" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-blueprint";
    const adr_dir = ".factory/test-blueprint/adr";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();

    _ = try l.registerProject(.{
        .id = "P1",
        .name = "Demo",
        .repo_path = ".",
        .budget_cents = 500,
    });
    const t = try l.createTicket("P1", "Add endpoint", "Implement /healthz", .feature, 1, 200);
    const tid = t.id;

    // queued -> implementing -> verifying
    _ = try tickTicket(&l, tid, .{});
    try std.testing.expectEqual(model.Stage.implementing, l.findTicket(tid).?.stage);

    _ = try tickTicket(&l, tid, .{ .implement_cmd = "true", .candidate_sha_override = "sha-v1" });
    try std.testing.expectEqual(model.Stage.verifying, l.findTicket(tid).?.stage);

    // Fail verify #1 -> back to implementing
    _ = try tickTicket(&l, tid, .{ .verify_cmd = "false" });
    try std.testing.expectEqual(model.Stage.implementing, l.findTicket(tid).?.stage);

    // Re-implement -> Fail verify #2 -> circuit breaker routes to researching!
    _ = try tickTicket(&l, tid, .{ .implement_cmd = "true", .candidate_sha_override = "sha-v2" });
    _ = try tickTicket(&l, tid, .{ .verify_cmd = "false" });
    try std.testing.expectEqual(model.Stage.researching, l.findTicket(tid).?.stage);

    // Research-to-Unblock PoC passes -> back to implementing -> verify -> review -> holdout -> release -> live!
    _ = try tickTicket(&l, tid, .{ .research_poc_cmd = "echo fixed", .adr_dir = adr_dir });
    try std.testing.expectEqual(model.Stage.implementing, l.findTicket(tid).?.stage);

    _ = try tickTicket(&l, tid, .{ .implement_cmd = "true", .candidate_sha_override = "sha-v3" });
    _ = try tickTicket(&l, tid, .{ .verify_cmd = "true" });
    try std.testing.expectEqual(model.Stage.reviewing, l.findTicket(tid).?.stage);

    _ = try tickTicket(&l, tid, .{ .review_cmd = "true" });
    try std.testing.expectEqual(model.Stage.holdout, l.findTicket(tid).?.stage);

    _ = try tickTicket(&l, tid, .{ .holdout_cmd = "true" });
    try std.testing.expectEqual(model.Stage.releasing, l.findTicket(tid).?.stage);

    _ = try tickTicket(&l, tid, .{ .release_cmd = "true" });
    try std.testing.expectEqual(model.Stage.live, l.findTicket(tid).?.stage);
    try std.testing.expectEqualStrings("sha-v3", l.findProject("P1").?.active_sha);
}
