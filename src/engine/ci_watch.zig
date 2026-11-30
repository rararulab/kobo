const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const ops = @import("ops.zig");

/// 100% Sans-I/O GitHub Actions CI Failure Decision & Ledger Sync Engine.
/// ZERO `std.Io`, ZERO subprocesses (`gh` execution lives in `src/runtime/driver.zig`).
pub const GhRun = struct {
    databaseId: u64 = 0,
    workflowName: []const u8 = "",
    headSha: []const u8 = "",
    headBranch: []const u8 = "",
    conclusion: []const u8 = "",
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

pub fn decideCiRun(branch: []const u8, conclusion: []const u8) CiDecision {
    const is_failed = std.mem.eql(u8, conclusion, "failure") or std.mem.eql(u8, conclusion, "timed_out");
    if (!is_failed) return .{ .should_alert = false, .severity = .p2, .blocks_self_upgrade = false };
    const is_main = std.mem.eql(u8, branch, "main") or std.mem.eql(u8, branch, "master");
    return .{
        .should_alert = true,
        .severity = if (is_main) .p0 else .p1,
        .blocks_self_upgrade = is_main,
    };
}

pub fn applyCiRunsJson(l: *ledger_mod.Ledger, project_id: []const u8, raw_json: []const u8) !CiSyncSummary {
    var parsed = std.json.parseFromSlice([]const GhRun, l.gpa, raw_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidCiJson;
    defer parsed.deinit();

    var sum: CiSyncSummary = .{};
    for (parsed.value) |run| {
        sum.runs_checked += 1;
        const dec = decideCiRun(run.headBranch, run.conclusion);
        if (!dec.should_alert) continue;
        sum.failures_detected += 1;
        if (dec.blocks_self_upgrade) sum.main_ci_red = true;

        const fp = try std.fmt.allocPrint(l.gpa, "ci:{s}", .{if (run.workflowName.len > 0) run.workflowName else "default"});
        defer l.gpa.free(fp);
        const sha = if (run.headSha.len > 0) run.headSha else "HEAD";
        const msg = try std.fmt.allocPrint(l.gpa, "GitHub Actions CI failed on {s} ({s}): {s}", .{ run.headBranch, run.workflowName, run.url });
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
    try std.testing.expect(s1.main_ci_red and s1.failures_detected == 1 and s1.incidents_opened == 1);
    const s2 = try applyCiRunsJson(&l, "META", sample);
    try std.testing.expect(s2.main_ci_red and s2.incidents_opened == 0);
}
