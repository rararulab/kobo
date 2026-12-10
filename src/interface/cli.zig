const std = @import("std");
const build_info = @import("build_info");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const blueprint = @import("../engine/blueprint.zig");
const audit_mod = @import("../engine/ops/audit.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const store_mod = @import("../runtime/store.zig");
const store_copy = @import("../runtime/store/copy.zig");
const gateway_mod = @import("../runtime/gateway.zig");
const sandbox_mod = @import("../runtime/sandbox.zig");
const k8s_gc = @import("../runtime/sandbox/k8s_gc.zig");
const github_io = @import("../runtime/github_io.zig");
const telemetry_mod = @import("../runtime/ops/telemetry.zig");
const driver = @import("../runtime/driver.zig");
const intake_io = @import("../runtime/intake_io.zig");
const lifecycle = @import("../runtime/lifecycle.zig");
const runner = @import("../runtime/runner.zig");
const platform_ops = @import("../runtime/platform_ops.zig");
const commands = @import("../engine/commands.zig");
const pool = @import("../runtime/pool.zig");
const http_server = @import("http_server.zig");
const mcp = @import("mcp.zig");
const args = @import("cli/args.zig");
const cli_project = @import("cli/project.zig");
const cli_ops = @import("cli/ops.zig");
const cli_holdout = @import("cli/holdout.zig");
const cli_remote = @import("cli/remote.zig");
const cli_agent = @import("cli/agent.zig");
const venture_io = @import("../runtime/venture_io.zig");
const notify_io = @import("../runtime/ops/notify_io.zig");
const repo_sync_io = @import("../runtime/repo_sync_io.zig");
const housekeeping = @import("../runtime/ops/housekeeping.zig");

pub const Context = struct {
    gpa: Allocator,
    /// Lives as long as the command: parsed arguments.
    arena: Allocator,
    io: Io,
    state_dir: []const u8,
    store: *store_mod.Store,
    env: ?*const std.process.Environ.Map = null,
    out: *Io.Writer,

    fn getEnv(self: *const Context, key: []const u8) ?[]const u8 {
        const m = self.env orelse return null;
        return m.get(key);
    }

    pub fn parse(self: *const Context, comptime name: []const u8, comptime spec: []const u8, argv: []const []const u8) !args.Parsed(spec) {
        return args.parse(self.out, self.arena, name, spec, argv);
    }
};

pub const CommandFn = *const fn (ctx: *Context, argv: []const []const u8) anyerror!void;

const command_table = std.StaticStringMap(CommandFn).initComptime(.{
    .{ "init", cmdInit },
    .{ "bootstrap", cmdBootstrap },
    .{ "spawn", cli_project.cmdSpawn },
    .{ "project", cli_project.cmdProject },
    .{ "sandbox", cli_ops.cmdSandbox },
    .{ "ask", cmdAsk },
    .{ "ticket", cmdTicket },
    .{ "tick", cmdTick },
    .{ "run", cmdRun },
    .{ "loop", cmdLoop },
    .{ "self-upgrade", cmdSelfUpgrade },
    .{ "daemon", cmdDaemon },
    .{ "research", cmdResearch },
    .{ "ops", cmdOps },
    .{ "holdout", cli_holdout.cmdHoldout },
    .{ "audit", cmdAudit },
    .{ "ci", cmdCi },
    .{ "issue", cmdIssue },
    .{ "pr", cmdPr },
    .{ "remote", cli_remote.cmdRemote },
    .{ "telemetry", cmdTelemetry },
    .{ "gate", cmdGate },
    .{ "status", cmdStatus },
    .{ "gateway", cmdGateway },
    .{ "agent", cli_agent.cmdAgent },
    .{ "db", cmdDb },
    .{ "serve", cmdServe },
    .{ "mcp", cmdMcp },
});

pub fn execute(gpa: Allocator, io: Io, raw_args: []const []const u8, out: *Io.Writer) !void {
    return executeWithEnv(gpa, io, raw_args, null, out);
}

/// Help requests print and succeed; `error.Usage` means the reason is already on `out`.
pub fn executeWithEnv(gpa: Allocator, io: Io, raw_args: []const []const u8, env: ?*const std.process.Environ.Map, out: *Io.Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const global = try args.parseGlobal(out, arena, raw_args[@min(1, raw_args.len)..]);
    const state_dir = global.state_dir;
    const command = global.command;
    if (global.help or command.len == 0 or std.mem.eql(u8, command, "help")) return printUsage(out);
    if (global.version or std.mem.eql(u8, command, "version")) return out.print("kobo {s} ({s})\n", .{ build_info.version, build_info.git_sha });

    // Polled every few seconds by every pod (deploy/entrypoint.sh): opens no ledger.
    if (std.mem.eql(u8, command, "wake")) return cli_ops.cmdWake(gpa, io, state_dir, env, global.rest, out);
    const handler = command_table.get(command) orelse {
        try out.print("Unknown command: {s}\n", .{command});
        try printUsage(out);
        return error.Usage;
    };

    var store = try store_mod.Store.initWith(gpa, io, state_dir, if (env) |m| m.get("KOBO_DATABASE_URL") else null);
    defer store.deinit();
    if (env) |m| store.node_name = m.get("KOBO_NODE_NAME") orelse store.node_name;
    store.runs.node = store.node_name;

    var ctx: Context = .{ .gpa = gpa, .arena = arena, .io = io, .state_dir = state_dir, .store = &store, .env = env, .out = out };
    handler(&ctx, global.rest) catch |err| if (err != error.Help) return err;
}

fn cmdInit(ctx: *Context, argv: []const []const u8) !void {
    _ = try ctx.parse("init", "", argv);
    try ctx.store.save();
    try ctx.out.print("Initialized Kobo ledger at {s}\n", .{ctx.state_dir});
}

fn cmdBootstrap(ctx: *Context, argv: []const []const u8) !void {
    _ = try ctx.parse("bootstrap", "", argv);
    try lifecycle.runSelfBootstrap(ctx.store, ctx.out);
}

/// The API only records wake requests under Kubernetes, or with `KOBO_LOOP_MODE=wake`
/// (`KOBO_LOOP_MODE=spawn` forces the local background cycle).
fn loopWakeOnly(ctx: *const Context) bool {
    if (ctx.getEnv("KOBO_LOOP_MODE")) |mode| return std.mem.eql(u8, mode, "wake");
    return ctx.getEnv("KUBERNETES_SERVICE_HOST") != null;
}

fn cmdAsk(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("ask", "--run\n" ++ step_spec ++ "<id>\n<text>\n", argv);
    const pid = p.positionals[0].?;
    const hooks = stepHooks(ctx, p.args, true);

    var plan_res = try intake_io.intakeRequirement(ctx.store, pid, p.positionals[1].?, null, hooks.sandbox_policy);
    defer plan_res.deinit(ctx.gpa);

    try ctx.out.print("Kobo Planner ({s}) decomposed requirement into {d} ticket(s) ({d} external holdout(s) locked):\nRationale: {s}\n", .{
        plan_res.winner_profile, plan_res.created_ticket_ids.items.len, plan_res.holdouts_locked, plan_res.rationale,
    });
    for (plan_res.created_ticket_ids.items) |tid| {
        const t = ctx.store.ledger.findTicket(tid).?;
        try ctx.out.print("  + {s} [{s}] P{d}: {s}\n", .{ t.id, @tagName(t.kind), t.priority, t.title });
    }
    if (plan_res.plan_gate_id) |g| try ctx.out.print("Plan waits for approval: kobo gate resolve {s} approve|reject \"<note>\"\n", .{g});
    if (p.args.run == 0) return;

    const sum = try pool.runParallelPool(ctx.store, .{
        .project_filter = pid,
        .concurrency = p.args.concurrency orelse 3,
        .max_steps_per_ticket = p.args.@"max-steps" orelse 15,
        .hooks = hooks,
    }, ctx.out);
    try ctx.out.print("Pool finished: workers={d} tickets={d} steps={d} live={d} waiting_human={d}\n", .{
        sum.workers_spawned, sum.tickets_processed, sum.steps_executed, sum.tickets_live, sum.tickets_waiting_human,
    });
}

fn cmdTicket(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "ticket", .{.{ "create", cmdTicketCreate }}, argv);
}

