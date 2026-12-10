const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const ledger_mod = @import("../../core/ledger.zig");
const ops = @import("../ops.zig");

/// 100% Sans-I/O GitHub Actions CI Failure Decision & Ledger Sync Engine.
/// ZERO `std.Io`, ZERO subprocesses (`gh` execution lives in `src/runtime/lifecycle.zig`).
pub const factory_branch_prefix = "factory/";
pub const default_watch_branch = "main";
pub const fallback_watch_branch = "master";
pub const default_run_limit = "10";
pub const gh_run_json_fields = "databaseId,workflowName,headSha,headBranch,conclusion,event,url";

pub const GhRun = struct {
    databaseId: u64 = 0,
    workflowName: []const u8 = "",
    headSha: []const u8 = "",
    headBranch: []const u8 = "",
    conclusion: []const u8 = "",
    event: []const u8 = "",
    url: []const u8 = "",
};

pub const CiDecision = struct {
    should_alert: bool,
    severity: model.Severity,
    blocks_self_upgrade: bool,
};

pub const CiSyncSummary = struct {
    runs_checked: u32 = 0,
    failures_detected: u32 = 0,
    incidents_opened: u32 = 0,
    incidents_resolved: u32 = 0,
    main_ci_red: bool = false,
    /// A default-branch run failed without running a step: GitHub Actions is down (billing,
    /// spending limit, runners). Such runs are no verdict; Kobo only waits (no self-upgrade).
    ci_outage: bool = false,
};

pub fn isFactoryCandidateBranch(branch: []const u8) bool {
    return std.mem.startsWith(u8, branch, factory_branch_prefix);
}

pub fn isPullRequestEvent(event: []const u8) bool {
    return std.mem.eql(u8, event, "pull_request") or std.mem.eql(u8, event, "pull_request_target");
}

pub fn isDefaultBranch(branch: []const u8) bool {
    return std.mem.eql(u8, branch, default_watch_branch) or std.mem.eql(u8, branch, fallback_watch_branch);
}

pub fn isNonVerdictConclusion(conclusion: []const u8) bool {
    return conclusion.len == 0 or
        std.mem.eql(u8, conclusion, "cancelled") or
        std.mem.eql(u8, conclusion, "skipped") or
        std.mem.eql(u8, conclusion, "stale");
}

pub fn decideCiRun(branch: []const u8, conclusion: []const u8) CiDecision {
    return decideCiRunEvent(branch, conclusion, "");
}

pub fn decideCiRunEvent(branch: []const u8, conclusion: []const u8, event: []const u8) CiDecision {
    const is_failed = std.mem.eql(u8, conclusion, "failure") or std.mem.eql(u8, conclusion, "timed_out");
    if (!is_failed) {
        return .{ .should_alert = false, .severity = .p2, .blocks_self_upgrade = false };
    }
    // Pre-merge PR checks and Kobo's own `factory/*` ticket branches are owned by the
    // ticket's release loop; turning them into production alerts causes incident storms.
    if (isFactoryCandidateBranch(branch) or isPullRequestEvent(event)) {
        return .{ .should_alert = false, .severity = .p2, .blocks_self_upgrade = false };
    }
    const is_main = isDefaultBranch(branch);
    const decision: CiDecision = .{
        .should_alert = true,
        .severity = if (is_main) .p0 else .p1,
        .blocks_self_upgrade = is_main,
    };
    limits.assert(!isFactoryCandidateBranch(branch));
    limits.assert(!isPullRequestEvent(event));
    limits.assert(!isNonVerdictConclusion(conclusion));
    return decision;
}

pub fn applyCiRunsJson(l: *ledger_mod.Ledger, project_id: []const u8, raw_json: []const u8) !CiSyncSummary {
    return applyCiRunsJsonOutages(l, project_id, raw_json, &.{});
}

