const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const limits = @import("../core/limits.zig");
const blueprint = @import("../engine/blueprint.zig");
const research_mod = @import("../engine/research.zig");
const review_mod = @import("../engine/review.zig");
const planner_mod = @import("../engine/planner.zig");
const ops_mod = @import("../engine/ops.zig");
const workspace_refresh = @import("../engine/workspace_refresh.zig");
const store_mod = @import("store.zig");
const runner = @import("runner.zig");
const worktree_mod = @import("worktree.zig");
const sandbox_mod = @import("sandbox.zig");
const gateway_mod = @import("gateway.zig");
const holdout_io = @import("holdout_io.zig");
const RunLog = @import("run_log.zig").RunLog;
const state_db = @import("state_db.zig");
const lease_policy = @import("../engine/lease_policy.zig");
const leases = @import("leases.zig");
const budget_io = @import("budget_io.zig");
const budget = @import("../engine/budget.zig");

/// Imperative Runtime Driver: executes `StepAction`s emitted by Sans-I/O `src/engine/`
/// inside sandboxes/worktrees/gateways and feeds `StepOutcome` back into `src/engine/`.
pub const StepHooks = struct {
    implement_cmd: ?[]const u8 = null,
    verify_cmd: ?[]const u8 = null,
    review_cmd: ?[]const u8 = null,
    holdout_cmd: ?[]const u8 = null,
    /// Shell override for the research agent; like it, must print a `KOBO_RESEARCH:` verdict line.
    research_poc_cmd: ?[]const u8 = null,
    release_cmd: ?[]const u8 = null,
    /// Research notes dir: relative paths land in the ticket's workspace, absolute ones as given.
    adr_dir: []const u8 = "docs/adr",
    candidate_sha_override: ?[]const u8 = null,
    use_worktree: bool = false,
    sandbox_policy: sandbox_mod.SandboxPolicy = .{ .backend = .none },
    ledger_mutex: ?*Io.Mutex = null,
    verify_mutex: ?*Io.Mutex = null,
    /// The pool worker's ticket lease, renewed in the background (`leases.Keeper`); read under
    /// `ledger_mutex`. A step that finishes after losing it is discarded, never saved.
    lease: ?*const lease_policy.LeaseState = null,
};