fn cmdTicketCreate(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("ticket create", "--brief <text>\n--kind <kind>\n--priority <0-3>\n--budget <cents>\n<id>\n<text>\n", argv);
    const req: commands.CreateTicketReq = .{ .project_id = p.positionals[0].?, .title = p.positionals[1].?, .brief = p.args.brief orelse "", .kind = @tagName(p.args.kind orelse .feature), .priority = p.args.priority orelse 2, .budget_cents = p.args.budget };
    const id = try platform_ops.applyTyped(ctx.store, commands.createTicket, req);
    const t = ctx.store.ledger.findTicketConst(id).?;
    try ctx.out.print("Created ticket {s} [{t}] stage={t}\n", .{ t.id, t.kind, t.stage });
}

fn cmdTick(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("tick", step_spec ++ "<id>...\n", argv);
    const hooks = stepHooks(ctx, p.args, false);
    const ids = p.positionals[0];
    const tid = if (ids.len > 0) ids[0] else blk: {
        const next = blueprint.pickNextRunnable(&ctx.store.ledger, p.args.project) orelse {
            try ctx.out.writeAll("No runnable tickets.\n");
            return;
        };
        break :blk next.id;
    };
    const res = try driver.tickTicket(ctx.store, tid, hooks);
    try ctx.out.print("[step 1] {s}: {s} -> {s} ({s})\n", .{ res.ticket_id, @tagName(res.previous_stage), @tagName(res.new_stage), res.note });
}

