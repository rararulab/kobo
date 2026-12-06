const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const audit_mod = @import("../engine/audit.zig");
const ci_watch = @import("../engine/ci_watch.zig");
const store_mod = @import("store.zig");
const github_io = @import("github_io.zig");

/// Imperative I/O Shell for Lifecycle Services:
/// Nightly Audit, GitHub Actions CI Sync, A/B Binary Canary Self-Upgrade,
/// Paved-Road Quality Pack Materialization, and Self-Bootstrap verification.
pub const AuditReport = struct {
    total_events: u32,
    graduation_candidates: u32,
    proposals_filed: u32 = 0,
    patterns: [6]audit_mod.PatternCount,
    report_path: []u8,

    pub fn deinit(self: *AuditReport, gpa: Allocator) void {
        gpa.free(self.report_path);
    }
};

const self_upgrade_io = @import("self_upgrade_io.zig");
const bootstrap_io = @import("bootstrap_io.zig");

pub const UpgradeOptions = self_upgrade_io.UpgradeOptions;
pub const UpgradeOutcome = self_upgrade_io.UpgradeOutcome;
pub const OwnedUpgradeState = self_upgrade_io.OwnedUpgradeState;

/// The audit is a nightly job: due when no report was written in the last `min_interval_s`.
pub fn auditDue(store: *store_mod.Store, min_interval_s: i64) bool {
    limits.assert(min_interval_s > 0);
    const dir = std.fmt.allocPrint(store.gpa, "{s}/audits", .{store.state_dir}) catch return true;
    defer store.gpa.free(dir);
    const st = Io.Dir.cwd().statFile(store.io, dir, .{}) catch return true;
    const now = Io.Clock.now(.real, store.io).nanoseconds;
    return now - st.mtime.nanoseconds >= @as(i96, min_interval_s) * std.time.ns_per_s;
}

pub fn runNightlyAudit(store: *store_mod.Store) !AuditReport {
    return runNightlyAuditInternal(store, false, null);
}

pub fn runNightlyAuditWithProposals(store: *store_mod.Store, repo_slug: ?[]const u8) !AuditReport {
    return runNightlyAuditInternal(store, true, repo_slug);
}

fn runNightlyAuditInternal(store: *store_mod.Store, publish_proposals: bool, repo_slug: ?[]const u8) !AuditReport {
    var machine: audit_mod.AuditMachine = .{};
    const events_path = try std.fmt.allocPrint(store.gpa, "{s}/ledger.events.jsonl", .{store.state_dir});
    defer store.gpa.free(events_path);

    if (readFileAlloc(store.gpa, store.io, events_path, limits.max_subprocess_output_bytes)) |raw| {
        defer store.gpa.free(raw);
        machine.ingestJsonl(raw);
    } else |_| {}

    const audits_dir = try std.fmt.allocPrint(store.gpa, "{s}/audits", .{store.state_dir});
    defer store.gpa.free(audits_dir);
    try Io.Dir.cwd().createDirPath(store.io, audits_dir);

    const path = try std.fmt.allocPrint(store.gpa, "{s}/audit-{d}.md", .{ audits_dir, store.ledger.next_seq });
    errdefer store.gpa.free(path);
    const md = try machine.renderMarkdownAlloc(store.gpa);
    defer store.gpa.free(md);
    try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = path, .data = md });

    const filed = if (publish_proposals) github_io.publishAuditProposals(store.gpa, store.io, repo_slug, &machine) else 0;
    try store.ledger.appendEvent("audit.nightly_completed", "audit-engine", "META", "AUDIT", path);
    if (filed > 0) {
        const msg = try std.fmt.allocPrint(store.gpa, "Filed {d} deduplicated kobo:proposal friction issue(s)", .{filed});
        defer store.gpa.free(msg);
        try store.ledger.appendEvent("audit.proposals_filed", "audit-engine", "META", "AUDIT", msg);
    }
    try store.save();
    return .{ .total_events = machine.total_events, .graduation_candidates = machine.graduationCandidates(), .proposals_filed = filed, .patterns = machine.patterns, .report_path = path };
}

pub fn syncGitHubCi(store: *store_mod.Store, project_id: []const u8, repo_slug: ?[]const u8, override_json: ?[]const u8) !ci_watch.CiSyncSummary {
    const raw_json = if (override_json) |raw| try store.gpa.dupe(u8, raw) else try fetchGhRuns(store.gpa, store.io, repo_slug);
    defer store.gpa.free(raw_json);
    const sum = try ci_watch.applyCiRunsJson(&store.ledger, project_id, raw_json);
    try store.save();
    return sum;
}

