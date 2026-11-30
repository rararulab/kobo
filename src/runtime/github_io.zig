const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const gh_engine = @import("../engine/github.zig");
const store_mod = @import("store.zig");

/// Imperative I/O Shell for GitHub Issue Sync & PR Release Automation (`gh` + `git`).
/// All parsing, deduplication, and SHA-pinning policy lives in Sans-I/O `src/engine/github.zig`.
pub const PrPublishOutcome = struct {
    pushed: bool = false,
    pr_ready: bool = false,
    ci_green: bool = false,
    merged: bool = false,
    head_sha: []u8,
    pr_url: []u8,
    note: []u8,

    pub fn deinit(self: *PrPublishOutcome, gpa: Allocator) void {
        gpa.free(self.head_sha);
        gpa.free(self.pr_url);
        gpa.free(self.note);
    }
};

pub const PrPublishOptions = struct {
    repo_slug: ?[]const u8 = null,
    base_branch: []const u8 = "main",
    watch_ci: bool = true,
    auto_merge: bool = true,
};

pub fn syncGitHubIssues(
    store: *store_mod.Store,
    project_id: []const u8,
    repo_slug: ?[]const u8,
    label: []const u8,
    override_json: ?[]const u8,
) !gh_engine.IssueSyncSummary {
    const raw_json = if (override_json) |raw|
        try store.gpa.dupe(u8, raw)
    else
        try fetchOpenIssuesJson(store.gpa, store.io, repo_slug, label);
    defer store.gpa.free(raw_json);

    const sum = try gh_engine.applyIssuesJson(&store.ledger, project_id, raw_json);
    try store.save();
    return sum;
}

fn fetchOpenIssuesJson(gpa: Allocator, io: Io, repo_slug: ?[]const u8, label: []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        "gh",      "issue", "list",   "--state",               "open",
        "--limit", "20",    "--json", "number,title,body,url",
    });
    if (label.len > 0) try argv.appendSlice(gpa, &.{ "--label", label });
    if (repo_slug) |slug| if (slug.len > 0) try argv.appendSlice(gpa, &.{ "-R", slug });

    const res = try std.process.run(gpa, io, .{ .argv = argv.items });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);
    if (!exitOk(res.term)) return error.GhIssueListFailed;
    return res.stdout;
}

pub fn publishTicketPr(
    store: *store_mod.Store,
    ticket_id: []const u8,
    opts: PrPublishOptions,
) !PrPublishOutcome {
    const ticket = store.ledger.findTicket(ticket_id) orelse return error.TicketNotFound;
    const proj = store.ledger.findProjectConst(ticket.project_id) orelse return error.ProjectNotFound;
    var plan = try gh_engine.buildPrPlan(store.gpa, ticket, opts.base_branch);
    defer plan.deinit(store.gpa);

    if (!runInDirOk(store.gpa, store.io, proj.repo_path, &.{ "git", "push", "--force-with-lease", "-u", "origin", plan.branch })) {
        return makeOutcome(store.gpa, false, false, false, false, plan.head_sha, "", "git push failed");
    }

    const pr_url = ensurePrExists(store.gpa, store.io, proj.repo_path, &plan, opts.repo_slug) catch {
        return makeOutcome(store.gpa, true, false, false, false, plan.head_sha, "", "gh pr create/view failed");
    };
    defer store.gpa.free(pr_url);
    try store.ledger.appendEvent("github.pr_opened", "github-io", proj.id, ticket.id, pr_url);
    applyPlannedLifecycleUpdate(
        store.gpa,
        store.io,
        proj.repo_path,
        opts.repo_slug,
        gh_engine.planPrOpenedUpdate(store.gpa, ticket, pr_url) catch null,
    );

    var ci_green = true;
    if (opts.watch_ci) {
        ci_green = watchPrChecks(store.gpa, store.io, proj.repo_path, plan.branch, opts.repo_slug);
    }
    if (!ci_green) {
        try store.save();
        return makeOutcome(store.gpa, true, true, false, false, plan.head_sha, pr_url, "PR checks failed on remote CI; merge blocked");
    }

    var merged = false;
    if (opts.auto_merge) {
        merged = mergePrPinned(store.gpa, store.io, proj.repo_path, &plan, opts.repo_slug);
        if (merged) {
            _ = runInDirOk(store.gpa, store.io, proj.repo_path, &.{ "git", "pull", "--ff-only", "origin", plan.base_branch });
            try store.ledger.appendEvent("github.pr_merged", "github-io", proj.id, ticket.id, plan.head_sha);
            applyPlannedLifecycleUpdate(
                store.gpa,
                store.io,
                proj.repo_path,
                opts.repo_slug,
                gh_engine.planPrMergedUpdate(store.gpa, ticket, pr_url) catch null,
            );
        }
    }
    try store.save();
    const note = if (merged) "PR checks green & squash-merged with --match-head-commit" else "PR published and checks green";
    return makeOutcome(store.gpa, true, true, true, merged, plan.head_sha, pr_url, note);
}

