const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const transition = @import("../core/transition.zig");
const runner = @import("../runtime/runner.zig");
const gateway_mod = @import("../runtime/gateway.zig");
const worktree_mod = @import("../runtime/worktree.zig");
const sandbox_mod = @import("../runtime/sandbox.zig");
const research_mod = @import("research.zig");
const acceptance = @import("acceptance.zig");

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
    sandbox_policy: sandbox_mod.SandboxPolicy = .{ .backend = .none },
    ledger_mutex: ?*Io.Mutex = null,
    /// Optional mutex serializing heavy verify/holdout suites across parallel workers (Magpie lesson).
    verify_mutex: ?*Io.Mutex = null,
};

pub const TickResult = struct {
    ticket_id: []const u8,
    previous_stage: model.Stage,
    new_stage: model.Stage,
    note: []const u8,
};

pub const isLegalTransition = transition.isLegalTransition;

/// RAII scope guard that unlocks `ledger_mutex` during slow sandbox/agent I/O
/// and ALWAYS re-locks on scope exit (normal return or error).
const ScopedUnlock = struct {
    mutex: ?*Io.Mutex,
    io: Io,

    fn enter(mutex: ?*Io.Mutex, io: Io) ScopedUnlock {
        if (mutex) |m| m.unlock(io);
        return .{ .mutex = mutex, .io = io };
    }

    fn exit(self: ScopedUnlock) void {
        if (self.mutex) |m| m.lockUncancelable(self.io);
    }
};

const ScopedLock = struct {
    mutex: ?*Io.Mutex,
    io: Io,

    fn enter(mutex: ?*Io.Mutex, io: Io) ScopedLock {
        if (mutex) |m| m.lockUncancelable(io);
        return .{ .mutex = mutex, .io = io };
    }

    fn exit(self: ScopedLock) void {
        if (self.mutex) |m| m.unlock(self.io);
    }
};

/// Immutable heap snapshot of ticket/project fields safe to read while `ledger_mutex` is unlocked.
const StepContext = struct {
    project_id: []u8,
    repo_path: []u8,
    state_dir: []u8,
    ticket_id: []u8,
    kind: model.TicketKind,
    title: []u8,
    brief: []u8,
    candidate_sha: []u8,
    verify_cmd: []u8,
    holdout_cmd: []u8,
    deploy_cmd: []u8,
    seq: u64,

    fn capture(l: *ledger_mod.Ledger, t: *const model.Ticket, p: *const model.Project, hooks: StepHooks) !StepContext {
        const seq = l.next_seq;
        l.next_seq += 1;
        return .{
            .project_id = try l.gpa.dupe(u8, p.id),
            .repo_path = try l.gpa.dupe(u8, p.repo_path),
            .state_dir = try l.gpa.dupe(u8, l.state_dir),
            .ticket_id = try l.gpa.dupe(u8, t.id),
            .kind = t.kind,
            .title = try l.gpa.dupe(u8, t.title),
            .brief = try l.gpa.dupe(u8, t.brief),
            .candidate_sha = try l.gpa.dupe(u8, t.candidate_sha),
            .verify_cmd = try l.gpa.dupe(u8, hooks.verify_cmd orelse p.verify_cmd),
            .holdout_cmd = try l.gpa.dupe(u8, hooks.holdout_cmd orelse p.holdout_cmd),
            .deploy_cmd = try l.gpa.dupe(u8, hooks.release_cmd orelse (if (p.gitops_deploy_cmd.len > 0) p.gitops_deploy_cmd else "true")),
            .seq = seq,
        };
    }

    fn deinit(self: *StepContext, gpa: Allocator) void {
        gpa.free(self.project_id);
        gpa.free(self.repo_path);
        gpa.free(self.state_dir);
        gpa.free(self.ticket_id);
        gpa.free(self.title);
        gpa.free(self.brief);
        gpa.free(self.candidate_sha);
        gpa.free(self.verify_cmd);
        gpa.free(self.holdout_cmd);
        gpa.free(self.deploy_cmd);
    }
};