fn cmdRun(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("run", step_spec, argv);
    const hooks = stepHooks(ctx, p.args, true);
    const sum = try pool.runParallelPool(ctx.store, .{
        .project_filter = p.args.project,
        .concurrency = p.args.concurrency orelse 3,
        .max_steps_per_ticket = p.args.@"max-steps" orelse 15,
        .hooks = hooks,
    }, ctx.out);
    try ctx.out.print("Pool finished: workers={d} tickets={d} steps={d} live={d} waiting_human={d}\n", .{
        sum.workers_spawned, sum.tickets_processed, sum.steps_executed, sum.tickets_live, sum.tickets_waiting_human,
    });
}

const loop_spec =
    \\--once
    \\--max-cycles <n>
    \\--ci-sync
    \\--issue-sync
    \\--audit
    \\--propose
    \\--self-upgrade
    \\--repo <owner/repo>
    \\--label <text>
    \\
;

fn cmdLoop(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("loop", loop_spec ++ step_spec, argv);
    const hooks = stepHooks(ctx, p.args, true);
    const max_cycles: u32 = if (p.args.once != 0) 1 else p.args.@"max-cycles" orelse 1;

    for (0..max_cycles) |cycle| {
        try ctx.out.print("=== Kobo Autonomous Loop [cycle {d}/{d}] ===\n", .{ cycle + 1, max_cycles });
        var cycle_arena: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer cycle_arena.deinit();
        ctx.store.syncClock();
        const orphaned = try ctx.store.runs.sweepOrphans(ctx.store.ledger.clock_unix);
        if (orphaned > 0) try ctx.out.print("  runs: closed {d} orphaned run(s)\n", .{orphaned});
        // Kobo's own repo (--repo, default: this checkout) syncs into --project; ventures into their own.
        const home = p.args.project orelse "META";
        var ci: repo_sync_io.CiTotals = .{};
        const ij = try platform_ops.runIntakeJobs(ctx.store, hooks.sandbox_policy);
        if (ij.done + ij.failed + ij.waiting > 0) try ctx.out.print("  intake: done={d} failed={d} waiting_for_agent={d}\n", .{ ij.done, ij.failed, ij.waiting });
        if (p.args.@"ci-sync" != 0 or p.args.@"issue-sync" != 0) _ = try venture_io.backfillRepoSlugs(ctx.store);
        if (p.args.@"ci-sync" != 0) {
            _ = venture_io.pullVentures(ctx.store);
            const released = venture_io.mergeReleasePrs(ctx.store);
            if (released > 0) try ctx.out.print("  release: merged {d} release PR(s)\n", .{released});
            const pr = try venture_io.syncPromotions(ctx.store);
            if (pr.paper_moved + pr.gates_opened + pr.prs_opened + pr.failed > 0) try ctx.out.print("  promote: paper_moved={d} gates_opened={d} live_prs={d} failed={d}\n", .{ pr.paper_moved, pr.gates_opened, pr.prs_opened, pr.failed });
            ci = try repo_sync_io.syncAllCi(ctx.store, cycle_arena.allocator(), home, p.args.repo);
            try ctx.out.print("  ci-sync: repos={d} repo_failures={d} checked={d} failures={d} incidents_opened={d} resolved={d} main_red={} outage={}\n", .{ ci.repos, ci.repo_failures, ci.sum.runs_checked, ci.sum.failures_detected, ci.sum.incidents_opened, ci.sum.incidents_resolved, ci.sum.main_ci_red, ci.sum.ci_outage });
        }
        if (p.args.@"issue-sync" != 0) {
            const iss = try repo_sync_io.syncAllIssues(ctx.store, home, p.args.repo, p.args.label orelse "kobo:auto");
            try ctx.out.print("  issue-sync: repos={d} repo_failures={d} scanned={d} created={d} dupes={d} untrusted={d}\n", .{ iss.repos, iss.repo_failures, iss.issues.issues_scanned, iss.issues.tickets_created, iss.issues.duplicates_skipped, iss.issues.untrusted_skipped });
            const fb = iss.feedback;
            try ctx.out.print("  feedback: comments={d} commands={d} notes={d} untrusted={d}\n", .{ fb.comments_seen, fb.commands_applied, fb.notes_added, fb.untrusted_skipped });
        }
        // The pool skips only the stages whose agent group is cooling down; verify/holdout/release keep moving.
        try reportUnavailableAgents(ctx);
        const sum = try pool.runParallelPool(ctx.store, .{ .project_filter = p.args.project, .concurrency = p.args.concurrency orelse 3, .max_steps_per_ticket = p.args.@"max-steps" orelse 15, .hooks = hooks }, ctx.out);
        try ctx.out.print("  pool: tickets={d} live={d} waiting_human={d}\n", .{ sum.tickets_processed, sum.tickets_live, sum.tickets_waiting_human });
        const pruned = try sandbox_mod.pruneTerminal(ctx.gpa, ctx.io, ctx.state_dir, ctx.store.ledger.tickets.items);
        if (pruned > 0) try ctx.out.print("  gc: pruned {d} sandbox(es) or parked build caches\n", .{pruned});
        if (p.args.@"ci-sync" != 0 and hooks.sandbox_policy.backend == .k8s) {
            const orphans = try k8s_gc.deleteOrphanPods(ctx.store, hooks.sandbox_policy.k8s_namespace);
            if (orphans > 0) try ctx.out.print("  gc: deleted {d} orphaned sandbox pod(s)\n", .{orphans});
        }
        if (p.args.@"issue-sync" != 0) {
            const lc = try repo_sync_io.syncAllIssueLifecycle(ctx.store, home, p.args.repo);
            if (lc.updated + lc.failed > 0) try ctx.out.print("  issues: labels updated={d} failed={d}\n", .{ lc.updated, lc.failed });
        }
        if (p.args.@"ci-sync" != 0) try notifyFounder(ctx, ci); // coordinator only: workers never notify
        if (p.args.@"ci-sync" != 0) if (try housekeeping.sweepIfDue(&ctx.store.db, ctx.store.ledger.clock_unix)) |sw| {
            try ctx.out.print("  retention: swept events={d} usage={d} audits={d}\n", .{ sw.events, sw.usage, sw.audits });
        };

        if (p.args.audit != 0 and lifecycle.auditDue(ctx.store, 20 * 3600)) {
            var rep = if (p.args.@"issue-sync" != 0 or p.args.propose != 0)
                try lifecycle.runNightlyAuditWithProposals(ctx.store, p.args.repo)
            else
                try lifecycle.runNightlyAudit(ctx.store);
            defer rep.deinit(ctx.gpa);
            try ctx.out.print("  audit: events={d} graduation_candidates={d} proposals_filed={d} report={s}\n", .{ rep.total_events, rep.graduation_candidates, rep.proposals_filed, rep.report_id });
        }
        ctx.store.syncClock();
        try housekeeping.recordLoopCycle(&ctx.store.db, ctx.store.ledger.clock_unix); // `/metrics` loop age
        if (p.args.@"self-upgrade" != 0 and !ci.sum.main_ci_red and !ci.sum.ci_outage) {
            const head = try runner.gitHeadSha(ctx.gpa, ctx.io, ".");
            defer ctx.gpa.free(head);
            var up = try lifecycle.runSelfUpgrade(ctx.gpa, ctx.io, .{ .state = &ctx.store.state, .state_dir = ctx.state_dir, .log = ctx.store.runs, .candidate_sha = head });
            defer up.deinit(ctx.gpa);
            try ctx.out.print("  self-upgrade: promoted={} rolled_back={} frozen={} ({s})\n", .{ up.promoted, up.rolled_back, up.frozen, up.note });
            if (up.frozen) break;
        }
    }
}