fn ensurePrExists(gpa: Allocator, io: Io, cwd: []const u8, plan: *const gh_engine.PrReleasePlan, repo_slug: ?[]const u8) ![]u8 {
    var view_argv: std.ArrayList([]const u8) = .empty;
    defer view_argv.deinit(gpa);
    try view_argv.appendSlice(gpa, &.{ "gh", "pr", "view", plan.branch, "--json", "url", "--jq", ".url" });
    if (repo_slug) |s| if (s.len > 0) try view_argv.appendSlice(gpa, &.{ "-R", s });

    if (runInDirCapture(gpa, io, cwd, view_argv.items)) |existing| {
        const trimmed = std.mem.trim(u8, existing, " \r\n\t");
        if (trimmed.len > 0) {
            const out = try gpa.dupe(u8, trimmed);
            gpa.free(existing);
            return out;
        }
        gpa.free(existing);
    } else |_| {}

    var create_argv: std.ArrayList([]const u8) = .empty;
    defer create_argv.deinit(gpa);
    try create_argv.appendSlice(gpa, &.{
        "gh",        "pr",             "create",
        "--base",    plan.base_branch, "--head",
        plan.branch, "--title",        plan.title,
        "--body",    plan.body,
    });
    if (repo_slug) |s| if (s.len > 0) try create_argv.appendSlice(gpa, &.{ "-R", s });
    const raw = try runInDirCapture(gpa, io, cwd, create_argv.items);
    defer gpa.free(raw);
    return gpa.dupe(u8, std.mem.trim(u8, raw, " \r\n\t"));
}

fn watchPrChecks(gpa: Allocator, io: Io, cwd: []const u8, branch: []const u8, repo_slug: ?[]const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, &.{ "gh", "pr", "checks", branch, "--watch", "--interval", "15" }) catch return false;
    if (repo_slug) |s| if (s.len > 0) argv.appendSlice(gpa, &.{ "-R", s }) catch return false;
    return runInDirOk(gpa, io, cwd, argv.items);
}

fn mergePrPinned(gpa: Allocator, io: Io, cwd: []const u8, plan: *const gh_engine.PrReleasePlan, repo_slug: ?[]const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, &.{
        "gh",       "pr",                  "merge",       plan.branch,
        "--squash", "--match-head-commit", plan.head_sha, "--delete-branch",
    }) catch return false;
    if (repo_slug) |s| if (s.len > 0) argv.appendSlice(gpa, &.{ "-R", s }) catch return false;
    return runInDirOk(gpa, io, cwd, argv.items);
}

/// Best-effort GitHub Issue label transition & progress comment via `gh`.
/// Non-fatal when offline, unauthenticated, or when `gh` is unavailable.
pub fn updateIssueLifecycle(
    gpa: Allocator,
    io: Io,
    repo_slug: ?[]const u8,
    issue_num: u64,
    add_label: ?[]const u8,
    remove_label: ?[]const u8,
    comment_body: ?[]const u8,
) void {
    limits.assert(issue_num > 0);
    updateIssueLifecycleInDir(gpa, io, null, repo_slug, issue_num, add_label, remove_label, comment_body);
}

