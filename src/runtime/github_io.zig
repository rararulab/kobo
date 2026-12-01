const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const gh_engine = @import("../engine/github.zig");
const audit_mod = @import("../engine/audit.zig");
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
    if (gh_engine.planPrOpenFeedback(store.gpa, ticket, pr_url) catch null) |act_val| {
        var act = act_val;
        defer act.deinit(store.gpa);
        updateIssueLifecycleInDir(store.gpa, store.io, proj.repo_path, opts.repo_slug, act.issue_num, act.add_label, act.remove_label, act.comment_body);
    }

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
            if (gh_engine.planStageFeedback(store.gpa, ticket, .releasing, .live, "PR squash-merged with --match-head-commit") catch null) |done_val| {
                var done_act = done_val;
                defer done_act.deinit(store.gpa);
                updateIssueLifecycleInDir(store.gpa, store.io, proj.repo_path, opts.repo_slug, done_act.issue_num, done_act.add_label, done_act.remove_label, done_act.comment_body);
            }
        }
    }
    try store.save();
    const note = if (merged) "PR checks green & squash-merged with --match-head-commit" else "PR published and checks green";
    return makeOutcome(store.gpa, true, true, true, merged, plan.head_sha, pr_url, note);
}

fn buildOpenPrLookupArgv(gpa: Allocator, branch: []const u8, repo_slug: ?[]const u8) !std.ArrayList([]const u8) {
    limits.assert(branch.len > 0);
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        "gh",      "pr",   "list",              "--head", branch,
        "--state", "open", "--limit",           "1",      "--json",
        "url",     "--jq", ".[0].url // empty",
    });
    if (trimNonEmpty(repo_slug)) |slug| {
        try argv.appendSlice(gpa, &.{ "-R", slug });
    }
    return argv;
}

fn ensurePrExists(gpa: Allocator, io: Io, cwd: []const u8, plan: *const gh_engine.PrReleasePlan, repo_slug: ?[]const u8) ![]u8 {
    var lookup_argv = try buildOpenPrLookupArgv(gpa, plan.branch, repo_slug);
    defer lookup_argv.deinit(gpa);

    if (runInDirCapture(gpa, io, cwd, lookup_argv.items)) |existing| {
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
    if (trimNonEmpty(repo_slug)) |s| try create_argv.appendSlice(gpa, &.{ "-R", s });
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

/// Best-effort GitHub Issue label transition and progress comment via `gh`.
/// Non-fatal when offline, unauthenticated, or when a label does not exist on the repo.
pub fn updateIssueLifecycle(
    gpa: Allocator,
    io: Io,
    repo_slug: ?[]const u8,
    issue_num: u64,
    add_label: ?[]const u8,
    remove_label: ?[]const u8,
    comment_body: ?[]const u8,
) void {
    updateIssueLifecycleInDir(gpa, io, null, repo_slug, issue_num, add_label, remove_label, comment_body);
}

fn trimNonEmpty(opt: ?[]const u8) ?[]const u8 {
    const raw = opt orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn effectiveRemoveLabel(add_label: ?[]const u8, remove_label: ?[]const u8) ?[]const u8 {
    const clean_rem = trimNonEmpty(remove_label) orelse return null;
    if (trimNonEmpty(add_label)) |clean_add| {
        if (std.mem.eql(u8, clean_add, clean_rem)) return null;
    }
    return clean_rem;
}

const LabelStyle = struct {
    color: []const u8,
    description: []const u8,
};

const label_styles = std.StaticStringMap(LabelStyle).initComptime(.{
    .{ gh_engine.label_auto, LabelStyle{ .color = "5E6AD2", .description = "Autonomous Kobo software factory pickup" } },
    .{ gh_engine.label_in_progress, LabelStyle{ .color = "1D76DB", .description = "Kobo agent actively implementing or verifying" } },
    .{ gh_engine.label_pr_open, LabelStyle{ .color = "FBCA04", .description = "Kobo release PR opened and awaiting CI/merge" } },
    .{ gh_engine.label_done, LabelStyle{ .color = "0E8A16", .description = "Kobo released live and verified" } },
    .{ gh_engine.label_blocked, LabelStyle{ .color = "D93F0B", .description = "Kobo paused awaiting human gate or unblock" } },
});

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
    var num_buf: [32]u8 = undefined;
    const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{issue_num}) catch return;

    const clean_repo = trimNonEmpty(repo_slug);
    const clean_add = trimNonEmpty(add_label);
    const effective_rem = effectiveRemoveLabel(clean_add, remove_label);
    if (clean_add != null or effective_rem != null) {
        var edited = editIssueLabels(gpa, io, cwd, clean_repo, num_str, clean_add, effective_rem);
        if (!edited) {
            if (clean_add) |lbl| {
                // Best-effort: auto-create missing lifecycle label on the repo before retrying.
                if (ensureIssueLabel(gpa, io, cwd, clean_repo, lbl)) {
                    edited = editIssueLabels(gpa, io, cwd, clean_repo, num_str, clean_add, effective_rem);
                }
                if (!edited and effective_rem != null) {
                    // Fallback: still apply add_label if remove_label was absent on the issue/repo.
                    _ = editIssueLabels(gpa, io, cwd, clean_repo, num_str, clean_add, null);
                }
            }
        }
    }

    if (trimNonEmpty(comment_body)) |clean_body| {
        _ = commentOnIssue(gpa, io, cwd, clean_repo, num_str, clean_body);
    }
}

fn buildLabelCreateArgv(
    gpa: Allocator,
    repo_slug: ?[]const u8,
    label: []const u8,
) !std.ArrayList([]const u8) {
    limits.assert(label.len > 0);
    const style = label_styles.get(label) orelse LabelStyle{
        .color = "5E6AD2",
        .description = "Kobo autonomous lifecycle status label",
    };
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        "gh",      "label",     "create",        label,
        "--color", style.color, "--description", style.description,
    });
    if (trimNonEmpty(repo_slug)) |slug| {
        try argv.appendSlice(gpa, &.{ "-R", slug });
    }
    return argv;
}