/// Founder notifications, on when `KOBO_NOTIFY_URL` is set (see deploy/README.md). Best-effort.
fn notifyFounder(ctx: *Context, ci: repo_sync_io.CiTotals) !void {
    const cfg = notify_io.configFrom(ctx.getEnv("KOBO_NOTIFY_URL"), ctx.getEnv("KOBO_NOTIFY_KIND"), ctx.getEnv("KOBO_TELEGRAM_CHAT_ID")) orelse return;
    const n = notify_io.run(ctx.store, cfg, .{ .checked = ci.checked, .red = ci.red });
    if (n.sent + n.failed > 0) try ctx.out.print("  notify: sent={d} failed={d}\n", .{ n.sent, n.failed });
}

/// Skips the pool (no ticket churn, no budget burn) while every implement agent is out of quota/auth.
fn reportUnavailableAgents(ctx: *Context) !void {
    var gw = try gateway_mod.Gateway.init(ctx.gpa, ctx.io, ctx.state_dir, &ctx.store.state);
    defer gw.deinit();
    const summary = gw.unavailableSummaryAlloc(ctx.gpa, "implement") catch |err| switch (err) {
        error.GroupNotFound => return,
        else => |e| return e,
    };
    defer ctx.gpa.free(summary);
    if (summary.len == 0) return;
    try ctx.out.print("  agents: all implement agents unavailable (quota/auth/missing):{s}\n", .{summary});
}

