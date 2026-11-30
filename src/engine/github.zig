const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");

/// 100% Sans-I/O GitHub Issue Intake & PR Release Plan Engine.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO `std.process`.
/// Imperative `gh` / `git` execution lives in `src/runtime/github_io.zig`.
pub const GhIssue = struct {
    number: u64 = 0,
    title: []const u8 = "",
    body: []const u8 = "",
    url: []const u8 = "",
};

pub const IssueSyncSummary = struct {
    issues_scanned: u32 = 0,
    tickets_created: u32 = 0,
    duplicates_skipped: u32 = 0,
};

pub const PrReleasePlan = struct {
    ticket_id: []u8,
    branch: []u8,
    base_branch: []u8,
    head_sha: []u8,
    title: []u8,
    body: []u8,
    closes_issue: ?u64 = null,

    pub fn deinit(self: *PrReleasePlan, gpa: Allocator) void {
        gpa.free(self.ticket_id);
        gpa.free(self.branch);
        gpa.free(self.base_branch);
        gpa.free(self.head_sha);
        gpa.free(self.title);
        gpa.free(self.body);
    }
};

pub const label_auto = "kobo:auto";
pub const label_in_progress = "kobo:in-progress";
pub const label_pr_open = "kobo:pr-open";
pub const label_done = "kobo:done";
pub const label_blocked = "kobo:blocked";

pub const KindPriority = struct {
    kind: model.TicketKind,
    priority: u8,
};

pub const LabelTransition = struct {
    add_label: []const u8,
    remove_label: []const u8,
};

pub const IssueLifecycleUpdate = struct {
    issue_num: u64,
    add_label: []const u8,
    remove_label: []const u8,
    comment_body: []u8,

    pub fn deinit(self: *IssueLifecycleUpdate, gpa: Allocator) void {
        gpa.free(self.comment_body);
    }
};

pub fn extractIssueNumber(text: []const u8) ?u64 {
    const marker = "[GH#";
    var offset: usize = 0;
    for (0..text.len) |_| {
        if (offset >= text.len) break;
        const rel = std.mem.indexOf(u8, text[offset..], marker) orelse return null;
        const digits_start = offset + rel + marker.len;
        const end_rel = std.mem.indexOfScalar(u8, text[digits_start..], ']') orelse return null;
        if (end_rel > 0) {
            const digits = text[digits_start .. digits_start + end_rel];
            if (isAllAsciiDigits(digits)) {
                if (std.fmt.parseUnsigned(u64, digits, 10)) |num| {
                    if (num > 0) return num;
                } else |_| {}
            }
        }
        offset = digits_start;
    }
    return null;
}

