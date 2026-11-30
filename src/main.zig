const std = @import("std");
const Io = std.Io;
const factory = @import("factory");
const model = factory.model;
const ledger_mod = factory.ledger;
const gateway_mod = factory.gateway;
const planner_mod = factory.planner;
const blueprint = factory.blueprint;
const research_mod = factory.research;
const ops = factory.ops;
const bootstrap = factory.bootstrap;
const mcp = factory.mcp;
const http_server = factory.http_server;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const raw_args = try init.minimal.args.toSlice(arena);

    var state_dir: []const u8 = ".factory";
    var cmd_args: std.ArrayList([]const u8) = .empty;
    defer cmd_args.deinit(gpa);

    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        if (std.mem.eql(u8, raw_args[i], "--state-dir") and i + 1 < raw_args.len) {
            state_dir = raw_args[i + 1];
            i += 1;
        } else {
            try cmd_args.append(gpa, raw_args[i]);
        }
    }

    var stdout_buf: [8192]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_fw.interface;
    defer out.flush() catch {};

    const args = cmd_args.items;
    if (args.len == 0 or std.mem.eql(u8, args[0], "help") or std.mem.eql(u8, args[0], "--help")) {
        try printUsage(out);
        return;
    }

    var l = try ledger_mod.Ledger.init(gpa, io, state_dir);
    defer l.deinit();

    const sub = args[0];

    if (std.mem.eql(u8, sub, "init")) {
        try l.save();
        try out.print("Initialized Meta-Factory ledger at {s}\n", .{state_dir});
        return;
    }

    if (std.mem.eql(u8, sub, "bootstrap")) {
        _ = try bootstrap.runSelfBootstrap(&l, out);
        return;
    }

    if (std.mem.eql(u8, sub, "spawn")) {
        if (args.len < 4) {
            try out.writeAll("Usage: factory spawn <project_id> <service_name> <target_dir>\n");
            return;
        }
        const pid = args[1];
        const svc_name = args[2];
        const target_dir = args[3];
        try bootstrap.spawnPavedRoadService(gpa, io, target_dir, svc_name);
        _ = try l.registerProject(.{
            .id = pid,
            .name = svc_name,
            .repo_path = target_dir,
            .verify_cmd = "test -f SPEC.md && test -f infra/main.tf",
            .holdout_cmd = "sh holdout/verify.sh",
        });
        try out.print("Spawned Paved-Road multi-cloud project {s} ({s}) at {s}\n", .{ pid, svc_name, target_dir });
        return;
    }

    if (std.mem.eql(u8, sub, "project")) {
        if (args.len >= 5 and std.mem.eql(u8, args[1], "register")) {
            var proj: model.Project = .{
                .id = args[2],
                .name = args[3],
                .repo_path = args[4],
            };
            var j: usize = 5;
            while (j < args.len) : (j += 1) {
                if (std.mem.eql(u8, args[j], "--verify") and j + 1 < args.len) {
                    proj.verify_cmd = args[j + 1];
                    j += 1;
                } else if (std.mem.eql(u8, args[j], "--holdout") and j + 1 < args.len) {
                    proj.holdout_cmd = args[j + 1];
                    j += 1;
                } else if (std.mem.eql(u8, args[j], "--budget") and j + 1 < args.len) {
                    proj.budget_cents = std.fmt.parseInt(u64, args[j + 1], 10) catch 5000;
                    j += 1;
                } else if (std.mem.eql(u8, args[j], "--runner") and j + 1 < args.len) {
                    proj.blueprint.implementer_runner = model.runnerKindFromString(args[j + 1]) orelse .magpie;
                    j += 1;
                } else if (std.mem.eql(u8, args[j], "--cloud") and j + 1 < args.len) {
                    proj.cloud_target = args[j + 1];
                    j += 1;
                }
            }
            const p = try l.registerProject(proj);
            try out.print("Registered project {s} ({s}) repo={s} runner={s}\n", .{
                p.id,
                p.name,
                p.repo_path,
                @tagName(p.blueprint.implementer_runner),
            });
            return;
        }
        try out.writeAll("Usage: factory project register <id> <name> <repo_path> [--verify <cmd>] [--holdout <cmd>] [--budget <cents>] [--runner <magpie|codex|claude|gemini|shell>]\n");
        return;
    }

    if (std.mem.eql(u8, sub, "ask")) {
        if (args.len < 3) {
            try out.writeAll("Usage: factory ask <project_id> \"<requirement>\" [--run] [--worktree] [--max-steps <n>]\n");
            return;
        }
        const pid = args[1];
        const requirement = args[2];
        var auto_run = false;
        var hooks: blueprint.StepHooks = .{};
        var max_steps: usize = 30;

        var j: usize = 3;
        while (j < args.len) : (j += 1) {
            if (std.mem.eql(u8, args[j], "--run")) {
                auto_run = true;
            } else if (std.mem.eql(u8, args[j], "--worktree")) {
                hooks.use_worktree = true;
            } else if (std.mem.eql(u8, args[j], "--max-steps") and j + 1 < args.len) {
                max_steps = std.fmt.parseInt(usize, args[j + 1], 10) catch 30;
                j += 1;
            }
        }

        var plan_res = try planner_mod.intakeRequirement(&l, pid, requirement, null);
        defer plan_res.deinit(gpa);

        try out.print("Factory Planner ({s}) decomposed requirement into {d} ticket(s):\n", .{
            plan_res.winner_profile,
            plan_res.created_ticket_ids.items.len,
        });
        try out.print("Rationale: {s}\n", .{plan_res.rationale});
        for (plan_res.created_ticket_ids.items) |tid| {
            const t = l.findTicket(tid).?;
            try out.print("  + {s} [{s}] P{d}: {s}\n", .{ t.id, @tagName(t.kind), t.priority, t.title });
        }

        if (auto_run) {
            try out.writeAll("\n--- Executing autonomous blueprint loop ---\n");
            try out.flush();
            var step: usize = 0;
            while (step < max_steps) : (step += 1) {
                const next_t = blueprint.pickNextRunnable(&l, pid) orelse break;
                const nid = next_t.id;
                const res = try blueprint.tickTicket(&l, nid, hooks);
                try out.print("[step {d}] {s}: {s} -> {s} ({s})\n", .{
                    step + 1,
                    res.ticket_id,
                    @tagName(res.previous_stage),
                    @tagName(res.new_stage),
                    res.note,
                });
                try out.flush();
            }
        }
        return;
    }

    if (std.mem.eql(u8, sub, "ticket")) {
        if (args.len >= 4 and std.mem.eql(u8, args[1], "create")) {
            const pid = args[2];
            const title = args[3];
            var brief: []const u8 = title;
            var kind: model.TicketKind = .feature;
            var priority: u8 = 2;
            var budget_override: ?u64 = null;

            var j: usize = 4;
            while (j < args.len) : (j += 1) {
                if (std.mem.eql(u8, args[j], "--brief") and j + 1 < args.len) {
                    brief = args[j + 1];
                    j += 1;
                } else if (std.mem.eql(u8, args[j], "--kind") and j + 1 < args.len) {
                    kind = model.ticketKindFromString(args[j + 1]) orelse .feature;
                    j += 1;
                } else if (std.mem.eql(u8, args[j], "--priority") and j + 1 < args.len) {
                    priority = std.fmt.parseInt(u8, args[j + 1], 10) catch 2;
                    j += 1;
                } else if (std.mem.eql(u8, args[j], "--budget") and j + 1 < args.len) {
                    budget_override = std.fmt.parseInt(u64, args[j + 1], 10) catch null;
                    j += 1;
                }
            }
            const t = try l.createTicket(pid, title, brief, kind, priority, budget_override);
            try out.print("Created ticket {s} [{s}] stage={s}\n", .{ t.id, @tagName(t.kind), @tagName(t.stage) });
            return;
        }
        try out.writeAll("Usage: factory ticket create <project_id> <title> [--brief <text>] [--kind <feature|bug|research|incident|maintenance>] [--priority <0-3>] [--budget <cents>]\n");
        return;
    }

    if (std.mem.eql(u8, sub, "tick") or std.mem.eql(u8, sub, "run")) {
        const is_loop = std.mem.eql(u8, sub, "run");
        var ticket_id_opt: ?[]const u8 = null;
        var project_filter: ?[]const u8 = null;
        var max_steps: usize = if (is_loop) 50 else 1;
        var hooks: blueprint.StepHooks = .{};

        var j: usize = 1;
        while (j < args.len) : (j += 1) {
            if (std.mem.eql(u8, args[j], "--project") and j + 1 < args.len) {
                project_filter = args[j + 1];
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--max-steps") and j + 1 < args.len) {
                max_steps = std.fmt.parseInt(usize, args[j + 1], 10) catch 50;
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--impl-cmd") and j + 1 < args.len) {
                hooks.implement_cmd = args[j + 1];
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--verify-cmd") and j + 1 < args.len) {
                hooks.verify_cmd = args[j + 1];
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--review-cmd") and j + 1 < args.len) {
                hooks.review_cmd = args[j + 1];
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--holdout-cmd") and j + 1 < args.len) {
                hooks.holdout_cmd = args[j + 1];
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--research-cmd") and j + 1 < args.len) {
                hooks.research_poc_cmd = args[j + 1];
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--release-cmd") and j + 1 < args.len) {
                hooks.release_cmd = args[j + 1];
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--worktree")) {
                hooks.use_worktree = true;
            } else if (!std.mem.startsWith(u8, args[j], "--") and ticket_id_opt == null) {
                ticket_id_opt = args[j];
            }
        }

        var step: usize = 0;
        while (step < max_steps) : (step += 1) {
            const target_id = if (ticket_id_opt) |tid| tid else blk: {
                const next_t = blueprint.pickNextRunnable(&l, project_filter) orelse break;
                break :blk next_t.id;
            };
            const res = try blueprint.tickTicket(&l, target_id, hooks);
            try out.print("[step {d}] {s}: {s} -> {s} ({s})\n", .{
                step + 1,
                res.ticket_id,
                @tagName(res.previous_stage),
                @tagName(res.new_stage),
                res.note,
            });
            if (!is_loop) break;
            if (ticket_id_opt != null and !res.new_stage.isRunnable()) break;
        }
        if (step == 0) {
            try out.writeAll("No runnable tickets.\n");
        }
        return;
    }

    if (std.mem.eql(u8, sub, "research")) {
        if (args.len < 5) {
            try out.writeAll("Usage: factory research <project_id> <ticket_id> <question> <poc_cmd>\n");
            return;
        }
        const adr_dir = try std.fmt.allocPrint(gpa, "{s}/adrs", .{state_dir});
        defer gpa.free(adr_dir);
        const res = try research_mod.executeResearch(&l, .{
            .project_id = args[1],
            .ticket_id = args[2],
            .question = args[3],
            .hypothesis = "Empirical PoC verifies solution",
            .poc_cmd = args[4],
            .adr_dir = adr_dir,
        });
        try out.print("Research {s} passed={s} adr={s}\n", .{
            res.record_id,
            if (res.poc_passed) "true" else "false",
            res.adr_path,
        });
        return;
    }

    if (std.mem.eql(u8, sub, "ops")) {
        if (args.len >= 7 and std.mem.eql(u8, args[1], "ingest")) {
            const sev = model.severityFromString(args[5]) orelse .p1;
            const res = try ops.ingestAlert(&l, .{
                .project_id = args[2],
                .fingerprint = args[3],
                .release_sha = args[4],
                .severity = sev,
                .summary = args[6],
            });
            try out.print("Incident {s} dedup={s} rolled_back={s} ticket={s} occurrences={d}\n", .{
                res.incident_id,
                if (res.deduplicated) "true" else "false",
                if (res.rolled_back) "true" else "false",
                res.ticket_id,
                res.occurrences,
            });
            return;
        }
        try out.writeAll("Usage: factory ops ingest <project_id> <fingerprint> <release_sha> <p0|p1|p2> <summary>\n");
        return;
    }

    if (std.mem.eql(u8, sub, "gate")) {
        if (args.len >= 2 and std.mem.eql(u8, args[1], "list")) {
            for (l.gates.items) |g| {
                try out.print("{s} [{s}] ({s}) {s}/{s}: {s}\n", .{
                    g.id,
                    @tagName(g.status),
                    @tagName(g.category),
                    g.project_id,
                    g.ticket_id,
                    g.prompt,
                });
            }
            return;
        }
        if (args.len >= 5 and std.mem.eql(u8, args[1], "resolve")) {
            const gate_id = args[2];
            const approve = std.mem.eql(u8, args[3], "approve");
            const note = args[4];
            var extra_budget: u64 = 0;
            var j: usize = 5;
            while (j < args.len) : (j += 1) {
                if (std.mem.eql(u8, args[j], "--budget") and j + 1 < args.len) {
                    extra_budget = std.fmt.parseInt(u64, args[j + 1], 10) catch 0;
                    j += 1;
                }
            }
            const g = try l.resolveHumanGate(gate_id, approve, note, extra_budget);
            try out.print("Resolved {s} -> {s}\n", .{ g.id, @tagName(g.status) });
            return;
        }
        try out.writeAll("Usage: factory gate list | factory gate resolve <gate_id> <approve|reject> <note> [--budget <cents>]\n");
        return;
    }

    if (std.mem.eql(u8, sub, "status")) {
        const as_json = args.len >= 2 and std.mem.eql(u8, args[1], "--json");
        if (as_json) {
            const j = try l.serializeJsonAlloc(gpa);
            defer gpa.free(j);
            try out.writeAll(j);
            try out.writeByte('\n');
            return;
        }
        try out.print("Meta-Factory Status (state={s})\n", .{state_dir});
        try out.print("Projects ({d}):\n", .{l.projects.items.len});
        for (l.projects.items) |p| {
            try out.print("  - {s}: {s} | active={s} | prev={s} | budget={d}/{d}c\n", .{
                p.id,
                p.name,
                p.active_sha,
                p.previous_good_sha,
                p.spent_cents,
                p.budget_cents,
            });
        }
        try out.print("Tickets ({d}):\n", .{l.tickets.items.len});
        for (l.tickets.items) |t| {
            try out.print("  - {s} [{s}] P{d} {s}: {s} (next: {s})\n", .{
                t.id,
                @tagName(t.stage),
                t.priority,
                @tagName(t.kind),
                t.title,
                t.next_step,
            });
        }
        try out.print("Human Gates ({d}):\n", .{l.gates.items.len});
        for (l.gates.items) |g| {
            try out.print("  - {s} [{s}] ({s}) {s}: {s}\n", .{
                g.id,
                @tagName(g.status),
                @tagName(g.category),
                g.ticket_id,
                g.prompt,
            });
        }
        return;
    }

    if (std.mem.eql(u8, sub, "serve")) {
        var host: []const u8 = "127.0.0.1";
        var port: u16 = 8787;
        var j: usize = 1;
        while (j < args.len) : (j += 1) {
            if (std.mem.eql(u8, args[j], "--host") and j + 1 < args.len) {
                host = args[j + 1];
                j += 1;
            } else if (std.mem.eql(u8, args[j], "--port") and j + 1 < args.len) {
                port = std.fmt.parseInt(u16, args[j + 1], 10) catch 8787;
                j += 1;
            }
        }
        try out.flush();
        try http_server.serve(&l, host, port);
        return;
    }

    if (std.mem.eql(u8, sub, "gateway")) {
        var gw = try gateway_mod.Gateway.init(gpa, io, state_dir);
        defer gw.deinit();

        if (args.len >= 2 and std.mem.eql(u8, args[1], "status")) {
            const as_json = args.len >= 3 and std.mem.eql(u8, args[2], "--json");
            if (as_json) {
                const j = try gw.serializeJsonAlloc(gpa);
                defer gpa.free(j);
                try out.writeAll(j);
                try out.writeByte('\n');
                return;
            }
            try out.print("Unified Agent Gateway (state={s})\n", .{state_dir});
            try out.print("Magpie LLM Gateway Endpoint: {s}\n", .{if (gw.default_magpie_endpoint.len > 0) gw.default_magpie_endpoint else "(direct / agent default)"});
            try out.print("Profiles ({d}):\n", .{gw.profiles.items.len});
            for (gw.profiles.items) |prof| {
                try out.print("  - {s}: kind={s} approval={s} model={s} cooldown_until={d} enabled={s}\n", .{
                    prof.id,
                    @tagName(prof.kind),
                    @tagName(prof.approval_mode),
                    if (prof.model.len > 0) prof.model else "default",
                    prof.cooldown_until,
                    if (prof.enabled) "true" else "false",
                });
            }
            try out.print("Routing Groups ({d}):\n", .{gw.groups.items.len});
            for (gw.groups.items) |grp| {
                try out.print("  - {s} [{s}]: ", .{ grp.name, @tagName(grp.strategy) });
                for (grp.members, 0..) |m, idx| {
                    if (idx > 0) try out.writeAll(" -> ");
                    try out.writeAll(m);
                }
                try out.writeByte('\n');
            }
            return;
        }

        if (args.len >= 3 and std.mem.eql(u8, args[1], "set-magpie")) {
            gw.default_magpie_endpoint = try gw.arena.allocator().dupe(u8, args[2]);
            try gw.save();
            try out.print("Configured Magpie LLM Gateway endpoint: {s}\n", .{gw.default_magpie_endpoint});
            return;
        }

        if (args.len >= 4 and std.mem.eql(u8, args[1], "dispatch")) {
            const group_name = args[2];
            const prompt = args[3];
            var cwd: []const u8 = ".";
            var j: usize = 4;
            while (j < args.len) : (j += 1) {
                if (std.mem.eql(u8, args[j], "--cwd") and j + 1 < args.len) {
                    cwd = args[j + 1];
                    j += 1;
                }
            }
            const run_id = try std.fmt.allocPrint(gpa, "gw-cli-{d}", .{l.next_seq});
            defer gpa.free(run_id);
            var res = try gw.dispatch(group_name, cwd, prompt, run_id);
            defer res.deinit(gpa);
            try out.print("Dispatched group={s} winner={s} attempts={d} failovers={d} passed={s} ({d}ms)\n", .{
                res.group,
                res.selected_profile_id,
                res.attempts,
                res.failovers,
                if (res.outcome.passed) "true" else "false",
                res.outcome.duration_ms,
            });
            try out.print("Receipt: {s}\n", .{res.outcome.receipt_path});
            if (res.outcome.stdout.len > 0) {
                try out.print("--- stdout ---\n{s}\n", .{res.outcome.stdout});
            }
            if (!res.outcome.passed and res.outcome.stderr.len > 0) {
                try out.print("--- stderr ---\n{s}\n", .{res.outcome.stderr});
            }
            return;
        }

        try out.writeAll("Usage: factory gateway status [--json] | set-magpie <url> | dispatch <group> <prompt> [--cwd <dir>]\n");
        return;
    }

    if (std.mem.eql(u8, sub, "mcp")) {
        try out.flush();
        try mcp.serveStdio(&l);
        return;
    }

    try out.print("Unknown command: {s}\n", .{sub});
    try printUsage(out);
}

