const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const ci_watch = @import("../engine/ci_watch.zig");
const gh_engine = @import("../engine/github.zig");
const feedback_mod = @import("../engine/feedback.zig");
const repo_sync = @import("../engine/repo_sync.zig");
const store_mod = @import("store.zig");
const lifecycle = @import("lifecycle.zig");
const github_io = @import("github_io.zig");

/// The coordinator's per-repo GitHub syncs (CI, issues, comment feedback, issue labels) run over
/// every sync target (`engine/repo_sync.zig`): Kobo's own repo into the home project, and each
/// venture's repo into that venture. A venture whose `gh` call fails is counted and skipped; the
/// home repo's error still propagates, as it did before ventures were synced.
pub const CiTotals = struct {
    repos: u32 = 0,
    repo_failures: u32 = 0,
    /// Summed over all repos; `main_ci_red` and `main_unverified` are the home repo's only (they gate
    /// Kobo's self-upgrade).
    sum: ci_watch.CiSyncSummary = .{},
    /// Projects whose main CI was read this cycle, and the red ones among them (arena-owned).
    checked: []const []const u8 = &.{},
    red: []const []const u8 = &.{},
};

pub fn syncAllCi(store: *store_mod.Store, arena: Allocator, home_project: []const u8, home_repo: ?[]const u8) !CiTotals {
    const ts = try repo_sync.targets(store.gpa, &store.ledger, home_project, home_repo);
    defer store.gpa.free(ts);
    var tot: CiTotals = .{};
    var checked: std.ArrayList([]const u8) = .empty;
    var red: std.ArrayList([]const u8) = .empty;
    for (ts, 0..) |t, i| {
        const s = lifecycle.syncGitHubCi(store, t.project_id, t.repo_slug, null) catch |err| {
            if (i == 0) return err;
            tot.repo_failures += 1;
            continue;
        };
        tot.repos += 1;
        tot.sum.runs_checked += s.runs_checked;
        tot.sum.failures_detected += s.failures_detected;
        tot.sum.incidents_opened += s.incidents_opened;
        tot.sum.incidents_resolved += s.incidents_resolved;
        if (i == 0) tot.sum.main_ci_red = s.main_ci_red;
        if (i == 0) tot.sum.main_unverified = s.main_unverified;
        const pid = try arena.dupe(u8, t.project_id);
        try checked.append(arena, pid);
        if (s.main_ci_red) try red.append(arena, pid);
    }
    limits.assert(tot.repos + tot.repo_failures == ts.len and red.items.len <= checked.items.len);
    tot.checked = checked.items;
    tot.red = red.items;
    return tot;
}

pub const IssueTotals = struct {
    repos: u32 = 0,
    repo_failures: u32 = 0,
    issues: gh_engine.IssueSyncSummary = .{},
    feedback: feedback_mod.FeedbackSummary = .{},
};

/// Issue intake, then comment feedback, per repo: tickets land on the repo's own project.
pub fn syncAllIssues(store: *store_mod.Store, home_project: []const u8, home_repo: ?[]const u8, label: []const u8) !IssueTotals {
    const ts = try repo_sync.targets(store.gpa, &store.ledger, home_project, home_repo);
    defer store.gpa.free(ts);
    var tot: IssueTotals = .{};
    for (ts, 0..) |t, i| {
        const iss = github_io.syncGitHubIssues(store, t.project_id, t.repo_slug, label, null) catch |err| {
            if (i == 0) return err;
            tot.repo_failures += 1;
            continue;
        };
        tot.repos += 1;
        tot.issues.issues_scanned += iss.issues_scanned;
        tot.issues.tickets_created += iss.tickets_created;
        tot.issues.duplicates_skipped += iss.duplicates_skipped;
        tot.issues.untrusted_skipped += iss.untrusted_skipped;
        const fb = try github_io.syncIssueFeedback(store, t.project_id, t.repo_slug);
        tot.feedback.comments_seen += fb.comments_seen;
        tot.feedback.untrusted_skipped += fb.untrusted_skipped;
        tot.feedback.commands_applied += fb.commands_applied;
        tot.feedback.notes_added += fb.notes_added;
    }
    limits.assert(tot.repos + tot.repo_failures == ts.len);
    return tot;
}

/// Lifecycle labels and progress comments, each ticket's on its own repo's issue.
pub fn syncAllIssueLifecycle(store: *store_mod.Store, home_project: []const u8, home_repo: ?[]const u8) !github_io.LifecycleSummary {
    const ts = try repo_sync.targets(store.gpa, &store.ledger, home_project, home_repo);
    defer store.gpa.free(ts);
    var tot: github_io.LifecycleSummary = .{};
    for (ts) |t| {
        const lc = try github_io.syncIssueLifecycle(store, t.project_id, t.repo_slug);
        tot.updated += lc.updated;
        tot.failed += lc.failed;
    }
    return tot;
}