const ExecEnv = struct {
    worktree: ?worktree_mod.WorktreeHandle = null,
    sandbox: ?sandbox_mod.SandboxHandle = null,
    cwd: []const u8,

    fn prepare(gpa: Allocator, io: Io, ctx: *const StepContext, hooks: StepHooks) !ExecEnv {
        if (hooks.sandbox_policy.backend != .none) {
            const sb = try sandbox_mod.provision(gpa, io, ctx.repo_path, ctx.state_dir, ctx.ticket_id, hooks.sandbox_policy);
            return .{ .sandbox = sb, .cwd = sb.workspace_dir };
        }
        if (hooks.use_worktree) {
            const wt = try worktree_mod.ensureWorktree(gpa, io, ctx.repo_path, ctx.state_dir, ctx.ticket_id);
            return .{ .worktree = wt, .cwd = wt.path };
        }
        return .{ .cwd = ctx.repo_path };
    }

    fn deinit(self: *ExecEnv, gpa: Allocator) void {
        if (self.worktree) |*w| w.deinit(gpa);
        if (self.sandbox) |*s| s.deinit(gpa);
    }

    fn runShell(self: *const ExecEnv, gpa: Allocator, io: Io, hooks: StepHooks, cmd: []const u8, state_dir: []const u8, run_id: []const u8) !runner.RunOutcome {
        if (self.sandbox) |*sb| {
            return sandbox_mod.execInSandbox(gpa, io, sb, hooks.sandbox_policy, &.{ "/bin/sh", "-c", cmd }, state_dir, run_id, cmd, &.{});
        }
        return runner.runShell(gpa, io, self.cwd, cmd, state_dir, run_id);
    }
};

pub fn pickNextRunnable(l: *ledger_mod.Ledger, project_filter: ?[]const u8) ?*model.Ticket {
    var best: ?*model.Ticket = null;
    for (l.tickets.items) |*t| {
        if (!t.stage.isRunnable()) continue;
        if (project_filter) |pf| if (!std.mem.eql(u8, t.project_id, pf)) continue;
        if (best == null or t.priority < best.?.priority) best = t;
    }
    return best;
}

pub fn tickTicket(l: *ledger_mod.Ledger, ticket_id: []const u8, hooks: StepHooks) !TickResult {
    const t = l.findTicket(ticket_id) orelse return error.TicketNotFound;
    const p = l.findProject(t.project_id) orelse return error.ProjectNotFound;
    const prev_stage = t.stage;

    if (!prev_stage.isRunnable()) {
        return .{ .ticket_id = t.id, .previous_stage = prev_stage, .new_stage = t.stage, .note = "Ticket is not in a runnable stage" };
    }
    if (transition.isBudgetExhausted(t, p)) {
        return tripBudgetGate(l, t, p, prev_stage);
    }

    var ctx = try StepContext.capture(l, t, p, hooks);
    defer ctx.deinit(l.gpa);

    const res = switch (prev_stage) {
        .queued => try stepQueued(l, t, p),
        .researching => try stepResearching(l, &ctx, hooks),
        .implementing => try stepImplementing(l, &ctx, hooks),
        .verifying => try stepVerifying(l, &ctx, hooks),
        .reviewing => try stepReviewing(l, &ctx, hooks),
        .holdout => try stepHoldout(l, &ctx, hooks),
        .releasing => try stepReleasing(l, &ctx, hooks),
        else => unreachable,
    };
    limits.assert(transition.isLegalTransition(prev_stage, res.new_stage));
    return res;
}