fn isAllAsciiDigits(slice: []const u8) bool {
    if (slice.len == 0) return false;
    for (slice) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

pub fn ticketIssueNumber(ticket: *const model.Ticket) ?u64 {
    return extractIssueNumber(ticket.title) orelse extractIssueNumber(ticket.brief);
}

/// Pure Magpie-style label state machine for GitHub Issues:
/// `kobo:auto` -> `kobo:in-progress` -> `kobo:pr-open` -> `kobo:done` / `kobo:blocked`.
/// Returns null for internal transitions or same-stage no-ops to avoid comment spam.
pub fn decideStageLabels(
    previous_stage: model.Stage,
    new_stage: model.Stage,
) ?LabelTransition {
    if (previous_stage == new_stage) return null;
    return switch (new_stage) {
        .implementing => switch (previous_stage) {
            .queued => .{ .add_label = label_in_progress, .remove_label = label_auto },
            .waiting_human => .{ .add_label = label_in_progress, .remove_label = label_blocked },
            .releasing => .{ .add_label = label_in_progress, .remove_label = label_pr_open },
            .researching, .implementing, .verifying, .reviewing, .holdout, .live, .failed, .cancelled => null,
        },
        .researching => switch (previous_stage) {
            .queued => .{ .add_label = label_in_progress, .remove_label = label_auto },
            .waiting_human => .{ .add_label = label_in_progress, .remove_label = label_blocked },
            .researching, .implementing, .verifying, .reviewing, .holdout, .releasing, .live, .failed, .cancelled => null,
        },
        .releasing => if (previous_stage == .holdout)
            .{ .add_label = label_pr_open, .remove_label = label_in_progress }
        else
            null,
        .live => if (previous_stage == .releasing)
            .{ .add_label = label_done, .remove_label = label_pr_open }
        else
            null,
        .waiting_human => switch (previous_stage) {
            .queued => .{ .add_label = label_blocked, .remove_label = label_auto },
            .researching, .implementing, .verifying, .reviewing, .holdout => .{
                .add_label = label_blocked,
                .remove_label = label_in_progress,
            },
            .releasing => .{ .add_label = label_blocked, .remove_label = label_pr_open },
            .waiting_human, .live, .failed, .cancelled => null,
        },
        .failed => switch (previous_stage) {
            .researching, .implementing, .verifying, .reviewing, .holdout => .{
                .add_label = label_blocked,
                .remove_label = label_in_progress,
            },
            .releasing => .{ .add_label = label_blocked, .remove_label = label_pr_open },
            .queued, .waiting_human, .live, .failed, .cancelled => null,
        },
        .queued, .verifying, .reviewing, .holdout, .cancelled => null,
    };
}

pub fn planStageLifecycleUpdate(
    gpa: Allocator,
    ticket: *const model.Ticket,
    previous_stage: model.Stage,
    new_stage: model.Stage,
    note: []const u8,
) !?IssueLifecycleUpdate {
    const issue_num = ticketIssueNumber(ticket) orelse return null;
    limits.assert(issue_num > 0);
    const labels = decideStageLabels(previous_stage, new_stage) orelse return null;
    limits.assert(labels.add_label.len > 0);

    const comment_body = try formatStageComment(gpa, ticket, previous_stage, new_stage, note);
    limits.assert(comment_body.len > 0);
    return .{
        .issue_num = issue_num,
        .add_label = labels.add_label,
        .remove_label = labels.remove_label,
        .comment_body = comment_body,
    };
}

fn formatStageComment(
    gpa: Allocator,
    ticket: *const model.Ticket,
    previous_stage: model.Stage,
    new_stage: model.Stage,
    note: []const u8,
) ![]u8 {
    const sha_display = if (ticket.candidate_sha.len > 0) ticket.candidate_sha else "HEAD";
    return switch (new_stage) {
        .implementing, .researching => blk: {
            const action_verb = switch (previous_stage) {
                .waiting_human => "Resumed",
                .releasing => "Returned",
                else => "Picked up",
            };
            const prefix = try std.fmt.allocPrint(
                gpa,
                "[kobo] {s} `{s}` (`{s}` -> `{s}`)",
                .{ action_verb, ticket.id, @tagName(previous_stage), @tagName(new_stage) },
            );
            defer gpa.free(prefix);
            break :blk formatPrefixWithNote(gpa, prefix, note);
        },
        .releasing => std.fmt.allocPrint(
            gpa,
            "[kobo] `{s}` passed verification, review, and holdout on `{s}`; opening PR.",
            .{ ticket.id, sha_display },
        ),
        .live => blk: {
            const prefix = try std.fmt.allocPrint(
                gpa,
                "[kobo] `{s}` is live (`{s}`)",
                .{ ticket.id, sha_display },
            );
            defer gpa.free(prefix);
            break :blk formatPrefixWithNote(gpa, prefix, note);
        },
        .waiting_human, .failed => formatBlockedComment(gpa, ticket, new_stage, note),
        else => unreachable,
    };
}

fn formatPrefixWithNote(gpa: Allocator, prefix: []const u8, note: []const u8) ![]u8 {
    if (note.len > 0) {
        return std.fmt.allocPrint(gpa, "{s}: {s}", .{ prefix, note });
    }
    return std.fmt.allocPrint(gpa, "{s}.", .{prefix});
}

fn formatBlockedComment(
    gpa: Allocator,
    ticket: *const model.Ticket,
    new_stage: model.Stage,
    note: []const u8,
) ![]u8 {
    const prefix = try std.fmt.allocPrint(
        gpa,
        "[kobo] `{s}` blocked (`{s}`)",
        .{ ticket.id, @tagName(new_stage) },
    );
    defer gpa.free(prefix);
    if (note.len > 0 and ticket.last_error.len > 0 and !std.mem.eql(u8, note, ticket.last_error)) {
        return std.fmt.allocPrint(gpa, "{s}: {s} ({s})", .{ prefix, note, ticket.last_error });
    }
    const reason = if (note.len > 0) note else ticket.last_error;
    return formatPrefixWithNote(gpa, prefix, reason);
}

pub fn planPrOpenedUpdate(
    gpa: Allocator,
    ticket: *const model.Ticket,
    pr_url: []const u8,
) !?IssueLifecycleUpdate {
    const issue_num = ticketIssueNumber(ticket) orelse return null;
    limits.assert(issue_num > 0);
    const sha_display = if (ticket.candidate_sha.len > 0) ticket.candidate_sha else "HEAD";
    const body = if (pr_url.len > 0)
        try std.fmt.allocPrint(gpa, "[kobo] PR opened for `{s}` (`{s}`): {s}", .{ ticket.id, sha_display, pr_url })
    else
        try std.fmt.allocPrint(gpa, "[kobo] PR opened for `{s}` (`{s}`).", .{ ticket.id, sha_display });
    limits.assert(body.len > 0);
    return .{
        .issue_num = issue_num,
        .add_label = label_pr_open,
        .remove_label = label_in_progress,
        .comment_body = body,
    };
}

pub fn planPrMergedUpdate(
    gpa: Allocator,
    ticket: *const model.Ticket,
    pr_url: []const u8,
) !?IssueLifecycleUpdate {
    const issue_num = ticketIssueNumber(ticket) orelse return null;
    limits.assert(issue_num > 0);
    const sha_display = if (ticket.candidate_sha.len > 0) ticket.candidate_sha else "HEAD";
    const body = if (pr_url.len > 0)
        try std.fmt.allocPrint(gpa, "[kobo] PR merged for `{s}` (`{s}`): {s}", .{ ticket.id, sha_display, pr_url })
    else
        try std.fmt.allocPrint(gpa, "[kobo] PR merged for `{s}` (`{s}`).", .{ ticket.id, sha_display });
    limits.assert(body.len > 0);
    return .{
        .issue_num = issue_num,
        .add_label = label_done,
        .remove_label = label_pr_open,
        .comment_body = body,
    };
}

pub fn hasIngestedIssue(l: *const ledger_mod.Ledger, project_id: []const u8, issue_num: u64) bool {
    for (l.tickets.items) |t| {
        if (!std.mem.eql(u8, t.project_id, project_id)) continue;
        if (extractIssueNumber(t.title)) |n| if (n == issue_num) return true;
        if (extractIssueNumber(t.brief)) |n| if (n == issue_num) return true;
    }
    return false;
}

pub fn inferKindAndPriority(title: []const u8) KindPriority {
    if (containsAsciiInsensitive(title, "p0") or containsAsciiInsensitive(title, "urgent") or containsAsciiInsensitive(title, "outage")) {
        return .{ .kind = .incident, .priority = 0 };
    }
    if (containsAsciiInsensitive(title, "bug") or containsAsciiInsensitive(title, "fix") or containsAsciiInsensitive(title, "regression")) {
        return .{ .kind = .bug, .priority = 1 };
    }
    if (containsAsciiInsensitive(title, "research") or containsAsciiInsensitive(title, "rfc") or containsAsciiInsensitive(title, "spike")) {
        return .{ .kind = .research, .priority = 2 };
    }
    return .{ .kind = .feature, .priority = 2 };
}

fn containsAsciiInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn applyIssuesJson(l: *ledger_mod.Ledger, project_id: []const u8, raw_json: []const u8) !IssueSyncSummary {
    if (l.findProjectConst(project_id) == null) return error.ProjectNotFound;
    var parsed = std.json.parseFromSlice([]const GhIssue, l.gpa, raw_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidIssueJson;
    defer parsed.deinit();

    var sum: IssueSyncSummary = .{};
    for (parsed.value) |iss| {
        if (iss.number == 0) continue;
        sum.issues_scanned += 1;
        if (hasIngestedIssue(l, project_id, iss.number)) {
            sum.duplicates_skipped += 1;
            continue;
        }
        const kp = inferKindAndPriority(iss.title);
        const title = try std.fmt.allocPrint(l.gpa, "[GH#{d}] {s}", .{ iss.number, iss.title });
        defer l.gpa.free(title);
        const brief = try std.fmt.allocPrint(l.gpa, "GitHub Issue #{d} ({s})\n\n{s}", .{ iss.number, iss.url, iss.body });
        defer l.gpa.free(brief);

        const t = try l.createTicket(project_id, title, brief, kp.kind, kp.priority, null);
        try l.appendEvent("github.issue_ingested", "github-sync", project_id, t.id, iss.url);
        sum.tickets_created += 1;
    }
    limits.assert(sum.issues_scanned == sum.tickets_created + sum.duplicates_skipped);
    return sum;
}

pub fn buildPrPlan(gpa: Allocator, ticket: *const model.Ticket, base_branch: []const u8) !PrReleasePlan {
    if (ticket.candidate_sha.len == 0) return error.MissingCandidateSha;
    if (ticket.verified_sha.len > 0 and !std.mem.eql(u8, ticket.verified_sha, ticket.candidate_sha)) return error.UnpinnedVerifiedSha;
    if (ticket.reviewed_sha.len > 0 and !std.mem.eql(u8, ticket.reviewed_sha, ticket.candidate_sha)) return error.UnpinnedReviewedSha;
    if (ticket.holdout_sha.len > 0 and !std.mem.eql(u8, ticket.holdout_sha, ticket.candidate_sha)) return error.UnpinnedHoldoutSha;

    const branch = try std.fmt.allocPrint(gpa, "factory/{s}", .{ticket.id});
    errdefer gpa.free(branch);
    const title = try std.fmt.allocPrint(gpa, "kobo({s}): {s}", .{ ticket.id, ticket.title });
    errdefer gpa.free(title);

    const closes = ticketIssueNumber(ticket);
    const closes_line = if (closes) |n|
        try std.fmt.allocPrint(gpa, "\nCloses #{d}\n", .{n})
    else
        try gpa.dupe(u8, "");
    defer gpa.free(closes_line);

    const body = try std.fmt.allocPrint(gpa,
        \\## Autonomous Kobo Release PR
        \\
        \\- **Ticket:** `{s}` (`{s}`, P{d})
        \\- **Pinned Head SHA:** `{s}` (merge guarded with `--match-head-commit`)
        \\- **Verified SHA:** `{s}`
        \\- **Reviewed SHA:** `{s}`
        \\- **Holdout SHA:** `{s}`
        \\
        \\### Brief
        \\{s}
        \\{s}
    , .{
        ticket.id,
        @tagName(ticket.kind),
        ticket.priority,
        ticket.candidate_sha,
        ticket.verified_sha,
        ticket.reviewed_sha,
        ticket.holdout_sha,
        ticket.brief,
        closes_line,
    });
    errdefer gpa.free(body);

    return .{
        .ticket_id = try gpa.dupe(u8, ticket.id),
        .branch = branch,
        .base_branch = try gpa.dupe(u8, base_branch),
        .head_sha = try gpa.dupe(u8, ticket.candidate_sha),
        .title = title,
        .body = body,
        .closes_issue = closes,
    };
}

test "Sans-I/O github engine ingests labeled issues idempotently and builds pinned PR plan" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const sample =
        \\[
        \\  {"number":42,"title":"Fix crash on empty snapshot","body":"Repro steps...","url":"https://github.com/rararulab/kobo/issues/42"},
        \\  {"number":43,"title":"Add remote SSH worker","body":"Need ssh backend","url":"https://github.com/rararulab/kobo/issues/43"}
        \\]
    ;
    const s1 = try applyIssuesJson(&l, "META", sample);
    try std.testing.expectEqual(@as(u32, 2), s1.tickets_created);
    try std.testing.expectEqual(@as(u32, 0), s1.duplicates_skipped);

    const s2 = try applyIssuesJson(&l, "META", sample);
    try std.testing.expectEqual(@as(u32, 0), s2.tickets_created);
    try std.testing.expectEqual(@as(u32, 2), s2.duplicates_skipped);

    const t = l.findTicket("META-T1").?;
    try std.testing.expectEqual(model.TicketKind.bug, t.kind);
    t.candidate_sha = try l.dupeStr("deadbeef1234");
    t.verified_sha = try l.dupeStr("deadbeef1234");
    t.reviewed_sha = try l.dupeStr("deadbeef1234");
    t.holdout_sha = try l.dupeStr("deadbeef1234");

    var plan = try buildPrPlan(gpa, t, "main");
    defer plan.deinit(gpa);
    try std.testing.expectEqualStrings("factory/META-T1", plan.branch);
    try std.testing.expectEqual(@as(?u64, 42), plan.closes_issue);
    try std.testing.expect(std.mem.indexOf(u8, plan.body, "Closes #42") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.body, "deadbeef1234") != null);

    // Unpinned SHA must be rejected fail-closed.
    t.reviewed_sha = try l.dupeStr("stale0000");
    try std.testing.expectError(error.UnpinnedReviewedSha, buildPrPlan(gpa, t, "main"));
}

