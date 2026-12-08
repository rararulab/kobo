const std = @import("std");
const build_info = @import("build_info");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const blueprint = @import("../engine/blueprint.zig");
const audit_mod = @import("../engine/audit.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const store_mod = @import("../runtime/store.zig");
const store_copy = @import("../runtime/store_copy.zig");
const gateway_mod = @import("../runtime/gateway.zig");
const sandbox_mod = @import("../runtime/sandbox.zig");
const github_io = @import("../runtime/github_io.zig");
const remote_mod = @import("../runtime/remote.zig");
const telemetry_mod = @import("../runtime/telemetry.zig");
const driver = @import("../runtime/driver.zig");
const lifecycle = @import("../runtime/lifecycle.zig");
const runner = @import("../runtime/runner.zig");
const platform_ops = @import("../runtime/platform_ops.zig");
const pool = @import("../runtime/pool.zig");
const http_server = @import("http_server.zig");
const mcp = @import("mcp.zig");
const args_mod = @import("args.zig");
const cli_project = @import("cli_project.zig");
const cli_holdout = @import("cli_holdout.zig");
const venture_io = @import("../runtime/venture_io.zig");
const notify_io = @import("../runtime/notify_io.zig");
const repo_sync_io = @import("../runtime/repo_sync_io.zig");
const store_side = @import("../runtime/store_side.zig");
const k8s_gc = @import("../runtime/k8s_gc.zig");

pub const Context = struct {
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    store: *store_mod.Store,
    env: ?*const std.process.Environ.Map = null,
    out: *Io.Writer,

    fn getEnv(self: *const Context, key: []const u8) ?[]const u8 {
        const m = self.env orelse return null;
        return m.get(key);
    }
};

const CommandFn = *const fn (ctx: *Context, argv: args_mod.ArgView) anyerror!void;

const command_table = std.StaticStringMap(CommandFn).initComptime(.{
    .{ "init", cmdInit },
    .{ "bootstrap", cmdBootstrap },
    .{ "spawn", cli_project.cmdSpawn },
    .{ "project", cli_project.cmdProject },
    .{ "sandbox", cmdSandbox },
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
    .{ "remote", cmdRemote },
    .{ "telemetry", cmdTelemetry },
    .{ "gate", cmdGate },
    .{ "status", cmdStatus },
    .{ "gateway", cmdGateway },
    .{ "db", cmdDb },
    .{ "serve", cmdServe },
    .{ "mcp", cmdMcp },
});

pub fn execute(gpa: Allocator, io: Io, raw_args: []const []const u8, out: *Io.Writer) !void {
    return executeWithEnv(gpa, io, raw_args, null, out);
}

pub fn executeWithEnv(gpa: Allocator, io: Io, raw_args: []const []const u8, env: ?*const std.process.Environ.Map, out: *Io.Writer) !void {
    const state_dir = extractGlobalStateDir(raw_args);
    var filtered: std.ArrayList([]const u8) = .empty;
    defer filtered.deinit(gpa);

    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        if (std.mem.eql(u8, raw_args[i], "--state-dir") and i + 1 < raw_args.len) {
            i += 1;
            continue;
        }
        try filtered.append(gpa, raw_args[i]);
    }

    const argv = filtered.items;
    if (argv.len == 0 or std.mem.eql(u8, argv[0], "help") or std.mem.eql(u8, argv[0], "--help")) {
        try printUsage(out);
        return;
    }
    if (argv.len > 0 and (std.mem.eql(u8, argv[0], "version") or std.mem.eql(u8, argv[0], "--version"))) {
        return out.print("kobo {s} ({s})\n", .{ build_info.version, build_info.git_sha });
    }

    // Polled every few seconds by every pod (deploy/entrypoint.sh): opens no ledger.
    if (std.mem.eql(u8, argv[0], "wake")) return cmdWake(gpa, io, state_dir, env, args_mod.ArgView.init(argv[1..]), out);
    const handler = command_table.get(argv[0]) orelse {
        try out.print("Unknown command: {s}\n", .{argv[0]});
        try printUsage(out);
        return;
    };

    var store = try store_mod.Store.initWith(gpa, io, state_dir, if (env) |m| m.get("KOBO_DATABASE_URL") else null);
    defer store.deinit();
    if (env) |m| store.node_name = m.get("KOBO_NODE_NAME") orelse store.node_name;
    store.runs.node = store.node_name;

    var ctx: Context = .{ .gpa = gpa, .io = io, .state_dir = state_dir, .store = &store, .env = env, .out = out };
    try handler(&ctx, args_mod.ArgView.init(argv[1..]));
}