fn ensureIssueLabel(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    label: []const u8,
) bool {
    var argv = buildLabelCreateArgv(gpa, repo_slug, label) catch return false;
    defer argv.deinit(gpa);
    return runGhOkInDir(gpa, io, cwd, argv.items);
}

fn buildIssueEditArgv(
    gpa: Allocator,
    repo_slug: ?[]const u8,
    issue_num_str: []const u8,
    add_label: ?[]const u8,
    remove_label: ?[]const u8,
) !std.ArrayList([]const u8) {
    limits.assert(issue_num_str.len > 0);
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "gh", "issue", "edit", issue_num_str });
    const clean_add = trimNonEmpty(add_label);
    if (clean_add) |lbl| {
        try argv.appendSlice(gpa, &.{ "--add-label", lbl });
    }
    if (effectiveRemoveLabel(clean_add, remove_label)) |lbl| {
        try argv.appendSlice(gpa, &.{ "--remove-label", lbl });
    }
    if (trimNonEmpty(repo_slug)) |slug| {
        try argv.appendSlice(gpa, &.{ "-R", slug });
    }
    return argv;
}

fn buildIssueCommentArgv(
    gpa: Allocator,
    repo_slug: ?[]const u8,
    issue_num_str: []const u8,
    comment_body: []const u8,
) !std.ArrayList([]const u8) {
    limits.assert(issue_num_str.len > 0);
    limits.assert(comment_body.len > 0);
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "gh", "issue", "comment", issue_num_str, "--body", comment_body });
    if (trimNonEmpty(repo_slug)) |slug| {
        try argv.appendSlice(gpa, &.{ "-R", slug });
    }
    return argv;
}

fn editIssueLabels(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    issue_num_str: []const u8,
    add_label: ?[]const u8,
    remove_label: ?[]const u8,
) bool {
    var argv = buildIssueEditArgv(gpa, repo_slug, issue_num_str, add_label, remove_label) catch return false;
    defer argv.deinit(gpa);
    return runGhOkInDir(gpa, io, cwd, argv.items);
}

fn commentOnIssue(
    gpa: Allocator,
    io: Io,
    cwd: ?[]const u8,
    repo_slug: ?[]const u8,
    issue_num_str: []const u8,
    comment_body: []const u8,
) bool {
    var argv = buildIssueCommentArgv(gpa, repo_slug, issue_num_str, comment_body) catch return false;
    defer argv.deinit(gpa);
    return runGhOkInDir(gpa, io, cwd, argv.items);
}

fn runGhOkInDir(gpa: Allocator, io: Io, cwd: ?[]const u8, argv: []const []const u8) bool {
    if (trimNonEmpty(cwd)) |dir| {
        return runInDirOk(gpa, io, dir, argv);
    }
    return runGhOk(gpa, io, argv);
}

fn runGhOk(gpa: Allocator, io: Io, argv: []const []const u8) bool {
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return exitOk(res.term);
}

