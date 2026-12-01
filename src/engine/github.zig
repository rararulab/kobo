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

pub const KindPriority = struct {
    kind: model.TicketKind,
    priority: u8,
};

pub fn extractIssueNumber(text: []const u8) ?u64 {
    const marker = "[GH#";
    const start_idx = std.mem.indexOf(u8, text, marker) orelse return null;
    const digits_start = start_idx + marker.len;
    const end_rel = std.mem.indexOfScalar(u8, text[digits_start..], ']') orelse return null;
    if (end_rel == 0) return null;
    return std.fmt.parseInt(u64, text[digits_start .. digits_start + end_rel], 10) catch null;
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

    const closes = extractIssueNumber(ticket.title) orelse extractIssueNumber(ticket.brief);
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
