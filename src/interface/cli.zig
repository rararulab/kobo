const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const gateway_mod = @import("../runtime/gateway.zig");
const sandbox_mod = @import("../runtime/sandbox.zig");
const blueprint = @import("../engine/blueprint.zig");
const scheduler = @import("../engine/scheduler.zig");
const research = @import("../engine/research.zig");
const planner = @import("../engine/planner.zig");
const ops = @import("../engine/ops.zig");
const bootstrap = @import("../engine/bootstrap.zig");
const templates = @import("../engine/templates.zig");
const acceptance = @import("../engine/acceptance.zig");
const audit = @import("../engine/audit.zig");
const ci_watch = @import("../engine/ci_watch.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const http_server = @import("http_server.zig");
const mcp = @import("mcp.zig");
const args_mod = @import("args.zig");

pub const Context = struct {
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    ledger: *ledger_mod.Ledger,
    env: ?*const std.process.Environ.Map = null,
    out: *Io.Writer,

    fn getEnv(self: *const Context, key: []const u8) ?[]const u8 {
        const m = self.env orelse return null;
        return m.get(key);
    }
};

const CommandFn = *const fn (ctx: *Context, argv: args_mod.ArgView) anyerror!void;

/// Compile-time subcommand dispatch table (zero `if/else if` chains).
const command_table = std.StaticStringMap(CommandFn).initComptime(.{
    .{ "init", cmdInit },
    .{ "bootstrap", cmdBootstrap },
    .{ "spawn", cmdSpawn },
    .{ "project", cmdProject },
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
    .{ "holdout", cmdHoldout },
    .{ "audit", cmdAudit },
    .{ "ci", cmdCi },
    .{ "gate", cmdGate },
    .{ "status", cmdStatus },
    .{ "gateway", cmdGateway },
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

    const handler = command_table.get(argv[0]) orelse {
        try out.print("Unknown command: {s}\n", .{argv[0]});
        try printUsage(out);
        return;
    };

    var l = try ledger_mod.Ledger.init(gpa, io, state_dir);
    defer l.deinit();

    var ctx: Context = .{ .gpa = gpa, .io = io, .state_dir = state_dir, .ledger = &l, .env = env, .out = out };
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
    try ctx.ledger.save();
    try ctx.out.print("Initialized Meta-Factory ledger at {s}\n", .{ctx.state_dir});
}

fn cmdBootstrap(ctx: *Context, _: args_mod.ArgView) !void {
    _ = try bootstrap.runSelfBootstrap(ctx.ledger, ctx.out);
}

fn cmdSpawn(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 3) return ctx.out.writeAll("Usage: factory spawn <project_id> <service_name> <target_dir> [--stack zig|rust|go|typescript]\n");
    const pid = argv.items[0];
    const name = argv.items[1];
    const dir = argv.items[2];
    const flags = args_mod.ArgView.init(argv.items[3..]);
    const stack = templates.stackFromString(flags.strOr("--stack", "zig")) orelse .zig;

    const cfg = try templates.spawnQualityProject(ctx.gpa, ctx.io, .{
        .target_dir = dir,
        .service_name = name,
        .stack = stack,
        .state_dir = ctx.state_dir,
        .project_id = pid,
    });
    _ = try ctx.ledger.registerProject(.{
        .id = pid,
        .name = name,
        .repo_path = dir,
        .verify_cmd = cfg.verify_cmd,
        .holdout_cmd = cfg.holdout_cmd,
    });
    try ctx.out.print("Spawned Paved-Road {s} project {s} ({s}) at {s}\n  verify_cmd:  {s}\n  holdout_dir: {s}/holdouts/{s}\n", .{
        @tagName(stack), pid, name, dir, cfg.verify_cmd, ctx.state_dir, pid,
    });
}

fn cmdProject(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 4 or !std.mem.eql(u8, argv.items[0], "register")) {
        return ctx.out.writeAll("Usage: factory project register <id> <name> <repo_path> [--verify <cmd>] [--holdout <cmd>] [--budget <cents>] [--runner <kind>]\n");
    }
    const flags = args_mod.ArgView.init(argv.items[4..]);
    var proj: model.Project = .{
        .id = argv.items[1],
        .name = argv.items[2],
        .repo_path = argv.items[3],
        .verify_cmd = flags.strOr("--verify", "zig build check"),
        .holdout_cmd = flags.strOr("--holdout", "./holdout/verify.sh"),
        .cloud_target = flags.strOr("--cloud", "multi-cloud-gitops"),
        .budget_cents = flags.intOr(u64, "--budget", 5000),
    };
    if (flags.str("--runner")) |r| proj.blueprint.implementer_runner = model.runnerKindFromString(r) orelse .agy;
    const p = try ctx.ledger.registerProject(proj);
    try ctx.out.print("Registered project {s} ({s}) repo={s} runner={s}\n", .{ p.id, p.name, p.repo_path, @tagName(p.blueprint.implementer_runner) });
}

