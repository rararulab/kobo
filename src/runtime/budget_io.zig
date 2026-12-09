const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const cost = @import("../engine/billing/cost.zig");
const gateway_mod = @import("gateway.zig");
const state_db = @import("store/state_db.zig");
const spend = @import("../engine/billing/spend.zig");
const runner = @import("runner.zig");
const model = @import("../core/model.zig");
const gh_engine = @import("../engine/github.zig");
const feedback_marker = @import("../engine/github/feedback.zig").bot_marker;

/// A shell step (verify, holdout, release, a shell override of an agent step) as a usage row:
/// what ran, for which project, and its cost at the shell rate (always an estimate).
pub const ShellStep = struct {
    project_id: []const u8,
    /// The pipeline step ("verify", "holdout", ...), stored as the row's group.
    step: []const u8,
    run_id: []const u8,
    run_ref: []const u8 = "",
    duration_ms: i64,
    exit_code: u8 = 0,
    passed: bool,

    pub fn from(project_id: []const u8, step: []const u8, run_id: []const u8, o: runner.RunOutcome) ShellStep {
        return .{ .project_id = project_id, .step = step, .run_id = run_id, .run_ref = o.run_ref, .duration_ms = o.duration_ms, .exit_code = o.exit_code, .passed = o.passed };
    }
};

/// Records the step's usage row and returns the cents to charge.
pub fn chargeShell(gpa: Allocator, io: Io, state: *state_db.StateDb, s: ShellStep) !u64 {
    limits.assert(s.project_id.len > 0 and s.step.len > 0);
    const cents = cost.estimateCents(@max(s.duration_ms, 0), cost.shell_rate);
    try gateway_mod.appendUsageRecord(gpa, state, .{
        .timestamp = @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s)),
        .run_id = s.run_id,
        .group = s.step,
        .profile_id = "shell",
        .agent_kind = "shell",
        .model = "",
        .attempt = 1,
        .exit_code = s.exit_code,
        .passed = s.passed,
        .rate_limited = false,
        .duration_ms = s.duration_ms,
        .run_ref = s.run_ref,
        .cost_cents = cents,
        .estimated = true,
        .project_id = s.project_id,
    });
    return cents;
}

/// `GET /api/v1/spend?days=N`: the usage table's last N UTC days as `engine/billing/spend.zig` totals.
pub fn spendJsonAlloc(gpa: Allocator, io: Io, state: *state_db.StateDb, query: []const u8) ![]u8 {
    const now: i64 = @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
    var report = spend.Spend.init(gpa, now, spend.parseDays(query));
    defer report.deinit();
    try state.scanUsageNewestFirst(limits.max_spend_scan_rows, &report);
    return report.toJsonAlloc(gpa);
}

/// Milliseconds since `start` on the monotonic clock.
pub fn elapsedMs(io: Io, start: Io.Timestamp) i64 {
    const ns = Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

/// Opt-out projects (`soft_budget`) keep running over budget; the ticket's issue hears about it.
pub fn notifySoftBudgetBestEffort(gpa: Allocator, io: Io, repo_path: []const u8, t: *const model.Ticket, p: *const model.Project) void {
    const issue_num = gh_engine.extractIssueNumber(t.title) orelse gh_engine.extractIssueNumber(t.brief);
    const body = std.fmt.allocPrint(
        gpa,
        feedback_marker ++ "Heads-up from **Kobo**: `{s}` reached its soft budget threshold (`{d}/{d}c`, project `{d}/{d}c`). Continuing autonomously without blocking.",
        .{ t.id, t.spent_cents, t.budget_cents, p.spent_cents, p.budget_cents },
    ) catch return;
    defer gpa.free(body);

    if (issue_num) |num| {
        const num_str = std.fmt.allocPrint(gpa, "{d}", .{num}) catch return;
        defer gpa.free(num_str);
        const res = std.process.run(gpa, io, .{
            .argv = &.{ "gh", "issue", "comment", num_str, "--body", body },
            .cwd = .{ .path = repo_path },
        }) catch return;
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
}

test "every pipeline step lands a costed usage row; spend totals them per project" {
    const store_mod = @import("store.zig");
    const driver = @import("driver.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp = ".factory/test-budget-io";
    Io.Dir.cwd().deleteTree(io, tmp) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp ++ "/repo");
    var store = try store_mod.Store.init(gpa, io, tmp ++ "/state");
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "V", .name = "v", .repo_path = tmp ++ "/repo", .verify_cmd = "sleep 0.02", .holdout_cmd = "true" });
    const tid = (try store.ledger.createTicket("V", "Ship", "S", .feature, 1, 1000)).id;
    const hooks: driver.StepHooks = .{ .implement_cmd = "sleep 0.02", .review_cmd = "sleep 0.02; echo 'KOBO_VERDICT: APPROVE'", .candidate_sha_override = "sha-1" };
    for (0..4) |_| _ = try driver.tickTicket(&store, tid, hooks); // queued, implement, verify, review
    // Each shell step ran for a moment: a cent apiece, never the old flat 10c.
    try std.testing.expectEqual(@as(u64, 3), store.ledger.findTicketConst(tid).?.spent_cents);

    const json = try spendJsonAlloc(gpa, io, &store.state, "days=1");
    defer gpa.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"project_id\":\"V\",\"cents\":3,\"estimated_cents\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"estimated_share\":1") != null);
}