fn tripBudgetGate(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project, prev: model.Stage) !TickResult {
    const prompt = try std.fmt.allocPrint(
        l.gpa,
        "Budget cap reached for {s} (ticket {d}/{d}c, project {d}/{d}c). Approve extra budget to continue.",
        .{ t.id, t.spent_cents, t.budget_cents, p.spent_cents, p.budget_cents },
    );
    defer l.gpa.free(prompt);
    _ = try l.openHumanGate(p.id, t.id, .billing_budget, prompt);
    return .{ .ticket_id = t.id, .previous_stage = prev, .new_stage = .waiting_human, .note = "Budget circuit breaker tripped; Human Gate opened" };
}

fn stepQueued(l: *ledger_mod.Ledger, t: *model.Ticket, p: *model.Project) !TickResult {
    const dec = transition.onQueued(t.kind);
    t.stage = dec.next_stage;
    t.next_step = try l.dupeStr(if (dec.next_stage == .researching) "Run Research-to-Unblock PoC" else "Execute implementation pass");
    t.updated_at = l.nowUnix();
    try l.appendEvent("blueprint.transition", "orchestrator", p.id, t.id, @tagName(dec.next_stage));
    try l.save();
    return .{ .ticket_id = t.id, .previous_stage = .queued, .new_stage = dec.next_stage, .note = dec.note };
}

fn stepResearching(l: *ledger_mod.Ledger, ctx: *const StepContext, hooks: StepHooks) !TickResult {
    const t = l.findTicket(ctx.ticket_id).?;
    t.research_rounds += 1;
    const question = if (t.last_error.len > 0)
        try std.fmt.allocPrint(l.gpa, "Unblock repeated verification failure: {s}", .{t.last_error})
    else
        try std.fmt.allocPrint(l.gpa, "Validate technical approach for: {s}", .{ctx.title});
    defer l.gpa.free(question);

    const res = try research_mod.executeResearch(l, .{
        .project_id = ctx.project_id,
        .ticket_id = ctx.ticket_id,
        .question = question,
        .hypothesis = "Empirical PoC resolves blocker and yields deterministic path forward",
        .poc_cmd = hooks.research_poc_cmd orelse "true",
        .adr_dir = hooks.adr_dir,
        .cost_cents = hooks.step_cost_cents,
    });

    const t2 = l.findTicket(ctx.ticket_id).?;
    const p2 = l.findProject(ctx.project_id).?;
    const dec = transition.onResearch(res.poc_passed, t2.research_rounds, p2.blueprint.max_research_rounds);

    if (dec.open_gate) |cat| {
        const prompt = try std.fmt.allocPrint(l.gpa, "Research exhausted {d} rounds for {s}. Review ADR {s}.", .{ t2.research_rounds, t2.id, res.adr_path });
        defer l.gpa.free(prompt);
        _ = try l.openHumanGate(p2.id, t2.id, cat, prompt);
        return .{ .ticket_id = t2.id, .previous_stage = .researching, .new_stage = .waiting_human, .note = dec.note };
    }

    t2.stage = dec.next_stage;
    if (dec.reset_verify_retries) t2.verify_retries = 0;
    t2.last_error = if (res.poc_passed) try l.dupeStr("") else res.decision;
    t2.evidence_url = res.adr_path;
    t2.next_step = if (res.poc_passed) try l.fmtStr("Research {s} succeeded; resume implementation", .{res.record_id}) else t2.next_step;
    t2.updated_at = l.nowUnix();
    if (res.poc_passed) try l.appendEvent("blueprint.research_unblocked", "researcher", p2.id, t2.id, res.adr_path);
    try l.save();
    return .{ .ticket_id = t2.id, .previous_stage = .researching, .new_stage = dec.next_stage, .note = dec.note };
}