/// Run ids whose jobs the runtime must read (`gh run view <id> --json jobs`) to tell an outage from
/// a code failure: every failed default-branch push run. Caller frees.
/// ponytail: one `gh` call per failed run, at most `default_run_limit`; cache by run id if it costs.
pub fn outageCandidates(gpa: Allocator, raw_json: []const u8) ![]u64 {
    var parsed = std.json.parseFromSlice([]const GhRun, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidCiJson;
    defer parsed.deinit();
    var ids: std.ArrayList(u64) = .empty;
    errdefer ids.deinit(gpa);
    for (parsed.value) |run| {
        if (!isDefaultBranch(run.headBranch) or !decideCiRunEvent(run.headBranch, run.conclusion, run.event).should_alert) continue;
        try ids.append(gpa, run.databaseId);
    }
    limits.assert(ids.items.len <= parsed.value.len);
    return ids.toOwnedSlice(gpa);
}

const GhJob = struct { conclusion: ?[]const u8 = null, steps: []const struct {} = &.{} };

/// `gh run view --json jobs` of a failed run: true when GitHub started none of its jobs (no job ran
/// a step, as in the 2026-12-08 billing block). A run without jobs is a broken workflow file.
pub fn neverStarted(gpa: Allocator, jobs_json: []const u8) !bool {
    var parsed = std.json.parseFromSlice(struct { jobs: []const GhJob }, gpa, jobs_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidCiJson;
    defer parsed.deinit();
    var counted: u32 = 0;
    for (parsed.value.jobs) |job| {
        if (std.mem.eql(u8, job.conclusion orelse "", "skipped")) continue;
        if (job.steps.len > 0) return false;
        counted += 1;
    }
    return counted > 0;
}

/// `applyCiRunsJson`, with `outage_ids` (runs that never started) taken as no verdict.
pub fn applyCiRunsJsonOutages(l: *ledger_mod.Ledger, project_id: []const u8, raw_json: []const u8, outage_ids: []const u64) !CiSyncSummary {
    limits.assert(project_id.len > 0);
    var parsed = std.json.parseFromSlice([]const GhRun, l.gpa, raw_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidCiJson;
    defer parsed.deinit();

    var seen_latest: std.StringHashMapUnmanaged(void) = .empty;
    defer freeStringSet(l.gpa, &seen_latest);

    var sum: CiSyncSummary = .{};
    for (parsed.value) |run| {
        sum.runs_checked += 1;
        if (isFactoryCandidateBranch(run.headBranch) or isPullRequestEvent(run.event)) continue;
        if (isNonVerdictConclusion(run.conclusion)) continue;
        if (std.mem.indexOfScalar(u64, outage_ids, run.databaseId) != null) {
            sum.ci_outage = true;
            continue;
        }

        const wf = if (run.workflowName.len > 0) run.workflowName else "default";
        if (try markLatestSeen(l.gpa, &seen_latest, wf, run.headBranch)) continue;
        if (std.mem.eql(u8, run.conclusion, "success")) {
            if (isDefaultBranch(run.headBranch)) sum.incidents_resolved += try resolveRecoveredCi(l, project_id, wf, run);
            continue;
        }

        const dec = decideCiRunEvent(run.headBranch, run.conclusion, run.event);
        if (!dec.should_alert) continue;
        sum.failures_detected += 1;
        if (dec.blocks_self_upgrade) sum.main_ci_red = true;

        const opened = try recordCiIncident(l, project_id, wf, run, dec.severity);
        if (opened) sum.incidents_opened += 1;
    }
    return sum;
}

fn recordCiIncident(l: *ledger_mod.Ledger, project_id: []const u8, wf: []const u8, run: GhRun, severity: model.Severity) !bool {
    const fp = try std.fmt.allocPrint(l.gpa, "ci:{s}", .{wf});
    defer l.gpa.free(fp);
    const sha = if (run.headSha.len > 0) run.headSha else "HEAD";
    const msg = try std.fmt.allocPrint(l.gpa, "GitHub Actions CI failed on {s} ({s}): {s}", .{ run.headBranch, run.workflowName, run.url });
    defer l.gpa.free(msg);

    const alert: ops.AlertInput = .{
        .project_id = project_id,
        .fingerprint = fp,
        .release_sha = sha,
        .severity = severity,
        .summary = msg,
    };
    var plan = try ops.beginAlert(l, alert);
    plan.should_run_rollback = false; // a red CI run deployed nothing: there is nothing to roll back
    const res = try ops.finalizeAlert(l, alert, plan, false);
    return !res.deduplicated;
}

/// The workflow's latest default-branch run is green: its CI incidents are over. Resolves them and
/// cancels their not-yet-finished fix tickets (nothing left to fix). Returns how many it resolved.
fn resolveRecoveredCi(l: *ledger_mod.Ledger, project_id: []const u8, wf: []const u8, run: GhRun) !u32 {
    const fp = try std.fmt.allocPrint(l.gpa, "ci:{s}", .{wf});
    defer l.gpa.free(fp);
    const note = try std.fmt.allocPrint(l.gpa, "CI recovered: {s} green on {s} at {s}", .{ wf, run.headBranch, run.headSha });
    defer l.gpa.free(note);
    var n: u32 = 0;
    for (l.incidents.items) |*inc| {
        if (inc.status == .resolved or !std.mem.eql(u8, inc.fingerprint, fp) or !std.mem.eql(u8, inc.project_id, project_id)) continue;
        inc.status = .resolved;
        inc.updated_at = l.nowUnix();
        try l.appendEvent("ops.incident_auto_resolved", "ci-watch", project_id, inc.id, note);
        n += 1;
        const t = l.findTicket(inc.ticket_id) orelse continue;
        if (t.stage.isTerminal()) continue;
        t.stage = .cancelled;
        t.next_step = try l.dupeStr(note);
        try l.appendEvent("ticket.auto_cancelled", "ci-watch", project_id, t.id, note);
    }
    limits.assert(n <= l.incidents.items.len);
    return n;
}

fn markLatestSeen(
    gpa: Allocator,
    set: *std.StringHashMapUnmanaged(void),
    workflow: []const u8,
    branch: []const u8,
) !bool {
    const key = try std.fmt.allocPrint(gpa, "{s}\x00{s}", .{ workflow, branch });
    if (set.contains(key)) {
        gpa.free(key);
        return true;
    }
    errdefer gpa.free(key);
    try set.put(gpa, key, {});
    return false;
}

fn freeStringSet(gpa: Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |key_ptr| gpa.free(key_ptr.*);
    set.deinit(gpa);
}

test "Sans-I/O ci_watch detects failed main CI, deduplicates polls, and blocks self-upgrade" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = ".", .previous_good_sha = "a1b2c3d" });

    const sample =
        \\[
        \\  {"databaseId":101,"workflowName":"Kobo CI","headSha":"b259c0f","headBranch":"main","conclusion":"failure","url":"https://github.com/rararulab/kobo/actions/runs/101"},
        \\  {"databaseId":100,"workflowName":"Kobo CI","headSha":"d2ea705","headBranch":"main","conclusion":"success","url":"https://github.com/rararulab/kobo/actions/runs/100"}
        \\]
    ;

    const s1 = try applyCiRunsJson(&l, "META", sample);
    try std.testing.expect(s1.main_ci_red and s1.failures_detected == 1 and s1.incidents_opened == 1);
    // A red CI run is not a deploy: nothing ran a rollback, so no release receipt says one failed.
    try std.testing.expectEqual(@as(usize, 0), l.releases.items.len);
    const s2 = try applyCiRunsJson(&l, "META", sample);
    try std.testing.expect(s2.main_ci_red and s2.incidents_opened == 0);

    // Main goes green again: the incident resolves and its unfinished fix ticket is cancelled.
    const green =
        \\[{"databaseId":102,"workflowName":"Kobo CI","headSha":"c0ffee1","headBranch":"main","conclusion":"success","url":"u"}]
    ;
    const s3 = try applyCiRunsJson(&l, "META", green);
    try std.testing.expect(!s3.main_ci_red and s3.incidents_resolved == 1);
    try std.testing.expectEqual(model.IncidentStatus.resolved, l.incidents.items[0].status);
    try std.testing.expectEqual(model.Stage.cancelled, l.findTicket(l.incidents.items[0].ticket_id).?.stage);
    try std.testing.expectEqual(@as(u32, 0), (try applyCiRunsJson(&l, "META", green)).incidents_resolved);
}