fn cmdSandbox(ctx: *Context, _: args_mod.ArgView) !void {
    const resolved = sandbox_mod.resolveBackend(ctx.gpa, ctx.io, .auto);
    try ctx.out.print(
        \\Meta-Factory Sandbox Status
        \\  Auto-resolved backend: {s}
        \\  Supported backends:    auto | docker | k8s | seatbelt | none
        \\  Workspace isolation:   independent git clone --no-hardlinks (zero host .git writes)
        \\
    , .{@tagName(resolved)});
}

fn cmdAsk(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 2) {
        return ctx.out.writeAll("Usage: factory ask <project_id> \"<requirement>\" [--run] [--concurrency <n>] [--sandbox <backend>]\n");
    }
    const pid = argv.items[0];
    const req = argv.items[1];
    const flags = args_mod.ArgView.init(argv.items[2..]);

    var plan_res = try planner.intakeRequirement(ctx.ledger, pid, req, null);
    defer plan_res.deinit(ctx.gpa);

    try ctx.out.print("Factory Planner ({s}) decomposed requirement into {d} ticket(s) ({d} external holdout(s) locked):\nRationale: {s}\n", .{
        plan_res.winner_profile, plan_res.created_ticket_ids.items.len, plan_res.holdouts_locked, plan_res.rationale,
    });
    for (plan_res.created_ticket_ids.items) |tid| {
        const t = ctx.ledger.findTicket(tid).?;
        try ctx.out.print("  + {s} [{s}] P{d}: {s}\n", .{ t.id, @tagName(t.kind), t.priority, t.title });
    }
    if (!flags.has("--run")) return;

    const hooks = parseStepHooks(ctx, flags, true);
    const concurrency = flags.intOr(usize, "--concurrency", 3);
    const eff_sb = sandbox_mod.resolveBackend(ctx.gpa, ctx.io, hooks.sandbox_policy.backend);
    try ctx.out.print("\n--- Executing parallel sandboxed pool (concurrency={d}, sandbox={s}) ---\n", .{ concurrency, @tagName(eff_sb) });
    try ctx.out.flush();

    const sum = try scheduler.runParallelPool(ctx.ledger, .{
        .project_filter = pid,
        .concurrency = concurrency,
        .max_steps_per_ticket = flags.intOr(usize, "--max-steps", 15),
        .hooks = hooks,
    }, ctx.out);
    try ctx.out.print("Pool finished: workers={d} tickets={d} steps={d} live={d} waiting_human={d}\n", .{
        sum.workers_spawned, sum.tickets_processed, sum.steps_executed, sum.tickets_live, sum.tickets_waiting_human,
    });
}

fn cmdTicket(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 3 or !std.mem.eql(u8, argv.items[0], "create")) {
        return ctx.out.writeAll("Usage: factory ticket create <project_id> <title> [--brief <text>] [--kind <kind>] [--priority <0-3>] [--budget <cents>]\n");
    }
    const flags = args_mod.ArgView.init(argv.items[3..]);
    const kind = model.ticketKindFromString(flags.strOr("--kind", "feature")) orelse .feature;
    const t = try ctx.ledger.createTicket(
        argv.items[1],
        argv.items[2],
        flags.strOr("--brief", argv.items[2]),
        kind,
        flags.intOr(u8, "--priority", 2),
        flags.int(u64, "--budget"),
    );
    try ctx.out.print("Created ticket {s} [{s}] stage={s}\n", .{ t.id, @tagName(t.kind), @tagName(t.stage) });
}

