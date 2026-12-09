const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const gh_engine = @import("../engine/github.zig");
const audit_mod = @import("../engine/ops/audit.zig");
const feedback_mod = @import("../engine/github/feedback.zig");
const delivery = @import("../engine/github/delivery.zig");
const limits = @import("../core/limits.zig");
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

/// Pulls comments on the GitHub issue behind every non-terminal `[GH#N]` ticket of `project_id`
/// into the ledger. One `gh issue view` per open ticket per cycle; a failed fetch skips that ticket.
pub fn syncIssueFeedback(store: *store_mod.Store, project_id: []const u8, repo_slug: ?[]const u8) !feedback_mod.FeedbackSummary {
    var total: feedback_mod.FeedbackSummary = .{};
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(store.gpa);
    for (store.ledger.tickets.items) |t| {
        if (!std.mem.eql(u8, t.project_id, project_id)) continue;
        if (t.stage.isTerminal() or gh_engine.extractIssueNumber(t.title) == null) continue;
        try ids.append(store.gpa, t.id);
    }
    for (ids.items) |tid| {
        const num = gh_engine.extractIssueNumber(store.ledger.findTicket(tid).?.title).?;
        const raw = fetchIssueCommentsJson(store.gpa, store.io, repo_slug, num) catch continue;
        defer store.gpa.free(raw);
        const s = feedback_mod.applyComments(&store.ledger, tid, raw) catch continue;
        total.comments_seen += s.comments_seen;
        total.untrusted_skipped += s.untrusted_skipped;
        total.commands_applied += s.commands_applied;
        total.notes_added += s.notes_added;
    }
    try store.save();
    return total;
}

pub const LifecycleSummary = struct { updated: u32 = 0, failed: u32 = 0 };

/// Mirrors ticket progress onto its GitHub issue: one lifecycle label (`gh_engine.lifecycleLabel`)
/// plus a short comment each time the stage group moves. Best-effort: a failed `gh` call leaves
/// the ticket's `issue_label` unchanged, so the next cycle retries.
pub fn syncIssueLifecycle(store: *store_mod.Store, project_id: []const u8, repo_slug: ?[]const u8) !LifecycleSummary {
    const gpa = store.gpa;
    // Planned across all projects, then narrowed: another repo's backlog must not use up this one's 10.
    const plan = try gh_engine.planIssueLifecycle(gpa, &store.ledger, limits.max_tickets);
    defer gpa.free(plan);
    var sum: LifecycleSummary = .{};
    var labels_ensured = false;
    for (plan) |u| {
        if (sum.updated + sum.failed >= 10) break;
        if (!std.mem.eql(u8, store.ledger.findTicket(u.ticket_id).?.project_id, project_id)) continue;
        var ok = try editIssueLabel(gpa, store.io, repo_slug, u);
        if (!ok and !labels_ensured) {
            // First use on a repo: the labels do not exist yet.
            ensureLifecycleLabels(gpa, store.io, repo_slug);
            labels_ensured = true;
            ok = try editIssueLabel(gpa, store.io, repo_slug, u);
        }
        if (!ok) {
            sum.failed += 1;
            continue;
        }
        const t = store.ledger.findTicket(u.ticket_id).?;
        const body = try std.fmt.allocPrint(gpa, feedback_mod.bot_marker ++ "Kobo: `{s}` is now **{s}** (`{s}`).", .{ t.id, @tagName(t.stage), u.add });
        defer gpa.free(body);
        var num_buf: [24]u8 = undefined;
        _ = runGh(gpa, store.io, repo_slug, &.{ "issue", "comment", try std.fmt.bufPrint(&num_buf, "{d}", .{u.issue}), "--body", body });
        t.issue_label = u.add;
        sum.updated += 1;
    }
    if (sum.updated > 0) try store.save();
    return sum;
}

fn editIssueLabel(gpa: Allocator, io: Io, repo_slug: ?[]const u8, u: gh_engine.IssueUpdate) !bool {
    var num_buf: [24]u8 = undefined;
    const num = try std.fmt.bufPrint(&num_buf, "{d}", .{u.issue});
    if (u.remove.len > 0) return runGh(gpa, io, repo_slug, &.{ "issue", "edit", num, "--add-label", u.add, "--remove-label", u.remove });
    return runGh(gpa, io, repo_slug, &.{ "issue", "edit", num, "--add-label", u.add });
}

fn ensureLifecycleLabels(gpa: Allocator, io: Io, repo_slug: ?[]const u8) void {
    for (gh_engine.lifecycle_labels) |name| {
        _ = runGh(gpa, io, repo_slug, &.{ "label", "create", name, "--force", "--color", "5319e7", "--description", "Kobo ticket status" });
    }
}

