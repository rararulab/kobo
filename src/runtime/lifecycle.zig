const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const audit_mod = @import("../engine/audit.zig");
const ci_watch = @import("../engine/ci_watch.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const templates = @import("../engine/templates.zig");
const blueprint = @import("../engine/blueprint.zig");
const store_mod = @import("store.zig");
const runner = @import("runner.zig");
const holdout_io = @import("holdout_io.zig");
const driver = @import("driver.zig");

/// Imperative I/O Shell for Lifecycle Services:
/// Nightly Audit, GitHub Actions CI Sync, A/B Binary Canary Self-Upgrade,
/// Paved-Road Quality Pack Materialization, and Self-Bootstrap verification.
pub const AuditReport = struct {
    total_events: u32,
    graduation_candidates: u32,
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

pub fn runNightlyAudit(store: *store_mod.Store) !AuditReport {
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

    try store.ledger.appendEvent("audit.nightly_completed", "audit-engine", "META", "AUDIT", path);
    try store.save();
    return .{ .total_events = machine.total_events, .graduation_candidates = machine.graduationCandidates(), .patterns = machine.patterns, .report_path = path };
}

pub fn syncGitHubCi(store: *store_mod.Store, project_id: []const u8, repo_slug: ?[]const u8, override_json: ?[]const u8) !ci_watch.CiSyncSummary {
    const raw_json = if (override_json) |raw| try store.gpa.dupe(u8, raw) else try fetchGhRuns(store.gpa, store.io, repo_slug);
    defer store.gpa.free(raw_json);
    const sum = try ci_watch.applyCiRunsJson(&store.ledger, project_id, raw_json);
    try store.save();
    return sum;
}

fn fetchGhRuns(gpa: Allocator, io: Io, repo_slug: ?[]const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "gh", "run", "list", "--limit", "5", "--json", "databaseId,workflowName,headSha,headBranch,conclusion,url" });
    if (repo_slug) |slug| if (slug.len > 0) try argv.appendSlice(gpa, &.{ "-R", slug });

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
