const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const blueprint = @import("../engine/blueprint.zig");
const gh_engine = @import("../engine/github.zig");
const research_mod = @import("../engine/research.zig");
const planner_mod = @import("../engine/planner.zig");
const ops_mod = @import("../engine/ops.zig");
const store_mod = @import("store.zig");
const runner = @import("runner.zig");
const worktree_mod = @import("worktree.zig");
const sandbox_mod = @import("sandbox.zig");
const gateway_mod = @import("gateway.zig");
const github_io = @import("github_io.zig");
const holdout_io = @import("holdout_io.zig");

/// Imperative Runtime Driver: executes `StepAction`s emitted by Sans-I/O `src/engine/`
/// inside sandboxes/worktrees/gateways and feeds `StepOutcome` back into `src/engine/`.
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
    verify_mutex: ?*Io.Mutex = null,
    repo_slug: ?[]const u8 = null,
    notify_github: bool = !builtin.is_test,
};

pub const IntakeResult = struct {
    project_id: []const u8,
    winner_profile: []const u8,
    receipt_path: []u8,
    rationale: []u8,
    holdouts_locked: u32 = 0,
    created_ticket_ids: std.ArrayList([]const u8),

    pub fn deinit(self: *IntakeResult, gpa: Allocator) void {
        gpa.free(self.receipt_path);
        gpa.free(self.rationale);
        self.created_ticket_ids.deinit(gpa);
    }
};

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