fn extractGlobalStateDir(raw_args: []const []const u8) []const u8 {
    var i: usize = 1;
    while (i + 1 < raw_args.len) : (i += 1) {
        if (std.mem.eql(u8, raw_args[i], "--state-dir")) return raw_args[i + 1];
    }
    return ".factory";
}

fn cmdInit(ctx: *Context, _: args_mod.ArgView) !void {
    try ctx.store.save();
    try ctx.out.print("Initialized Kobo ledger at {s}\n", .{ctx.state_dir});
}

fn cmdBootstrap(ctx: *Context, _: args_mod.ArgView) !void {
    try lifecycle.runSelfBootstrap(ctx.store, ctx.out);
}

/// `wake request` asks idle loop processes for a cycle now; `wake check` prints "wake" (and clears
/// the request) or "idle". Only the side connection: no ledger load, no schema work.
fn cmdWake(gpa: Allocator, io: Io, state_dir: []const u8, env: ?*const std.process.Environ.Map, argv: args_mod.ArgView, out: *Io.Writer) !void {
    const sub = if (argv.items.len > 0) argv.items[0] else "";
    const check = std.mem.eql(u8, sub, "check");
    if (!check and !std.mem.eql(u8, sub, "request")) return out.writeAll("Usage: kobo wake check | request\n");
    try Io.Dir.cwd().createDirPath(io, state_dir);
    const db_path = try std.fmt.allocPrintSentinel(gpa, "{s}/kobo.db", .{state_dir}, 0);
    defer gpa.free(db_path);
    const side = try store_side.Side.open(gpa, io, db_path, if (env) |m| m.get("KOBO_DATABASE_URL") else null);
    defer side.close();
    var state = side.state;
    if (!check) {
        try state.requestWake("cli");
        return out.writeAll("wake requested\n");
    }
    return out.writeAll(if (try state.takeWake()) "wake\n" else "idle\n");
}

/// The API only records wake requests under Kubernetes, or with `KOBO_LOOP_MODE=wake`
/// (`KOBO_LOOP_MODE=spawn` forces the local background cycle).
fn loopWakeOnly(ctx: *const Context) bool {
    if (ctx.getEnv("KOBO_LOOP_MODE")) |mode| return std.mem.eql(u8, mode, "wake");
    return ctx.getEnv("KUBERNETES_SERVICE_HOST") != null;
}

fn cmdSandbox(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len > 0 and std.mem.eql(u8, argv.items[0], "gc-pods")) {
        const policy = (sandbox_mod.SandboxPolicy{ .backend = .k8s }).withK8sEnv(ctx.env);
        const n = try k8s_gc.deleteOrphanPods(ctx.store, policy.k8s_namespace);
        return ctx.out.print("sandbox gc-pods: deleted {d} orphaned pod(s)\n", .{n});
    }
    const resolved = sandbox_mod.resolveBackend(ctx.gpa, ctx.io, .auto);
    try ctx.out.print("Kobo Sandbox Status\n  Auto-resolved backend: {s}\n  Supported backends:    auto | docker | k8s | seatbelt | ssh | none\n", .{@tagName(resolved)});
}

fn cmdAsk(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 2) return ctx.out.writeAll("Usage: kobo ask <project_id> \"<requirement>\" [--run] [--concurrency <n>] [--sandbox <backend>]\n");
    const pid = argv.items[0];
    const flags = args_mod.ArgView.init(argv.items[2..]);

    var plan_res = try driver.intakeRequirement(ctx.store, pid, argv.items[1], null);
    defer plan_res.deinit(ctx.gpa);

    try ctx.out.print("Kobo Planner ({s}) decomposed requirement into {d} ticket(s) ({d} external holdout(s) locked):\nRationale: {s}\n", .{
        plan_res.winner_profile, plan_res.created_ticket_ids.items.len, plan_res.holdouts_locked, plan_res.rationale,
    });
    for (plan_res.created_ticket_ids.items) |tid| {
        const t = ctx.store.ledger.findTicket(tid).?;
        try ctx.out.print("  + {s} [{s}] P{d}: {s}\n", .{ t.id, @tagName(t.kind), t.priority, t.title });
    }
    if (!flags.has("--run")) return;

    const hooks = parseStepHooks(ctx, flags, true);
    const sum = try pool.runParallelPool(ctx.store, .{
        .project_filter = pid,
        .concurrency = flags.intOr(usize, "--concurrency", 3),
        .max_steps_per_ticket = flags.intOr(usize, "--max-steps", 15),
        .hooks = hooks,
    }, ctx.out);
    try ctx.out.print("Pool finished: workers={d} tickets={d} steps={d} live={d} waiting_human={d}\n", .{
        sum.workers_spawned, sum.tickets_processed, sum.steps_executed, sum.tickets_live, sum.tickets_waiting_human,
    });
}

