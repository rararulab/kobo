const std = @import("std");
const Io = std.Io;
const limits = @import("core/limits.zig");
const model = @import("core/model.zig");
const transition = @import("core/transition.zig");
const machines = @import("core/machines.zig");
const ledger_mod = @import("core/ledger.zig");
const blueprint = @import("engine/blueprint.zig");
const ops = @import("engine/ops.zig");

// matklad / TigerStyle Seeded Deterministic Simulation Test (DST):
// Drives randomized interleavings of ticket creation, verification failures,
// retry-breaker -> Research-to-Unblock, budget-breaker -> Human Gate,
// alert storms, P0 rollbacks, and gate resolutions under a fixed PRNG seed.
// Any failure prints the exact seed for 100% deterministic replay.
test "deterministic simulation preserves all factory invariants across randomized interleavings" {
    const seed: u64 = 0xFACC_7012_2026_0001;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-dst";
    const adr_dir = ".factory/test-dst/adrs";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();

    _ = try l.registerProject(.{
        .id = "SIM",
        .name = "DST Simulated Service",
        .repo_path = ".",
        .budget_cents = 50_000,
        .active_sha = "sim-sha-0",
        .previous_good_sha = "sim-sha-base",
        .gitops_deploy_cmd = "true",
        .gitops_rollback_cmd = "true",
        .blueprint = .{
            .max_verify_retries = 2,
            .max_research_rounds = 2,
            .default_ticket_budget_cents = 250,
        },
    });

    // Seed 6 tickets with varying budgets (including 1 zero-budget ticket to trigger budget gate)
    for (0..6) |idx| {
        const title = try std.fmt.allocPrint(gpa, "DST ticket #{d}", .{idx + 1});
        defer gpa.free(title);
        const budget: u64 = if (idx == 5) 0 else 250;
        _ = try l.createTicket("SIM", title, "Simulated workload", .feature, @intCast(idx % 3), budget);
    }

    // Run 120 deterministic randomized events
    const total_events: u32 = 120;
    for (0..total_events) |step_idx| {
        const action = rand.intRangeAtMost(u8, 0, 9);

        if (action <= 6) {
            // Advance a runnable ticket with randomized pass/fail verification outcomes
            if (blueprint.pickNextRunnable(&l, "SIM")) |t| {
                const tid = t.id;
                const prev = t.stage;
                const verify_passes = rand.intRangeAtMost(u8, 0, 2) != 0; // 66% pass, 33% fail
                const sha = try std.fmt.allocPrint(gpa, "sim-sha-{d}", .{step_idx + 1});
                defer gpa.free(sha);

                const res = try blueprint.tickTicket(&l, tid, .{
                    .implement_cmd = "true",
                    .verify_cmd = if (verify_passes) "true" else "false",
                    .review_cmd = "true",
                    .holdout_cmd = "true",
                    .research_poc_cmd = "true",
                    .release_cmd = "true",
                    .adr_dir = adr_dir,
                    .candidate_sha_override = sha,
                });

                // Paired invariant check: every transition must be strictly legal!
                limits.assertFmt(
                    blueprint.isLegalTransition(prev, res.new_stage),
                    "seed=0x{x} step={d} illegal transition {s} -> {s}",
                    .{ seed, step_idx, @tagName(prev), @tagName(res.new_stage) },
                );
            }
        } else if (action == 7 or action == 8) {
            // Inject randomized alert storm (same fingerprint repeated to verify dedup + P0 rollback)
            const cur_sha = try gpa.dupe(u8, l.findProject("SIM").?.active_sha);
            defer gpa.free(cur_sha);
            const prev_good = try gpa.dupe(u8, l.findProject("SIM").?.previous_good_sha);
            defer gpa.free(prev_good);

            const fp = if (rand.boolean()) "dst_err_alpha" else "dst_err_beta";
            const sev: model.Severity = if (rand.intRangeAtMost(u8, 0, 3) == 0) .p0 else .p1;

            const r = try ops.ingestAlert(&l, .{
                .project_id = "SIM",
                .fingerprint = fp,
                .release_sha = cur_sha,
                .severity = sev,
                .summary = "Simulated production anomaly",
            });

            // Invariant: if P0 rolled back, active_sha MUST immediately equal previous_good_sha
            if (!r.deduplicated and r.rolled_back) {
                limits.assertFmt(
                    std.mem.eql(u8, l.findProject("SIM").?.active_sha, prev_good),
                    "seed=0x{x} P0 rollback failed to restore previous_good_sha",
                    .{seed},
                );
            }
        } else {
            // Randomly approve any pending human gate with extra budget
            for (l.gates.items) |g| {
                if (g.status == .pending) {
                    _ = try l.resolveHumanGate(g.id, true, "DST founder approved", 300);
                    break;
                }
            }
        }
    }

    // Global post-simulation invariants:
    // 1. No duplicate open incidents for the same (project, fingerprint, release_sha)
    for (l.incidents.items, 0..) |inc_a, i| {
        if (inc_a.status == .resolved) continue;
        for (l.incidents.items[i + 1 ..]) |inc_b| {
            if (inc_b.status == .resolved) continue;
            const dup = std.mem.eql(u8, inc_a.project_id, inc_b.project_id) and
                std.mem.eql(u8, inc_a.fingerprint, inc_b.fingerprint) and
                std.mem.eql(u8, inc_a.release_sha, inc_b.release_sha);
            limits.assertFmt(!dup, "seed=0x{x} duplicate open incident detected: {s}", .{ seed, inc_a.fingerprint });
        }
    }

    // 2. Bounded counts never exceed global limits
    limits.assert(l.projects.items.len <= limits.max_projects);
    limits.assert(l.tickets.items.len <= limits.max_tickets);
    // 3. Simulation made real progress (at least 1 ticket converged to live)
    var live_count: u32 = 0;
    for (l.tickets.items) |t| {
        if (t.stage == .live) live_count += 1;
    }
    try std.testing.expect(live_count >= 1);
}

