const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");

/// 100% Sans-I/O GitHub Issue Intake, Lifecycle Feedback & PR Release Plan Engine.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO `std.process`.
/// Imperative `gh` / `git` execution lives in `src/runtime/github_io.zig`.
pub const label_auto = "kobo:auto";
pub const label_in_progress = "kobo:in-progress";
pub const label_pr_open = "kobo:pr-open";
pub const label_done = "kobo:done";
pub const label_blocked = "kobo:blocked";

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

pub const IssueLifecycleAction = struct {
    issue_num: u64,
    add_label: []const u8,
    remove_label: ?[]const u8 = null,
    comment_body: []u8,

    pub fn deinit(self: *IssueLifecycleAction, gpa: Allocator) void {
        gpa.free(self.comment_body);
    }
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

pub const KindPriority = struct {
    kind: model.TicketKind,
    priority: u8,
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
            var all_digits = true;
            for (digits) |ch| {
                if (!std.ascii.isDigit(ch)) {
                    all_digits = false;
                    break;
                }
            }
            if (all_digits) {
                if (std.fmt.parseInt(u64, digits, 10) catch null) |num| {
                    if (num > 0) return num;
                }
            }
        }
        offset = digits_start;
    }
    return null;
}

pub fn ticketIssueNumber(ticket: *const model.Ticket) ?u64 {
    return extractIssueNumber(ticket.title) orelse extractIssueNumber(ticket.brief);
}

pub fn labelForStage(stage: model.Stage) []const u8 {
    return switch (stage) {
        .queued => label_auto,
        .releasing => label_pr_open,
        .live => label_done,
        .waiting_human, .failed, .cancelled => label_blocked,
        .researching, .implementing, .verifying, .reviewing, .holdout => label_in_progress,
    };
}

fn removeLabelForTransition(previous_stage: model.Stage, add_label: []const u8) ?[]const u8 {
    const prior = labelForStage(previous_stage);
    return if (std.mem.eql(u8, prior, add_label)) null else prior;
}

fn formatBlockedComment(
    gpa: Allocator,
    ticket: *const model.Ticket,
    previous_stage: model.Stage,
    new_stage: model.Stage,
    note: []const u8,
    include_last_error: bool,
) ![]u8 {
    const clean_note = std.mem.trim(u8, note, " \t\r\n");
    const clean_err = if (include_last_error) std.mem.trim(u8, ticket.last_error, " \t\r\n") else "";
    if (clean_note.len > 0 and clean_err.len > 0 and !std.mem.eql(u8, clean_note, clean_err)) {
        return std.fmt.allocPrint(
            gpa,
            "Kobo blocked ticket `{s}` in `{s}` (from `{s}`): {s} (last error: {s})",
            .{ ticket.id, @tagName(new_stage), @tagName(previous_stage), clean_note, clean_err },
        );
    }
    const reason = if (clean_note.len > 0) clean_note else clean_err;
    if (reason.len > 0) {
        return std.fmt.allocPrint(
            gpa,
            "Kobo blocked ticket `{s}` in `{s}` (from `{s}`): {s}",
            .{ ticket.id, @tagName(new_stage), @tagName(previous_stage), reason },
        );
    }
    return std.fmt.allocPrint(
        gpa,
        "Kobo blocked ticket `{s}` in `{s}` (from `{s}`)",
        .{ ticket.id, @tagName(new_stage), @tagName(previous_stage) },
    );
}

fn formatWithOptionalNote(gpa: Allocator, prefix: []const u8, note: []const u8) ![]u8 {
    const clean_note = std.mem.trim(u8, note, " \t\r\n");
    if (clean_note.len == 0) return gpa.dupe(u8, prefix);
    return std.fmt.allocPrint(gpa, "{s} {s}", .{ prefix, clean_note });
}

fn displaySha(candidate_sha: []const u8) []const u8 {
    const clean_sha = std.mem.trim(u8, candidate_sha, " \t\r\n");
    return if (clean_sha.len > 0) clean_sha else "HEAD";
}