fn cmdTicket(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 3 or !std.mem.eql(u8, argv.items[0], "create")) {
        return ctx.out.writeAll("Usage: kobo ticket create <project_id> <title> [--brief <text>] [--kind <kind>] [--priority <0-3>] [--budget <cents>]\n");
    }
    const flags = args_mod.ArgView.init(argv.items[3..]);
    const kind = model.ticketKindFromString(flags.strOr("--kind", "feature")) orelse .feature;
    const t = try ctx.store.ledger.createTicket(argv.items[1], argv.items[2], flags.strOr("--brief", argv.items[2]), kind, flags.intOr(u8, "--priority", 2), flags.int(u64, "--budget"));
    try ctx.store.save();
    try ctx.out.print("Created ticket {s} [{s}] stage={s}\n", .{ t.id, @tagName(t.kind), @tagName(t.stage) });
}

fn cmdTick(ctx: *Context, argv: args_mod.ArgView) !void {
    const hooks = parseStepHooks(ctx, argv, false);
    const tid = argv.positional(0, &step_value_flags) orelse blk: {
        const next = blueprint.pickNextRunnable(&ctx.store.ledger, argv.str("--project")) orelse {
            try ctx.out.writeAll("No runnable tickets.\n");
            return;
        };
        break :blk next.id;
    };
    const res = try driver.tickTicket(ctx.store, tid, hooks);
    try ctx.out.print("[step 1] {s}: {s} -> {s} ({s})\n", .{ res.ticket_id, @tagName(res.previous_stage), @tagName(res.new_stage), res.note });
}

fn cmdRun(ctx: *Context, argv: args_mod.ArgView) !void {
    const hooks = parseStepHooks(ctx, argv, true);
    const sum = try pool.runParallelPool(ctx.store, .{
        .project_filter = argv.str("--project"),
        .concurrency = argv.intOr(usize, "--concurrency", 3),
        .max_steps_per_ticket = argv.intOr(usize, "--max-steps", 15),
        .hooks = hooks,
    }, ctx.out);
    try ctx.out.print("Pool finished: workers={d} tickets={d} steps={d} live={d} waiting_human={d}\n", .{
        sum.workers_spawned, sum.tickets_processed, sum.steps_executed, sum.tickets_live, sum.tickets_waiting_human,
    });
}