fn cmdTick(ctx: *Context, argv: args_mod.ArgView) !void {
    const hooks = parseStepHooks(ctx, argv, false);
    const tid = argv.positional(0, &step_value_flags) orelse blk: {
        const next = blueprint.pickNextRunnable(ctx.ledger, argv.str("--project")) orelse {
            try ctx.out.writeAll("No runnable tickets.\n");
            return;
        };
        break :blk next.id;
    };
    const res = try blueprint.tickTicket(ctx.ledger, tid, hooks);
    try ctx.out.print("[step 1] {s}: {s} -> {s} ({s})\n", .{ res.ticket_id, @tagName(res.previous_stage), @tagName(res.new_stage), res.note });
}

fn cmdRun(ctx: *Context, argv: args_mod.ArgView) !void {
    const hooks = parseStepHooks(ctx, argv, true);
    const concurrency = argv.intOr(usize, "--concurrency", 3);
    const eff_sb = sandbox_mod.resolveBackend(ctx.gpa, ctx.io, hooks.sandbox_policy.backend);
    try ctx.out.print("Running parallel sandboxed pool (concurrency={d}, sandbox={s})\n", .{ concurrency, @tagName(eff_sb) });
    const sum = try scheduler.runParallelPool(ctx.ledger, .{
        .project_filter = argv.str("--project"),
        .concurrency = concurrency,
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
    const concurrency = argv.intOr(usize, "--concurrency", 3);
    const run_audit = argv.has("--audit");
    const run_ci_sync = argv.has("--ci-sync");
    const do_upgrade = argv.has("--self-upgrade");

    for (0..max_cycles) |cycle| {
        try ctx.out.print("=== Kobo Autonomous Loop [cycle {d}/{d}] ===\n", .{ cycle + 1, max_cycles });
        var main_ci_red = false;
        if (run_ci_sync) {
            const ci = try ci_watch.syncGitHubCi(ctx.ledger, argv.strOr("--project", "META"), argv.str("--repo"), null);
            main_ci_red = ci.main_ci_red;
            try ctx.out.print("  ci-sync: checked={d} failures={d} incidents_opened={d} main_red={s}\n", .{
                ci.runs_checked, ci.failures_detected, ci.incidents_opened, if (ci.main_ci_red) "true" else "false",
            });
        }
        const sum = try scheduler.runParallelPool(ctx.ledger, .{
            .project_filter = argv.str("--project"),
            .concurrency = concurrency,
            .max_steps_per_ticket = argv.intOr(usize, "--max-steps", 15),
            .hooks = hooks,
        }, ctx.out);
        try ctx.out.print("  pool: tickets={d} live={d} waiting_human={d}\n", .{ sum.tickets_processed, sum.tickets_live, sum.tickets_waiting_human });

        if (run_audit) {
            var rep = try audit.runNightlyAudit(ctx.ledger);
            defer rep.deinit(ctx.gpa);
            try ctx.out.print("  audit: events={d} graduation_candidates={d} report={s}\n", .{ rep.total_events, rep.graduation_candidates, rep.report_path });
        }
        if (do_upgrade and !main_ci_red) {
            var up = try self_upgrade.runSelfUpgrade(ctx.gpa, ctx.io, .{ .state_dir = ctx.state_dir });
            defer up.deinit(ctx.gpa);
            try ctx.out.print("  self-upgrade: promoted={s} rolled_back={s} frozen={s} ({s})\n", .{
                if (up.promoted) "true" else "false", if (up.rolled_back) "true" else "false", if (up.frozen) "true" else "false", up.note,
            });
            if (up.frozen) break;
        }
    }
}

fn cmdSelfUpgrade(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.has("--unfreeze")) {
        try self_upgrade.unfreezeState(ctx.gpa, ctx.io, ctx.state_dir);
        return ctx.out.writeAll("Unfroze Kobo self-evolution state (consecutive_failures reset to 0).\n");
    }
    if (argv.has("--run")) {
        var up = try self_upgrade.runSelfUpgrade(ctx.gpa, ctx.io, .{
            .state_dir = ctx.state_dir,
            .canary_cmd = argv.strOr("--canary-cmd", "./holdout/verify.sh"),
        });
        defer up.deinit(ctx.gpa);
        return ctx.out.print("Self-upgrade: promoted={s} rolled_back={s} frozen={s}\n  live: {s}\n  prev: {s}\n  note: {s}\n", .{
            if (up.promoted) "true" else "false", if (up.rolled_back) "true" else "false", if (up.frozen) "true" else "false", up.live_binary_path, up.prev_binary_path, up.note,
        });
    }
    var owned = try self_upgrade.loadState(ctx.gpa, ctx.io, ctx.state_dir);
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
    const state_abs = if (std.fs.path.isAbsolute(ctx.state_dir))
        try ctx.gpa.dupe(u8, ctx.state_dir)
    else
        try std.fmt.allocPrint(ctx.gpa, "{s}/{s}", .{ cwd_abs, ctx.state_dir });
    defer ctx.gpa.free(state_abs);

    const plist = try self_upgrade.renderLaunchdPlist(ctx.gpa, bin_abs, cwd_abs, state_abs, argv.intOr(u32, "--interval", 300));
    defer ctx.gpa.free(plist);
    if (argv.str("--out")) |out_path| {
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out_path, .data = plist });
        return ctx.out.print("Wrote macOS launchd plist to {s}\n", .{out_path});
    }
    try ctx.out.writeAll(plist);
}