fn cmdSelfUpgrade(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("self-upgrade", "--run\n--unfreeze\n--canary-cmd <cmd>\n", argv);
    if (p.args.unfreeze != 0) {
        try lifecycle.unfreezeUpgradeState(ctx.gpa, &ctx.store.state);
        return ctx.out.writeAll("Unfroze Kobo self-evolution state (consecutive_failures reset to 0).\n");
    }
    if (p.args.run != 0) {
        var up = try lifecycle.runSelfUpgrade(ctx.gpa, ctx.io, .{ .state = &ctx.store.state, .state_dir = ctx.state_dir, .log = ctx.store.runs, .canary_cmd = p.args.@"canary-cmd" orelse "./holdout/verify.sh" });
        defer up.deinit(ctx.gpa);
        return ctx.out.print("Self-upgrade: promoted={} rolled_back={} frozen={}\n  live: {s}\n  prev: {s}\n  note: {s}\n", .{
            up.promoted, up.rolled_back, up.frozen, up.live_binary_path, up.prev_binary_path, up.note,
        });
    }
    var owned = try lifecycle.loadUpgradeState(ctx.gpa, &ctx.store.state);
    defer owned.deinit();
    const st = owned.state;
    try ctx.out.print("Kobo Self-Upgrade Status (state={s})\n  frozen: {} | consecutive_failures: {d}/{d}\n  succeeded: {d} | rolled_back: {d} | last_good_sha: {s}\n", .{
        ctx.state_dir, st.frozen, st.consecutive_failures, self_upgrade.max_consecutive_failures, st.upgrades_succeeded, st.upgrades_rolled_back, st.last_good_sha,
    });
}

fn cmdDaemon(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("daemon", "--interval <n>\n--out <path>\n", argv);
    const cwd_abs = try std.process.currentPathAlloc(ctx.io, ctx.gpa);
    defer ctx.gpa.free(cwd_abs);
    const bin_abs = try std.fmt.allocPrint(ctx.gpa, "{s}/zig-out/bin/kobo", .{cwd_abs});
    defer ctx.gpa.free(bin_abs);
    const state_abs = if (std.fs.path.isAbsolute(ctx.state_dir)) try ctx.gpa.dupe(u8, ctx.state_dir) else try std.fmt.allocPrint(ctx.gpa, "{s}/{s}", .{ cwd_abs, ctx.state_dir });
    defer ctx.gpa.free(state_abs);
    const plist = try self_upgrade.renderLaunchdPlist(ctx.gpa, bin_abs, cwd_abs, state_abs, ctx.getEnv("HOME") orelse "/tmp", p.args.interval orelse 300);
    defer ctx.gpa.free(plist);
    if (p.args.out) |out_path| {
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out_path, .data = plist });
        return ctx.out.print("Wrote macOS launchd plist to {s}\n", .{out_path});
    }
    try ctx.out.writeAll(plist);
}

fn cmdResearch(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("research", "<id>\n<id>\n<text>\n<cmd>\n", argv);
    const adr_dir = try std.fmt.allocPrint(ctx.gpa, "{s}/adrs", .{ctx.state_dir});
    defer ctx.gpa.free(adr_dir);
    const res = try driver.executeResearch(ctx.store, .{ .project_id = p.positionals[0].?, .ticket_id = p.positionals[1].?, .question = p.positionals[2].?, .hypothesis = "Empirical PoC verifies solution", .poc_cmd = p.positionals[3].?, .adr_dir = adr_dir });
    try ctx.out.print("Research {s} passed={} adr={s}\n", .{ res.record_id, res.poc_passed, res.adr_path });
}

fn cmdOps(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "ops", .{.{ "ingest", cmdOpsIngest }}, argv);
}

fn cmdOpsIngest(ctx: *Context, argv: []const []const u8) !void {
    const p = (try ctx.parse("ops ingest", "<id>\n<text>\n<text>\n<p0|p1|p2>\n<text>\n", argv)).positionals;
    const res = try driver.ingestAlert(ctx.store, .{ .project_id = p[0].?, .fingerprint = p[1].?, .release_sha = p[2].?, .severity = p[3].?, .summary = p[4].? });
    try ctx.out.print("Incident {s} dedup={} rolled_back={} ticket={s} occurrences={d}\n", .{ res.incident_id, res.deduplicated, res.rolled_back, res.ticket_id, res.occurrences });
}