fn cmdLoop(ctx: *Context, argv: args_mod.ArgView) !void {
    const hooks = parseStepHooks(ctx, argv, true);
    const max_cycles: u32 = if (argv.has("--once")) 1 else argv.intOr(u32, "--max-cycles", 1);

    for (0..max_cycles) |cycle| {
        try ctx.out.print("=== Kobo Autonomous Loop [cycle {d}/{d}] ===\n", .{ cycle + 1, max_cycles });
        var cycle_arena: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer cycle_arena.deinit();
        ctx.store.syncClock();
        const orphaned = try ctx.store.runs.sweepOrphans(ctx.store.ledger.clock_unix);
        if (orphaned > 0) try ctx.out.print("  runs: closed {d} orphaned run(s)\n", .{orphaned});
        // Kobo's own repo (--repo, default: this checkout) syncs into --project; ventures into their own.
        const home = argv.strOr("--project", "META");
        var ci: repo_sync_io.CiTotals = .{};
        const ij = try platform_ops.runIntakeJobs(ctx.store);
        if (ij.done + ij.failed + ij.waiting > 0) try ctx.out.print("  intake: done={d} failed={d} waiting_for_agent={d}\n", .{ ij.done, ij.failed, ij.waiting });
        if (argv.has("--ci-sync") or argv.has("--issue-sync")) _ = try venture_io.backfillRepoSlugs(ctx.store);
        if (argv.has("--ci-sync")) {
            _ = venture_io.pullVentures(ctx.store);
            const released = venture_io.mergeReleasePrs(ctx.store);
            if (released > 0) try ctx.out.print("  release: merged {d} release PR(s)\n", .{released});
            ci = try repo_sync_io.syncAllCi(ctx.store, cycle_arena.allocator(), home, argv.str("--repo"));
            try ctx.out.print("  ci-sync: repos={d} repo_failures={d} checked={d} failures={d} incidents_opened={d} resolved={d} main_red={s}\n", .{ ci.repos, ci.repo_failures, ci.sum.runs_checked, ci.sum.failures_detected, ci.sum.incidents_opened, ci.sum.incidents_resolved, if (ci.sum.main_ci_red) "true" else "false" });
        }
        if (argv.has("--issue-sync")) {
            const iss = try repo_sync_io.syncAllIssues(ctx.store, home, argv.str("--repo"), argv.strOr("--label", "kobo:auto"));
            try ctx.out.print("  issue-sync: repos={d} repo_failures={d} scanned={d} created={d} dupes={d} untrusted={d}\n", .{ iss.repos, iss.repo_failures, iss.issues.issues_scanned, iss.issues.tickets_created, iss.issues.duplicates_skipped, iss.issues.untrusted_skipped });
            const fb = iss.feedback;
            try ctx.out.print("  feedback: comments={d} commands={d} notes={d} untrusted={d}\n", .{ fb.comments_seen, fb.commands_applied, fb.notes_added, fb.untrusted_skipped });
        }
        // The pool skips only the stages whose agent group is cooling down; verify/holdout/release keep moving.
        try reportUnavailableAgents(ctx);
        const sum = try pool.runParallelPool(ctx.store, .{ .project_filter = argv.str("--project"), .concurrency = argv.intOr(usize, "--concurrency", 3), .max_steps_per_ticket = argv.intOr(usize, "--max-steps", 15), .hooks = hooks }, ctx.out);
        try ctx.out.print("  pool: tickets={d} live={d} waiting_human={d}\n", .{ sum.tickets_processed, sum.tickets_live, sum.tickets_waiting_human });
        const pruned = try sandbox_mod.pruneTerminal(ctx.gpa, ctx.io, ctx.state_dir, ctx.store.ledger.tickets.items);
        if (pruned > 0) try ctx.out.print("  gc: pruned {d} sandbox(es) or parked build caches\n", .{pruned});
        if (argv.has("--issue-sync")) {
            const lc = try repo_sync_io.syncAllIssueLifecycle(ctx.store, home, argv.str("--repo"));
            if (lc.updated + lc.failed > 0) try ctx.out.print("  issues: labels updated={d} failed={d}\n", .{ lc.updated, lc.failed });
        }
        if (argv.has("--ci-sync")) try notifyFounder(ctx, ci); // coordinator only: workers never notify

        if (argv.has("--audit") and lifecycle.auditDue(ctx.store, 20 * 3600)) {
            var rep = if (argv.has("--issue-sync") or argv.has("--propose"))
                try lifecycle.runNightlyAuditWithProposals(ctx.store, argv.str("--repo"))
            else
                try lifecycle.runNightlyAudit(ctx.store);
            defer rep.deinit(ctx.gpa);
            try ctx.out.print("  audit: events={d} graduation_candidates={d} proposals_filed={d} report={s}\n", .{ rep.total_events, rep.graduation_candidates, rep.proposals_filed, rep.report_id });
        }
        if (argv.has("--self-upgrade") and !ci.sum.main_ci_red) {
            const head = try runner.gitHeadSha(ctx.gpa, ctx.io, ".");
            defer ctx.gpa.free(head);
            var up = try lifecycle.runSelfUpgrade(ctx.gpa, ctx.io, .{ .state = &ctx.store.state, .state_dir = ctx.state_dir, .log = ctx.store.runs, .candidate_sha = head });
            defer up.deinit(ctx.gpa);
            try ctx.out.print("  self-upgrade: promoted={s} rolled_back={s} frozen={s} ({s})\n", .{ if (up.promoted) "true" else "false", if (up.rolled_back) "true" else "false", if (up.frozen) "true" else "false", up.note });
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

fn cmdSelfUpgrade(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.has("--unfreeze")) {
        try lifecycle.unfreezeUpgradeState(ctx.gpa, &ctx.store.state);
        return ctx.out.writeAll("Unfroze Kobo self-evolution state (consecutive_failures reset to 0).\n");
    }
    if (argv.has("--run")) {
        var up = try lifecycle.runSelfUpgrade(ctx.gpa, ctx.io, .{ .state = &ctx.store.state, .state_dir = ctx.state_dir, .log = ctx.store.runs, .canary_cmd = argv.strOr("--canary-cmd", "./holdout/verify.sh") });
        defer up.deinit(ctx.gpa);
        return ctx.out.print("Self-upgrade: promoted={s} rolled_back={s} frozen={s}\n  live: {s}\n  prev: {s}\n  note: {s}\n", .{
            if (up.promoted) "true" else "false", if (up.rolled_back) "true" else "false", if (up.frozen) "true" else "false", up.live_binary_path, up.prev_binary_path, up.note,
        });
    }
    var owned = try lifecycle.loadUpgradeState(ctx.gpa, &ctx.store.state);
    defer owned.deinit();
    const st = owned.state;
    try ctx.out.print("Kobo Self-Upgrade Status (state={s})\n  frozen: {s} | consecutive_failures: {d}/{d}\n  succeeded: {d} | rolled_back: {d} | last_good_sha: {s}\n", .{
        ctx.state_dir, if (st.frozen) "true" else "false", st.consecutive_failures, self_upgrade.max_consecutive_failures, st.upgrades_succeeded, st.upgrades_rolled_back, st.last_good_sha,
    });
}

fn cmdDaemon(ctx: *Context, argv: args_mod.ArgView) !void {
    const cwd_abs = try std.process.currentPathAlloc(ctx.io, ctx.gpa);
    defer ctx.gpa.free(cwd_abs);
    const bin_abs = try std.fmt.allocPrint(ctx.gpa, "{s}/zig-out/bin/kobo", .{cwd_abs});
    defer ctx.gpa.free(bin_abs);
    const state_abs = if (std.fs.path.isAbsolute(ctx.state_dir)) try ctx.gpa.dupe(u8, ctx.state_dir) else try std.fmt.allocPrint(ctx.gpa, "{s}/{s}", .{ cwd_abs, ctx.state_dir });
    defer ctx.gpa.free(state_abs);
    const plist = try self_upgrade.renderLaunchdPlist(ctx.gpa, bin_abs, cwd_abs, state_abs, ctx.getEnv("HOME") orelse "/tmp", argv.intOr(u32, "--interval", 300));
    defer ctx.gpa.free(plist);
    if (argv.str("--out")) |out_path| {
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out_path, .data = plist });
        return ctx.out.print("Wrote macOS launchd plist to {s}\n", .{out_path});
    }
    try ctx.out.writeAll(plist);
}