const ExecEnv = struct {
    worktree: ?worktree_mod.WorktreeHandle = null,
    sandbox: ?sandbox_mod.SandboxHandle = null,
    cwd: []const u8,

    fn prepare(gpa: Allocator, io: Io, repo_path: []const u8, state_dir: []const u8, ticket_id: []const u8, hooks: StepHooks) !ExecEnv {
        if (hooks.sandbox_policy.backend != .none) {
            const sb = try sandbox_mod.provision(gpa, io, repo_path, state_dir, ticket_id, hooks.sandbox_policy);
            return .{ .sandbox = sb, .cwd = sb.workspace_dir };
        }
        if (hooks.use_worktree) {
            const wt = try worktree_mod.ensureWorktree(gpa, io, repo_path, state_dir, ticket_id);
            return .{ .worktree = wt, .cwd = wt.path };
        }
        return .{ .cwd = repo_path };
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

pub fn tickTicket(store: *store_mod.Store, ticket_id: []const u8, hooks: StepHooks) !blueprint.TickResult {
    store.syncClock();
    var action = try blueprint.beginStep(&store.ledger, ticket_id);
    defer action.deinit(store.gpa);

    if (action == .completed) {
        try store.save();
        maybeSyncGitHubIssueLifecycle(store, ticket_id, action.completed, hooks);
        return action.completed;
    }

    const p = store.ledger.findProjectConst(store.ledger.findTicket(ticket_id).?.project_id) orelse return error.ProjectNotFound;
    const repo_path = try store.gpa.dupe(u8, p.repo_path);
    defer store.gpa.free(repo_path);
    const state_dir = try store.gpa.dupe(u8, store.state_dir);
    defer store.gpa.free(state_dir);
    const pid = try store.gpa.dupe(u8, p.id);
    defer store.gpa.free(pid);

    const res = switch (action) {
        .run_research => |r| try execResearchStep(store, r, hooks),
        .run_implement => |imp| try execImplementStep(store, pid, repo_path, state_dir, imp.ticket_id, imp.title, imp.prompt, imp.seq, hooks),
        .run_verify => |v| try execVerifyStep(store, repo_path, state_dir, v.ticket_id, hooks.verify_cmd orelse v.verify_cmd, v.seq, hooks),
        .run_review => |rev| try execReviewStep(store, repo_path, state_dir, rev.ticket_id, rev.kind, rev.prompt, rev.seq, hooks),
        .run_holdout => |h| try execHoldoutStep(store, pid, repo_path, state_dir, h.ticket_id, h.kind, hooks.holdout_cmd orelse h.holdout_cmd, h.seq, hooks),
        .run_release => |rel| try execReleaseStep(store, repo_path, state_dir, rel.ticket_id, hooks.release_cmd orelse rel.deploy_cmd, rel.seq, hooks),
        .completed => unreachable,
    };
    maybeSyncGitHubIssueLifecycle(store, ticket_id, res, hooks);
    return res;
}

fn maybeSyncGitHubIssueLifecycle(
    store: *store_mod.Store,
    ticket_id: []const u8,
    res: blueprint.TickResult,
    hooks: StepHooks,
) void {
    if (!hooks.notify_github) return;
    const ticket = store.ledger.findTicket(ticket_id) orelse return;
    var feedback = (gh_engine.planStageFeedback(
        store.gpa,
        ticket,
        res.previous_stage,
        res.new_stage,
        res.note,
    ) catch return) orelse return;
    defer feedback.deinit(store.gpa);

    const repo_path_owned: ?[]u8 = if (store.ledger.findProjectConst(ticket.project_id)) |proj|
        store.gpa.dupe(u8, proj.repo_path) catch null
    else
        null;
    defer if (repo_path_owned) |rp| store.gpa.free(rp);

    const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
    defer unlock.exit();
    github_io.updateIssueLifecycleInDir(
        store.gpa,
        store.io,
        repo_path_owned,
        hooks.repo_slug,
        feedback.issue_num,
        feedback.add_label,
        feedback.remove_label,
        feedback.comment_body,
    );
}

fn execResearchStep(store: *store_mod.Store, r: anytype, hooks: StepHooks) !blueprint.TickResult {
    const out = try executeResearch(store, .{
        .project_id = r.project_id,
        .ticket_id = r.ticket_id,
        .question = r.question,
        .hypothesis = r.hypothesis,
        .poc_cmd = hooks.research_poc_cmd orelse "true",
        .adr_dir = hooks.adr_dir,
        .cost_cents = hooks.step_cost_cents,
    });
    const res = try blueprint.applyStepOutcome(&store.ledger, r.ticket_id, .{ .research = .{
        .record_id = out.record_id,
        .poc_passed = out.poc_passed,
        .adr_path = out.adr_path,
        .decision = out.decision,
    } });
    try store.save();
    return res;
}

fn execImplementStep(store: *store_mod.Store, _: []const u8, repo_path: []const u8, state_dir: []const u8, tid: []const u8, title: []const u8, prompt: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "impl-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    var outcome: runner.RunOutcome = undefined;
    var all_auth = false;
    var sha: []u8 = undefined;
    {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();

        const hidden_dir = try holdout_io.holdoutRootAbs(store.gpa, store.io, state_dir);
        defer store.gpa.free(hidden_dir);
        var impl_hooks = hooks;
        impl_hooks.sandbox_policy.hidden_read_dir = hidden_dir;

        var env = try ExecEnv.prepare(store.gpa, store.io, repo_path, state_dir, tid, impl_hooks);
        defer env.deinit(store.gpa);
        outcome = try dispatchOrShell(store.gpa, store.io, &env, impl_hooks, impl_hooks.implement_cmd, "implement", prompt, state_dir, run_id, &all_auth);
        errdefer outcome.deinit(store.gpa);
        sha = try resolveCandidateSha(store.gpa, store.io, &env, repo_path, tid, title, impl_hooks);
    }
    defer outcome.deinit(store.gpa);
    defer store.gpa.free(sha);

    const was_over = blk: {
        const t = store.ledger.findTicket(tid) orelse break :blk false;
        const p = store.ledger.findProjectConst(t.project_id) orelse break :blk false;
        break :blk blueprint.isSoftBudgetExceeded(t, p);
    };
    const res = try blueprint.applyStepOutcome(&store.ledger, tid, .{ .implement = .{
        .passed = outcome.passed,
        .all_auth_billing_failed = all_auth,
        .candidate_sha = sha,
        .exit_code = outcome.exit_code,
        .receipt_path = outcome.receipt_path,
        .cost_cents = hooks.step_cost_cents,
    } });
    try store.save();

    if (!was_over) {
        if (store.ledger.findTicket(tid)) |t| {
            if (store.ledger.findProjectConst(t.project_id)) |p| {
                if (blueprint.isSoftBudgetExceeded(t, p) and !p.blueprint.hard_budget_cap) {
                    notifyBudgetAdvisoryBestEffort(store, repo_path, t, p, hooks);
                }
            }
        }
    }
    return res;
}

fn notifyBudgetAdvisoryBestEffort(store: *store_mod.Store, repo_path: []const u8, t: *const model.Ticket, p: *const model.Project, hooks: StepHooks) void {
    if (!hooks.notify_github) return;
    const issue_num = gh_engine.ticketIssueNumber(t) orelse return;
    const body = std.fmt.allocPrint(
        store.gpa,
        "Heads-up from **Kobo**: `{s}` reached its soft budget threshold (`{d}/{d}c`, project `{d}/{d}c`). Continuing autonomously without blocking.",
        .{ t.id, t.spent_cents, t.budget_cents, p.spent_cents, p.budget_cents },
    ) catch return;
    defer store.gpa.free(body);

    const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
    defer unlock.exit();
    github_io.updateIssueLifecycleInDir(store.gpa, store.io, repo_path, hooks.repo_slug, issue_num, null, null, body);
}

fn execVerifyStep(store: *store_mod.Store, repo_path: []const u8, state_dir: []const u8, tid: []const u8, verify_cmd: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "verify-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    var outcome = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();
        const vlock = ScopedLock.enter(hooks.verify_mutex, store.io);
        defer vlock.exit();
        var env = try ExecEnv.prepare(store.gpa, store.io, repo_path, state_dir, tid, hooks);
        defer env.deinit(store.gpa);
        break :blk try env.runShell(store.gpa, store.io, hooks, verify_cmd, state_dir, run_id);
    };
    defer outcome.deinit(store.gpa);

    const res = try blueprint.applyStepOutcome(&store.ledger, tid, .{ .verify = .{
        .passed = outcome.passed,
        .exit_code = outcome.exit_code,
        .receipt_path = outcome.receipt_path,
    } });
    try store.save();
    return res;
}

fn execReviewStep(store: *store_mod.Store, repo_path: []const u8, state_dir: []const u8, tid: []const u8, kind: model.TicketKind, prompt: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "review-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    var unused_auth = false;
    var tamper_msg: ?[]u8 = null;
    defer if (tamper_msg) |m| store.gpa.free(m);

    var outcome: ?runner.RunOutcome = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();
        var env = try ExecEnv.prepare(store.gpa, store.io, repo_path, state_dir, tid, hooks);
        defer env.deinit(store.gpa);

        if (env.sandbox != null or env.worktree != null) {
            var audit = try holdout_io.auditWorkspaceDiff(store.gpa, store.io, env.cwd, kind);
            if (!audit.passed) {
                tamper_msg = audit.summary;
                break :blk null;
            }
            audit.deinit(store.gpa);
        }
        break :blk try dispatchOrShell(store.gpa, store.io, &env, hooks, hooks.review_cmd, "review", prompt, state_dir, run_id, &unused_auth);
    };
    defer if (outcome) |*o| o.deinit(store.gpa);

    const res = try blueprint.applyStepOutcome(&store.ledger, tid, .{ .review = .{
        .passed = if (outcome) |o| o.passed else false,
        .tamper_violation = tamper_msg,
        .exit_code = if (outcome) |o| o.exit_code else 1,
        .receipt_path = if (outcome) |o| o.receipt_path else "",
        .cost_cents = hooks.step_cost_cents,
    } });
    try store.save();
    return res;
}