test "regression META-T7: ci_watch ignores factory candidate branches and pull_request checks" {
    // Reproduces production alert run 46503732969 on factory/META-T5 (6ddb3fd) while main is green.
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    try std.testing.expect(!decideCiRun("factory/META-T5", "failure").should_alert);
    try std.testing.expect(!decideCiRunEvent("factory/META-T5", "failure", "pull_request").should_alert);
    try std.testing.expect(!decideCiRunEvent("feat/external-pr", "failure", "pull_request").should_alert);
    try std.testing.expect(!decideCiRunEvent("feat/external-pr", "timed_out", "pull_request_target").should_alert);

    const sample =
        \\[
        \\  {"databaseId":46503732969,"workflowName":"Kobo CI & Architectural Gate","headSha":"6ddb3fdc651bd6dde5794811cb2fe1ccd7f97a5b","headBranch":"factory/META-T5","conclusion":"failure","event":"pull_request","url":"https://github.com/rararulab/kobo/actions/runs/46503732969"},
        \\  {"databaseId":46503732970,"workflowName":"Kobo CI & Architectural Gate","headSha":"01ed47c","headBranch":"factory/META-T5","conclusion":"failure","url":"https://github.com/rararulab/kobo/actions/runs/46503732970"},
        \\  {"databaseId":46503732971,"workflowName":"Kobo CI & Architectural Gate","headSha":"abc1234","headBranch":"feat/user-pr","conclusion":"failure","event":"pull_request","url":"https://github.com/rararulab/kobo/actions/runs/46503732971"},
        \\  {"databaseId":46448733751,"workflowName":"Kobo CI & Architectural Gate","headSha":"3dbf908","headBranch":"main","conclusion":"success","event":"push","url":"https://github.com/rararulab/kobo/actions/runs/46448733751"}
        \\]
    ;

    const sum = try applyCiRunsJson(&l, "META", sample);
    try std.testing.expectEqual(@as(u32, 4), sum.runs_checked);
    try std.testing.expectEqual(@as(u32, 0), sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 0), sum.incidents_opened);
    try std.testing.expect(!sum.main_ci_red);
    try std.testing.expectEqual(@as(usize, 0), l.incidents.items.len);
    try std.testing.expectEqual(@as(usize, 0), l.tickets.items.len);
}