fn createProposalIssue(gpa: Allocator, io: Io, repo_slug: ?[]const u8, title: []const u8, body: []const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, &.{ "gh", "issue", "create", "--label", "kobo:proposal", "--title", title, "--body", body }) catch return false;
    if (repo_slug) |s| if (s.len > 0) argv.appendSlice(gpa, &.{ "-R", s }) catch return false;
    return runGhOk(gpa, io, argv.items);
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

    var edit_argv = try buildIssueEditArgv(gpa, "rararulab/kobo", "4", "kobo:in-progress", "kobo:auto");
    defer edit_argv.deinit(gpa);
    try std.testing.expectEqualStrings("edit", edit_argv.items[2]);
    try std.testing.expectEqualStrings("--add-label", edit_argv.items[4]);
    try std.testing.expectEqualStrings("kobo:in-progress", edit_argv.items[5]);
    try std.testing.expectEqualStrings("--remove-label", edit_argv.items[6]);
    try std.testing.expectEqualStrings("kobo:auto", edit_argv.items[7]);
    try std.testing.expectEqualStrings("-R", edit_argv.items[8]);
    try std.testing.expectEqualStrings("rararulab/kobo", edit_argv.items[9]);

    var comment_argv = try buildIssueCommentArgv(gpa, "rararulab/kobo", "4", "Started work");
    defer comment_argv.deinit(gpa);
    try std.testing.expectEqualStrings("comment", comment_argv.items[2]);
    try std.testing.expectEqualStrings("--body", comment_argv.items[4]);
    try std.testing.expectEqualStrings("Started work", comment_argv.items[5]);

    try std.testing.expect(effectiveRemoveLabel("kobo:blocked", "kobo:blocked") == null);
    try std.testing.expect(effectiveRemoveLabel("kobo:blocked", "") == null);
    try std.testing.expect(effectiveRemoveLabel("kobo:blocked", "   ") == null);
    try std.testing.expect(effectiveRemoveLabel(" kobo:blocked ", "kobo:blocked") == null);
    try std.testing.expectEqualStrings("kobo:auto", effectiveRemoveLabel("kobo:in-progress", " kobo:auto ").?);

    var blank_flags = try buildIssueEditArgv(gpa, "  ", "4", "  ", "  ");
    defer blank_flags.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), blank_flags.items.len);

    var same_label_argv = try buildIssueEditArgv(gpa, null, "4", "kobo:blocked", " kobo:blocked ");
    defer same_label_argv.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 6), same_label_argv.items.len);
    try std.testing.expectEqualStrings("--add-label", same_label_argv.items[4]);
    try std.testing.expectEqualStrings("kobo:blocked", same_label_argv.items[5]);
}

test "runtime github_io builds open-only PR lookup and lifecycle label creation argv" {
    const gpa = std.testing.allocator;

    var pr_lookup = try buildOpenPrLookupArgv(gpa, "factory/META-T3", "rararulab/kobo");
    defer pr_lookup.deinit(gpa);
    try std.testing.expectEqualStrings("list", pr_lookup.items[2]);
    try std.testing.expectEqualStrings("--head", pr_lookup.items[3]);
    try std.testing.expectEqualStrings("factory/META-T3", pr_lookup.items[4]);
    try std.testing.expectEqualStrings("--state", pr_lookup.items[5]);
    try std.testing.expectEqualStrings("open", pr_lookup.items[6]);
    try std.testing.expectEqualStrings("-R", pr_lookup.items[13]);
    try std.testing.expectEqualStrings("rararulab/kobo", pr_lookup.items[14]);

    var lbl_argv = try buildLabelCreateArgv(gpa, "rararulab/kobo", gh_engine.label_in_progress);
    defer lbl_argv.deinit(gpa);
    try std.testing.expectEqualStrings("label", lbl_argv.items[1]);
    try std.testing.expectEqualStrings("create", lbl_argv.items[2]);
    try std.testing.expectEqualStrings(gh_engine.label_in_progress, lbl_argv.items[3]);
    try std.testing.expectEqualStrings("--color", lbl_argv.items[4]);
    try std.testing.expectEqualStrings("1D76DB", lbl_argv.items[5]);
    try std.testing.expectEqualStrings("-R", lbl_argv.items[8]);
    try std.testing.expectEqualStrings("rararulab/kobo", lbl_argv.items[9]);

    var custom_lbl = try buildLabelCreateArgv(gpa, "  ", "kobo:custom");
    defer custom_lbl.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 8), custom_lbl.items.len);
    try std.testing.expectEqualStrings("kobo:custom", custom_lbl.items[3]);
}