pub fn updateIssueLifecycleInDir(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    issue_num: u64,
    add_label: ?[]const u8,
    remove_label: ?[]const u8,
    comment_body: ?[]const u8,
) void {
    limits.assert(issue_num > 0);
    const effective_cwd: ?[]const u8 = if (cwd) |dir| (if (dir.len > 0) dir else null) else null;
    var num_buf: [32]u8 = undefined;
    const issue_str = std.fmt.bufPrint(&num_buf, "{d}", .{issue_num}) catch return;

    editIssueLabels(gpa, io, effective_cwd, repo_slug, issue_str, add_label, remove_label);
    postIssueComment(gpa, io, effective_cwd, repo_slug, issue_str, comment_body);
}

fn editIssueLabels(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    issue_str: []const u8,
    add_label: ?[]const u8,
    remove_label: ?[]const u8,
) void {
    const add = if (add_label) |lbl| (if (lbl.len > 0) lbl else null) else null;
    const remove = if (remove_label) |lbl| (if (lbl.len > 0) lbl else null) else null;
    if (add == null and remove == null) return;

    const first = runIssueEdit(gpa, io, cwd, repo_slug, issue_str, add, remove);
    if (first == .ok) return;

    // Self-heal missing `kobo:*` repository labels on first transition without
    // adding extra retries when offline or unauthenticated.
    if (first == .label_not_found) {
        if (add) |lbl| {
            ensureRepoLabelBestEffort(gpa, io, cwd, repo_slug, lbl);
            if (runIssueEdit(gpa, io, cwd, repo_slug, issue_str, add, remove) == .ok) return;
            if (remove != null) {
                _ = runIssueEdit(gpa, io, cwd, repo_slug, issue_str, add, null);
            }
        }
    }
}

const EditResult = enum { ok, label_not_found, failed };

fn runIssueEdit(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    issue_str: []const u8,
    add_label: ?[]const u8,
    remove_label: ?[]const u8,
) EditResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, &.{ "gh", "issue", "edit", issue_str }) catch return .failed;
    if (add_label) |lbl| argv.appendSlice(gpa, &.{ "--add-label", lbl }) catch return .failed;
    if (remove_label) |lbl| argv.appendSlice(gpa, &.{ "--remove-label", lbl }) catch return .failed;
    if (repo_slug) |slug| {
        if (slug.len > 0) argv.appendSlice(gpa, &.{ "-R", slug }) catch return .failed;
    }

    const res = std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
    }) catch return .failed;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (exitOk(res.term)) return .ok;
    if (isMissingLabelError(res.stderr, add_label, remove_label)) return .label_not_found;
    return .failed;
}

fn isMissingLabelError(
    stderr: []const u8,
    add_label: ?[]const u8,
    remove_label: ?[]const u8,
) bool {
    if (std.ascii.indexOfIgnoreCase(stderr, "not found") == null) return false;
    if (std.ascii.indexOfIgnoreCase(stderr, "label") != null) return true;
    if (add_label) |lbl| {
        if (lbl.len > 0 and std.ascii.indexOfIgnoreCase(stderr, lbl) != null) return true;
    }
    if (remove_label) |lbl| {
        if (lbl.len > 0 and std.ascii.indexOfIgnoreCase(stderr, lbl) != null) return true;
    }
    return false;
}

fn ensureRepoLabelBestEffort(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    label: []const u8,
) void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, &.{ "gh", "label", "create", label }) catch return;
    if (repo_slug) |slug| {
        if (slug.len > 0) argv.appendSlice(gpa, &.{ "-R", slug }) catch return;
    }
    runBestEffort(gpa, io, cwd, argv.items);
}

fn postIssueComment(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    issue_str: []const u8,
    comment_body: ?[]const u8,
) void {
    const body = comment_body orelse return;
    if (body.len == 0) return;

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, &.{ "gh", "issue", "comment", issue_str, "--body", body }) catch return;
    if (repo_slug) |slug| {
        if (slug.len > 0) argv.appendSlice(gpa, &.{ "-R", slug }) catch return;
    }
    runBestEffort(gpa, io, cwd, argv.items);
}