pub const IntakeResult = struct {
    project_id: []const u8,
    winner_profile: []const u8,
    /// The planner's run ("run:<id>"), or "inline" for a deterministic override.
    run_ref: []u8,
    rationale: []u8,
    holdouts_locked: u32 = 0,
    created_ticket_ids: std.ArrayList([]const u8),

    pub fn deinit(self: *IntakeResult, gpa: Allocator) void {
        gpa.free(self.run_ref);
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
    log: *RunLog,

    fn prepare(gpa: Allocator, io: Io, log: *RunLog, repo_path: []const u8, state_dir: []const u8, ticket_id: []const u8, hooks: StepHooks) !ExecEnv {
        if (hooks.sandbox_policy.backend != .none) {
            const sb = try sandbox_mod.provision(gpa, io, repo_path, state_dir, ticket_id, hooks.sandbox_policy);
            return .{ .sandbox = sb, .cwd = sb.workspace_dir, .log = log };
        }
        if (hooks.use_worktree) {
            const wt = try worktree_mod.ensureWorktree(gpa, io, repo_path, state_dir, ticket_id);
            return .{ .worktree = wt, .cwd = wt.path, .log = log };
        }
        return .{ .cwd = repo_path, .log = log };
    }

    fn deinit(self: *ExecEnv, gpa: Allocator) void {
        if (self.worktree) |*w| w.deinit(gpa);
        if (self.sandbox) |*s| s.deinit(gpa);
    }

    fn runShell(self: *const ExecEnv, gpa: Allocator, io: Io, hooks: StepHooks, cmd: []const u8, run_id: []const u8) !runner.RunOutcome {
        if (self.sandbox) |*sb| {
            return sandbox_mod.execInSandbox(gpa, io, sb, hooks.sandbox_policy, &.{ "/bin/sh", "-c", cmd }, self.log, run_id, cmd, &.{});
        }
        return runner.runShell(gpa, io, self.cwd, cmd, self.log, run_id);
    }
};

pub fn tickTicket(store: *store_mod.Store, ticket_id: []const u8, hooks: StepHooks) !blueprint.TickResult {
    store.syncClock();
    var action = try blueprint.beginStep(&store.ledger, ticket_id);
    defer action.deinit(store.gpa);

    if (action == .completed) {
        try store.save();
        return action.completed;
    }

    const p = store.ledger.findProjectConst(store.ledger.findTicket(ticket_id).?.project_id) orelse return error.ProjectNotFound;
    const repo_path = try store.gpa.dupe(u8, p.repo_path);
    defer store.gpa.free(repo_path);
    const state_dir = try store.gpa.dupe(u8, store.state_dir);
    defer store.gpa.free(state_dir);
    const pid = try store.gpa.dupe(u8, p.id);
    defer store.gpa.free(pid);

    return switch (action) {
        .run_research => |r| execResearchStep(store, repo_path, state_dir, r, hooks),
        .run_implement => |imp| execImplementStep(store, pid, repo_path, state_dir, imp.ticket_id, imp.title, imp.prompt, imp.seq, hooks),
        .run_verify => |v| execVerifyStep(store, pid, repo_path, state_dir, v.ticket_id, hooks.verify_cmd orelse v.verify_cmd, v.seq, hooks),
        .run_review => |rev| execReviewStep(store, pid, repo_path, state_dir, rev.ticket_id, rev.kind, rev.prompt, rev.seq, hooks),
        .run_holdout => |h| execHoldoutStep(store, pid, repo_path, state_dir, h.ticket_id, h.kind, hooks.holdout_cmd orelse h.holdout_cmd, h.seq, hooks),
        .run_release => |rel| execReleaseStep(store, pid, repo_path, state_dir, rel.ticket_id, hooks.release_cmd orelse rel.deploy_cmd, rel.seq, hooks),
        .completed => unreachable,
    };
}

/// Dispatches the `research` agent in the ticket's workspace (holdouts hidden, like implement);
/// its `KOBO_RESEARCH:` verdict decides pass/fail and its notes land in that workspace.
fn execResearchStep(store: *store_mod.Store, repo_path: []const u8, state_dir: []const u8, r: anytype, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "research-{s}-{d}", .{ r.ticket_id, r.seq });
    defer store.gpa.free(run_id);

    var outcome: runner.RunOutcome = undefined;
    var workspace: []u8 = undefined;
    {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();

        const hidden = try holdout_io.hiddenReadPaths(store.gpa, store.io, state_dir);
        defer for (hidden) |p| store.gpa.free(p);
        var rs_hooks = hooks;
        rs_hooks.sandbox_policy.hidden_read_paths = &hidden;

        var env = try ExecEnv.prepare(store.gpa, store.io, store.runs, repo_path, state_dir, r.ticket_id, rs_hooks);
        defer env.deinit(store.gpa);
        outcome = try dispatchOrShell(store.gpa, store.io, &store.state, &env, rs_hooks, hooks.research_poc_cmd, r.project_id, "research", r.prompt, state_dir, run_id);
        errdefer outcome.deinit(store.gpa);
        workspace = try store.gpa.dupe(u8, env.cwd);
    }
    defer outcome.deinit(store.gpa);
    defer store.gpa.free(workspace);

    const verdict = research_mod.parseVerdict(outcome.exit_code, outcome.stdout);
    try store.syncCounters(); // the ADR number comes from the shared research counter
    const out = try writeFindings(store, workspace, .{
        .project_id = r.project_id,
        .ticket_id = r.ticket_id,
        .question = r.question,
        .hypothesis = r.hypothesis,
        .poc_cmd = hooks.research_poc_cmd orelse "agent:research",
        .adr_dir = hooks.adr_dir,
        .cost_cents = outcome.cost_cents.?,
    }, verdict, &outcome);
    limits.assert(out.poc_passed == verdict.resolved);
    const res = try applyAndSave(store, hooks, r.ticket_id, .{ .research = .{
        .record_id = out.record_id,
        .poc_passed = out.poc_passed,
        .adr_path = out.adr_path,
        .decision = out.decision,
    } });
    return res;
}