test "ci_watch supersedes recovered failures, ignores in-progress runs, and alerts non-PR branch pushes" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    // Newer green run on main supersedes an older historical failure for the same workflow.
    const recovered =
        \\[
        \\  {"databaseId":202,"workflowName":"Kobo CI","headSha":"good-2","headBranch":"main","conclusion":"success","event":"push","url":"https://example/202"},
        \\  {"databaseId":201,"workflowName":"Kobo CI","headSha":"bad-1","headBranch":"main","conclusion":"failure","event":"push","url":"https://example/201"}
        \\]
    ;
    const rec_sum = try applyCiRunsJson(&l, "META", recovered);
    try std.testing.expect(!rec_sum.main_ci_red);
    try std.testing.expectEqual(@as(u32, 0), rec_sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 0), rec_sum.incidents_opened);

    // An in-progress run (empty conclusion) must not mask an active main failure,
    // and a push failure on a persistent non-factory branch still raises a p1 alert.
    const active =
        \\[
        \\  {"databaseId":303,"workflowName":"Kobo CI","headSha":"wip-3","headBranch":"main","conclusion":"","event":"push","url":"https://example/303"},
        \\  {"databaseId":302,"workflowName":"Kobo CI","headSha":"bad-2","headBranch":"main","conclusion":"failure","event":"push","url":"https://example/302"},
        \\  {"databaseId":301,"workflowName":"Release Gate","headSha":"rel-1","headBranch":"release/v1","conclusion":"failure","event":"push","url":"https://example/301"}
        \\]
    ;
    const act_sum = try applyCiRunsJson(&l, "META", active);
    try std.testing.expect(act_sum.main_ci_red);
    try std.testing.expectEqual(@as(u32, 2), act_sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 2), act_sum.incidents_opened);
    try std.testing.expectEqual(model.Severity.p0, l.incidents.items[0].severity);
    try std.testing.expectEqual(model.Severity.p1, l.incidents.items[1].severity);
}