fn cmdAudit(ctx: *Context, argv: []const []const u8) !void {
    _ = try ctx.parse("audit", "", argv);
    var rep = try lifecycle.runNightlyAudit(ctx.store);
    defer rep.deinit(ctx.gpa);
    try ctx.out.print("Nightly Audit complete: scanned={d} graduation_candidates={d} report={s}\n", .{ rep.total_events, rep.graduation_candidates, rep.report_id });
    for (rep.patterns) |p| {
        if (p.count == 0) continue;
        try ctx.out.print("  [{s}] {s} ({d}x) -> {s}\n", .{ if (p.count >= audit_mod.graduation_threshold) "GRADUATE" else "WATCH", p.event_kind, p.count, p.remediation });
    }
}

fn cmdCi(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "ci", .{.{ "sync", cmdCiSync }}, argv);
}

fn cmdCiSync(ctx: *Context, argv: []const []const u8) !void {
    const a = (try ctx.parse("ci sync", "--project <id>\n--repo <owner/repo>\n", argv)).args;
    const sum = try lifecycle.syncGitHubCi(ctx.store, a.project orelse "META", a.repo, null);
    try ctx.out.print("GitHub CI sync: checked={d} failures={d} incidents_opened={d} resolved={d} main_red={} outage={}\n", .{ sum.runs_checked, sum.failures_detected, sum.incidents_opened, sum.incidents_resolved, sum.main_ci_red, sum.ci_outage });
}

fn cmdIssue(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "issue", .{.{ "sync", cmdIssueSync }}, argv);
}

fn cmdIssueSync(ctx: *Context, argv: []const []const u8) !void {
    const a = (try ctx.parse("issue sync", "--project <id>\n--repo <owner/repo>\n--label <text>\n", argv)).args;
    const sum = try github_io.syncGitHubIssues(ctx.store, a.project orelse "META", a.repo, a.label orelse "kobo:auto", null);
    try ctx.out.print("GitHub Issue sync: scanned={d} created={d} duplicates_skipped={d} untrusted={d}\n", .{ sum.issues_scanned, sum.tickets_created, sum.duplicates_skipped, sum.untrusted_skipped });
}

fn cmdPr(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "pr", .{.{ "publish", cmdPrPublish }}, argv);
}

fn cmdPrPublish(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("pr publish", "--repo <owner/repo>\n--base <text>\n--no-watch\n--no-merge\n<id>\n", argv);
    const tid = p.positionals[0].?;
    var res = try github_io.publishTicketPr(ctx.store, tid, .{
        .repo_slug = p.args.repo,
        .base_branch = p.args.base orelse "main",
        .watch_ci = p.args.@"no-watch" == 0,
        .auto_merge = p.args.@"no-merge" == 0,
    });
    defer res.deinit(ctx.gpa);
    try ctx.out.print("PR publish ({s}): pushed={} pr={} ci_green={} merged={}\n  url:  {s}\n  sha:  {s}\n  note: {s}\n", .{
        tid, res.pushed, res.pr_ready, res.ci_green, res.merged, res.pr_url, res.head_sha, res.note,
    });
}

fn cmdTelemetry(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "telemetry", .{ .{ "snapshot", cmdTelemetrySnapshot }, .{ "push", cmdTelemetryPush } }, argv);
}

fn cmdTelemetrySnapshot(ctx: *Context, argv: []const []const u8) !void {
    const a = (try ctx.parse("telemetry snapshot", "--node <text>\n", argv)).args;
    const j = try telemetry_mod.buildTelemetryJsonAlloc(ctx.store, a.node orelse ctx.store.node_name);
    defer ctx.gpa.free(j);
    try ctx.out.writeAll(j);
}

fn cmdTelemetryPush(ctx: *Context, argv: []const []const u8) !void {
    const a = (try ctx.parse("telemetry push", "--endpoint <url>\n--node <text>\n--token <text>\n", argv)).args;
    const ep = a.endpoint orelse ctx.getEnv("KOBO_TELEMETRY_URL") orelse {
        try ctx.out.writeAll("telemetry push needs --endpoint <url> or KOBO_TELEMETRY_URL\n");
        return error.Usage;
    };
    const node = a.node orelse ctx.store.node_name;
    const ok = try telemetry_mod.pushTelemetry(ctx.store, ep, a.token orelse ctx.getEnv("KOBO_TELEMETRY_TOKEN"), node);
    try ctx.out.print("Telemetry push ({s} -> {s}): ok={}\n", .{ node, ep, ok });
}

fn cmdGate(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "gate", .{ .{ "list", cmdGateList }, .{ "resolve", cmdGateResolve } }, argv);
}