fn formatStageComment(
    gpa: Allocator,
    ticket: *const model.Ticket,
    previous_stage: model.Stage,
    new_stage: model.Stage,
    note: []const u8,
) ![]u8 {
    const sha = displaySha(ticket.candidate_sha);
    return switch (new_stage) {
        .implementing, .researching => blk: {
            const verb = switch (previous_stage) {
                .waiting_human => "resumed",
                .releasing => "returned",
                else => "picked up",
            };
            const base = try std.fmt.allocPrint(
                gpa,
                "Kobo {s} ticket `{s}` (`{s}` -> `{s}`).",
                .{ verb, ticket.id, @tagName(previous_stage), @tagName(new_stage) },
            );
            defer gpa.free(base);
            break :blk formatWithOptionalNote(gpa, base, note);
        },
        .releasing => blk: {
            const base = try std.fmt.allocPrint(
                gpa,
                "Kobo verified ticket `{s}` (branch `factory/{s}`, SHA `{s}`); opening release PR.",
                .{ ticket.id, ticket.id, sha },
            );
            defer gpa.free(base);
            break :blk formatWithOptionalNote(gpa, base, note);
        },
        .live => blk: {
            const base = try std.fmt.allocPrint(
                gpa,
                "Kobo released ticket `{s}` live (SHA `{s}`).",
                .{ ticket.id, sha },
            );
            defer gpa.free(base);
            break :blk formatWithOptionalNote(gpa, base, note);
        },
        .waiting_human, .failed => formatBlockedComment(gpa, ticket, previous_stage, new_stage, note, true),
        .cancelled => formatBlockedComment(gpa, ticket, previous_stage, new_stage, note, false),
        else => unreachable,
    };
}

/// Pure Sans-I/O Magpie-style Issue lifecycle decision helper.
/// Emits label transitions + concise progress comments only on meaningful milestone stages
/// for tickets linked to a GitHub Issue (`[GH#<num>]`).
pub fn planStageFeedback(
    gpa: Allocator,
    ticket: *const model.Ticket,
    previous_stage: model.Stage,
    new_stage: model.Stage,
    note: []const u8,
) !?IssueLifecycleAction {
    limits.assert(ticket.id.len > 0);
    if (previous_stage == new_stage) return null;
    const issue_num = ticketIssueNumber(ticket) orelse return null;
    limits.assert(issue_num > 0);

    const should_emit = switch (new_stage) {
        .implementing, .researching => previous_stage == .queued or
            previous_stage == .waiting_human or
            previous_stage == .releasing,
        .releasing, .live, .waiting_human, .failed, .cancelled => true,
        else => false,
    };
    if (!should_emit) return null;

    const add_label = labelForStage(new_stage);
    const remove_label = removeLabelForTransition(previous_stage, add_label);
    const comment_body = try formatStageComment(gpa, ticket, previous_stage, new_stage, note);

    limits.assert(add_label.len > 0);
    limits.assert(comment_body.len > 0);
    if (remove_label) |rem| limits.assert(!std.mem.eql(u8, add_label, rem));
    return .{
        .issue_num = issue_num,
        .add_label = add_label,
        .remove_label = remove_label,
        .comment_body = comment_body,
    };
}

/// Pure Sans-I/O helper for PR creation feedback when a concrete PR URL is available.
pub fn planPrOpenFeedback(
    gpa: Allocator,
    ticket: *const model.Ticket,
    pr_url: []const u8,
) !?IssueLifecycleAction {
    limits.assert(ticket.id.len > 0);
    const clean_url = std.mem.trim(u8, pr_url, " \t\r\n");
    if (clean_url.len == 0) return null;
    const issue_num = ticketIssueNumber(ticket) orelse return null;
    limits.assert(issue_num > 0);

    const sha = displaySha(ticket.candidate_sha);
    const comment_body = try std.fmt.allocPrint(
        gpa,
        "Kobo opened PR for ticket `{s}` (SHA `{s}`): {s}",
        .{ ticket.id, sha, clean_url },
    );
    limits.assert(comment_body.len > 0);
    return .{
        .issue_num = issue_num,
        .add_label = label_pr_open,
        .remove_label = label_in_progress,
        .comment_body = comment_body,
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

fn conventionalPrefix(kind: model.TicketKind) []const u8 {
    return switch (kind) {
        .feature => "feat",
        .bug, .incident => "fix",
        .research => "docs",
        .maintenance, .bootstrap => "chore",
    };
}

fn cleanHumanTitle(raw_title: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw_title, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "[GH#")) {
        if (std.mem.indexOfScalar(u8, trimmed, ']')) |close_idx| {
            return std.mem.trim(u8, trimmed[close_idx + 1 ..], " \t:-");
        }
    }
    return trimmed;
}