/// `gh <args> [-R slug]`; true on exit 0.
fn runGh(gpa: Allocator, io: Io, repo_slug: ?[]const u8, args: []const []const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.append(gpa, "gh") catch return false;
    argv.appendSlice(gpa, args) catch return false;
    if (repo_slug) |slug| if (slug.len > 0) argv.appendSlice(gpa, &.{ "-R", slug }) catch return false;
    const res = std.process.run(gpa, io, .{ .argv = argv.items }) catch return false;
    gpa.free(res.stdout);
    gpa.free(res.stderr);
    return exitOk(res.term);
}

fn fetchIssueCommentsJson(gpa: Allocator, io: Io, repo_slug: ?[]const u8, num: u64) ![]u8 {
    var num_buf: [24]u8 = undefined;
    const num_str = try std.fmt.bufPrint(&num_buf, "{d}", .{num});
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "gh", "issue", "view", num_str, "--json", "comments" });
    if (repo_slug) |slug| if (slug.len > 0) try argv.appendSlice(gpa, &.{ "-R", slug });
    const res = try std.process.run(gpa, io, .{ .argv = argv.items });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);
    if (!exitOk(res.term)) return error.GhIssueViewFailed;
    return res.stdout;
}

/// Open issues in `gh issue list --json number,title,body,url` shape plus `authorAssociation`,
/// which `gh issue list` cannot emit: read through the REST API (pull requests filtered out).
const issues_jq = "[.[] | select(.pull_request == null) | {number, title, body: (.body // \"\"), url: .html_url, authorAssociation: .author_association}]";

fn fetchOpenIssuesJson(gpa: Allocator, io: Io, repo_slug: ?[]const u8, label: []const u8) ![]u8 {
    const slug: []const u8 = if (repo_slug) |s| (if (s.len > 0) s else "{owner}/{repo}") else "{owner}/{repo}";
    const path = try std.fmt.allocPrint(gpa, "repos/{s}/issues", .{slug});
    defer gpa.free(path);
    const label_param = try std.fmt.allocPrint(gpa, "labels={s}", .{label});
    defer gpa.free(label_param);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "gh", "api", "-X", "GET", path, "-f", "state=open", "-f", "per_page=20", "--jq", issues_jq });
    if (label.len > 0) try argv.appendSlice(gpa, &.{ "-f", label_param });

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
    try delivery.recordPr(&store.ledger, ticket, pr_url);
    try store.ledger.appendEvent("github.pr_opened", "github-io", proj.id, ticket.id, pr_url);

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

pub fn publishAuditProposals(
    gpa: Allocator,
    io: Io,
    repo_slug: ?[]const u8,
    machine: *const audit_mod.AuditMachine,
) u32 {
    if (machine.graduationCandidates() == 0) return 0;
    const existing = fetchOpenIssuesJson(gpa, io, repo_slug, "kobo:proposal") catch return 0;
    defer gpa.free(existing);

    var candidates = machine.extractProposalsAlloc(gpa, existing) catch return 0;
    defer {
        for (candidates.items) |*c| c.deinit(gpa);
        candidates.deinit(gpa);
    }

    var filed: u32 = 0;
    for (candidates.items) |cand| {
        if (createProposalIssue(gpa, io, repo_slug, cand.title, cand.body)) filed += 1;
    }
    return filed;
}

fn createProposalIssue(gpa: Allocator, io: Io, repo_slug: ?[]const u8, title: []const u8, body: []const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, &.{ "gh", "issue", "create", "--label", "kobo:proposal", "--title", title, "--body", body }) catch return false;
    if (repo_slug) |s| if (s.len > 0) argv.appendSlice(gpa, &.{ "-R", s }) catch return false;
    const res = std.process.run(gpa, io, .{ .argv = argv.items }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return exitOk(res.term);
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

    const json = "[{\"number\":7,\"title\":\"Bug: test issue sync\",\"body\":\"details\",\"url\":\"https://github.com/rararulab/kobo/issues/7\",\"authorAssociation\":\"COLLABORATOR\"}," ++
        "{\"number\":8,\"title\":\"Drive-by\",\"body\":\"x\",\"url\":\"https://github.com/rararulab/kobo/issues/8\",\"authorAssociation\":\"CONTRIBUTOR\"}]";
    const sum = try syncGitHubIssues(&store, "META", null, "kobo:auto", json);
    try std.testing.expectEqual(@as(u32, 1), sum.tickets_created);
    try std.testing.expectEqual(@as(u32, 1), sum.untrusted_skipped);
    try std.testing.expect(store.ledger.findTicket("META-T1") != null);
}