fn applyPlannedLifecycleUpdate(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    update_opt: ?gh_engine.IssueLifecycleUpdate,
) void {
    var upd = update_opt orelse return;
    defer upd.deinit(gpa);
    updateIssueLifecycleInDir(
        gpa,
        io,
        cwd,
        repo_slug,
        upd.issue_num,
        upd.add_label,
        upd.remove_label,
        upd.comment_body,
    );
}

fn runBestEffort(gpa: Allocator, io: Io, cwd: ?[]const u8, argv: []const []const u8) void {
    const res = std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = if (cwd) |dir| .{ .path = dir } else .inherit,
    }) catch return;
    gpa.free(res.stdout);
    gpa.free(res.stderr);
}

fn runInDirOk(gpa: Allocator, io: Io, cwd: []const u8, argv: []const []const u8) bool {
    const res = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = cwd } }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return exitOk(res.term);
}

fn runInDirCapture(gpa: Allocator, io: Io, cwd: []const u8, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = cwd } });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);
    if (!exitOk(res.term)) return error.SubprocessFailed;
    return res.stdout;
}

fn exitOk(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
}

fn makeOutcome(gpa: Allocator, pushed: bool, pr_ready: bool, ci_green: bool, merged: bool, sha: []const u8, url: []const u8, note: []const u8) !PrPublishOutcome {
    return .{
        .pushed = pushed,
        .pr_ready = pr_ready,
        .ci_green = ci_green,
        .merged = merged,
        .head_sha = try gpa.dupe(u8, sha),
        .pr_url = try gpa.dupe(u8, url),
        .note = try gpa.dupe(u8, note),
    };
}

test "runtime github_io syncGitHubIssues persists ingested tickets with override JSON" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const state_dir = ".factory/test-github-io";
    Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, state_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const json = "[{\"number\":7,\"title\":\"Bug: test issue sync\",\"body\":\"details\",\"url\":\"https://github.com/rararulab/kobo/issues/7\"}]";
    const sum = try syncGitHubIssues(&store, "META", null, "kobo:auto", json);
    try std.testing.expectEqual(@as(u32, 1), sum.tickets_created);
    try std.testing.expect(store.ledger.findTicket("META-T1") != null);

    // No-op lifecycle calls return cleanly without spawning `gh` or leaking memory.
    updateIssueLifecycle(gpa, io, null, 7, "", "", "");
    updateIssueLifecycleInDir(gpa, io, "", null, 7, null, null, null);
    updateIssueLifecycleInDir(gpa, io, ".", null, 7, null, null, null);

    // Non-existent cwd exercises best-effort argv building & failure handling offline with zero leaks.
    updateIssueLifecycleInDir(
        gpa,
        io,
        ".factory/nonexistent-github-io-cwd",
        "rararulab/kobo",
        7,
        gh_engine.label_in_progress,
        gh_engine.label_auto,
        "[kobo] offline best-effort check",
    );

    // Verify missing-label detection matches both `gh` error phrasings without false positives.
    try std.testing.expect(isMissingLabelError(
        "could not edit issue: 'kobo:in-progress' not found",
        gh_engine.label_in_progress,
        gh_engine.label_auto,
    ));
    try std.testing.expect(isMissingLabelError(
        "could not remove label: 'kobo:auto' not found",
        gh_engine.label_in_progress,
        gh_engine.label_auto,
    ));
    try std.testing.expect(isMissingLabelError(
        "Label 'kobo:in-progress' Not Found",
        gh_engine.label_in_progress,
        gh_engine.label_auto,
    ));
    try std.testing.expect(isMissingLabelError(
        "could not edit issue: 'KOBO:IN-PROGRESS' not found",
        gh_engine.label_in_progress,
        gh_engine.label_auto,
    ));
    try std.testing.expect(!isMissingLabelError(
        "repository not found",
        gh_engine.label_in_progress,
        gh_engine.label_auto,
    ));
    try std.testing.expect(!isMissingLabelError(
        "GraphQL: Could not resolve to an Issue with the number of 999",
        gh_engine.label_in_progress,
        gh_engine.label_auto,
    ));
}