fn execHoldoutStep(store: *store_mod.Store, pid: []const u8, repo_path: []const u8, state_dir: []const u8, tid: []const u8, kind: model.TicketKind, holdout_cmd: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "holdout-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    const HoldoutBundle = struct { repo: runner.RunOutcome, ext: ?holdout_io.ExternalHoldoutRun, rg: ?@import("../engine/acceptance.zig").DiffAuditResult };
    const bundle: HoldoutBundle = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();
        const vlock = ScopedLock.enter(hooks.verify_mutex, store.io);
        defer vlock.exit();
        var env = try ExecEnv.prepare(store.gpa, store.io, repo_path, state_dir, tid, hooks);
        defer env.deinit(store.gpa);

        const repo_out = try env.runShell(store.gpa, store.io, hooks, holdout_cmd, state_dir, run_id);
        if (!repo_out.passed) break :blk .{ .repo = repo_out, .ext = null, .rg = null };

        const ext = try holdout_io.runExternalHoldouts(store.gpa, store.io, state_dir, pid, tid, env.cwd, run_id);
        const need_rg = ext.passed and (kind == .bug or kind == .incident);
        const rg = if (need_rg) try holdout_io.verifyRedGreenOnBase(store.gpa, store.io, state_dir, pid, tid, env.cwd, run_id) else null;
        break :blk .{ .repo = repo_out, .ext = ext, .rg = rg };
    };
    var repo_out = bundle.repo;
    defer repo_out.deinit(store.gpa);
    var ext_opt = bundle.ext;
    defer if (ext_opt) |*e| e.deinit(store.gpa);
    var rg_opt = bundle.rg;
    defer if (rg_opt) |*r| r.deinit(store.gpa);

    const ext_ok = if (ext_opt) |e| e.passed else true;
    const rg_ok = if (rg_opt) |r| r.passed else true;
    const all_ok = repo_out.passed and ext_ok and rg_ok;
    const err_msg = if (!repo_out.passed) "Holdout scenario failed" else if (!ext_ok) ext_opt.?.summary else if (!rg_ok) rg_opt.?.summary else "";
    const receipt = if (ext_opt) |e| (if (e.receipt_path.len > 0) e.receipt_path else repo_out.receipt_path) else repo_out.receipt_path;

    const res = try blueprint.applyStepOutcome(&store.ledger, tid, .{ .holdout = .{ .passed = all_ok, .failure_summary = err_msg, .receipt_path = receipt } });
    try store.save();
    return res;
}