fn cmdResearch(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 4) return ctx.out.writeAll("Usage: factory research <project_id> <ticket_id> <question> <poc_cmd>\n");
    const adr_dir = try std.fmt.allocPrint(ctx.gpa, "{s}/adrs", .{ctx.state_dir});
    defer ctx.gpa.free(adr_dir);
    const res = try research.executeResearch(ctx.ledger, .{
        .project_id = argv.items[0],
        .ticket_id = argv.items[1],
        .question = argv.items[2],
        .hypothesis = "Empirical PoC verifies solution",
        .poc_cmd = argv.items[3],
        .adr_dir = adr_dir,
    });
    try ctx.out.print("Research {s} passed={s} adr={s}\n", .{ res.record_id, if (res.poc_passed) "true" else "false", res.adr_path });
}

fn cmdOps(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 6 or !std.mem.eql(u8, argv.items[0], "ingest")) {
        return ctx.out.writeAll("Usage: factory ops ingest <project_id> <fingerprint> <release_sha> <p0|p1|p2> <summary>\n");
    }
    const res = try ops.ingestAlert(ctx.ledger, .{
        .project_id = argv.items[1],
        .fingerprint = argv.items[2],
        .release_sha = argv.items[3],
        .severity = model.severityFromString(argv.items[4]) orelse .p1,
        .summary = argv.items[5],
    });
    try ctx.out.print("Incident {s} dedup={s} rolled_back={s} ticket={s} occurrences={d}\n", .{
        res.incident_id,
        if (res.deduplicated) "true" else "false",
        if (res.rolled_back) "true" else "false",
        res.ticket_id,
        res.occurrences,
    });
}