fn stepImplementing(l: *ledger_mod.Ledger, ctx: *const StepContext, hooks: StepHooks) !TickResult {
    const run_id = try std.fmt.allocPrint(l.gpa, "impl-{s}-{d}", .{ ctx.ticket_id, ctx.seq });
    defer l.gpa.free(run_id);
    const prompt = try std.fmt.allocPrint(
        l.gpa,
        "Implement ticket {s} ({s}): {s}. Follow SPEC.md, INVARIANTS.md, docs/ZIG_STANDARDS.md, and .agents/skills/zig-0-16 + zig-tiger-style. Keep changes minimal, layered, and tested.",
        .{ ctx.ticket_id, ctx.title, ctx.brief },
    );
    defer l.gpa.free(prompt);

    var outcome: runner.RunOutcome = undefined;
    var all_auth_billing = false;
    var sha: []u8 = undefined;
    {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, l.io);
        defer unlock.exit();

        const hidden_dir = try acceptance.holdoutRootAbs(l.gpa, l.io, ctx.state_dir);
        defer l.gpa.free(hidden_dir);
        var impl_hooks = hooks;
        impl_hooks.sandbox_policy.hidden_read_dir = hidden_dir;

        var env = try ExecEnv.prepare(l.gpa, l.io, ctx, impl_hooks);
        defer env.deinit(l.gpa);

        outcome = try dispatchOrShell(l.gpa, l.io, &env, impl_hooks, impl_hooks.implement_cmd, "implement", prompt, ctx.state_dir, run_id, &all_auth_billing);
        errdefer outcome.deinit(l.gpa);
        sha = try resolveCandidateSha(l.gpa, l.io, &env, ctx, impl_hooks);
    }
    defer outcome.deinit(l.gpa);
    defer l.gpa.free(sha);

    const exceeded = try l.chargeCost(ctx.project_id, ctx.ticket_id, hooks.step_cost_cents);
    const t2 = l.findTicket(ctx.ticket_id).?;
    const p2 = l.findProject(ctx.project_id).?;
    const dec = transition.onImplement(outcome.passed, all_auth_billing, exceeded, t2.verify_retries, p2.blueprint.max_verify_retries);

    if (dec.open_gate) |cat| {
        const msg = try std.fmt.allocPrint(l.gpa, "{s} ({s}, receipt: {s})", .{ dec.note, t2.id, outcome.receipt_path });
        defer l.gpa.free(msg);
        _ = try l.openHumanGate(p2.id, t2.id, cat, msg);
        return .{ .ticket_id = t2.id, .previous_stage = .implementing, .new_stage = .waiting_human, .note = dec.note };
    }

    t2.stage = dec.next_stage;
    t2.evidence_url = try l.dupeStr(outcome.receipt_path);
    if (dec.increment_verify_retries) {
        t2.verify_retries += 1;
        t2.last_error = try l.fmtStr("Implementer failed (exit={d}): {s}", .{ outcome.exit_code, outcome.receipt_path });
    } else {
        t2.candidate_sha = try l.dupeStr(sha);
        t2.verified_sha = try l.dupeStr("");
        t2.reviewed_sha = try l.dupeStr("");
        t2.holdout_sha = try l.dupeStr("");
        t2.next_step = try l.dupeStr("Run deterministic verification suite inside sandbox");
    }
    t2.updated_at = l.nowUnix();
    try l.appendEvent(if (outcome.passed) "blueprint.implemented" else "blueprint.implement_failed", "implementer", p2.id, t2.id, if (outcome.passed) t2.candidate_sha else t2.last_error);
    try l.save();
    return .{ .ticket_id = t2.id, .previous_stage = .implementing, .new_stage = dec.next_stage, .note = dec.note };
}