fn execReleaseStep(store: *store_mod.Store, repo_path: []const u8, state_dir: []const u8, tid: []const u8, deploy_cmd: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "release-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    const t_snap = store.ledger.findTicket(tid);
    const t_title = try store.gpa.dupe(u8, if (t_snap) |t| t.title else tid);
    defer store.gpa.free(t_title);
    const t_kind = try store.gpa.dupe(u8, if (t_snap) |t| @tagName(t.kind) else "feature");
    defer store.gpa.free(t_kind);
    const t_prio = try std.fmt.allocPrint(store.gpa, "P{d}", .{if (t_snap) |t| t.priority else 2});
    defer store.gpa.free(t_prio);
    const raw_brief = if (t_snap) |t| t.brief else "";
    const brief_cap = @min(raw_brief.len, 1600);
    const t_brief = try store.gpa.dupe(u8, raw_brief[0..brief_cap]);
    defer store.gpa.free(t_brief);

    var outcome = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();
        if (hooks.sandbox_policy.backend != .none) {
            if (sandbox_mod.provision(store.gpa, store.io, repo_path, state_dir, tid, hooks.sandbox_policy)) |sb_val| {
                var sb = sb_val;
                defer sb.deinit(store.gpa);
                if (sandbox_mod.fetchVerifiedCommitToHost(store.gpa, store.io, repo_path, &sb)) |f| store.gpa.free(f) else |_| {}
            } else |_| {}
        }
        const rel_env = [_]runner.EnvKV{
            .{ .key = "KOBO_TICKET_ID", .value = tid },
            .{ .key = "KOBO_TICKET_TITLE", .value = t_title },
            .{ .key = "KOBO_TICKET_KIND", .value = t_kind },
            .{ .key = "KOBO_TICKET_PRIORITY", .value = t_prio },
            .{ .key = "KOBO_TICKET_BRIEF", .value = t_brief },
        };
        break :blk try runner.runArgv(store.gpa, store.io, &.{ "/bin/sh", "-c", deploy_cmd }, repo_path, state_dir, run_id, deploy_cmd, &rel_env);
    };
    defer outcome.deinit(store.gpa);

    const res = try blueprint.applyStepOutcome(&store.ledger, tid, .{ .release = .{ .passed = outcome.passed, .exit_code = outcome.exit_code } });
    try store.save();
    return res;
}

pub fn executeResearch(store: *store_mod.Store, req: research_mod.ResearchRequest) !research_mod.ResearchOutcome {
    const proj = store.ledger.findProjectConst(req.project_id) orelse return error.ProjectNotFound;
    const run_id = try std.fmt.allocPrint(store.gpa, "research-{s}-{d}", .{ req.ticket_id, store.ledger.next_seq });
    defer store.gpa.free(run_id);

    var poc = try runner.runShell(store.gpa, store.io, proj.repo_path, req.poc_cmd, store.state_dir, run_id);
    defer poc.deinit(store.gpa);

    try Io.Dir.cwd().createDirPath(store.io, req.adr_dir);
    const adr_num = store.ledger.next_research_num;
    const adr_path = try std.fmt.allocPrint(store.gpa, "{s}/ADR-{d:0>4}-{s}.md", .{ req.adr_dir, adr_num, req.ticket_id });
    defer store.gpa.free(adr_path);

    var rendered = try research_mod.renderAdr(store.gpa, adr_num, req, poc.passed, poc.exit_code, poc.duration_ms, poc.receipt_path);
    defer rendered.deinit(store.gpa);
    try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = adr_path, .data = rendered.markdown });

    const out = try research_mod.recordResearchOutcome(&store.ledger, req, poc.passed, rendered.decision, adr_path);
    try store.save();
    return out;
}