fn cmdHoldout(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 2 and std.mem.eql(u8, argv.items[0], "list")) {
        var list = try acceptance.listProjectHoldouts(ctx.gpa, ctx.io, ctx.state_dir, argv.items[1]);
        defer {
            for (list.items) |s| ctx.gpa.free(s);
            list.deinit(ctx.gpa);
        }
        try ctx.out.print("External isolated holdouts for {s} ({d}):\n", .{ argv.items[1], list.items.len });
        for (list.items) |name| try ctx.out.print("  - {s}\n", .{name});
        return;
    }
    if (argv.items.len >= 4 and std.mem.eql(u8, argv.items[0], "add")) {
        const path = try acceptance.writeHoldoutScript(ctx.gpa, ctx.io, ctx.state_dir, argv.items[1], argv.items[2], argv.items[3]);
        defer ctx.gpa.free(path);
        try ctx.out.print("Locked external holdout scenario at {s}\n", .{path});
        return;
    }
    try ctx.out.writeAll("Usage: factory holdout list <project_id> | factory holdout add <project_id> <name> <script_cmd>\n");
}

fn cmdAudit(ctx: *Context, _: args_mod.ArgView) !void {
    var rep = try audit.runNightlyAudit(ctx.ledger);
    defer rep.deinit(ctx.gpa);
    try ctx.out.print("Nightly Audit complete: scanned={d} graduation_candidates={d} report={s}\n", .{
        rep.total_events, rep.graduation_candidates, rep.report_path,
    });
    for (rep.patterns) |p| {
        if (p.count == 0) continue;
        const tag = if (p.count >= audit.graduation_threshold) "GRADUATE" else "WATCH";
        try ctx.out.print("  [{s}] {s} ({d}x) -> {s}\n", .{ tag, p.event_kind, p.count, p.remediation });
    }
}

fn cmdCi(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 1 and std.mem.eql(u8, argv.items[0], "sync")) {
        const flags = args_mod.ArgView.init(argv.items[1..]);
        const sum = try ci_watch.syncGitHubCi(ctx.ledger, flags.strOr("--project", "META"), flags.str("--repo"), null);
        return ctx.out.print("GitHub CI sync: checked={d} failures={d} incidents_opened={d} main_red={s}\n", .{
            sum.runs_checked, sum.failures_detected, sum.incidents_opened, if (sum.main_ci_red) "true" else "false",
        });
    }
    try ctx.out.writeAll("Usage: kobo ci sync [--project META] [--repo owner/name]\n");
}

fn cmdGate(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.items.len >= 1 and std.mem.eql(u8, argv.items[0], "list")) {
        for (ctx.ledger.gates.items) |g| {
            try ctx.out.print("{s} [{s}] ({s}) {s}/{s}: {s}\n", .{ g.id, @tagName(g.status), @tagName(g.category), g.project_id, g.ticket_id, g.prompt });
        }
        return;
    }
    if (argv.items.len >= 4 and std.mem.eql(u8, argv.items[0], "resolve")) {
        const flags = args_mod.ArgView.init(argv.items[4..]);
        const g = try ctx.ledger.resolveHumanGate(argv.items[1], std.mem.eql(u8, argv.items[2], "approve"), argv.items[3], flags.intOr(u64, "--budget", 0));
        try ctx.out.print("Resolved {s} -> {s}\n", .{ g.id, @tagName(g.status) });
        return;
    }
    try ctx.out.writeAll("Usage: factory gate list | factory gate resolve <gate_id> <approve|reject> <note> [--budget <cents>]\n");
}

fn cmdStatus(ctx: *Context, argv: args_mod.ArgView) !void {
    if (argv.has("--json")) {
        const j = try ctx.ledger.serializeJsonAlloc(ctx.gpa);
        defer ctx.gpa.free(j);
        try ctx.out.writeAll(j);
        try ctx.out.writeByte('\n');
        return;
    }
    try ctx.out.print("Meta-Factory Status (state={s})\nProjects ({d}):\n", .{ ctx.state_dir, ctx.ledger.projects.items.len });
    for (ctx.ledger.projects.items) |p| {
        try ctx.out.print("  - {s}: {s} | active={s} | prev={s} | budget={d}/{d}c\n", .{ p.id, p.name, p.active_sha, p.previous_good_sha, p.spent_cents, p.budget_cents });
    }
    try ctx.out.print("Tickets ({d}):\n", .{ctx.ledger.tickets.items.len});
    for (ctx.ledger.tickets.items) |t| {
        try ctx.out.print("  - {s} [{s}] P{d} {s}: {s}\n", .{ t.id, @tagName(t.stage), t.priority, @tagName(t.kind), t.title });
    }
    try ctx.out.print("Human Gates ({d}):\n", .{ctx.ledger.gates.items.len});
    for (ctx.ledger.gates.items) |g| {
        try ctx.out.print("  - {s} [{s}] ({s}) {s}: {s}\n", .{ g.id, @tagName(g.status), @tagName(g.category), g.ticket_id, g.prompt });
    }
}