fn cmdResearch(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 4) return ctx.out.writeAll("Usage: kobo research <project_id> <ticket_id> <question> <poc_cmd>\n");
    const adr_dir = try std.fmt.allocPrint(ctx.gpa, "{s}/adrs", .{ctx.state_dir});
    defer ctx.gpa.free(adr_dir);
    const res = try driver.executeResearch(ctx.store, .{ .project_id = argv.items[0], .ticket_id = argv.items[1], .question = argv.items[2], .hypothesis = "Empirical PoC verifies solution", .poc_cmd = argv.items[3], .adr_dir = adr_dir });
    try ctx.out.print("Research {s} passed={s} adr={s}\n", .{ res.record_id, if (res.poc_passed) "true" else "false", res.adr_path });
}

fn cmdOps(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 6 or !std.mem.eql(u8, argv.items[0], "ingest")) return ctx.out.writeAll("Usage: kobo ops ingest <project_id> <fingerprint> <release_sha> <p0|p1|p2> <summary>\n");
    const res = try driver.ingestAlert(ctx.store, .{ .project_id = argv.items[1], .fingerprint = argv.items[2], .release_sha = argv.items[3], .severity = model.severityFromString(argv.items[4]) orelse .p1, .summary = argv.items[5] });
    try ctx.out.print("Incident {s} dedup={s} rolled_back={s} ticket={s} occurrences={d}\n", .{ res.incident_id, if (res.deduplicated) "true" else "false", if (res.rolled_back) "true" else "false", res.ticket_id, res.occurrences });
}