pub fn intakeRequirement(store: *store_mod.Store, project_id: []const u8, requirement: []const u8, override_json: ?[]const u8) !IntakeResult {
    const proj = store.ledger.findProjectConst(project_id) orelse return error.ProjectNotFound;
    const agent_out = try runPlannerOrOverride(store, proj, requirement, override_json);
    defer store.gpa.free(agent_out.raw);
    errdefer store.gpa.free(agent_out.receipt);

    var applied = try planner_mod.applyDecomposition(&store.ledger, project_id, requirement, agent_out.raw, agent_out.winner);
    errdefer applied.deinit(store.gpa);

    var locked: u32 = 0;
    for (applied.holdouts.items) |h| {
        const hp = try holdout_io.writeHoldoutScript(store.gpa, store.io, store.state_dir, project_id, h.ticket_id, h.script_body);
        defer store.gpa.free(hp);
        locked += 1;
        try store.ledger.appendEvent("acceptance.holdout_locked", agent_out.winner, project_id, h.ticket_id, hp);
    }
    for (applied.holdouts.items) |h| store.gpa.free(h.script_body);
    applied.holdouts.deinit(store.gpa);
    try store.save();

    return .{
        .project_id = applied.project_id,
        .winner_profile = agent_out.winner,
        .receipt_path = agent_out.receipt,
        .rationale = applied.rationale,
        .holdouts_locked = locked,
        .created_ticket_ids = applied.created_ticket_ids,
    };
}

pub fn ingestAlert(store: *store_mod.Store, alert: ops_mod.AlertInput) !ops_mod.AlertIngestResult {
    store.syncClock();
    const plan = try ops_mod.beginAlert(&store.ledger, alert);
    var rb_ok = true;
    if (plan.should_run_rollback and plan.rollback_cmd.len > 0) {
        const proj = store.ledger.findProjectConst(alert.project_id).?;
        const run_id = try std.fmt.allocPrint(store.gpa, "rollback-{s}-{d}", .{ proj.id, store.ledger.next_seq });
        defer store.gpa.free(run_id);
        var out = try runner.runShell(store.gpa, store.io, proj.repo_path, plan.rollback_cmd, store.state_dir, run_id);
        defer out.deinit(store.gpa);
        rb_ok = out.passed;
    }
    const res = try ops_mod.finalizeAlert(&store.ledger, alert, plan, rb_ok);
    try store.save();
    return res;
}

pub fn resolveIncident(store: *store_mod.Store, incident_id: []const u8, regression_note: []const u8) !*model.Incident {
    store.syncClock();
    const pid = (store.ledger.findIncident(incident_id) orelse return error.IncidentNotFound).project_id;
    var spec = try ops_mod.resolveIncident(&store.ledger, incident_id, regression_note);
    defer spec.deinit(store.gpa);
    const reg_path = try holdout_io.writeHoldoutScript(store.gpa, store.io, store.state_dir, pid, spec.scenario_name, spec.script_body);
    defer store.gpa.free(reg_path);
    try store.ledger.appendEvent("acceptance.regression_locked", "sre-agent", pid, incident_id, reg_path);
    try store.save();
    return store.ledger.findIncident(incident_id).?;
}

pub fn openHumanGate(
    store: *store_mod.Store,
    project_id: []const u8,
    ticket_id: []const u8,
    category: model.GateCategory,
    prompt: []const u8,
    repo_slug: ?[]const u8,
) !*model.HumanGate {
    store.syncClock();
    const prev_stage: ?model.Stage = if (store.ledger.findTicket(ticket_id)) |t| t.stage else null;
    const gate = try store.ledger.openHumanGate(project_id, ticket_id, category, prompt);
    try store.save();
    if (prev_stage) |prev| {
        if (store.ledger.findTicket(gate.ticket_id)) |t| {
            maybeSyncGitHubIssueLifecycle(
                store,
                t.id,
                .{ .ticket_id = t.id, .previous_stage = prev, .new_stage = t.stage, .note = prompt },
                .{ .repo_slug = repo_slug },
            );
        }
    }
    return gate;
}