fn writeFindings(store: *store_mod.Store, workspace: []const u8, req: research_mod.ResearchRequest, verdict: research_mod.Verdict, outcome: *const runner.RunOutcome) !research_mod.ResearchOutcome {
    const gpa = store.gpa;
    const dir = if (std.fs.path.isAbsolute(req.adr_dir)) try gpa.dupe(u8, req.adr_dir) else try std.fs.path.join(gpa, &.{ workspace, req.adr_dir });
    defer gpa.free(dir);
    try Io.Dir.cwd().createDirPath(store.io, dir);
    const adr_num = store.ledger.next_research_num;
    const adr_path = try std.fmt.allocPrint(gpa, "{s}/ADR-{d:0>4}-{s}.md", .{ dir, adr_num, req.ticket_id });
    defer gpa.free(adr_path);

    var rendered = try research_mod.renderFindings(gpa, adr_num, req, verdict, outcome.stdout, outcome.run_ref);
    defer rendered.deinit(gpa);
    try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = adr_path, .data = rendered.markdown });
    return research_mod.recordResearchOutcome(&store.ledger, req, verdict.resolved, rendered.decision, adr_path);
}

fn execImplementStep(store: *store_mod.Store, pid: []const u8, repo_path: []const u8, state_dir: []const u8, tid: []const u8, title: []const u8, prompt: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "impl-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    var outcome: runner.RunOutcome = undefined;
    var sha: []u8 = undefined;
    var refresh_note: ?[]u8 = null;
    defer if (refresh_note) |n| store.gpa.free(n);
    {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();

        const hidden = try holdout_io.hiddenReadPaths(store.gpa, store.io, state_dir);
        defer for (hidden) |p| store.gpa.free(p);
        var impl_hooks = hooks;
        impl_hooks.sandbox_policy.hidden_read_paths = &hidden;

        var env = try ExecEnv.prepare(store.gpa, store.io, store.runs, repo_path, state_dir, tid, impl_hooks);
        defer env.deinit(store.gpa);
        const refresh_id = try std.fmt.allocPrint(store.gpa, "refresh-{s}-{d}", .{ tid, seq });
        defer store.gpa.free(refresh_id);
        if (env.sandbox) |*sb| refresh_note = try sandbox_mod.refreshWorkspace(store.gpa, store.io, repo_path, sb, impl_hooks.sandbox_policy, store.runs, refresh_id);
        const impl_prompt = if (refresh_note) |n| try workspace_refresh.promptWithNoteAlloc(store.gpa, prompt, n) else prompt;
        defer if (refresh_note != null) store.gpa.free(impl_prompt);
        outcome = try dispatchOrShell(store.gpa, store.io, &store.state, &env, impl_hooks, impl_hooks.implement_cmd, pid, "implement", impl_prompt, state_dir, run_id);
        errdefer outcome.deinit(store.gpa);
        sha = try resolveCandidateSha(store.gpa, store.io, &env, repo_path, tid, title, impl_hooks);
    }
    defer outcome.deinit(store.gpa);
    defer store.gpa.free(sha);
    if (refresh_note) |n| try store.ledger.appendEvent("sandbox.rebase_conflict", "sandbox", pid, tid, n);

    const was_over = blk: {
        const t = store.ledger.findTicket(tid) orelse break :blk false;
        const p = store.ledger.findProjectConst(t.project_id) orelse break :blk false;
        break :blk blueprint.isSoftBudgetExceeded(t, p);
    };
    const res = try applyAndSave(store, hooks, tid, .{ .implement = .{
        .passed = outcome.passed,
        .candidate_sha = sha,
        .exit_code = outcome.exit_code,
        .run_ref = outcome.run_ref,
        .cost_cents = outcome.cost_cents.?,
    } });

    if (!was_over) {
        if (store.ledger.findTicket(tid)) |t| {
            if (store.ledger.findProjectConst(t.project_id)) |p| {
                if (blueprint.isSoftBudgetExceeded(t, p) and p.blueprint.soft_budget) {
                    budget_io.notifySoftBudgetBestEffort(store.gpa, store.io, repo_path, t, p);
                }
            }
        }
    }
    return res;
}