fn stepVerifying(l: *ledger_mod.Ledger, ctx: *const StepContext, hooks: StepHooks) !TickResult {
    const run_id = try std.fmt.allocPrint(l.gpa, "verify-{s}-{d}", .{ ctx.ticket_id, ctx.seq });
    defer l.gpa.free(run_id);

    var outcome = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, l.io);
        defer unlock.exit();
        const vlock = ScopedLock.enter(hooks.verify_mutex, l.io);
        defer vlock.exit();
        var env = try ExecEnv.prepare(l.gpa, l.io, ctx, hooks);
        defer env.deinit(l.gpa);
        break :blk try env.runShell(l.gpa, l.io, hooks, ctx.verify_cmd, ctx.state_dir, run_id);
    };
    defer outcome.deinit(l.gpa);

    const t2 = l.findTicket(ctx.ticket_id).?;
    const p2 = l.findProject(ctx.project_id).?;
    const dec = transition.onVerify(outcome.passed, t2.verify_retries, p2.blueprint.max_verify_retries);

    t2.stage = dec.next_stage;
    t2.evidence_url = try l.dupeStr(outcome.receipt_path);
    if (dec.reset_verify_retries) {
        t2.verify_retries = 0;
        t2.verified_sha = try l.dupeStr(ctx.candidate_sha);
        t2.last_error = try l.dupeStr("");
    }
    if (dec.increment_verify_retries) {
        t2.verify_retries += 1;
        t2.last_error = try l.fmtStr("Verification failed ({d}/{d}, exit={d})", .{ t2.verify_retries, p2.blueprint.max_verify_retries, outcome.exit_code });
    }
    t2.next_step = try l.dupeStr(dec.note);
    t2.updated_at = l.nowUnix();
    try l.appendEvent(if (outcome.passed) "blueprint.verified" else "blueprint.verify_failed", "verifier", p2.id, t2.id, outcome.receipt_path);
    try l.save();
    return .{ .ticket_id = t2.id, .previous_stage = .verifying, .new_stage = dec.next_stage, .note = dec.note };
}

fn stepReviewing(l: *ledger_mod.Ledger, ctx: *const StepContext, hooks: StepHooks) !TickResult {
    const run_id = try std.fmt.allocPrint(l.gpa, "review-{s}-{d}", .{ ctx.ticket_id, ctx.seq });
    defer l.gpa.free(run_id);
    const prompt = try std.fmt.allocPrint(
        l.gpa,
        "Independently review exact revision {s} for ticket {s} against SPEC.md, INVARIANTS.md, and docs/ZIG_STANDARDS.md. REJECT (exit 1) if the diff introduces flat files in src/, functions > 75 lines, else-if ladders, layer violations, or weakens src/tools/lint.zig / tools/check_zig_style.sh / holdout/verify.sh. Do not edit files; exit 0 only if approved.",
        .{ ctx.candidate_sha, ctx.ticket_id },
    );
    defer l.gpa.free(prompt);

    var unused_auth = false;
    var tamper_msg: ?[]u8 = null;
    defer if (tamper_msg) |m| l.gpa.free(m);

    var outcome: ?runner.RunOutcome = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, l.io);
        defer unlock.exit();
        var env = try ExecEnv.prepare(l.gpa, l.io, ctx, hooks);
        defer env.deinit(l.gpa);

        if (env.sandbox != null or env.worktree != null) {
            var audit = try acceptance.auditWorkspaceDiff(l.gpa, l.io, env.cwd, ctx.kind);
            if (!audit.passed) {
                tamper_msg = audit.summary;
                break :blk null;
            }
            audit.deinit(l.gpa);
        }
        break :blk try dispatchOrShell(l.gpa, l.io, &env, hooks, hooks.review_cmd, "review", prompt, ctx.state_dir, run_id, &unused_auth);
    };
    defer if (outcome) |*o| o.deinit(l.gpa);

    if (tamper_msg) |msg| {
        const t2 = l.findTicket(ctx.ticket_id).?;
        const p2 = l.findProject(ctx.project_id).?;
        t2.last_error = try l.dupeStr(msg);
        try l.appendEvent("blueprint.tamper_blocked", "tamper-guard", p2.id, t2.id, msg);
        _ = try l.openHumanGate(p2.id, t2.id, .compliance_security, msg);
        return .{ .ticket_id = t2.id, .previous_stage = .reviewing, .new_stage = .waiting_human, .note = "Tamper guard blocked protected-path edit; Human Gate opened" };
    }

    const out = outcome.?;
    _ = try l.chargeCost(ctx.project_id, ctx.ticket_id, hooks.step_cost_cents);
    const t2 = l.findTicket(ctx.ticket_id).?;
    const p2 = l.findProject(ctx.project_id).?;
    const dec = transition.onReview(out.passed);

    t2.stage = dec.next_stage;
    t2.evidence_url = try l.dupeStr(out.receipt_path);
    if (out.passed) t2.reviewed_sha = try l.dupeStr(ctx.candidate_sha);
    if (!out.passed) t2.last_error = try l.fmtStr("Independent review rejected (exit={d})", .{out.exit_code});
    t2.next_step = try l.dupeStr(dec.note);
    t2.updated_at = l.nowUnix();
    try l.appendEvent(if (out.passed) "blueprint.reviewed" else "blueprint.review_rejected", "reviewer", p2.id, t2.id, t2.candidate_sha);
    try l.save();
    return .{ .ticket_id = t2.id, .previous_stage = .reviewing, .new_stage = dec.next_stage, .note = dec.note };
}