pub fn resolveHumanGate(
    store: *store_mod.Store,
    gate_id: []const u8,
    approve: bool,
    note: []const u8,
    extra_budget_cents: u64,
    repo_slug: ?[]const u8,
) !*model.HumanGate {
    store.syncClock();
    const prev_stage: ?model.Stage = if (store.ledger.findGate(gate_id)) |g|
        (if (store.ledger.findTicket(g.ticket_id)) |t| t.stage else null)
    else
        null;
    const gate = try store.ledger.resolveHumanGate(gate_id, approve, note, extra_budget_cents);
    try store.save();
    if (prev_stage) |prev| {
        if (store.ledger.findTicket(gate.ticket_id)) |t| {
            maybeSyncGitHubIssueLifecycle(
                store,
                t.id,
                .{ .ticket_id = t.id, .previous_stage = prev, .new_stage = t.stage, .note = note },
                .{ .repo_slug = repo_slug },
            );
        }
    }
    return gate;
}

fn runPlannerOrOverride(store: *store_mod.Store, proj: *const model.Project, requirement: []const u8, override_json: ?[]const u8) !struct { raw: []u8, receipt: []u8, winner: []const u8 } {
    if (override_json) |fixed| {
        return .{ .raw = try store.gpa.dupe(u8, fixed), .receipt = try store.gpa.dupe(u8, "inline"), .winner = "deterministic-override" };
    }
    const prompt = try planner_mod.buildPlannerPrompt(store.gpa, proj, requirement);
    defer store.gpa.free(prompt);
    var gw = try gateway_mod.Gateway.init(store.gpa, store.io, store.state_dir);
    defer gw.deinit();
    const run_id = try std.fmt.allocPrint(store.gpa, "plan-{s}-{d}", .{ proj.id, store.ledger.next_seq });
    defer store.gpa.free(run_id);
    var disp = try gw.dispatch("research", proj.repo_path, prompt, run_id);
    defer disp.deinit(store.gpa);
    if (!disp.outcome.passed) return error.PlannerAgentFailed;
    return .{ .raw = try store.gpa.dupe(u8, disp.outcome.stdout), .receipt = try store.gpa.dupe(u8, disp.outcome.receipt_path), .winner = try store.ledger.dupeStr(disp.selected_profile_id) };
}

fn dispatchOrShell(gpa: Allocator, io: Io, env: *const ExecEnv, hooks: StepHooks, shell_override: ?[]const u8, group: []const u8, prompt: []const u8, state_dir: []const u8, run_id: []const u8, all_auth_out: *bool) !runner.RunOutcome {
    if (shell_override) |cmd| return env.runShell(gpa, io, hooks, cmd, state_dir, run_id);
    var gw = try gateway_mod.Gateway.init(gpa, io, state_dir);
    defer gw.deinit();
    const sb_ptr: ?*const sandbox_mod.SandboxHandle = if (env.sandbox) |*s| s else null;
    const disp = try gw.dispatchWithSandbox(group, env.cwd, prompt, run_id, sb_ptr, hooks.sandbox_policy);
    all_auth_out.* = disp.all_auth_or_billing_failed;
    return disp.outcome;
}

fn resolveCandidateSha(gpa: Allocator, io: Io, env: *const ExecEnv, repo_path: []const u8, tid: []const u8, title: []const u8, hooks: StepHooks) ![]u8 {
    if (hooks.candidate_sha_override) |s| return gpa.dupe(u8, s);
    const msg = try std.fmt.allocPrint(gpa, "kobo({s}): {s}", .{ tid, title });
    defer gpa.free(msg);
    if (env.sandbox) |sb| if (sb.isolated_clone) return worktree_mod.commitIfDirty(gpa, io, sb.workspace_dir, msg) catch runner.gitHeadSha(gpa, io, sb.workspace_dir);
    if (env.worktree) |w| if (w.isolated) return worktree_mod.commitIfDirty(gpa, io, w.path, msg) catch runner.gitHeadSha(gpa, io, w.path);
    return runner.gitHeadSha(gpa, io, repo_path);
}