fn cmdGateList(ctx: *Context, argv: []const []const u8) !void {
    _ = try ctx.parse("gate list", "", argv);
    for (ctx.store.ledger.gates.items) |g| try ctx.out.print("{s} [{t}] ({t}) {s}/{s}: {s}\n", .{ g.id, g.status, g.category, g.project_id, g.ticket_id, g.prompt });
}

fn cmdGateResolve(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("gate resolve", "--budget <cents>\n<id>\n<approve|reject>\n<text>\n", argv);
    const req: commands.ResolveGateReq = .{ .gate_id = p.positionals[0].?, .approve = p.positionals[1].? == .approve, .note = p.positionals[2].?, .extra_budget_cents = p.args.budget orelse 0 };
    const id = try platform_ops.applyTyped(ctx.store, commands.resolveGate, req);
    try ctx.out.print("Resolved {s} -> {t}\n", .{ id, ctx.store.ledger.findGate(id).?.status });
}

fn cmdStatus(ctx: *Context, argv: []const []const u8) !void {
    if ((try ctx.parse("status", "--json\n", argv)).args.json != 0) {
        const j = try ctx.store.ledger.serializeJsonAlloc(ctx.gpa);
        defer ctx.gpa.free(j);
        try ctx.out.writeAll(j);
        return ctx.out.writeByte('\n');
    }
    try ctx.out.print("Kobo Status (state={s})\nProjects ({d}):\n", .{ ctx.state_dir, ctx.store.ledger.projects.items.len });
    for (ctx.store.ledger.projects.items) |p| try ctx.out.print("  - {s}: {s} | active={s} | prev={s} | budget={d}/{d}c\n", .{ p.id, p.name, p.active_sha, p.previous_good_sha, p.spent_cents, p.budget_cents });
    try ctx.out.print("Tickets ({d}):\n", .{ctx.store.ledger.tickets.items.len});
    for (ctx.store.ledger.tickets.items) |t| try ctx.out.print("  - {s} [{s}] P{d} {s}: {s}\n", .{ t.id, @tagName(t.stage), t.priority, @tagName(t.kind), t.title });
}

fn cmdDb(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "db", .{ .{ "stats", cmdDbStats }, .{ "backup", cmdDbBackup }, .{ "copy-to", cmdDbCopyTo } }, argv);
}

fn cmdDbStats(ctx: *Context, argv: []const []const u8) !void {
    _ = try ctx.parse("db stats", "", argv);
    const s = try ctx.store.statsAlloc(ctx.gpa);
    defer ctx.gpa.free(s);
    try ctx.out.print("{s}\n", .{s});
}

fn cmdDbBackup(ctx: *Context, argv: []const []const u8) !void {
    const dest = (try ctx.parse("db backup", "<path>\n", argv)).positionals[0].?;
    try ctx.store.backupTo(dest);
    try ctx.out.print("Backed up kobo.db to {s}\n", .{dest});
}

fn cmdDbCopyTo(ctx: *Context, argv: []const []const u8) !void {
    const url = (try ctx.parse("db copy-to", "<url>\n", argv)).positionals[0].?;
    var dst = try store_mod.Store.initWith(ctx.gpa, ctx.io, ctx.state_dir, url);
    defer dst.deinit();
    const rows = try store_copy.copyAll(&ctx.store.db, &dst.db);
    try ctx.out.print("Copied {d} rows; set KOBO_DATABASE_URL to use the new database\n", .{rows});
}

fn cmdGateway(ctx: *Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "gateway", .{ .{ "status", cmdGatewayStatus }, .{ "dispatch", cmdGatewayDispatch } }, argv);
}

fn cmdGatewayStatus(ctx: *Context, argv: []const []const u8) !void {
    const a = (try ctx.parse("gateway status", "--json\n", argv)).args;
    var gw = try gateway_mod.Gateway.init(ctx.gpa, ctx.io, ctx.state_dir, &ctx.store.state);
    defer gw.deinit();
    if (a.json == 0) return ctx.out.print("Unified Agent Gateway: profiles={d} groups={d}\n", .{ gw.profiles.items.len, gw.groups.items.len });
    const j = try gw.serializeJsonAlloc(ctx.gpa);
    defer ctx.gpa.free(j);
    try ctx.out.print("{s}\n", .{j});
}