fn cmdAudit(ctx: *Context, _: args_mod.ArgView) !void {
    var rep = try lifecycle.runNightlyAudit(ctx.store);
    defer rep.deinit(ctx.gpa);
    try ctx.out.print("Nightly Audit complete: scanned={d} graduation_candidates={d} report={s}\n", .{ rep.total_events, rep.graduation_candidates, rep.report_id });
    for (rep.patterns) |p| {
        if (p.count == 0) continue;
        try ctx.out.print("  [{s}] {s} ({d}x) -> {s}\n", .{ if (p.count >= audit_mod.graduation_threshold) "GRADUATE" else "WATCH", p.event_kind, p.count, p.remediation });
    }
}

fn cmdCi(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 1 and std.mem.eql(u8, argv.items[0], "sync")) {
        const flags = args_mod.ArgView.init(argv.items[1..]);
        const sum = try lifecycle.syncGitHubCi(ctx.store, flags.strOr("--project", "META"), flags.str("--repo"), null);
        return ctx.out.print("GitHub CI sync: checked={d} failures={d} incidents_opened={d} resolved={d} main_red={s}\n", .{ sum.runs_checked, sum.failures_detected, sum.incidents_opened, sum.incidents_resolved, if (sum.main_ci_red) "true" else "false" });
    }
    try ctx.out.writeAll("Usage: kobo ci sync [--project META] [--repo owner/name]\n");
}

fn cmdIssue(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 1 and std.mem.eql(u8, argv.items[0], "sync")) {
        const flags = args_mod.ArgView.init(argv.items[1..]);
        const sum = try github_io.syncGitHubIssues(ctx.store, flags.strOr("--project", "META"), flags.str("--repo"), flags.strOr("--label", "kobo:auto"), null);
        return ctx.out.print("GitHub Issue sync: scanned={d} created={d} duplicates_skipped={d} untrusted={d}\n", .{ sum.issues_scanned, sum.tickets_created, sum.duplicates_skipped, sum.untrusted_skipped });
    }
    try ctx.out.writeAll("Usage: kobo issue sync [--project META] [--repo owner/name] [--label kobo:auto]\n");
}

fn cmdPr(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 2 and std.mem.eql(u8, argv.items[0], "publish")) {
        const flags = args_mod.ArgView.init(argv.items[2..]);
        var res = try github_io.publishTicketPr(ctx.store, argv.items[1], .{
            .repo_slug = flags.str("--repo"),
            .base_branch = flags.strOr("--base", "main"),
            .watch_ci = !flags.has("--no-watch"),
            .auto_merge = !flags.has("--no-merge"),
        });
        defer res.deinit(ctx.gpa);
        return ctx.out.print("PR publish ({s}): pushed={s} pr={s} ci_green={s} merged={s}\n  url:  {s}\n  sha:  {s}\n  note: {s}\n", .{
            argv.items[1],
            if (res.pushed) "true" else "false",
            if (res.pr_ready) "true" else "false",
            if (res.ci_green) "true" else "false",
            if (res.merged) "true" else "false",
            res.pr_url,
            res.head_sha,
            res.note,
        });
    }
    try ctx.out.writeAll("Usage: kobo pr publish <ticket_id> [--repo owner/name] [--base main] [--no-watch] [--no-merge]\n");
}

fn cmdRemote(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 2 and std.mem.eql(u8, argv.items[0], "status")) {
        var st = try remote_mod.probeHost(ctx.gpa, ctx.io, argv.items[1]);
        defer st.deinit(ctx.gpa);
        return ctx.out.print("Remote host {s}: reachable={s} host={s} arch={s} zig={s} gh_auth={s} codex={s} agy={s} claude={s} docker={s}\n", .{
            st.host,
            if (st.reachable) "true" else "false",
            st.hostname,
            st.arch,
            st.zig_version,
            if (st.gh_authed) "true" else "false",
            if (st.codex_available) "true" else "false",
            if (st.agy_available) "true" else "false",
            if (st.claude_available) "true" else "false",
            if (st.docker_available) "true" else "false",
        });
    }
    if (argv.items.len >= 2 and std.mem.eql(u8, argv.items[0], "bootstrap")) {
        const flags = args_mod.ArgView.init(argv.items[2..]);
        var out = try remote_mod.bootstrapRemote(ctx.gpa, ctx.io, argv.items[1], flags.strOr("--repo-url", "https://github.com/rararulab/kobo.git"), flags.strOr("--dir", "~/code/rararulab/kobo"), ctx.store.runs);
        defer out.deinit(ctx.gpa);
        return ctx.out.print("Remote bootstrap ({s}): passed={s} exit={d}\n{s}{s}\n", .{ argv.items[1], if (out.passed) "true" else "false", out.exit_code, out.stdout, out.stderr });
    }
    if (argv.items.len >= 3 and std.mem.eql(u8, argv.items[0], "exec")) {
        const flags = args_mod.ArgView.init(argv.items[3..]);
        var out = try remote_mod.execRemote(ctx.gpa, ctx.io, argv.items[1], flags.str("--dir"), argv.items[2], ctx.store.runs, "remote-exec");
        defer out.deinit(ctx.gpa);
        return ctx.out.print("Remote exec ({s}): passed={s} exit={d}\n{s}{s}\n", .{ argv.items[1], if (out.passed) "true" else "false", out.exit_code, out.stdout, out.stderr });
    }
    try ctx.out.writeAll("Usage: kobo remote status <host> | bootstrap <host> [--dir ~/code/rararulab/kobo] [--repo-url ...] | exec <host> \"<cmd>\" [--dir <dir>]\n");
}