fn execVerifyStep(store: *store_mod.Store, pid: []const u8, repo_path: []const u8, state_dir: []const u8, tid: []const u8, verify_cmd: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "verify-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    var outcome = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();
        const vlock = ScopedLock.enter(hooks.verify_mutex, store.io);
        defer vlock.exit();
        var env = try ExecEnv.prepare(store.gpa, store.io, store.runs, repo_path, state_dir, tid, hooks);
        defer env.deinit(store.gpa);
        break :blk try env.runShell(store.gpa, store.io, hooks, verify_cmd, run_id);
    };
    defer outcome.deinit(store.gpa);

    const res = try applyAndSave(store, hooks, tid, .{ .verify = .{
        .passed = outcome.passed,
        .exit_code = outcome.exit_code,
        .run_ref = outcome.run_ref,
        .cost_cents = try budget_io.chargeShell(store.gpa, store.io, &store.state, .from(pid, "verify", run_id, outcome)),
    } });
    return res;
}

fn execReviewStep(store: *store_mod.Store, pid: []const u8, repo_path: []const u8, state_dir: []const u8, tid: []const u8, kind: model.TicketKind, prompt: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "review-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    var tamper_msg: ?[]u8 = null;
    defer if (tamper_msg) |m| store.gpa.free(m);

    var outcome: ?runner.RunOutcome = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();
        var env = try ExecEnv.prepare(store.gpa, store.io, store.runs, repo_path, state_dir, tid, hooks);
        defer env.deinit(store.gpa);

        if (env.sandbox != null or env.worktree != null) {
            var audit = try holdout_io.auditWorkspaceDiff(store.gpa, store.io, env.cwd, kind);
            if (!audit.passed) {
                tamper_msg = audit.summary;
                break :blk null;
            }
            audit.deinit(store.gpa);
        }
        break :blk try dispatchOrShell(store.gpa, store.io, &store.state, &env, hooks, hooks.review_cmd, pid, "review", prompt, state_dir, run_id);
    };
    defer if (outcome) |*o| o.deinit(store.gpa);

    // The verdict line decides, not the CLI exit code (an agent exits 0 whatever it concluded).
    const verdict: review_mod.Verdict = if (outcome) |o| review_mod.verdictFor(o.exit_code, o.stdout) else .{ .reject = "tamper guard" };
    const res = try applyAndSave(store, hooks, tid, .{
        .review = .{
            .passed = verdict.approved(),
            .reason = if (verdict.approved()) "" else verdict.reject,
            .tamper_violation = tamper_msg,
            .run_ref = if (outcome) |o| o.run_ref else "",
            .cost_cents = if (outcome) |o| o.cost_cents.? else 0, // the tamper guard runs nothing
        },
    });
    return res;
}