fn buildGhRunListArgv(gpa: Allocator, repo_slug: ?[]const u8, branch: []const u8) !std.ArrayList([]const u8) {
    limits.assert(branch.len > 0);
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        "gh",                       "run",    "list",
        "--branch",                 branch,   "--limit",
        ci_watch.default_run_limit, "--json", ci_watch.gh_run_json_fields,
    });
    if (repo_slug) |slug| {
        if (slug.len > 0) try argv.appendSlice(gpa, &.{ "-R", slug });
    }
    return argv;
}

fn fetchGhRunsForBranch(gpa: Allocator, io: Io, repo_slug: ?[]const u8, branch: []const u8) ![]u8 {
    var argv = try buildGhRunListArgv(gpa, repo_slug, branch);
    defer argv.deinit(gpa);

    const res = try std.process.run(gpa, io, .{ .argv = argv.items });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return error.GhCliFailed;
    return res.stdout;
}

fn shouldFallbackToMaster(raw_json: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_json, " \t\r\n");
    return trimmed.len == 0 or std.mem.eql(u8, trimmed, "[]");
}

fn fetchGhRuns(gpa: Allocator, io: Io, repo_slug: ?[]const u8) ![]u8 {
    // Query the production default branch directly so active PRs cannot push main runs out of the window.
    const main_json = try fetchGhRunsForBranch(gpa, io, repo_slug, ci_watch.default_watch_branch);
    if (!shouldFallbackToMaster(main_json)) return main_json;
    gpa.free(main_json);
    return fetchGhRunsForBranch(gpa, io, repo_slug, ci_watch.fallback_watch_branch);
}

pub fn loadUpgradeState(gpa: Allocator, io: Io, state_dir: []const u8) !OwnedUpgradeState {
    return self_upgrade_io.loadUpgradeState(gpa, io, state_dir);
}

pub const saveUpgradeState = self_upgrade_io.saveUpgradeState;
pub const unfreezeUpgradeState = self_upgrade_io.unfreezeUpgradeState;
pub const runSelfUpgrade = self_upgrade_io.runSelfUpgrade;
pub const spawnQualityProject = bootstrap_io.spawnQualityProject;
pub const runSelfBootstrap = bootstrap_io.runSelfBootstrap;

fn readFileAlloc(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size: usize = @intCast(@min(stat.size, max_bytes));
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    return buf[0..n];
}

fn countSourceLines(src: []const u8) u32 {
    var lines: u32 = 1;
    for (src) |ch| {
        if (ch == '\n') lines += 1;
    }
    return lines;
}

// Regression test for META-T6 (CI run 46511844659):
// `src/runtime/lifecycle.zig` previously bundled 5 unrelated runtime services and crossed
// arch-lint's 600-line ceiling (610 lines) when independent audit and self-upgrade PRs merged.
test "lifecycle services are split into focused modules with ample arch-lint line headroom" {
    comptime limits.assert(UpgradeOptions == self_upgrade_io.UpgradeOptions);
    comptime limits.assert(UpgradeOutcome == self_upgrade_io.UpgradeOutcome);
    comptime limits.assert(OwnedUpgradeState == self_upgrade_io.OwnedUpgradeState);

    const lifecycle_lines = countSourceLines(@embedFile("lifecycle.zig"));
    const upgrade_lines = countSourceLines(@embedFile("self_upgrade_io.zig"));
    const bootstrap_lines = countSourceLines(@embedFile("bootstrap_io.zig"));

    try std.testing.expect(lifecycle_lines <= 300);
    try std.testing.expect(upgrade_lines <= 350);
    try std.testing.expect(bootstrap_lines <= 250);
}

test "runtime lifecycle runs self-bootstrap and materializes Zig Quality Pack passing zig build check" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-lifecycle";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    var store = try store_mod.Store.init(gpa, io, ".factory/test-lifecycle/state");
    defer store.deinit();
    var sink: Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    try runSelfBootstrap(&store, &sink.writer);
    try std.testing.expectEqualStrings("meta-sha-v3", store.ledger.findProject("META").?.active_sha);
    try std.testing.expectEqualStrings("v1-sha-1", store.ledger.findProject("V1").?.active_sha);

    const check_res = try std.process.run(gpa, io, .{ .argv = &.{ "zig", "build", "check" }, .cwd = .{ .path = ".factory/test-lifecycle/state/ventures/v1-demo" } });
    defer gpa.free(check_res.stdout);
    defer gpa.free(check_res.stderr);
    const ok = switch (check_res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    try std.testing.expect(ok);
}

