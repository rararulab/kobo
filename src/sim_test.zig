const std = @import("std");
const limits = @import("core/limits.zig");
const model = @import("core/model.zig");
const ledger_mod = @import("core/ledger.zig");
const blueprint = @import("engine/blueprint.zig");
const scheduler = @import("engine/scheduler.zig");
const acceptance = @import("engine/acceptance.zig");
const ops = @import("engine/ops.zig");
const audit = @import("engine/audit.zig");
const self_upgrade = @import("engine/self_upgrade.zig");
const ci_watch = @import("engine/ci_watch.zig");
const github = @import("engine/github.zig");

// True TigerBeetle-style 100% Zero-I/O Full-Stack Deterministic Simulation Test (DST):
// ZERO disk, ZERO temp directories, ZERO subprocesses, ZERO `std.Io`.
// Drives the ENTIRE `core/` + `engine/` stack (in-memory Ledger + Blueprint + Scheduler +
// Ops + Acceptance + Audit + SelfUpgrade + CiWatch) across randomized interleavings and fault injection!
test "full-stack zero-I/O DST verifies core + engine invariants across 2,000 randomized events" {
    const seed: u64 = 0x5A15_1000_2026_0003;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const gpa = std.testing.allocator;

    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    var q = scheduler.ScheduleQueue.init(gpa, 1);
    defer q.deinit();
    var up: self_upgrade.SelfUpgradeMachine = .{};
    var aud: audit.AuditMachine = .{};

    _ = try l.registerProject(.{
        .id = "SIM",
        .name = "Sans-I/O Simulated Service",
        .repo_path = ".",
        .budget_cents = 500_000,
        .active_sha = "sim-sha-0",
        .previous_good_sha = "sim-sha-base",
        .blueprint = .{ .max_verify_retries = 2, .max_research_rounds = 2, .default_ticket_budget_cents = 300 },
    });
    for (0..8) |idx| {
        const title = try std.fmt.allocPrint(gpa, "DST ticket #{d}", .{idx + 1});
        defer gpa.free(title);
        _ = try l.createTicket("SIM", title, "Simulated workload", .feature, @intCast(idx % 3), if (idx == 7) 0 else 300);
    }

    for (0..2_000) |step_idx| {
        l.setClock(@intCast(1_700_000_000 + step_idx));
        const action = rand.intRangeAtMost(u8, 0, 11);

        if (action <= 7) {
            if (try q.claimNext(&l, "SIM")) |tid| {
                defer gpa.free(tid);
                defer q.releaseTicket(tid);
                try simulateBlueprintStep(gpa, &l, tid, step_idx, rand);
            }
        } else if (action == 8 or action == 9) {
            try simulateOpsStorm(gpa, &l, rand);
        } else if (action == 10) {
            for (l.gates.items) |g| {
                if (g.status == .pending) {
                    _ = try l.resolveHumanGate(g.id, true, "DST approved", 400);
                    break;
                }
            }
        } else {
            simulateSelfUpgrade(&up, rand);
        }

        if (step_idx % 200 == 199) {
            const jsonl = try l.drainPendingEventsJsonlAlloc(gpa);
            defer gpa.free(jsonl);
            aud.ingestJsonl(jsonl);

            // Simulate crash + atomic snapshot reload roundtrip in memory!
            const snap = try l.serializeJsonAlloc(gpa);
            defer gpa.free(snap);
            var reloaded = ledger_mod.Ledger.init(gpa);
            try reloaded.loadSnapshotBytes(snap);
            l.deinit();
            l = reloaded;
        }
    }

    assertNoDuplicateOpenIncidents(&l);
    limits.assert(l.projects.items.len <= limits.max_projects);
    limits.assert(l.tickets.items.len <= limits.max_tickets);
    limits.assert(acceptance.countProtectedViolations("src/tools/lint.zig\n", .feature) == 1);
    limits.assert(ci_watch.decideCiRun("main", "failure").blocks_self_upgrade);
    limits.assert(!ci_watch.decideCiRun("factory/META-T5", "failure").should_alert);
    limits.assert(!ci_watch.decideCiRunEvent("feat/pr", "failure", "pull_request").should_alert);
    const gh_sync = try github.applyIssuesJson(&l, "SIM", "[{\"number\":99,\"title\":\"Fix DST edge\",\"body\":\"sim\",\"url\":\"https://example/99\"}]");
    limits.assert(gh_sync.tickets_created == 1 and github.hasIngestedIssue(&l, "SIM", 99));
    const gh_ticket = l.tickets.items[l.tickets.items.len - 1];
    const gh_path = [_]model.Stage{ .queued, .implementing, .verifying, .waiting_human, .implementing, .holdout, .releasing, .implementing, .releasing, .live };
    var active_label: []const u8 = github.labelForStage(gh_path[0]);
    for (1..gh_path.len) |idx| {
        const prev = gh_path[idx - 1];
        const next = gh_path[idx];
        if (try github.planStageFeedback(gpa, &gh_ticket, prev, next, "dst")) |act_val| {
            var act = act_val;
            defer act.deinit(gpa);
            limits.assert(act.issue_num == 99);
            if (act.remove_label) |rem| limits.assert(std.mem.eql(u8, rem, active_label));
            active_label = act.add_label;
        }
        limits.assert(std.mem.eql(u8, active_label, github.labelForStage(next)));
    }
    limits.assert(std.mem.eql(u8, active_label, github.label_done));
    limits.assert(self_upgrade.shouldSkipUpgrade(.{ .last_good_sha = "sim-sha-ok" }, "sim-sha-ok"));
    limits.assert(!self_upgrade.shouldSkipUpgrade(.{ .frozen = true, .last_good_sha = "sim-sha-ok" }, "sim-sha-ok"));

    try std.testing.expect(scheduler.countStage(&l, .live) >= 1);
    try std.testing.expect(aud.total_events > 0);
    try std.testing.expect(up.upgrades_succeeded >= 10);
}