fn execHoldoutStep(store: *store_mod.Store, pid: []const u8, repo_path: []const u8, state_dir: []const u8, tid: []const u8, kind: model.TicketKind, holdout_cmd: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    const run_id = try std.fmt.allocPrint(store.gpa, "holdout-{s}-{d}", .{ tid, seq });
    defer store.gpa.free(run_id);

    const HoldoutBundle = struct { repo: runner.RunOutcome, ext: ?holdout_io.ExternalHoldoutRun, rg: ?@import("../engine/acceptance.zig").DiffAuditResult };
    const holdouts = try store.holdoutsLoad(store.gpa, pid); // read under the ledger lock
    defer holdouts.deinit(store.gpa);
    const started = Io.Timestamp.now(store.io, .awake);
    const bundle: HoldoutBundle = blk: {
        const unlock = ScopedUnlock.enter(hooks.ledger_mutex, store.io);
        defer unlock.exit();
        const vlock = ScopedLock.enter(hooks.verify_mutex, store.io);
        defer vlock.exit();
        var env = try ExecEnv.prepare(store.gpa, store.io, store.runs, repo_path, state_dir, tid, hooks);
        defer env.deinit(store.gpa);

        const repo_out = try env.runShell(store.gpa, store.io, hooks, holdout_cmd, run_id);
        if (!repo_out.passed) break :blk .{ .repo = repo_out, .ext = null, .rg = null };

        const sr: holdout_io.ScriptRunner = .{ .sandbox = if (env.sandbox) |*s| s else null, .policy = hooks.sandbox_policy };
        const ext = try holdout_io.runExternalHoldouts(store.gpa, store.io, env.log, holdouts, sr, pid, tid, env.cwd, run_id);
        const need_rg = ext.passed and (kind == .bug or kind == .incident);
        const rg = if (need_rg) try holdout_io.verifyRedGreenOnBase(store.gpa, store.io, env.log, holdouts, sr, state_dir, tid, env.cwd, run_id) else null;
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
    const run_ref = if (ext_opt) |e| (if (e.run_ref.len > 0) e.run_ref else repo_out.run_ref) else repo_out.run_ref;

    var spent: budget_io.ShellStep = .from(pid, "holdout", run_id, repo_out);
    spent.duration_ms = budget_io.elapsedMs(store.io, started); // the repo command plus external holdouts
    const cents = try budget_io.chargeShell(store.gpa, store.io, &store.state, spent);
    const res = try applyAndSave(store, hooks, tid, .{ .holdout = .{ .passed = all_ok, .failure_summary = err_msg, .run_ref = run_ref, .cost_cents = cents } });
    return res;
}

fn execReleaseStep(store: *store_mod.Store, pid: []const u8, repo_path: []const u8, state_dir: []const u8, tid: []const u8, deploy_cmd: []const u8, seq: u64, hooks: StepHooks) !blueprint.TickResult {
    if (deploy_cmd.len == 0) return applyAndSave(store, hooks, tid, .{ .release = .{ .passed = false, .no_command = true } });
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
        break :blk try runner.runArgv(store.gpa, store.io, &.{ "/bin/sh", "-c", deploy_cmd }, repo_path, store.runs, run_id, deploy_cmd, &rel_env);
    };
    defer outcome.deinit(store.gpa);

    const log_tail = if (outcome.stdout.len > 3000) outcome.stdout[outcome.stdout.len - 3000 ..] else outcome.stdout;
    const cents = try budget_io.chargeShell(store.gpa, store.io, &store.state, .from(pid, "release", run_id, outcome));
    const res = try applyAndSave(store, hooks, tid, .{ .release = .{ .passed = outcome.passed, .exit_code = outcome.exit_code, .failure_summary = log_tail, .cost_cents = cents } });
    return res;
}