fn stepHoldout(l: *ledger_mod.Ledger, ctx: *const StepContext, hooks: StepHooks) !TickResult {
    const run_id = try std.fmt.allocPrint(l.gpa, "holdout-{s}-{d}", .{ ctx.ticket_id, ctx.seq });
    defer l.gpa.free(run_id);

    const HoldoutPair = struct { repo: runner.RunOutcome, ext: ?acceptance.ExternalHoldoutRun, rg: ?acceptance.DiffAuditResult };
    const holdout_res: HoldoutPair = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, l.io);
        defer unlock.exit();
        const vlock = ScopedLock.enter(hooks.verify_mutex, l.io);
        defer vlock.exit();
        var env = try ExecEnv.prepare(l.gpa, l.io, ctx, hooks);
        defer env.deinit(l.gpa);

        const repo_out = try env.runShell(l.gpa, l.io, hooks, ctx.holdout_cmd, ctx.state_dir, run_id);
        if (!repo_out.passed) break :blk .{ .repo = repo_out, .ext = null, .rg = null };

        const ext = try acceptance.runExternalHoldouts(l.gpa, l.io, ctx.state_dir, ctx.project_id, ctx.ticket_id, env.cwd, run_id);
        const need_rg = ext.passed and (ctx.kind == .bug or ctx.kind == .incident);
        const rg = if (need_rg) try acceptance.verifyRedGreenOnBase(l.gpa, l.io, ctx.state_dir, ctx.project_id, ctx.ticket_id, env.cwd, run_id) else null;
        break :blk .{ .repo = repo_out, .ext = ext, .rg = rg };
    };
    var repo_out = holdout_res.repo;
    defer repo_out.deinit(l.gpa);
    var ext_opt = holdout_res.ext;
    defer if (ext_opt) |*e| e.deinit(l.gpa);
    var rg_opt = holdout_res.rg;
    defer if (rg_opt) |*r| r.deinit(l.gpa);

    const ext_ok = if (ext_opt) |e| e.passed else true;
    const rg_ok = if (rg_opt) |r| r.passed else true;
    const all_passed = repo_out.passed and ext_ok and rg_ok;
    const t2 = l.findTicket(ctx.ticket_id).?;
    const p2 = l.findProject(ctx.project_id).?;
    const dec = transition.onHoldout(all_passed, t2.verify_retries, p2.blueprint.max_verify_retries);

    t2.stage = dec.next_stage;
    if (all_passed) t2.holdout_sha = try l.dupeStr(ctx.candidate_sha);
    const receipt = if (ext_opt) |e| (if (e.receipt_path.len > 0) e.receipt_path else repo_out.receipt_path) else repo_out.receipt_path;
    t2.evidence_url = try l.dupeStr(receipt);
    if (dec.increment_verify_retries) {
        t2.verify_retries += 1;
        t2.last_error = if (!repo_out.passed)
            try l.fmtStr("Holdout scenario failed (exit={d})", .{repo_out.exit_code})
        else if (!ext_ok)
            try l.dupeStr(ext_opt.?.summary)
        else
            try l.dupeStr(rg_opt.?.summary);
    }
    t2.next_step = try l.dupeStr(dec.note);
    t2.updated_at = l.nowUnix();
    try l.appendEvent(if (all_passed) "blueprint.holdout_passed" else "blueprint.holdout_failed", "holdout", p2.id, t2.id, receipt);
    try l.save();
    return .{ .ticket_id = t2.id, .previous_stage = .holdout, .new_stage = dec.next_stage, .note = dec.note };
}