fn cmdTelemetry(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 1 and std.mem.eql(u8, argv.items[0], "snapshot")) {
        const flags = args_mod.ArgView.init(argv.items[1..]);
        const j = try telemetry_mod.buildTelemetryJsonAlloc(ctx.store, flags.strOr("--node", ctx.store.node_name));
        defer ctx.gpa.free(j);
        return ctx.out.writeAll(j);
    }
    if (argv.items.len >= 1 and std.mem.eql(u8, argv.items[0], "push")) {
        const flags = args_mod.ArgView.init(argv.items[1..]);
        const ep = flags.str("--endpoint") orelse ctx.getEnv("KOBO_TELEMETRY_URL") orelse {
            return ctx.out.writeAll("Usage: kobo telemetry push --endpoint <worker_url> [--node <name>] [--token <secret>]\n");
        };
        const tok = flags.str("--token") orelse ctx.getEnv("KOBO_TELEMETRY_TOKEN");
        const node = flags.strOr("--node", ctx.store.node_name);
        const ok = try telemetry_mod.pushTelemetry(ctx.store, ep, tok, node);
        return ctx.out.print("Telemetry push ({s} -> {s}): ok={s}\n", .{ node, ep, if (ok) "true" else "false" });
    }
    try ctx.out.writeAll("Usage: kobo telemetry snapshot [--node <name>] | push --endpoint <url> [--node <name>] [--token <secret>]\n");
}

fn cmdGate(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 1 and std.mem.eql(u8, argv.items[0], "list")) {
        for (ctx.store.ledger.gates.items) |g| try ctx.out.print("{s} [{s}] ({s}) {s}/{s}: {s}\n", .{ g.id, @tagName(g.status), @tagName(g.category), g.project_id, g.ticket_id, g.prompt });
        return;
    }
    if (argv.items.len >= 4 and std.mem.eql(u8, argv.items[0], "resolve")) {
        const flags = args_mod.ArgView.init(argv.items[4..]);
        const g = try ctx.store.ledger.resolveHumanGate(argv.items[1], std.mem.eql(u8, argv.items[2], "approve"), argv.items[3], flags.intOr(u64, "--budget", 0));
        try ctx.store.save();
        return ctx.out.print("Resolved {s} -> {s}\n", .{ g.id, @tagName(g.status) });
    }
    try ctx.out.writeAll("Usage: kobo gate list | kobo gate resolve <gate_id> <approve|reject> <note> [--budget <cents>]\n");
}