pub fn executeResearch(store: *store_mod.Store, req: research_mod.ResearchRequest) !research_mod.ResearchOutcome {
    const proj = store.ledger.findProjectConst(req.project_id) orelse return error.ProjectNotFound;
    const run_id = try std.fmt.allocPrint(store.gpa, "research-{s}-{d}", .{ req.ticket_id, store.ledger.next_seq });
    defer store.gpa.free(run_id);

    var poc = try runner.runShell(store.gpa, store.io, proj.repo_path, req.poc_cmd, store.runs, run_id);
    defer poc.deinit(store.gpa);

    try Io.Dir.cwd().createDirPath(store.io, req.adr_dir);
    const adr_num = store.ledger.next_research_num;
    const adr_path = try std.fmt.allocPrint(store.gpa, "{s}/ADR-{d:0>4}-{s}.md", .{ req.adr_dir, adr_num, req.ticket_id });
    defer store.gpa.free(adr_path);

    var rendered = try research_mod.renderAdr(store.gpa, adr_num, req, poc.passed, poc.exit_code, poc.duration_ms, poc.run_ref);
    defer rendered.deinit(store.gpa);
    try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = adr_path, .data = rendered.markdown });

    var charged = req;
    charged.cost_cents = try budget_io.chargeShell(store.gpa, store.io, &store.state, .from(req.project_id, "research", run_id, poc));
    const out = try research_mod.recordResearchOutcome(&store.ledger, charged, poc.passed, rendered.decision, adr_path);
    try store.save();
    return out;
}