fn simulateBlueprintStep(gpa: std.mem.Allocator, l: *ledger_mod.Ledger, tid: []const u8, step_idx: usize, rand: std.Random) !void {
    const prev = l.findTicket(tid).?.stage;
    var act = try blueprint.beginStep(l, tid);
    defer act.deinit(gpa);

    const res = switch (act) {
        .completed => |c| c,
        .run_research => try blueprint.applyStepOutcome(l, tid, .{ .research = .{ .record_id = "R-SIM", .poc_passed = rand.boolean(), .adr_path = "sim.md", .decision = "sim" } }),
        .run_implement => blk: {
            const sha = try std.fmt.allocPrint(gpa, "sim-sha-{d}", .{step_idx + 1});
            defer gpa.free(sha);
            break :blk try blueprint.applyStepOutcome(l, tid, .{ .implement = .{ .passed = rand.intRangeAtMost(u8, 0, 4) != 0, .candidate_sha = sha } });
        },
        .run_verify => try blueprint.applyStepOutcome(l, tid, .{ .verify = .{ .passed = rand.intRangeAtMost(u8, 0, 2) != 0 } }),
        .run_review => try blueprint.applyStepOutcome(l, tid, .{ .review = .{ .passed = rand.intRangeAtMost(u8, 0, 4) != 0 } }),
        .run_holdout => try blueprint.applyStepOutcome(l, tid, .{ .holdout = .{ .passed = rand.intRangeAtMost(u8, 0, 3) != 0 } }),
        .run_release => try blueprint.applyStepOutcome(l, tid, .{ .release = .{ .passed = true } }),
    };
    limits.assert(blueprint.isLegalTransition(prev, res.new_stage));
}

fn simulateOpsStorm(gpa: std.mem.Allocator, l: *ledger_mod.Ledger, rand: std.Random) !void {
    const cur_sha = try gpa.dupe(u8, l.findProject("SIM").?.active_sha);
    defer gpa.free(cur_sha);
    const prev_good = try gpa.dupe(u8, l.findProject("SIM").?.previous_good_sha);
    defer gpa.free(prev_good);

    const alert: ops.AlertInput = .{
        .project_id = "SIM",
        .fingerprint = if (rand.boolean()) "dst_err_alpha" else "dst_err_beta",
        .release_sha = cur_sha,
        .severity = if (rand.intRangeAtMost(u8, 0, 3) == 0) .p0 else .p1,
        .summary = "Simulated anomaly",
    };
    const plan = try ops.beginAlert(l, alert);
    const r = try ops.finalizeAlert(l, alert, plan, true);
    if (!r.deduplicated and r.rolled_back) {
        limits.assert(std.mem.eql(u8, l.findProject("SIM").?.active_sha, prev_good));
    }
}

fn simulateSelfUpgrade(up: *self_upgrade.SelfUpgradeMachine, rand: std.Random) void {
    const eff = up.step(.begin);
    if (eff == .emit_freeze_alert) {
        limits.assert(up.frozen);
        if (rand.intRangeAtMost(u8, 0, 3) == 0) _ = up.step(.unfreeze);
        return;
    }
    limits.assert(eff == .run_build and !up.frozen);
    if (!rand.boolean()) {
        _ = up.step(.build_fail);
        limits.assert(up.consecutive_failures < self_upgrade.max_consecutive_failures or up.frozen);
        return;
    }
    limits.assert(up.step(.build_ok) == .run_canary);
    if (rand.boolean()) {
        limits.assert(up.step(.canary_ok) == .promote_atomic);
        limits.assert(up.consecutive_failures == 0 and !up.frozen);
    } else {
        _ = up.step(.canary_fail);
        limits.assert(up.consecutive_failures < self_upgrade.max_consecutive_failures or up.frozen);
    }
}