fn cmdGateway(ctx: *Context, argv: args_mod.ArgView) !void {
    var gw = try gateway_mod.Gateway.init(ctx.gpa, ctx.io, ctx.state_dir);
    defer gw.deinit();
    if (argv.items.len == 0) return ctx.out.writeAll("Usage: factory gateway status [--json] | set-magpie <url> | dispatch <group> <prompt>\n");

    const sub = argv.items[0];
    if (std.mem.eql(u8, sub, "status")) return printGatewayStatus(ctx, &gw, argv.has("--json"));
    if (std.mem.eql(u8, sub, "set-magpie") and argv.items.len >= 2) {
        gw.default_magpie_endpoint = try gw.arena.allocator().dupe(u8, argv.items[1]);
        try gw.save();
        return ctx.out.print("Configured Magpie LLM Gateway endpoint: {s}\n", .{gw.default_magpie_endpoint});
    }
    if (std.mem.eql(u8, sub, "dispatch") and argv.items.len >= 3) {
        const flags = args_mod.ArgView.init(argv.items[3..]);
        const run_id = try std.fmt.allocPrint(ctx.gpa, "gw-cli-{d}", .{ctx.ledger.next_seq});
        defer ctx.gpa.free(run_id);
        var res = try gw.dispatch(argv.items[1], flags.strOr("--cwd", "."), argv.items[2], run_id);
        defer res.deinit(ctx.gpa);
        try ctx.out.print("Dispatched group={s} winner={s} attempts={d} failovers={d} passed={s} ({d}ms)\nReceipt: {s}\n", .{
            res.group, res.selected_profile_id, res.attempts, res.failovers, if (res.outcome.passed) "true" else "false", res.outcome.duration_ms, res.outcome.receipt_path,
        });
        if (res.outcome.stdout.len > 0) try ctx.out.print("--- stdout ---\n{s}\n", .{res.outcome.stdout});
        return;
    }
    try ctx.out.writeAll("Usage: factory gateway status [--json] | set-magpie <url> | dispatch <group> <prompt>\n");
}

fn printGatewayStatus(ctx: *Context, gw: *const gateway_mod.Gateway, as_json: bool) !void {
    if (as_json) {
        const j = try gw.serializeJsonAlloc(ctx.gpa);
        defer ctx.gpa.free(j);
        try ctx.out.writeAll(j);
        try ctx.out.writeByte('\n');
        return;
    }
    try ctx.out.print("Unified Agent Gateway (state={s})\nMagpie LLM Gateway Endpoint: {s}\nProfiles ({d}):\n", .{
        ctx.state_dir,
        if (gw.default_magpie_endpoint.len > 0) gw.default_magpie_endpoint else "(direct / agent default)",
        gw.profiles.items.len,
    });
    for (gw.profiles.items) |prof| {
        try ctx.out.print("  - {s}: kind={s} approval={s} cooldown_until={d}\n", .{ prof.id, @tagName(prof.kind), @tagName(prof.approval_mode), prof.cooldown_until });
    }
    try ctx.out.print("Routing Groups ({d}):\n", .{gw.groups.items.len});
    for (gw.groups.items) |grp| {
        try ctx.out.print("  - {s} [{s}]: ", .{ grp.name, @tagName(grp.strategy) });
        for (grp.members, 0..) |m, idx| {
            if (idx > 0) try ctx.out.writeAll(" -> ");
            try ctx.out.writeAll(m);
        }
        try ctx.out.writeByte('\n');
    }
}