test "ci_watch takes runs GitHub never started as an outage, not red CI" {
    const gpa = std.testing.allocator;
    // `gh run view --json jobs` of kobo run 48061555890 (2026-12-08 billing block), trimmed.
    const never =
        \\{"jobs":[{"conclusion":"failure","name":"verify","status":"completed","steps":[]},{"conclusion":"failure","name":"web-verify","status":"completed","steps":[]}]}
    ;
    const real =
        \\{"jobs":[{"conclusion":"failure","name":"verify","steps":[{"conclusion":"success","name":"Set up job"},{"conclusion":"failure","name":"zig build check"}]},{"conclusion":"failure","name":"web-verify","steps":[]}]}
    ;
    try std.testing.expect(try neverStarted(gpa, never));
    try std.testing.expect(!try neverStarted(gpa, real));
    try std.testing.expect(!try neverStarted(gpa, "{\"jobs\":[]}"));

    const runs =
        \\[
        \\  {"databaseId":503,"workflowName":"Kobo CI","headSha":"c","headBranch":"main","conclusion":"failure","event":"push","url":"u3"},
        \\  {"databaseId":502,"workflowName":"Kobo CI","headSha":"b","headBranch":"main","conclusion":"failure","event":"pull_request","url":"u2"},
        \\  {"databaseId":501,"workflowName":"Kobo CI","headSha":"a","headBranch":"main","conclusion":"success","event":"push","url":"u1"}
        \\]
    ;
    const ids = try outageCandidates(gpa, runs);
    defer gpa.free(ids);
    try std.testing.expectEqualSlices(u64, &.{503}, ids);

    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });
    const sum = try applyCiRunsJsonOutages(&l, "META", runs, ids);
    try std.testing.expect(sum.ci_outage and !sum.main_ci_red);
    try std.testing.expectEqual(@as(u32, 0), sum.failures_detected);
    try std.testing.expectEqual(@as(usize, 0), l.incidents.items.len);
    try std.testing.expect((try applyCiRunsJson(&l, "META", runs)).main_ci_red); // without jobs: red
}

test "ci_watch ignores cancelled and skipped runs so active main failures are not masked" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    try std.testing.expect(isNonVerdictConclusion(""));
    try std.testing.expect(isNonVerdictConclusion("cancelled"));
    try std.testing.expect(isNonVerdictConclusion("skipped"));
    try std.testing.expect(isNonVerdictConclusion("stale"));
    try std.testing.expect(!isNonVerdictConclusion("success"));
    try std.testing.expect(!isNonVerdictConclusion("failure"));

    const payload =
        \\[
        \\  {"databaseId":403,"workflowName":"Kobo CI","headSha":"skip-3","headBranch":"main","conclusion":"skipped","event":"push","url":"https://example/403"},
        \\  {"databaseId":402,"workflowName":"Kobo CI","headSha":"cancel-2","headBranch":"main","conclusion":"cancelled","event":"push","url":"https://example/402"},
        \\  {"databaseId":401,"workflowName":"Kobo CI","headSha":"bad-1","headBranch":"main","conclusion":"failure","event":"push","url":"https://example/401"}
        \\]
    ;
    const sum = try applyCiRunsJson(&l, "META", payload);
    try std.testing.expect(sum.main_ci_red);
    try std.testing.expectEqual(@as(u32, 3), sum.runs_checked);
    try std.testing.expectEqual(@as(u32, 1), sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 1), sum.incidents_opened);
    try std.testing.expectEqual(model.Severity.p0, l.incidents.items[0].severity);
}