// Pure Sans-I/O Deterministic Simulation Test (ZERO disk, ZERO subprocesses, ZERO file paths):
// Drives 10,000 randomized steps across Blueprint transitions, SelfUpgradeMachine, AuditMachine,
// TamperPolicy, and OpsAlertDecision under a fixed PRNG seed in <2ms.
test "sans-io deterministic simulation verifies 10,000 state-machine steps with zero I/O" {
    const seed: u64 = 0x5A15_1000_2026_0002;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var up: machines.SelfUpgradeMachine = .{};
    var aud: machines.AuditMachine = .{};
    var stage: model.Stage = .queued;
    var retries: u32 = 0;
    var rounds: u32 = 0;

    for (0..10_000) |_| {
        // 1. Pure Blueprint transition invariant
        const prev = stage;
        const dec = switch (stage) {
            .queued => transition.onQueued(if (rand.boolean()) .feature else .research),
            .researching => blk: {
                rounds += 1;
                break :blk transition.onResearch(rand.boolean(), rounds, 2);
            },
            .implementing => transition.onImplement(rand.intRangeAtMost(u8, 0, 3) != 0, false, false, retries, 2),
            .verifying => transition.onVerify(rand.boolean(), retries, 2),
            .reviewing => transition.onReview(rand.boolean()),
            .holdout => transition.onHoldout(rand.boolean(), retries, 2),
            .releasing => transition.onRelease(rand.boolean()),
            else => transition.TransitionDecision{ .next_stage = .queued, .note = "reset" },
        };
        if (prev.isRunnable()) limits.assert(transition.isLegalTransition(prev, dec.next_stage));
        if (dec.reset_verify_retries) retries = 0;
        if (dec.increment_verify_retries) retries += 1;
        stage = if (dec.next_stage.isTerminal() or dec.next_stage == .waiting_human) blk: {
            retries = 0;
            rounds = 0;
            break :blk .queued;
        } else dec.next_stage;

        // 2. Pure SelfUpgradeMachine invariant (never promotes while frozen; >=2 failures always freezes)
        const eff = up.step(.begin);
        if (eff == .emit_freeze_alert) {
            limits.assert(up.frozen);
            if (rand.intRangeAtMost(u8, 0, 4) == 0) _ = up.step(.unfreeze);
        } else {
            limits.assert(eff == .run_build and !up.frozen);
            if (rand.boolean()) {
                limits.assert(up.step(.build_ok) == .run_canary);
                if (rand.boolean()) {
                    limits.assert(up.step(.canary_ok) == .promote_atomic);
                    limits.assert(up.consecutive_failures == 0 and !up.frozen);
                } else {
                    _ = up.step(.canary_fail);
                    limits.assert(up.consecutive_failures < machines.max_consecutive_upgrade_failures or up.frozen);
                }
            } else {
                _ = up.step(.build_fail);
                limits.assert(up.consecutive_failures < machines.max_consecutive_upgrade_failures or up.frozen);
            }
        }

        // 3. Pure Audit & Tamper & Ops invariants
        aud.ingestRecord(if (rand.boolean()) "blueprint.verify_failed" else "blueprint.tamper_blocked");
        limits.assert(machines.countProtectedViolations("src/tools/lint.zig\n", .feature) == 1);
        limits.assert(machines.countProtectedViolations("src/tools/lint.zig\n", .maintenance) == 0);
        const od = machines.decideOpsAlert(rand.boolean(), .p0, true);
        limits.assert(od.deduplicated != od.should_rollback);
    }

    try std.testing.expectEqual(@as(u32, 10_000), aud.total_events);
    try std.testing.expect(aud.graduationCandidates() >= 1);
    try std.testing.expect(up.upgrades_succeeded >= 100);
}