test "runtime syncGitHubCi scopes gh run list to default branch and ignores factory PR failures" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var argv = try buildGhRunListArgv(gpa, "rararulab/kobo", ci_watch.default_watch_branch);
    defer argv.deinit(gpa);
    try std.testing.expectEqualStrings("--branch", argv.items[3]);
    try std.testing.expectEqualStrings("main", argv.items[4]);
    try std.testing.expect(std.mem.indexOf(u8, argv.items[8], "event") != null);
    try std.testing.expectEqualStrings("-R", argv.items[9]);
    try std.testing.expectEqualStrings("rararulab/kobo", argv.items[10]);

    const state_dir = ".factory/test-lifecycle-ci-sync";
    Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, state_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const pr_fail_json =
        \\[{"databaseId":46503732969,"workflowName":"Kobo CI & Architectural Gate","headSha":"6ddb3fdc651bd6dde5794811cb2fe1ccd7f97a5b","headBranch":"factory/META-T5","conclusion":"failure","event":"pull_request","url":"https://github.com/rararulab/kobo/actions/runs/46503732969"}]
    ;
    const sum = try syncGitHubCi(&store, "META", "rararulab/kobo", pr_fail_json);
    try std.testing.expectEqual(@as(u32, 0), sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 0), sum.incidents_opened);
    try std.testing.expect(!sum.main_ci_red);
    try std.testing.expectEqual(@as(usize, 0), store.ledger.incidents.items.len);
}

// Regression test for META-T10 (CI run 46485813231 on factory/META-T5, commit c744d795):
// Verifies runtime CI sync ignores pre-merge factory/* PR failures (both with and without event),
// falls back to master on empty run arrays, and still opens p0 alerts on real main push failures.
test "regression META-T10: run 46485813231 on factory/META-T5 (c744d795) never opens production incident" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(shouldFallbackToMaster(""));
    try std.testing.expect(shouldFallbackToMaster(" \r\n\t "));
    try std.testing.expect(shouldFallbackToMaster("[]"));
    try std.testing.expect(shouldFallbackToMaster(" []\n"));
    try std.testing.expect(!shouldFallbackToMaster("[{\"databaseId\":46448733751}]"));

    const state_dir = ".factory/test-lifecycle-meta-t10";
    Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, state_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const payload =
        \\[
        \\  {"databaseId":46485813231,"workflowName":"Kobo CI & Architectural Gate","headSha":"c744d795bcc820c76b66040fc926be3f7be2cb32","headBranch":"factory/META-T5","conclusion":"failure","event":"pull_request","url":"https://github.com/rararulab/kobo/actions/runs/46485813231"},
        \\  {"databaseId":46485813232,"workflowName":"Kobo CI & Architectural Gate","headSha":"c744d795bcc820c76b66040fc926be3f7be2cb32","headBranch":"factory/META-T5","conclusion":"failure","url":"https://github.com/rararulab/kobo/actions/runs/46485813231"},
        \\  {"databaseId":46448733751,"workflowName":"Kobo CI & Architectural Gate","headSha":"3dbf9088","headBranch":"main","conclusion":"success","event":"push","url":"https://github.com/rararulab/kobo/actions/runs/46448733751"}
        \\]
    ;
    const pr_sum = try syncGitHubCi(&store, "META", "rararulab/kobo", payload);
    try std.testing.expectEqual(@as(u32, 3), pr_sum.runs_checked);
    try std.testing.expectEqual(@as(u32, 0), pr_sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 0), pr_sum.incidents_opened);
    try std.testing.expect(!pr_sum.main_ci_red);
    try std.testing.expectEqual(@as(usize, 0), store.ledger.incidents.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.ledger.tickets.items.len);

    // Negative space: genuine push failure on main must still block self-upgrade and open a p0 alert.
    const main_fail =
        \\[{"databaseId":46485899999,"workflowName":"Kobo CI & Architectural Gate","headSha":"deadbeef","headBranch":"main","conclusion":"failure","event":"push","url":"https://github.com/rararulab/kobo/actions/runs/46485899999"}]
    ;
    const main_sum = try syncGitHubCi(&store, "META", "rararulab/kobo", main_fail);
    try std.testing.expect(main_sum.main_ci_red);
    try std.testing.expectEqual(@as(u32, 1), main_sum.failures_detected);
    try std.testing.expectEqual(@as(u32, 1), main_sum.incidents_opened);
    try std.testing.expectEqual(@as(usize, 1), store.ledger.incidents.items.len);
    try std.testing.expectEqual(@as(usize, 1), store.ledger.tickets.items.len);
}

test "lifecycle throttles the nightly audit to once per interval" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const state_dir = ".factory/test-lifecycle-audit-due";
    Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    try std.testing.expect(auditDue(&store, 3600));
    var rep = try runNightlyAudit(&store);
    rep.deinit(gpa);
    try std.testing.expect(!auditDue(&store, 3600));
}