pub fn buildPrPlan(gpa: Allocator, ticket: *const model.Ticket, base_branch: []const u8) !PrReleasePlan {
    if (ticket.candidate_sha.len == 0) return error.MissingCandidateSha;
    if (ticket.verified_sha.len > 0 and !std.mem.eql(u8, ticket.verified_sha, ticket.candidate_sha)) return error.UnpinnedVerifiedSha;
    if (ticket.reviewed_sha.len > 0 and !std.mem.eql(u8, ticket.reviewed_sha, ticket.candidate_sha)) return error.UnpinnedReviewedSha;
    if (ticket.holdout_sha.len > 0 and !std.mem.eql(u8, ticket.holdout_sha, ticket.candidate_sha)) return error.UnpinnedHoldoutSha;

    const branch = try std.fmt.allocPrint(gpa, "factory/{s}", .{ticket.id});
    errdefer gpa.free(branch);
    const human_title = cleanHumanTitle(ticket.title);
    const title = try std.fmt.allocPrint(gpa, "{s}({s}): {s}", .{ conventionalPrefix(ticket.kind), ticket.id, human_title });
    errdefer gpa.free(title);

    const closes = ticketIssueNumber(ticket);
    const closes_line = if (closes) |n|
        try std.fmt.allocPrint(gpa, "\nCloses #{d}\n", .{n})
    else
        try gpa.dupe(u8, "");
    defer gpa.free(closes_line);

    const short_sha = if (ticket.candidate_sha.len > 10) ticket.candidate_sha[0..7] else ticket.candidate_sha;
    const body = try std.fmt.allocPrint(gpa,
        \\## Summary
        \\{s}
        \\{s}
        \\## Verification
        \\- [x] Deterministic checks passed on `{s}`
        \\- [x] Independent agent review approved on `{s}`
        \\- [x] External black-box holdout passed on `{s}`
        \\- [ ] Remote GitHub Actions CI green (required before `--match-head-commit` auto-merge)
        \\
        \\<details>
        \\<summary>Kobo Release Metadata</summary>
        \\
        \\| Field | Value |
        \\| :--- | :--- |
        \\| Ticket | `{s}` (`{s}`, P{d}) |
        \\| Branch | `{s}` → `{s}` |
        \\| Pinned Head SHA | `{s}` |
        \\
        \\</details>
        \\
    , .{
        ticket.brief,
        closes_line,
        short_sha,
        short_sha,
        short_sha,
        ticket.id,
        @tagName(ticket.kind),
        ticket.priority,
        branch,
        base_branch,
        ticket.candidate_sha,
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
    try std.testing.expectEqualStrings("fix(META-T1): Fix crash on empty snapshot", plan.title);
    try std.testing.expectEqual(@as(?u64, 42), plan.closes_issue);
    try std.testing.expect(std.mem.indexOf(u8, plan.body, "## Summary") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.body, "Closes #42") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.body, "deadbeef1234") != null);

    // Unpinned SHA must be rejected fail-closed.
    t.reviewed_sha = try l.dupeStr("stale0000");
    try std.testing.expectError(error.UnpinnedReviewedSha, buildPrPlan(gpa, t, "main"));
}

