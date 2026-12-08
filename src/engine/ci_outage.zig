const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");

/// 100% Sans-I/O: GitHub Actions refusing to start jobs (no minutes left, failed payment). Such a
/// run says "failure" but tested nothing, so it is neither a code failure nor a pass. While a
/// project's Actions are down one ticketless incident is open for it: the founder sees it on the
/// 运维 page and is notified once (`notify.zig`), and no release PR is merged (`venture_io.zig`).
pub const fingerprint = "ci-outage";
pub const headline = "GitHub Actions 没有启动：多半是额度用完或付款失败";

/// `tools/pr_release.sh` exits with this (EX_TEMPFAIL) when the PR's failed checks never started.
pub const release_deferred_exit: i32 = 75;
/// A deferred release is tried again this often. Each try re-runs the PR's checks, and GitHub
/// allows 50 re-runs of one run.
pub const release_hold_s: i64 = 2 * 3600;

pub const RunClass = enum { executed, never_started };

/// What the jobs of one failed run showed. A re-run keeps the id and raises the attempt.
pub const ClassifiedRun = struct { id: u64, attempt: u32, class: RunClass };

const Step = struct {};
const Job = struct { conclusion: ?[]const u8 = null, steps: []const Step = &.{} };
const JobsDoc = struct { jobs: []const Job };

const failed_conclusions = std.StaticStringMap(void).initComptime(.{ .{"failure"}, .{"timed_out"}, .{"startup_failure"} });