fn stepReleasing(l: *ledger_mod.Ledger, ctx: *const StepContext, hooks: StepHooks) !TickResult {
    const t_pre = l.findTicket(ctx.ticket_id).?;
    if (!transition.isShaPinnedForRelease(t_pre)) {
        t_pre.stage = .implementing;
        t_pre.last_error = try l.dupeStr("SHA drift blocked release: verified/reviewed/holdout SHA must match candidate_sha");
        t_pre.updated_at = l.nowUnix();
        try l.appendEvent("blueprint.sha_drift_blocked", "release-guard", ctx.project_id, t_pre.id, t_pre.candidate_sha);
        try l.save();
        return .{ .ticket_id = t_pre.id, .previous_stage = .releasing, .new_stage = .implementing, .note = "SHA drift detected; returned to implementation" };
    }

    const run_id = try std.fmt.allocPrint(l.gpa, "release-{s}-{d}", .{ ctx.ticket_id, ctx.seq });
    defer l.gpa.free(run_id);

    var outcome = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, l.io);
        defer unlock.exit();
        if (hooks.sandbox_policy.backend != .none) {
            if (sandbox_mod.provision(l.gpa, l.io, ctx.repo_path, ctx.state_dir, ctx.ticket_id, hooks.sandbox_policy)) |sb_val| {
                var sb = sb_val;
                defer sb.deinit(l.gpa);
                if (sandbox_mod.fetchVerifiedCommitToHost(l.gpa, l.io, ctx.repo_path, &sb)) |f| l.gpa.free(f) else |_| {}
            } else |_| {}
        }
        break :blk try runner.runShell(l.gpa, l.io, ctx.repo_path, ctx.deploy_cmd, ctx.state_dir, run_id);
    };
    defer outcome.deinit(l.gpa);

    const t2 = l.findTicket(ctx.ticket_id).?;
    const p2 = l.findProject(ctx.project_id).?;
    const sha = if (t2.candidate_sha.len > 0) t2.candidate_sha else "HEAD";
    const dec = transition.onRelease(outcome.passed);

    if (!outcome.passed) {
        _ = try l.recordRelease(p2.id, t2.id, sha, p2.active_sha, .rejected, "GitOps deployment failed");
        const t3 = l.findTicket(ctx.ticket_id).?;
        t3.stage = dec.next_stage;
        t3.last_error = try l.fmtStr("GitOps deploy failed (exit={d})", .{outcome.exit_code});
        t3.updated_at = l.nowUnix();
        try l.save();
        return .{ .ticket_id = t3.id, .previous_stage = .releasing, .new_stage = dec.next_stage, .note = dec.note };
    }

    if (p2.active_sha.len > 0 and !std.mem.eql(u8, p2.active_sha, sha)) p2.previous_good_sha = p2.active_sha;
    p2.active_sha = sha;
    const rel = try l.recordRelease(p2.id, t2.id, sha, sha, .released, "GitOps reconciliation verified");
    const t3 = l.findTicket(ctx.ticket_id).?;
    t3.stage = dec.next_stage;
    t3.next_step = try l.fmtStr("Live in production ({s})", .{rel.release_id});
    t3.updated_at = l.nowUnix();
    try l.appendEvent("blueprint.live", "gitops", p2.id, t3.id, rel.release_id);
    try l.save();
    return .{ .ticket_id = t3.id, .previous_stage = .releasing, .new_stage = dec.next_stage, .note = dec.note };
}