test "Sans-I/O github lifecycle plans Magpie labels and comments for GH tickets only" {
    const gpa = std.testing.allocator;
    const gh_ticket: model.Ticket = .{
        .id = "META-T3",
        .project_id = "META",
        .title = "[GH#4] Magpie issue lifecycle",
        .brief = "GitHub Issue #4",
        .candidate_sha = "abc1234567",
        .last_error = "Budget cap exceeded",
    };

    // Picked up: queued -> implementing transitions kobo:auto -> kobo:in-progress.
    var pickup = (try planStageLifecycleUpdate(gpa, &gh_ticket, .queued, .implementing, "Dequeued")).?;
    defer pickup.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 4), pickup.issue_num);
    try std.testing.expectEqualStrings(label_in_progress, pickup.add_label);
    try std.testing.expectEqualStrings(label_auto, pickup.remove_label);
    try std.testing.expect(std.mem.indexOf(u8, pickup.comment_body, "META-T3") != null);

    // Internal transitions and same-label/same-stage no-ops emit nothing.
    try std.testing.expect(try planStageLifecycleUpdate(gpa, &gh_ticket, .implementing, .verifying, "ok") == null);
    try std.testing.expect(try planStageLifecycleUpdate(gpa, &gh_ticket, .verifying, .implementing, "retry") == null);
    try std.testing.expect(try planStageLifecycleUpdate(gpa, &gh_ticket, .waiting_human, .waiting_human, "noop") == null);
    try std.testing.expect(try planStageLifecycleUpdate(gpa, &gh_ticket, .waiting_human, .failed, "already blocked") == null);

    // Holdout -> releasing transitions kobo:in-progress -> kobo:pr-open.
    var pr_stage = (try planStageLifecycleUpdate(gpa, &gh_ticket, .holdout, .releasing, "Holdout passed")).?;
    defer pr_stage.deinit(gpa);
    try std.testing.expectEqualStrings(label_pr_open, pr_stage.add_label);
    try std.testing.expectEqualStrings(label_in_progress, pr_stage.remove_label);
    try std.testing.expect(std.mem.indexOf(u8, pr_stage.comment_body, "abc1234567") != null);

    // Releasing -> live transitions kobo:pr-open -> kobo:done; direct jump from non-releasing emits nothing.
    var live = (try planStageLifecycleUpdate(gpa, &gh_ticket, .releasing, .live, "Merged")).?;
    defer live.deinit(gpa);
    try std.testing.expectEqualStrings(label_done, live.add_label);
    try std.testing.expectEqualStrings(label_pr_open, live.remove_label);
    try std.testing.expect(try planStageLifecycleUpdate(gpa, &gh_ticket, .implementing, .live, "illegal") == null);

    // Blocked / waiting_human transitions to kobo:blocked and preserves both note and last_error.
    var blocked = (try planStageLifecycleUpdate(gpa, &gh_ticket, .implementing, .waiting_human, "Gate opened")).?;
    defer blocked.deinit(gpa);
    try std.testing.expectEqualStrings(label_blocked, blocked.add_label);
    try std.testing.expectEqualStrings(label_in_progress, blocked.remove_label);
    try std.testing.expect(std.mem.indexOf(u8, blocked.comment_body, "Gate opened") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocked.comment_body, "Budget cap exceeded") != null);

    var queued_blocked = (try planStageLifecycleUpdate(gpa, &gh_ticket, .queued, .waiting_human, "Budget")).?;
    defer queued_blocked.deinit(gpa);
    try std.testing.expectEqualStrings(label_blocked, queued_blocked.add_label);
    try std.testing.expectEqualStrings(label_auto, queued_blocked.remove_label);

    var releasing_blocked = (try planStageLifecycleUpdate(gpa, &gh_ticket, .releasing, .waiting_human, "Release gate")).?;
    defer releasing_blocked.deinit(gpa);
    try std.testing.expectEqualStrings(label_blocked, releasing_blocked.add_label);
    try std.testing.expectEqualStrings(label_pr_open, releasing_blocked.remove_label);

    // Resuming from waiting_human moves kobo:blocked -> kobo:in-progress.
    var resumed = (try planStageLifecycleUpdate(gpa, &gh_ticket, .waiting_human, .implementing, "Approved")).?;
    defer resumed.deinit(gpa);
    try std.testing.expectEqualStrings(label_in_progress, resumed.add_label);
    try std.testing.expectEqualStrings(label_blocked, resumed.remove_label);
    try std.testing.expect(std.mem.indexOf(u8, resumed.comment_body, "Resumed") != null);

    // Release rejection returns kobo:pr-open -> kobo:in-progress without leaving stale labels.
    var returned = (try planStageLifecycleUpdate(gpa, &gh_ticket, .releasing, .implementing, "Release rejected")).?;
    defer returned.deinit(gpa);
    try std.testing.expectEqualStrings(label_in_progress, returned.add_label);
    try std.testing.expectEqualStrings(label_pr_open, returned.remove_label);
    try std.testing.expect(std.mem.indexOf(u8, returned.comment_body, "Returned") != null);

    // Explicit PR opened / merged helpers carry the PR URL.
    var pr_open = (try planPrOpenedUpdate(gpa, &gh_ticket, "https://github.com/rararulab/kobo/pull/9")).?;
    defer pr_open.deinit(gpa);
    try std.testing.expectEqualStrings(label_pr_open, pr_open.add_label);
    try std.testing.expect(std.mem.indexOf(u8, pr_open.comment_body, "pull/9") != null);

    var pr_merged = (try planPrMergedUpdate(gpa, &gh_ticket, "https://github.com/rararulab/kobo/pull/9")).?;
    defer pr_merged.deinit(gpa);
    try std.testing.expectEqualStrings(label_done, pr_merged.add_label);
    try std.testing.expectEqualStrings(label_pr_open, pr_merged.remove_label);

    var pr_open_empty = (try planPrOpenedUpdate(gpa, &gh_ticket, "")).?;
    defer pr_open_empty.deinit(gpa);
    try std.testing.expect(std.mem.endsWith(u8, pr_open_empty.comment_body, ")."));

    var pr_merged_empty = (try planPrMergedUpdate(gpa, &gh_ticket, "")).?;
    defer pr_merged_empty.deinit(gpa);
    try std.testing.expect(std.mem.endsWith(u8, pr_merged_empty.comment_body, ")."));

    // Empty notes and empty last_error omit trailing ": ".
    const bare_gh_ticket: model.Ticket = .{
        .id = "META-T4",
        .project_id = "META",
        .title = "[GH#4] Bare",
        .brief = "",
    };
    var empty_resume = (try planStageLifecycleUpdate(gpa, &bare_gh_ticket, .waiting_human, .implementing, "")).?;
    defer empty_resume.deinit(gpa);
    try std.testing.expect(std.mem.endsWith(u8, empty_resume.comment_body, ")."));

    var empty_blocked = (try planStageLifecycleUpdate(gpa, &bare_gh_ticket, .implementing, .waiting_human, "")).?;
    defer empty_blocked.deinit(gpa);
    try std.testing.expect(std.mem.endsWith(u8, empty_blocked.comment_body, ")."));

    // Non-GitHub local tickets must never emit issue updates.
    const local_ticket: model.Ticket = .{
        .id = "META-T99",
        .project_id = "META",
        .title = "Local refactor without issue tag",
        .brief = "No GH marker",
    };
    try std.testing.expect(extractIssueNumber("[GH#0] Invalid issue zero") == null);
    try std.testing.expect(extractIssueNumber("[GH#+4] Signed prefix") == null);
    try std.testing.expect(extractIssueNumber("[GH#1_2] Underscore separator") == null);
    try std.testing.expectEqual(@as(?u64, 42), extractIssueNumber("Example [GH#<num>] followed by [GH#42]"));
    try std.testing.expectEqual(@as(?u64, 42), extractIssueNumber("[GH#[GH#42]]"));
    try std.testing.expect(try planStageLifecycleUpdate(gpa, &local_ticket, .queued, .implementing, "Dequeued") == null);
    try std.testing.expect(try planPrOpenedUpdate(gpa, &local_ticket, "https://example.com/pr/1") == null);
    try std.testing.expect(try planPrMergedUpdate(gpa, &local_ticket, "https://example.com/pr/1") == null);

    // Exhaustive transition invariant: every label transition emitted by decideStageLabels
    // must be a legal blueprint transition (terminal stages never transition).
    const blueprint = @import("blueprint.zig");
    const stages = std.enums.values(model.Stage);
    for (stages) |from| {
        for (stages) |to| {
            if (decideStageLabels(from, to) != null) {
                try std.testing.expect(blueprint.isLegalTransition(from, to));
            }
        }
    }
    try std.testing.expect(decideStageLabels(.live, .waiting_human) == null);
    try std.testing.expect(decideStageLabels(.cancelled, .failed) == null);
    try std.testing.expect(decideStageLabels(.queued, .failed) == null);
    try std.testing.expect(decideStageLabels(.releasing, .researching) == null);
}