fn cmdStatus(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.has("--json")) {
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

fn cmdDb(ctx: *Context, argv: args_mod.ArgView) !void {
    const sub = if (argv.items.len > 0) argv.items[0] else "";
    if (std.mem.eql(u8, sub, "stats")) {
        const s = try ctx.store.statsAlloc(ctx.gpa);
        defer ctx.gpa.free(s);
        return ctx.out.print("{s}\n", .{s});
    }
    if (std.mem.eql(u8, sub, "backup") and argv.items.len > 1) {
        try ctx.store.backupTo(argv.items[1]);
        return ctx.out.print("Backed up kobo.db to {s}\n", .{argv.items[1]});
    }
    if (std.mem.eql(u8, sub, "copy-to") and argv.items.len > 1) {
        var dst = try store_mod.Store.initWith(ctx.gpa, ctx.io, ctx.state_dir, argv.items[1]);
        defer dst.deinit();
        const rows = try store_copy.copyAll(&ctx.store.db, &dst.db);
        return ctx.out.print("Copied {d} rows; set KOBO_DATABASE_URL to use the new database\n", .{rows});
    }
    return ctx.out.writeAll("Usage: kobo db stats | backup <dest.db> | copy-to <postgres-url>\n");
}

fn cmdGateway(ctx: *Context, argv: args_mod.ArgView) !void {
    var gw = try gateway_mod.Gateway.init(ctx.gpa, ctx.io, ctx.state_dir, &ctx.store.state);
    defer gw.deinit();
    if (argv.items.len == 0) return ctx.out.writeAll("Usage: kobo gateway status [--json] | dispatch <group> <prompt>\n");
    const sub = argv.items[0];
    if (std.mem.eql(u8, sub, "status")) {
        if (argv.has("--json")) {
            const j = try gw.serializeJsonAlloc(ctx.gpa);
            defer ctx.gpa.free(j);
            try ctx.out.writeAll(j);
            return ctx.out.writeByte('\n');
        }
        return ctx.out.print("Unified Agent Gateway: profiles={d} groups={d}\n", .{ gw.profiles.items.len, gw.groups.items.len });
    }
    if (std.mem.eql(u8, sub, "dispatch") and argv.items.len >= 3) {
        const flags = args_mod.ArgView.init(argv.items[3..]);
        const run_id = try std.fmt.allocPrint(ctx.gpa, "gw-cli-{d}", .{ctx.store.ledger.next_seq});
        defer ctx.gpa.free(run_id);
        var res = try gw.dispatch(ctx.store.runs, argv.items[1], flags.strOr("--cwd", "."), argv.items[2], run_id);
        defer res.deinit(ctx.gpa);
        return ctx.out.print("Dispatched group={s} winner={s} passed={s}\n{s}\n", .{ res.group, res.selected_profile_id, if (res.outcome.passed) "true" else "false", res.outcome.stdout });
    }
}

fn cmdServe(ctx: *Context, argv: args_mod.ArgView) !void {
    ctx.store.state.wake_only = loopWakeOnly(ctx);
    try ctx.out.print("loop trigger mode: {s}\n", .{if (ctx.store.state.wake_only) "wake request (workers poll)" else "local background cycle"});
    try ctx.out.flush();
    try http_server.serve(ctx.store, argv.strOr("--host", "127.0.0.1"), argv.intOr(u16, "--port", 8787), ctx.getEnv("FACTORY_API_TOKEN"));
}

fn cmdMcp(ctx: *Context, _: args_mod.ArgView) !void {
    try ctx.out.flush();
    try mcp.serveStdio(ctx.store);
}

const step_value_flags = [_][]const u8{ "--project", "--max-steps", "--concurrency", "--sandbox", "--ssh-host", "--ssh-dir", "--impl-cmd", "--verify-cmd", "--review-cmd", "--holdout-cmd", "--research-cmd", "--release-cmd" };

fn parseStepHooks(ctx: *const Context, flags: args_mod.ArgView, default_sandbox_auto: bool) driver.StepHooks {
    var backend: sandbox_mod.SandboxBackend = if (default_sandbox_auto) .auto else .none;
    if (flags.has("--worktree")) backend = .none;
    if (flags.str("--sandbox") orelse ctx.getEnv("KOBO_SANDBOX")) |sb| backend = sandbox_mod.backendFromString(sb) orelse backend;
    return .{
        .implement_cmd = flags.str("--impl-cmd"),
        .verify_cmd = flags.str("--verify-cmd"),
        .review_cmd = flags.str("--review-cmd"),
        .holdout_cmd = flags.str("--holdout-cmd"),
        .research_poc_cmd = flags.str("--research-cmd"),
        .release_cmd = flags.str("--release-cmd"),
        .use_worktree = flags.has("--worktree"),
        .sandbox_policy = (sandbox_mod.SandboxPolicy{
            .backend = backend,
            .ssh_host = flags.strOr("--ssh-host", ""),
            .ssh_remote_dir = flags.strOr("--ssh-dir", "~/code/rararulab/kobo"),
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
        \\Commands:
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
        \\  gateway status|dispatch | serve [--host] [--port] | mcp
        \\
    );
}