fn cmdServe(ctx: *Context, argv: args_mod.ArgView) !void {
    try ctx.out.flush();
    try http_server.serve(ctx.ledger, argv.strOr("--host", "127.0.0.1"), argv.intOr(u16, "--port", 8787), ctx.getEnv("FACTORY_API_TOKEN"));
}

fn cmdMcp(ctx: *Context, _: args_mod.ArgView) !void {
    try ctx.out.flush();
    try mcp.serveStdio(ctx.ledger);
}

const step_value_flags = [_][]const u8{
    "--project",      "--max-steps",   "--concurrency", "--sandbox",
    "--impl-cmd",     "--verify-cmd",  "--review-cmd",  "--holdout-cmd",
    "--research-cmd", "--release-cmd",
};

fn parseStepHooks(ctx: *const Context, flags: args_mod.ArgView, default_sandbox_auto: bool) blueprint.StepHooks {
    var backend: sandbox_mod.SandboxBackend = if (default_sandbox_auto) .auto else .none;
    if (flags.has("--worktree")) backend = .none;
    if (flags.str("--sandbox")) |sb| backend = sandbox_mod.backendFromString(sb) orelse backend;

    return .{
        .implement_cmd = flags.str("--impl-cmd"),
        .verify_cmd = flags.str("--verify-cmd"),
        .review_cmd = flags.str("--review-cmd"),
        .holdout_cmd = flags.str("--holdout-cmd"),
        .research_poc_cmd = flags.str("--research-cmd"),
        .release_cmd = flags.str("--release-cmd"),
        .use_worktree = flags.has("--worktree"),
        .sandbox_policy = .{ .backend = backend, .home_dir = ctx.getEnv("HOME") orelse "/tmp" },
    };
}

fn printUsage(out: *Io.Writer) !void {
    try out.writeAll(
        \\Kobo (工房) — Zig 0.16 Self-Bootstrapping Software Factory (rararulab/kobo)
        \\
        \\Usage: kobo [--state-dir <path>] <command> [args]   (alias: factory)
        \\
        \\Commands:
        \\  init                        Initialize durable ledger
        \\  bootstrap                   Run end-to-end self-bootstrap verification loop
        \\  spawn <id> <name> <dir> [--stack zig|rust|go|typescript]  Spawn Paved-Road service + Quality Pack
        \\  project register ...        Register a managed project & BYOA runner config
        \\  ask <pid> "<req>" [--run]   Decompose requirement + lock hidden acceptance holdouts
        \\  ticket create ...           Create a feature/bug/research/incident ticket
        \\  tick [ticket_id] [flags]    Advance one deterministic blueprint step
        \\  run [--concurrency N]       Run parallel sandboxed worker pool
        \\  loop [--once] [--audit] [--self-upgrade]  Run autonomous self-bootstrap cycle
        \\  self-upgrade [--run|--unfreeze]           Run or inspect A/B Canary self-upgrade
        \\  daemon [--interval 300] [--out plist]     Generate macOS launchd plist for 24/7 loop
        \\  research <pid> <tid> ...    Run time-boxed PoC research & write ADR + Knowledge
        \\  ops ingest ...              Ingest prod alert (dedup + P0 auto-rollback + SRE ticket)
        \\  holdout list|add ...        Inspect or lock external isolated black-box holdout scenarios
        \\  audit                       Run Magpie-style nightly postmortem & 3-strikes graduation audit
        \\  ci sync [--repo o/r]        Sync GitHub Actions CI failures into Kobo incident ledger
        \\  gate list | resolve ...     Inspect or approve/reject async Human Gates
        \\  status [--json]             Print factory ledger status
        \\  gateway status|set-magpie|dispatch  Manage Unified Multi-Agent Gateway
        \\  sandbox                     Show active sandbox isolation backend (docker/k8s/seatbelt)
        \\  serve [--host] [--port]     Start HTTP Control Plane + Mobile Gate UI + /metrics
        \\  mcp                         Start MCP JSON-RPC 2.0 stdio server for BYOA agents
        \\
    );
}