fn cmdGatewayDispatch(ctx: *Context, argv: []const []const u8) !void {
    const p = try ctx.parse("gateway dispatch", "--cwd <path>\n<id>\n<text>\n", argv);
    var gw = try gateway_mod.Gateway.init(ctx.gpa, ctx.io, ctx.state_dir, &ctx.store.state);
    defer gw.deinit();
    const run_id = try std.fmt.allocPrint(ctx.arena, "gw-cli-{d}", .{ctx.store.ledger.next_seq});
    var res = try gw.dispatch(ctx.store.runs, p.positionals[0].?, p.args.cwd orelse ".", p.positionals[1].?, run_id);
    defer res.deinit(ctx.gpa);
    try ctx.out.print("Dispatched group={s} winner={s} passed={}\n{s}\n", .{ res.group, res.selected_profile_id, res.outcome.passed, res.outcome.stdout });
}

fn cmdServe(ctx: *Context, argv: []const []const u8) !void {
    const a = (try ctx.parse("serve", "--host <host>\n--port <port>\n", argv)).args;
    ctx.store.state.wake_only = loopWakeOnly(ctx);
    if (ctx.getEnv("KUBERNETES_SERVICE_HOST") != null) {
        const policy = (sandbox_mod.SandboxPolicy{ .backend = .k8s }).withK8sEnv(ctx.env);
        ctx.store.state.agent_secrets_namespace = policy.k8s_namespace;
        ctx.store.state.agent_homes_root = policy.k8s_pvc_root;
    }
    try ctx.out.print("loop trigger mode: {s}\n", .{if (ctx.store.state.wake_only) "wake request (workers poll)" else "local background cycle"});
    try ctx.out.flush();
    try http_server.serve(ctx.store, a.host orelse "127.0.0.1", a.port orelse 8787, ctx.getEnv("FACTORY_API_TOKEN"));
}

fn cmdMcp(ctx: *Context, argv: []const []const u8) !void {
    _ = try ctx.parse("mcp", "", argv);
    try ctx.out.flush();
    try mcp.serveStdio(ctx.store);
}

/// Flags of every command that runs ticket steps; read by `stepHooks`.
const step_spec =
    \\--project <id>
    \\--max-steps <n>
    \\--concurrency <n>
    \\--worktree
    \\--sandbox <auto|docker|k8s|seatbelt|none>
    \\--impl-cmd <cmd>
    \\--verify-cmd <cmd>
    \\--review-cmd <cmd>
    \\--holdout-cmd <cmd>
    \\--research-cmd <cmd>
    \\--release-cmd <cmd>
    \\
;

/// `a`: the parsed flags of a spec that includes `step_spec`.
fn stepHooks(ctx: *const Context, a: anytype, default_sandbox_auto: bool) driver.StepHooks {
    const worktree = a.worktree != 0;
    const default: sandbox_mod.SandboxBackend = if (default_sandbox_auto and !worktree) .auto else .none;
    const from_env = if (ctx.getEnv("KOBO_SANDBOX")) |sb| sandbox_mod.backendFromString(sb) else null;
    return .{
        .implement_cmd = a.@"impl-cmd",
        .verify_cmd = a.@"verify-cmd",
        .review_cmd = a.@"review-cmd",
        .holdout_cmd = a.@"holdout-cmd",
        .research_poc_cmd = a.@"research-cmd",
        .release_cmd = a.@"release-cmd",
        .use_worktree = worktree,
        .sandbox_policy = (sandbox_mod.SandboxPolicy{
            .backend = a.sandbox orelse from_env orelse default,
            .home_dir = ctx.getEnv("HOME") orelse "/tmp",
        }).withK8sEnv(ctx.env),
    };
}

fn printUsage(out: *Io.Writer) !void {
    try out.writeAll(
        \\Kobo (工房) — Zig 0.16 Sans-I/O Self-Bootstrapping Software Factory (rararulab/kobo)
        \\
        \\Usage: kobo [--state-dir <path>] <command> [args]   (alias: factory)
        \\
        \\Commands (kobo <command> --help lists every flag):
        \\  init | bootstrap | status [--json] | sandbox [gc-pods] | wake check|request
        \\  spawn <id> <name> <dir> [--stack zig|rust|go|typescript]
        \\  project register <id> <name> <repo> [...]
        \\  ask <pid> "<req>" [--run] | ticket create ... | tick | run
        \\  db stats | backup <dest.db> | copy-to <url>
        \\  loop [--once] [--ci-sync] [--issue-sync] [--audit] [--self-upgrade]
        \\  issue sync [--label kobo:auto] | pr publish <tid> [--no-merge]
        \\  remote status|bootstrap|exec <host> [...]
        \\  self-upgrade [--run|--unfreeze] | daemon [--interval 300] [--out plist]
        \\  holdout list|add ... | audit | ci sync [--repo o/r] | ops ingest ... | gate list|resolve
        \\  gateway status|dispatch | agent status [--json] [--save] | agent login <profile_id>
        \\  serve [--host] [--port] | mcp
        \\
    );
}