test "Sans-I/O github lifecycle planner maps milestone stages and ignores internal/unlinked tickets" {
    const gpa = std.testing.allocator;
    var linked: model.Ticket = .{
        .id = "META-T3",
        .project_id = "META",
        .title = "[GH#4] Magpie-style lifecycle",
        .brief = "Issue #4 details",
        .candidate_sha = "abc1234",
    };

    // 1. Picked up from queued -> implementing.
    var pickup = (try planStageFeedback(gpa, &linked, .queued, .implementing, "Dequeued")).?;
    defer pickup.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 4), pickup.issue_num);
    try std.testing.expectEqualStrings(label_in_progress, pickup.add_label);
    try std.testing.expectEqualStrings(label_auto, pickup.remove_label.?);
    try std.testing.expect(std.mem.indexOf(u8, pickup.comment_body, "META-T3") != null);

    // 2. Internal transitions and retries emit no comment noise.
    try std.testing.expect((try planStageFeedback(gpa, &linked, .implementing, .verifying, "v")) == null);
    try std.testing.expect((try planStageFeedback(gpa, &linked, .verifying, .implementing, "retry")) == null);
    try std.testing.expect((try planStageFeedback(gpa, &linked, .verifying, .reviewing, "r")) == null);
    try std.testing.expect((try planStageFeedback(gpa, &linked, .implementing, .implementing, "same")) == null);

    // 3. Entering releasing (PR open) and concrete PR URL feedback.
    var rel = (try planStageFeedback(gpa, &linked, .holdout, .releasing, "Holdout passed")).?;
    defer rel.deinit(gpa);
    try std.testing.expectEqualStrings(label_pr_open, rel.add_label);
    try std.testing.expectEqualStrings(label_in_progress, rel.remove_label.?);
    try std.testing.expect(std.mem.indexOf(u8, rel.comment_body, "abc1234") != null);

    var pr_open = (try planPrOpenFeedback(gpa, &linked, "https://github.com/rararulab/kobo/pull/99")).?;
    defer pr_open.deinit(gpa);
    try std.testing.expectEqualStrings(label_pr_open, pr_open.add_label);
    try std.testing.expect(std.mem.indexOf(u8, pr_open.comment_body, "/pull/99") != null);
    try std.testing.expect((try planPrOpenFeedback(gpa, &linked, "")) == null);

    var empty_sha_ticket = linked;
    empty_sha_ticket.candidate_sha = "";
    var pr_open_head = (try planPrOpenFeedback(gpa, &empty_sha_ticket, "https://github.com/rararulab/kobo/pull/100")).?;
    defer pr_open_head.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, pr_open_head.comment_body, "SHA `HEAD`") != null);

    // 4. Released live -> kobo:done.
    var live = (try planStageFeedback(gpa, &linked, .releasing, .live, "Merged")).?;
    defer live.deinit(gpa);
    try std.testing.expectEqualStrings(label_done, live.add_label);
    try std.testing.expectEqualStrings(label_pr_open, live.remove_label.?);

    // 5. Blocked in waiting_human / failed -> kobo:blocked, preserving both gate note and last_error.
    linked.last_error = "Budget cap exceeded";
    var blocked = (try planStageFeedback(gpa, &linked, .implementing, .waiting_human, "Gate opened")).?;
    defer blocked.deinit(gpa);
    try std.testing.expectEqualStrings(label_blocked, blocked.add_label);
    try std.testing.expectEqualStrings(label_in_progress, blocked.remove_label.?);
    try std.testing.expect(std.mem.indexOf(u8, blocked.comment_body, "Gate opened") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocked.comment_body, "Budget cap exceeded") != null);

    var same_reason = (try planStageFeedback(gpa, &linked, .implementing, .waiting_human, "Budget cap exceeded")).?;
    defer same_reason.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, same_reason.comment_body, "last error:") == null);

    var queued_blocked = (try planStageFeedback(gpa, &linked, .queued, .waiting_human, "Budget exhausted")).?;
    defer queued_blocked.deinit(gpa);
    try std.testing.expectEqualStrings(label_blocked, queued_blocked.add_label);
    try std.testing.expectEqualStrings(label_auto, queued_blocked.remove_label.?);

    var rel_failed = (try planStageFeedback(gpa, &linked, .releasing, .failed, "Release failed")).?;
    defer rel_failed.deinit(gpa);
    try std.testing.expectEqualStrings(label_blocked, rel_failed.add_label);
    try std.testing.expectEqualStrings(label_pr_open, rel_failed.remove_label.?);

    // 5a. Transitioning between two blocked stages never adds and removes the same label.
    var still_blocked = (try planStageFeedback(gpa, &linked, .waiting_human, .failed, "Gate rejected")).?;
    defer still_blocked.deinit(gpa);
    try std.testing.expectEqualStrings(label_blocked, still_blocked.add_label);
    try std.testing.expect(still_blocked.remove_label == null);

    // 5b. Resumed from waiting_human -> kobo:in-progress, removing kobo:blocked.
    var resumed = (try planStageFeedback(gpa, &linked, .waiting_human, .implementing, "Gate approved")).?;
    defer resumed.deinit(gpa);
    try std.testing.expectEqualStrings(label_in_progress, resumed.add_label);
    try std.testing.expectEqualStrings(label_blocked, resumed.remove_label.?);
    try std.testing.expect(std.mem.indexOf(u8, resumed.comment_body, "resumed") != null);

    // 5c. Release failure returning to implementing reverts kobo:pr-open -> kobo:in-progress.
    var rel_retry = (try planStageFeedback(gpa, &linked, .releasing, .implementing, "Release rejected")).?;
    defer rel_retry.deinit(gpa);
    try std.testing.expectEqualStrings(label_in_progress, rel_retry.add_label);
    try std.testing.expectEqualStrings(label_pr_open, rel_retry.remove_label.?);
    try std.testing.expect(std.mem.indexOf(u8, rel_retry.comment_body, "returned") != null);

    // 5d. Gate rejection transitioning waiting_human -> cancelled keeps kobo:blocked without self-removal
    // and never leaks a stale prior last_error (even when the rejection note is blank).
    var cancelled = (try planStageFeedback(gpa, &linked, .waiting_human, .cancelled, "Gate rejected")).?;
    defer cancelled.deinit(gpa);
    try std.testing.expectEqualStrings(label_blocked, cancelled.add_label);
    try std.testing.expect(cancelled.remove_label == null);
    try std.testing.expect(std.mem.indexOf(u8, cancelled.comment_body, "Gate rejected") != null);
    try std.testing.expect(std.mem.indexOf(u8, cancelled.comment_body, "Budget cap exceeded") == null);

    var cancelled_quiet = (try planStageFeedback(gpa, &linked, .waiting_human, .cancelled, "  ")).?;
    defer cancelled_quiet.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, cancelled_quiet.comment_body, "Budget cap exceeded") == null);
    try std.testing.expect(!std.mem.endsWith(u8, cancelled_quiet.comment_body, ": "));

    // 6. Empty notes / empty last_error omit trailing whitespace and dangling colons.
    var no_err_ticket = linked;
    no_err_ticket.last_error = "";
    var quiet_pickup = (try planStageFeedback(gpa, &no_err_ticket, .queued, .implementing, "  ")).?;
    defer quiet_pickup.deinit(gpa);
    try std.testing.expect(!std.mem.endsWith(u8, quiet_pickup.comment_body, " "));

    var quiet_block = (try planStageFeedback(gpa, &no_err_ticket, .implementing, .waiting_human, "")).?;
    defer quiet_block.deinit(gpa);
    try std.testing.expect(!std.mem.endsWith(u8, quiet_block.comment_body, ": "));
    try std.testing.expect((try planPrOpenFeedback(gpa, &linked, "   ")) == null);

    // 7. Unlinked ticket or invalid [GH#0] emits no GitHub action.
    const unlinked: model.Ticket = .{
        .id = "META-T99",
        .project_id = "META",
        .title = "Internal maintenance",
        .brief = "No GH tag [GH#0]",
    };
    try std.testing.expect((try planStageFeedback(gpa, &unlinked, .queued, .implementing, "x")) == null);
    try std.testing.expect((try planPrOpenFeedback(gpa, &unlinked, "https://example.com/pr/1")) == null);
    try std.testing.expect(extractIssueNumber("[GH#+4] signed") == null);
    try std.testing.expect(extractIssueNumber("[GH#4_2] underscored") == null);
    try std.testing.expectEqual(@as(?u64, 42), extractIssueNumber("Example [GH#bad] then [GH#0] then [GH#42]"));
}