fn dispatchOrShell(
    gpa: Allocator,
    io: Io,
    env: *const ExecEnv,
    hooks: StepHooks,
    shell_override: ?[]const u8,
    group: []const u8,
    prompt: []const u8,
    state_dir: []const u8,
    run_id: []const u8,
    all_auth_billing_out: *bool,
) !runner.RunOutcome {
    if (shell_override) |cmd| {
        return env.runShell(gpa, io, hooks, cmd, state_dir, run_id);
    }
    var gw = try gateway_mod.Gateway.init(gpa, io, state_dir);
    defer gw.deinit();
    const sb_ptr: ?*const sandbox_mod.SandboxHandle = if (env.sandbox) |*s| s else null;
    const disp = try gw.dispatchWithSandbox(group, env.cwd, prompt, run_id, sb_ptr, hooks.sandbox_policy);
    all_auth_billing_out.* = disp.all_auth_or_billing_failed;
    return disp.outcome;
}

fn resolveCandidateSha(gpa: Allocator, io: Io, env: *const ExecEnv, ctx: *const StepContext, hooks: StepHooks) ![]u8 {
    if (hooks.candidate_sha_override) |s| return gpa.dupe(u8, s);
    const msg = try std.fmt.allocPrint(gpa, "factory({s}): {s}", .{ ctx.ticket_id, ctx.title });
    defer gpa.free(msg);
    if (env.sandbox) |sb| {
        if (sb.isolated_clone) return worktree_mod.commitIfDirty(gpa, io, sb.workspace_dir, msg) catch runner.gitHeadSha(gpa, io, sb.workspace_dir);
    }
    if (env.worktree) |w| {
        if (w.isolated) return worktree_mod.commitIfDirty(gpa, io, w.path, msg) catch runner.gitHeadSha(gpa, io, w.path);
    }
    return runner.gitHeadSha(gpa, io, ctx.repo_path);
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
    _ = try l.registerProject(.{ .id = "P1", .name = "Demo", .repo_path = ".", .budget_cents = 500 });
    const tid = (try l.createTicket("P1", "Add endpoint", "Implement /healthz", .feature, 1, 200)).id;

    _ = try tickTicket(&l, tid, .{});
    _ = try tickTicket(&l, tid, .{ .implement_cmd = "true", .candidate_sha_override = "sha-v1" });
    _ = try tickTicket(&l, tid, .{ .verify_cmd = "false" });
    _ = try tickTicket(&l, tid, .{ .implement_cmd = "true", .candidate_sha_override = "sha-v2" });
    _ = try tickTicket(&l, tid, .{ .verify_cmd = "false" });
    try std.testing.expectEqual(model.Stage.researching, l.findTicket(tid).?.stage);

    _ = try tickTicket(&l, tid, .{ .research_poc_cmd = "echo fixed", .adr_dir = adr_dir });
    _ = try tickTicket(&l, tid, .{ .implement_cmd = "true", .candidate_sha_override = "sha-v3" });
    _ = try tickTicket(&l, tid, .{ .verify_cmd = "true" });
    _ = try tickTicket(&l, tid, .{ .review_cmd = "true" });
    _ = try tickTicket(&l, tid, .{ .holdout_cmd = "true" });
    _ = try tickTicket(&l, tid, .{ .release_cmd = "true" });
    try std.testing.expectEqual(model.Stage.live, l.findTicket(tid).?.stage);
    try std.testing.expectEqualStrings("sha-v3", l.findProject("P1").?.active_sha);
}