fn assertNoDuplicateOpenIncidents(l: *const ledger_mod.Ledger) void {
    for (l.incidents.items, 0..) |inc_a, i| {
        if (inc_a.status == .resolved) continue;
        for (l.incidents.items[i + 1 ..]) |inc_b| {
            if (inc_b.status == .resolved) continue;
            const dup = std.mem.eql(u8, inc_a.project_id, inc_b.project_id) and
                std.mem.eql(u8, inc_a.fingerprint, inc_b.fingerprint) and
                std.mem.eql(u8, inc_a.release_sha, inc_b.release_sha);
            limits.assert(!dup);
        }
    }
}

test "regression META-T8: run 46501805446 on factory/META-T5 (01ed47c6) never opens production incident" {
    // Reproduces production alert on 01ed47c6abbcec62fdb5e1dd6a763f130a60c67f where
    // factory/META-T5 failed CI (run 46501805446) while main remained green.
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const pr_decision = ci_watch.decideCiRunEvent("factory/META-T5", "failure", "pull_request");
    try std.testing.expect(!pr_decision.should_alert);
    try std.testing.expect(!pr_decision.blocks_self_upgrade);

    const push_decision = ci_watch.decideCiRunEvent("factory/META-T5", "failure", "push");
    try std.testing.expect(!push_decision.should_alert);
    try std.testing.expect(!push_decision.blocks_self_upgrade);

    const payload =
        \\[
        \\  {"databaseId":46501805446,"workflowName":"Kobo CI & Architectural Gate","headSha":"01ed47c6abbcec62fdb5e1dd6a763f130a60c67f","headBranch":"factory/META-T5","conclusion":"failure","event":"pull_request","url":"https://github.com/rararulab/kobo/actions/runs/46501805446"},
        \\  {"databaseId":46448733751,"workflowName":"Kobo CI & Architectural Gate","headSha":"3dbf9088","headBranch":"main","conclusion":"success","event":"push","url":"https://github.com/rararulab/kobo/actions/runs/46448733751"}
        \\]
    ;
    const sum = try ci_watch.applyCiRunsJson(&l, "META", payload);
    try std.testing.expectEqual(@as(u32, 2), sum.runs_checked);
    try std.testing.expectEqual(@as(u32, 0), sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 0), sum.incidents_opened);
    try std.testing.expect(!sum.main_ci_red);
    try std.testing.expectEqual(@as(usize, 0), l.incidents.items.len);
    try std.testing.expectEqual(@as(usize, 0), l.tickets.items.len);
}

test "regression META-T9: run 46487578681 on factory/META-T5 (e8265570) never opens production incident" {
    // Reproduces production alert on e82655705b5b6f10c60cc47c230d4ddea102aaae where
    // factory/META-T5 failed CI (run 46487578681) while main remained green.
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const pr_decision = ci_watch.decideCiRunEvent("factory/META-T5", "failure", "pull_request");
    try std.testing.expect(!pr_decision.should_alert);
    try std.testing.expect(!pr_decision.blocks_self_upgrade);

    const legacy_decision = ci_watch.decideCiRun("factory/META-T5", "failure");
    try std.testing.expect(!legacy_decision.should_alert);
    try std.testing.expect(!legacy_decision.blocks_self_upgrade);

    const payload =
        \\[
        \\  {"databaseId":46487578681,"workflowName":"Kobo CI & Architectural Gate","headSha":"e82655705b5b6f10c60cc47c230d4ddea102aaae","headBranch":"factory/META-T5","conclusion":"failure","event":"pull_request","url":"https://github.com/rararulab/kobo/actions/runs/46487578681"},
        \\  {"databaseId":46487578682,"workflowName":"Kobo CI & Architectural Gate","headSha":"e82655705b5b6f10c60cc47c230d4ddea102aaae","headBranch":"factory/META-T5","conclusion":"failure","url":"https://github.com/rararulab/kobo/actions/runs/46487578681"},
        \\  {"databaseId":46448733751,"workflowName":"Kobo CI & Architectural Gate","headSha":"3dbf9088","headBranch":"main","conclusion":"success","event":"push","url":"https://github.com/rararulab/kobo/actions/runs/46448733751"}
        \\]
    ;
    const sum = try ci_watch.applyCiRunsJson(&l, "META", payload);
    try std.testing.expectEqual(@as(u32, 3), sum.runs_checked);
    try std.testing.expectEqual(@as(u32, 0), sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 0), sum.incidents_opened);
    try std.testing.expect(!sum.main_ci_red);
    try std.testing.expectEqual(@as(usize, 0), l.incidents.items.len);
    try std.testing.expectEqual(@as(usize, 0), l.tickets.items.len);
}
