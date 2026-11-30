const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const ops = @import("ops.zig");

/// 100% Sans-I/O GitHub Actions CI Failure Decision & Ledger Sync Engine.
/// ZERO `std.Io`, ZERO subprocesses (`gh` execution lives in `src/runtime/lifecycle.zig`).
pub const max_ci_runs_per_sync: u32 = 128;
pub const factory_branch_prefix = "factory/";

comptime {
    if (max_ci_runs_per_sync == 0 or max_ci_runs_per_sync > 1024) {
        @compileError("max_ci_runs_per_sync out of safe range");
    }
}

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
    main_ci_red: bool = false,
};

pub fn isFactoryBranch(branch: []const u8) bool {
    return std.mem.startsWith(u8, branch, factory_branch_prefix);
}

pub fn isPullRequestEvent(event: []const u8) bool {
    return std.mem.eql(u8, event, "pull_request") or
        std.mem.eql(u8, event, "pull_request_target");
}

pub fn isMainBranch(branch: []const u8) bool {
    return std.mem.eql(u8, branch, "main") or std.mem.eql(u8, branch, "master");
}

pub fn isCompletedRun(conclusion: []const u8) bool {
    return conclusion.len > 0;
}

/// Returns false only for an empty JSON array (`[]`). Malformed payloads return true
/// so `applyCiRunsJson` fails closed with `error.InvalidCiJson` instead of hiding errors.
pub fn hasJsonRunEntries(raw_json: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_json, " \t\r\n");
    if (trimmed.len < 2) return false;
    if (trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return true;
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    return inner.len > 0;
}

pub fn decideCiRun(branch: []const u8, conclusion: []const u8) CiDecision {
    return decideCiRunForEvent(branch, conclusion, "");
}

/// Evaluates whether a completed CI workflow run represents a production branch incident.
/// Ephemeral autonomous ticket branches (`factory/*`) and pre-merge PR events are excluded
/// because their failures are already owned by the ticket's PR/release retry loop.
pub fn decideCiRunForEvent(
    branch: []const u8,
    conclusion: []const u8,
    event: []const u8,
) CiDecision {
    const no_alert: CiDecision = .{
        .should_alert = false,
        .severity = .p2,
        .blocks_self_upgrade = false,
    };
    if (isFactoryBranch(branch)) return no_alert;
    if (isPullRequestEvent(event)) return no_alert;
    const is_failed = std.mem.eql(u8, conclusion, "failure") or
        std.mem.eql(u8, conclusion, "timed_out");
    if (!is_failed) return no_alert;

    const is_main = isMainBranch(branch);
    const decision: CiDecision = .{
        .should_alert = true,
        .severity = if (is_main) .p0 else .p1,
        .blocks_self_upgrade = is_main,
    };
    if (decision.blocks_self_upgrade) {
        limits.assert(decision.severity == .p0);
    }
    return decision;
}

fn selectLatestCompletedRuns(gpa: Allocator, runs: []const GhRun) !std.ArrayList(GhRun) {
    var latest: std.ArrayList(GhRun) = .empty;
    errdefer latest.deinit(gpa);

    const scan_limit = @min(runs.len, max_ci_runs_per_sync);
    for (0..scan_limit) |idx| {
        const run = runs[idx];
        if (!isCompletedRun(run.conclusion)) continue;
        if (isFactoryBranch(run.headBranch)) continue;
        if (isPullRequestEvent(run.event)) continue;

        var matched = false;
        for (latest.items) |*slot| {
            const same_branch = std.mem.eql(u8, slot.headBranch, run.headBranch);
            const same_workflow = std.mem.eql(u8, slot.workflowName, run.workflowName);
            if (same_branch and same_workflow) {
                if (run.databaseId > slot.databaseId) slot.* = run;
                matched = true;
                break;
            }
        }
        if (!matched) try latest.append(gpa, run);
    }
    limits.assert(latest.items.len <= scan_limit);
    return latest;
}

pub fn applyCiRunsJson(
    l: *ledger_mod.Ledger,
    project_id: []const u8,
    raw_json: []const u8,
) !CiSyncSummary {
    limits.assert(project_id.len > 0);
    var parsed = std.json.parseFromSlice(
        []const GhRun,
        l.gpa,
        raw_json,
        .{ .ignore_unknown_fields = true },
    ) catch return error.InvalidCiJson;
    defer parsed.deinit();

    const scan_limit = @min(parsed.value.len, max_ci_runs_per_sync);
    var latest = try selectLatestCompletedRuns(l.gpa, parsed.value[0..scan_limit]);
    defer latest.deinit(l.gpa);

    var sum: CiSyncSummary = .{ .runs_checked = @intCast(scan_limit) };
    for (latest.items) |run| {
        const dec = decideCiRunForEvent(run.headBranch, run.conclusion, run.event);
        if (!dec.should_alert) continue;
        limits.assert(!isFactoryBranch(run.headBranch));
        limits.assert(!isPullRequestEvent(run.event));
        sum.failures_detected += 1;
        if (dec.blocks_self_upgrade) sum.main_ci_red = true;

        const wf = if (run.workflowName.len > 0) run.workflowName else "default";
        const fp = try std.fmt.allocPrint(l.gpa, "ci:{s}", .{wf});
        defer l.gpa.free(fp);
        const sha = if (run.headSha.len > 0) run.headSha else "HEAD";
        const msg = try std.fmt.allocPrint(
            l.gpa,
            "GitHub Actions CI failed on {s} ({s}): {s}",
            .{ run.headBranch, run.workflowName, run.url },
        );
        defer l.gpa.free(msg);

        const alert: ops.AlertInput = .{
            .project_id = project_id,
            .fingerprint = fp,
            .release_sha = sha,
            .severity = dec.severity,
            .summary = msg,
        };
        const plan = try ops.beginAlert(l, alert);
        const res = try ops.finalizeAlert(l, alert, plan, false);
        if (!res.deduplicated) sum.incidents_opened += 1;
    }
    limits.assert(sum.failures_detected <= sum.runs_checked);
    limits.assert(sum.incidents_opened <= sum.failures_detected);
    return sum;
}