/// Classifies a failed run from `gh run view --json jobs`. Never started: no failed job ran a step
/// (a sibling may have been cut short by the matrix's fail-fast), or no job failed and none ran a
/// step. A run with no jobs at all is a broken workflow file, which is a code failure.
pub fn classifyJobs(gpa: Allocator, raw_json: []const u8) !RunClass {
    var parsed = std.json.parseFromSlice(JobsDoc, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidCiJson;
    defer parsed.deinit();
    var failed: u32 = 0;
    var unstarted: u32 = 0;
    var ran: u32 = 0;
    for (parsed.value.jobs) |job| {
        const conclusion = job.conclusion orelse "";
        if (std.mem.eql(u8, conclusion, "skipped")) continue;
        const is_failed = failed_conclusions.has(conclusion);
        if (is_failed and job.steps.len > 0) return .executed;
        failed += @intFromBool(is_failed);
        if (job.steps.len > 0) ran += 1 else unstarted += 1;
    }
    limits.assert(failed <= unstarted);
    return if (failed > 0 or (unstarted > 0 and ran == 0)) .never_started else .executed;
}

pub fn findOpen(l: *ledger_mod.Ledger, project_id: []const u8) ?*model.Incident {
    return l.findOpenIncident(project_id, fingerprint, "");
}

/// Opens the project's outage incident unless it is open. P2 and without a ticket: there is nothing
/// for an agent to fix, and it must not reset a venture's paper soak (`promotion.zig`).
pub fn open(l: *ledger_mod.Ledger, project_id: []const u8, url: []const u8) !void {
    limits.assert(project_id.len > 0);
    if (findOpen(l, project_id) != null) return;
    const summary = try l.fmtStr("{s}。处理好付款后，在 GitHub 上重跑失败的任务。恢复前 Kobo 不为它开工单，也不合并发布 PR: {s}", .{ headline, url });
    const now = l.nowUnix();
    const id = try l.fmtStr("INC-{d}", .{l.next_incident_num});
    l.next_incident_num += 1;
    try l.incidents.append(l.gpa, .{
        .id = id,
        .project_id = try l.dupeStr(project_id),
        .fingerprint = fingerprint,
        .release_sha = "",
        .severity = .p2,
        .status = .open,
        .summary = summary,
        .created_at = now,
        .updated_at = now,
    });
    try l.appendEvent("ops.incident_opened", "ci-watch", project_id, id, summary);
    limits.assert(findOpen(l, project_id) != null);
}

/// Jobs run again on main. A ticket still waiting on its own never-started checks keeps the
/// incident open: its PR is the newer evidence.
pub fn clear(l: *ledger_mod.Ledger, project_id: []const u8) !void {
    const inc = findOpen(l, project_id) orelse return;
    for (l.tickets.items) |*t| {
        if (t.stage == .releasing and t.release_hold_until > 0 and std.mem.eql(u8, t.project_id, project_id)) return;
    }
    inc.status = .resolved;
    inc.updated_at = l.nowUnix();
    try l.appendEvent("ops.incident_auto_resolved", "ci-watch", project_id, inc.id, "GitHub Actions 已恢复运行");
}

/// The release could not be verified: the ticket stays in `releasing`, no retry is spent, and the
/// scheduler leaves it alone until the hold ends. Returns the step's note.
pub fn deferRelease(l: *ledger_mod.Ledger, t: *model.Ticket) ![]const u8 {
    limits.assert(t.stage == .releasing);
    t.release_hold_until = l.nowUnix() + release_hold_s;
    t.next_step = headline ++ "。恢复后自动继续发布";
    t.updated_at = l.nowUnix();
    try l.appendEvent("blueprint.release_deferred", "gitops", t.project_id, t.id, t.next_step);
    try open(l, t.project_id, t.pr_url);
    return "GitHub Actions never started the PR checks; release deferred";
}

pub fn holdsTicket(l: *const ledger_mod.Ledger, t: *const model.Ticket) bool {
    return t.stage == .releasing and t.release_hold_until > l.nowUnix();
}

// `gh run view --json jobs` of kobo runs 48061555890 and 48061442632 (2026-12-08), trimmed.
pub const test_never_started =
    \\{"jobs":[{"completedAt":"2026-12-08T12:37:32Z","conclusion":"failure","databaseId":147460645649,"name":"verify","startedAt":"2026-12-08T12:37:31Z","status":"completed","steps":[],"url":"https://github.com/rararulab/kobo/actions/runs/48061555890/job/147460645649"},
    \\{"completedAt":"2026-12-08T12:37:33Z","conclusion":"failure","databaseId":147460646175,"name":"web-verify","startedAt":"2026-12-08T12:37:31Z","status":"completed","steps":[],"url":"https://github.com/rararulab/kobo/actions/runs/48061555890/job/147460646175"}]}
;
pub const test_real_failure =
    \\{"jobs":[{"conclusion":"failure","name":"verify","status":"completed","steps":[{"conclusion":"success","name":"Set up job","number":1,"status":"completed"},{"conclusion":"failure","name":"zig build check","number":4,"status":"completed"}]},
    \\{"conclusion":"cancelled","name":"web-verify","status":"completed","steps":[]}]}
;

test "classifyJobs: only a run whose failed jobs ran no step is an outage" {
    const gpa = std.testing.allocator;
    const fail_fast =
        \\{"jobs":[{"conclusion":"cancelled","name":"build (amd64)","steps":[{"name":"Set up job","conclusion":"success"},{"name":"build","conclusion":"cancelled"}]},
        \\{"conclusion":"failure","name":"build (arm64)","steps":[]},{"conclusion":"skipped","name":"manifest","steps":[]}]}
    ;
    const all_cancelled =
        \\{"jobs":[{"conclusion":"cancelled","steps":[]},{"conclusion":"cancelled","steps":[]}]}
    ;
    const timed_out_job =
        \\{"jobs":[{"conclusion":"cancelled","steps":[{"name":"Set up job"}]},{"conclusion":"cancelled","steps":[]}]}
    ;
    try std.testing.expectEqual(RunClass.never_started, try classifyJobs(gpa, test_never_started));
    try std.testing.expectEqual(RunClass.never_started, try classifyJobs(gpa, fail_fast));
    try std.testing.expectEqual(RunClass.never_started, try classifyJobs(gpa, all_cancelled));
    try std.testing.expectEqual(RunClass.executed, try classifyJobs(gpa, test_real_failure));
    try std.testing.expectEqual(RunClass.executed, try classifyJobs(gpa, timed_out_job));
    try std.testing.expectEqual(RunClass.executed, try classifyJobs(gpa, "{\"jobs\":[]}")); // broken workflow file
    try std.testing.expectError(error.InvalidCiJson, classifyJobs(gpa, "gh: HTTP 502"));
}

test "a deferred release waits out its hold and keeps the outage open until it moves on" {
    var l = ledger_mod.Ledger.init(std.testing.allocator);
    defer l.deinit();
    l.clock_unix = 1000;
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    const t = try l.createTicket("P", "Ship", "b", .feature, 2, null);
    t.stage = .releasing;
    _ = try deferRelease(&l, t);
    try std.testing.expect(holdsTicket(&l, t) and t.release_retries == 0);
    try clear(&l, "P"); // main's last run predates the outage
    try std.testing.expect(findOpen(&l, "P") != null);
    l.clock_unix += release_hold_s;
    try std.testing.expect(!holdsTicket(&l, t));
    _ = try deferRelease(&l, t);
    try std.testing.expectEqual(@as(usize, 1), l.incidents.items.len); // still the same outage
    t.stage = .live;
    try clear(&l, "P");
    try std.testing.expect(findOpen(&l, "P") == null);
}