fn printUsage(out: *Io.Writer) !void {
    try out.writeAll(
        \\Meta-Factory (Zig 0.16) — Self-Bootstrapping Factory of Factories
        \\
        \\Usage: factory [--state-dir <path>] <command> [args]
        \\
        \\Commands:
        \\  init                        Initialize durable ledger
        \\  bootstrap                   Run end-to-end self-bootstrap verification loop
        \\  spawn <id> <name> <dir>     Spawn a multi-cloud Paved-Road GitOps child service
        \\  project register ...        Register a managed project & BYOA runner config
        \\  ask <pid> "<req>" [--run]   Drop a natural-language requirement; Factory Agent decomposes it into tickets
        \\  ticket create ...           Create a feature/bug/research/incident ticket
        \\  tick [ticket_id] [flags]    Advance one deterministic blueprint step
        \\  run [--project id] [flags]  Run autonomous blueprint loop until live/gated
        \\  research <pid> <tid> ...    Run time-boxed PoC research & write ADR + Knowledge
        \\  ops ingest ...              Ingest prod alert (dedup + P0 auto-rollback + SRE ticket)
        \\  gate list | resolve ...     Inspect or approve/reject async Human Gates
        \\  status [--json]             Print factory ledger status
        \\  gateway status|set-magpie|dispatch  Manage Unified Multi-Agent Gateway & failover pools
        \\  serve [--host] [--port]     Start HTTP Control Plane + Mobile Gate UI + /metrics
        \\  mcp                         Start MCP JSON-RPC 2.0 stdio server for BYOA agents
        \\
    );
}