test "Sans-I/O ci_watch detects failed main CI, deduplicates polls, and blocks self-upgrade" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const sample =
        \\[
        \\  {"databaseId":101,"workflowName":"Kobo CI","headSha":"b259c0f","headBranch":"main","conclusion":"failure","url":"https://github.com/rararulab/kobo/actions/runs/101"},
        \\  {"databaseId":100,"workflowName":"Kobo CI","headSha":"d2ea705","headBranch":"main","conclusion":"success","url":"https://github.com/rararulab/kobo/actions/runs/100"}
        \\]
    ;

    const s1 = try applyCiRunsJson(&l, "META", sample);
    try std.testing.expect(s1.main_ci_red);
    try std.testing.expectEqual(@as(u32, 1), s1.failures_detected);
    try std.testing.expectEqual(@as(u32, 1), s1.incidents_opened);

    const s2 = try applyCiRunsJson(&l, "META", sample);
    try std.testing.expect(s2.main_ci_red);
    try std.testing.expectEqual(@as(u32, 0), s2.incidents_opened);
}

test "regression META-T8: factory/* PR failures never spawn production incidents" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const sample =
        \\[
        \\  {"databaseId":46501805446,"workflowName":"Kobo CI & Architectural Gate","headSha":"01ed47c6abbcec62fdb5e1dd6a763f130a60c67f","headBranch":"factory/META-T5","conclusion":"failure","event":"pull_request","url":"https://github.com/rararulab/kobo/actions/runs/46501805446"},
        \\  {"databaseId":46501805445,"workflowName":"Kobo CI & Architectural Gate","headSha":"e82655705b5b6f10c60cc47c230d4ddea102aaae","headBranch":"factory/META-T5","conclusion":"failure","event":"push","url":"https://github.com/rararulab/kobo/actions/runs/46501805445"},
        \\  {"databaseId":46501805444,"workflowName":"Kobo CI & Architectural Gate","headSha":"abc1234","headBranch":"feat/manual-pr","conclusion":"failure","event":"pull_request","url":"https://github.com/rararulab/kobo/actions/runs/46501805444"},
        \\  {"databaseId":46448733751,"workflowName":"Kobo CI & Architectural Gate","headSha":"3dbf9088","headBranch":"main","conclusion":"success","event":"push","url":"https://github.com/rararulab/kobo/actions/runs/46448733751"}
        \\]
    ;

    const sum = try applyCiRunsJson(&l, "META", sample);
    try std.testing.expectEqual(@as(u32, 4), sum.runs_checked);
    try std.testing.expectEqual(@as(u32, 0), sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 0), sum.incidents_opened);
    try std.testing.expect(!sum.main_ci_red);
    try std.testing.expectEqual(@as(usize, 0), l.incidents.items.len);
    try std.testing.expectEqual(@as(usize, 0), l.tickets.items.len);

    // Non-factory, non-PR release branch push failures still raise P1 without blocking main upgrade.
    const rel_dec = decideCiRunForEvent("release/v1", "failure", "push");
    try std.testing.expect(rel_dec.should_alert);
    try std.testing.expectEqual(model.Severity.p1, rel_dec.severity);
    try std.testing.expect(!rel_dec.blocks_self_upgrade);
}

test "ci_watch evaluates only the latest completed run per branch and workflow" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    // Older failure on main superseded by newer green run (even when listed out of order).
    const recovered =
        \\[
        \\  {"databaseId":201,"workflowName":"Kobo CI","headSha":"old-bad","headBranch":"main","conclusion":"failure","event":"push","url":"https://example/201"},
        \\  {"databaseId":202,"workflowName":"Kobo CI","headSha":"new-good","headBranch":"main","conclusion":"success","event":"push","url":"https://example/202"}
        \\]
    ;
    const s_ok = try applyCiRunsJson(&l, "META", recovered);
    try std.testing.expect(!s_ok.main_ci_red);
    try std.testing.expectEqual(@as(u32, 0), s_ok.failures_detected);
    try std.testing.expectEqual(@as(u32, 0), s_ok.incidents_opened);

    // An in-progress run (empty conclusion) must not hide the latest completed failure on main.
    const in_progress_over_fail =
        \\[
        \\  {"databaseId":204,"workflowName":"Kobo CI","headSha":"wip","headBranch":"main","conclusion":"","event":"push","url":"https://example/204"},
        \\  {"databaseId":203,"workflowName":"Kobo CI","headSha":"still-bad","headBranch":"main","conclusion":"failure","event":"push","url":"https://example/203"}
        \\]
    ;
    const s_fail = try applyCiRunsJson(&l, "META", in_progress_over_fail);
    try std.testing.expect(s_fail.main_ci_red);
    try std.testing.expectEqual(@as(u32, 1), s_fail.failures_detected);
    try std.testing.expectEqual(@as(u32, 1), s_fail.incidents_opened);

    try std.testing.expect(!hasJsonRunEntries("[]"));
    try std.testing.expect(!hasJsonRunEntries("  [ \n ]  "));
    try std.testing.expect(hasJsonRunEntries("[{\"databaseId\":1}]"));
    try std.testing.expect(hasJsonRunEntries("not-json"));
}
