//! Delivery trail: links a ticket to its GitHub issue, work branch, pull request and release, so
//! the founder can follow a ticket to what shipped. Pure: callers hand in command output and slugs.
const std = @import("std");
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const ledger_mod = @import("../../core/ledger.zig");
const github = @import("../github.zig");

pub const PrRef = struct {
    url: []const u8,
    number: u32,
};

const github_prefix = "https://github.com/";

/// The last GitHub pull-request URL in `text` (`gh pr create` / `tools/pr_release.sh` output),
/// as a slice of `text`. The last one wins: a release log names the PR it finally acted on.
pub fn parsePrUrl(text: []const u8) ?PrRef {
    var found: ?PrRef = null;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n\"'`<>()[]");
    while (it.next()) |tok| {
        const start = std.mem.indexOf(u8, tok, github_prefix) orelse continue;
        if (parsePrToken(tok[start..])) |ref| found = ref;
    }
    return found;
}

/// `https://github.com/<owner>/<repo>/pull/<N>`, trailing punctuation ignored.
fn parsePrToken(tok: []const u8) ?PrRef {
    limits.assert(std.mem.startsWith(u8, tok, github_prefix));
    var parts = std.mem.splitScalar(u8, tok[github_prefix.len..], '/');
    const owner = parts.next() orelse return null;
    const repo = parts.next() orelse return null;
    const kind = parts.next() orelse return null;
    const num_part = parts.next() orelse return null;
    if (owner.len == 0 or repo.len == 0 or !std.mem.eql(u8, kind, "pull")) return null;
    const digits = std.mem.indexOfNone(u8, num_part, "0123456789") orelse num_part.len;
    if (digits == 0) return null;
    const number = std.fmt.parseInt(u32, num_part[0..digits], 10) catch return null;
    if (number == 0) return null;
    const url_len = github_prefix.len + owner.len + repo.len + kind.len + 3 + digits;
    return .{ .url = tok[0..url_len], .number = number };
}

/// Records the PR found in `text` on the ticket (and the branch it was opened from). No PR, no change.
pub fn recordPr(l: *ledger_mod.Ledger, t: *model.Ticket, text: []const u8) !void {
    const ref = parsePrUrl(text) orelse return;
    limits.assert(ref.number > 0);
    if (!std.mem.eql(u8, t.pr_url, ref.url)) t.pr_url = try l.dupeStr(ref.url);
    t.pr_number = ref.number;
    try recordBranch(l, t);
}

/// The work branch every ticket's worktree and PR use (`runtime/sandbox/worktree.zig`, `buildPrPlan`).
pub fn recordBranch(l: *ledger_mod.Ledger, t: *model.Ticket) !void {
    if (t.branch.len > 0) return;
    t.branch = try l.fmtStr("factory/{s}", .{t.id});
}

/// Fills the issue URL from the project's `owner/name` slug and the `[GH#N]` title prefix.
pub fn recordIssueFromTitle(l: *ledger_mod.Ledger, t: *model.Ticket, repo_slug: []const u8) !void {
    if (t.issue_url.len > 0 or repo_slug.len == 0) return;
    const num = github.extractIssueNumber(t.title) orelse return;
    t.issue_url = try l.fmtStr(github_prefix ++ "{s}/issues/{d}", .{ repo_slug, num });
}

/// The ticket went live in `rel`: the receipt id and the version (commit) it deployed.
pub fn recordLive(l: *ledger_mod.Ledger, t: *model.Ticket, rel: *const model.ReleaseReceipt) !void {
    limits.assert(rel.status == .released and std.mem.eql(u8, rel.ticket_id, t.id));
    t.release_id = try l.dupeStr(rel.release_id);
    t.deployed_version = try l.dupeStr(rel.active_sha);
}

const testing = std.testing;

test "parsePrUrl finds the PR in gh and pr_release.sh output" {
    const created = parsePrUrl("https://github.com/rararulab/kobo/pull/14\n").?;
    try testing.expectEqualStrings("https://github.com/rararulab/kobo/pull/14", created.url);
    try testing.expectEqual(@as(u32, 14), created.number);

    const log =
        \\[pr-release] Pushing factory/T-3 (abc) -> origin...
        \\[pr-release] PR: https://github.com/o/r/pull/7
        \\[pr-release] Watching remote CI checks...
        \\[pr-release] ERROR: remote CI failed for https://github.com/o/r/pull/8.
    ;
    const last = parsePrUrl(log).?;
    try testing.expectEqualStrings("https://github.com/o/r/pull/8", last.url);
    try testing.expectEqual(@as(u32, 8), last.number);

    try testing.expectEqual(@as(u32, 9), parsePrUrl("Already merged: https://github.com/o/r/pull/9/files").?.number);
}

test "parsePrUrl ignores issues, actions runs and malformed links" {
    try testing.expect(parsePrUrl("") == null);
    try testing.expect(parsePrUrl("https://github.com/o/r/issues/3") == null);
    try testing.expect(parsePrUrl("https://github.com/o/r/actions/runs/465018") == null);
    try testing.expect(parsePrUrl("https://github.com/o/r/pull/") == null);
    try testing.expect(parsePrUrl("https://github.com/o/r/pull/abc") == null);
    try testing.expect(parsePrUrl("https://github.com//r/pull/3") == null);
    try testing.expect(parsePrUrl("https://github.com/o/r/pull/99999999999") == null);
}

test "the trail fills step by step: issue, branch, PR, release" {
    var l = ledger_mod.Ledger.init(testing.allocator);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "p", .repo_path = "/p", .repo_slug = "o/r" });
    const t = try l.createTicket("P", "[GH#12] Add auth", "b", .feature, 1, null);

    try recordIssueFromTitle(&l, t, "o/r");
    try testing.expectEqualStrings("https://github.com/o/r/issues/12", t.issue_url);
    try recordIssueFromTitle(&l, t, "x/y"); // an issue URL, once known, is kept
    try testing.expectEqualStrings("https://github.com/o/r/issues/12", t.issue_url);

    try recordPr(&l, t, "no pr here");
    try testing.expectEqual(@as(u32, 0), t.pr_number);
    try testing.expectEqualStrings("", t.branch);
    try recordPr(&l, t, "[pr-release] PR: https://github.com/o/r/pull/21");
    try testing.expectEqual(@as(u32, 21), t.pr_number);
    try testing.expectEqualStrings("https://github.com/o/r/pull/21", t.pr_url);
    const branch = try std.fmt.allocPrint(testing.allocator, "factory/{s}", .{t.id});
    defer testing.allocator.free(branch);
    try testing.expectEqualStrings(branch, t.branch);

    const rel = try l.recordRelease("P", t.id, "sha-9", "sha-9", .released, "ok");
    try recordLive(&l, l.findTicket(t.id).?, rel);
    try testing.expectEqualStrings(rel.release_id, l.findTicket(t.id).?.release_id);
    try testing.expectEqualStrings("sha-9", l.findTicket(t.id).?.deployed_version);
}

test "no slug or no [GH#N] prefix leaves the issue URL empty" {
    var l = ledger_mod.Ledger.init(testing.allocator);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "p", .repo_path = "/p" });
    const t = try l.createTicket("P", "Plain ticket", "b", .feature, 1, null);
    try recordIssueFromTitle(&l, t, "o/r");
    try recordIssueFromTitle(&l, t, "");
    try testing.expectEqualStrings("", t.issue_url);
}