pub fn intakeRequirement(store: *store_mod.Store, project_id: []const u8, requirement: []const u8, override_json: ?[]const u8) !IntakeResult {
    const proj = store.ledger.findProjectConst(project_id) orelse return error.ProjectNotFound;
    const agent_out = try runPlannerOrOverride(store, proj, requirement, override_json);
    defer store.gpa.free(agent_out.raw);
    errdefer store.gpa.free(agent_out.run_ref);

    var applied = try planner_mod.applyDecomposition(&store.ledger, project_id, requirement, agent_out.raw, agent_out.winner);
    errdefer applied.deinit(store.gpa);

    var locked: u32 = 0;
    for (applied.holdouts.items) |h| {
        const hp = try holdout_io.lockHoldout(store, project_id, h.ticket_id, h.script_body);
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
        .run_ref = agent_out.run_ref,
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
        var out = try runner.runShell(store.gpa, store.io, proj.repo_path, plan.rollback_cmd, store.runs, run_id);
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
    const reg_path = try holdout_io.lockHoldout(store, pid, spec.scenario_name, spec.script_body);
    defer store.gpa.free(reg_path);
    try store.ledger.appendEvent("acceptance.regression_locked", "sre-agent", pid, incident_id, reg_path);
    try store.save();
    return store.ledger.findIncident(incident_id).?;
}

fn runPlannerOrOverride(store: *store_mod.Store, proj: *const model.Project, requirement: []const u8, override_json: ?[]const u8) !struct { raw: []u8, run_ref: []u8, winner: []const u8 } {
    if (override_json) |fixed| {
        return .{ .raw = try store.gpa.dupe(u8, fixed), .run_ref = try store.gpa.dupe(u8, "inline"), .winner = "deterministic-override" };
    }
    const prompt = try planner_mod.buildPlannerPrompt(store.gpa, proj, requirement);
    defer store.gpa.free(prompt);
    var gw = try gateway_mod.Gateway.init(store.gpa, store.io, store.state_dir, &store.state);
    defer gw.deinit();
    gw.project_id = proj.id;
    const run_id = try std.fmt.allocPrint(store.gpa, "plan-{s}-{d}", .{ proj.id, store.ledger.next_seq });
    defer store.gpa.free(run_id);
    var disp = try gw.dispatch(store.runs, "research", proj.repo_path, prompt, run_id);
    defer disp.deinit(store.gpa);
    // A planner job has no ticket: the project pays.
    _ = try budget.charge(&store.ledger, proj.id, "", disp.outcome.cost_cents.?);
    if (!disp.outcome.passed) return error.PlannerAgentFailed;
    return .{ .raw = try store.gpa.dupe(u8, disp.outcome.stdout), .run_ref = try store.gpa.dupe(u8, disp.outcome.run_ref), .winner = try store.ledger.dupeStr(disp.selected_profile_id) };
}

/// Every step outcome lands here: counters are refreshed first so ids created by the outcome
/// (gates, research, releases) never collide with ones another process just made.
fn applyAndSave(store: *store_mod.Store, hooks: StepHooks, tid: []const u8, outcome: blueprint.StepOutcome) !blueprint.TickResult {
    if (hooks.lease) |lease| {
        store.syncClock();
        // Another worker may have run this step meanwhile: two outcomes must never both land.
        if (lease_policy.stepVerdict(lease.*, store.ledger.clock_unix, leases.default_ttl_s) == .discard) return error.LeaseLost;
    }
    try store.syncCounters();
    const res = try blueprint.applyStepOutcome(&store.ledger, tid, outcome);
    try store.save();
    return res;
}

/// The outcome always carries the step's cost: the agents' (reported or estimated), or the shell rate.
fn dispatchOrShell(gpa: Allocator, io: Io, state: *state_db.StateDb, env: *const ExecEnv, hooks: StepHooks, shell_override: ?[]const u8, pid: []const u8, group: []const u8, prompt: []const u8, state_dir: []const u8, run_id: []const u8) !runner.RunOutcome {
    if (shell_override) |cmd| {
        var o = try env.runShell(gpa, io, hooks, cmd, run_id);
        errdefer o.deinit(gpa);
        o.cost_cents = try budget_io.chargeShell(gpa, io, state, .from(pid, group, run_id, o));
        return o;
    }
    var gw = try gateway_mod.Gateway.init(gpa, io, state_dir, state);
    defer gw.deinit();
    gw.project_id = pid;
    const sb_ptr: ?*const sandbox_mod.SandboxHandle = if (env.sandbox) |*s| s else null;
    const disp = try gw.dispatchWithSandbox(env.log, group, env.cwd, prompt, run_id, sb_ptr, hooks.sandbox_policy);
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

test "gates verify something real: verdict lines decide review and research; no release command, no live" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp = ".factory/test-driver-truthful";
    Io.Dir.cwd().deleteTree(io, tmp) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp ++ "/repo");
    var store = try store_mod.Store.init(gpa, io, tmp ++ "/state");
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "V", .name = "v", .repo_path = tmp ++ "/repo", .verify_cmd = "true", .holdout_cmd = "true" });

    const rt = (try store.ledger.createTicket("V", "Probe", "Why", .research, 1, 1000)).id;
    _ = try tickTicket(&store, rt, .{}); // queued -> researching
    _ = try tickTicket(&store, rt, .{ .research_poc_cmd = "echo 'KOBO_RESEARCH: BLOCKED needs creds'", .adr_dir = "adr" });
    try std.testing.expectEqual(model.Stage.researching, store.ledger.findTicket(rt).?.stage);
    try std.testing.expectEqualStrings("needs creds", store.ledger.findTicket(rt).?.last_error);
    try Io.Dir.cwd().access(io, tmp ++ "/repo/adr/ADR-0001-V-T1.md", .{}); // in the workspace, not the cwd

    const tid = (try store.ledger.createTicket("V", "Ship", "S", .feature, 1, 1000)).id;
    const base: StepHooks = .{ .implement_cmd = "true", .review_cmd = "true", .candidate_sha_override = "sha-1" };
    for (0..3) |_| _ = try tickTicket(&store, tid, base); // queued, implement, verify
    const rejected = try tickTicket(&store, tid, base); // exit 0 but no verdict line
    try std.testing.expectEqual(model.Stage.implementing, rejected.new_stage);
    try std.testing.expectEqualStrings("Independent review rejected: no verdict", store.ledger.findTicket(tid).?.last_error);

    var approve = base;
    approve.review_cmd = "echo 'KOBO_VERDICT: APPROVE'";
    for (0..4) |_| _ = try tickTicket(&store, tid, approve); // implement, verify, review, holdout
    const rel = try tickTicket(&store, tid, approve);
    try std.testing.expectEqual(model.Stage.waiting_human, rel.new_stage);
    try std.testing.expect(std.mem.indexOf(u8, store.ledger.gates.items[0].prompt, "has no release command configured") != null);
}
