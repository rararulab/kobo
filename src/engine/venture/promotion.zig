const std = @import("std");
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const ledger_mod = @import("../../core/ledger.zig");

/// Live promotion of a venture (real money). Paper (`<name>-paper`) follows every release tag; live
/// stays pinned until a human approves a `promote_live` gate, which Kobo opens only once paper has
/// run one release for `Project.promote_after_days` days with no P0/P1 incident in that window.
/// Approving opens a kobo-gitops PR (runtime/venture_io.zig) that a human still merges.
/// Sans-I/O: the facts come from the ledger, the clock is a parameter.
///
/// `ticket_id` of the release receipt recording that a venture's paper deploy follows a new tag.
/// Its `candidate_sha` holds the tag and `created_at` when Kobo first saw it.
pub const paper_marker = "PAPER";
const day_s: i64 = 24 * 3600;

pub const Paper = struct { version: []const u8, since: i64 };

pub const Verdict = union(enum) {
    eligible,
    no_paper_release,
    /// Seconds paper must still run the version.
    soaking: i64,
    /// Id of a P0/P1 incident open during the window.
    incident: []const u8,
};

/// A release tag safe to put in a branch name, an argv and a YAML image tag.
pub fn validVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > 40) return false;
    for (v) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return false;
    return true;
}

/// The newest tag paper follows, or null when none was recorded.
pub fn currentPaper(releases: []const model.ReleaseReceipt, project_id: []const u8) ?Paper {
    var found: ?Paper = null;
    for (releases) |r| {
        if (!std.mem.eql(u8, r.project_id, project_id) or !std.mem.eql(u8, r.ticket_id, paper_marker)) continue;
        found = .{ .version = r.candidate_sha, .since = r.created_at };
    }
    return found;
}

pub fn evaluate(paper: ?Paper, incidents: []const model.Incident, project_id: []const u8, days: u32, now: i64) Verdict {
    limits.assert(days >= 1 and days <= limits.max_promote_days);
    const p = paper orelse return .no_paper_release;
    const left = p.since + @as(i64, days) * day_s - now;
    if (left > 0) return .{ .soaking = left };
    for (incidents) |inc| {
        if (!std.mem.eql(u8, inc.project_id, project_id) or inc.severity == .p2) continue;
        // Still open, or resolved after the window began: it was open inside the window.
        if (inc.status != .resolved or inc.updated_at >= p.since) return .{ .incident = inc.id };
    }
    return .eligible;
}

const prompt_fmt = "{s} 模拟盘已稳定运行 {s} {d} 天，批准后将上线实盘（真实资金）";
const version_lead = "稳定运行 ";

/// The version a promote gate asks to put live, read back from its prompt.
pub fn gateVersion(prompt: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, prompt, version_lead) orelse return null;
    const rest = prompt[at + version_lead.len ..];
    const v = rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse return null];
    return if (validVersion(v)) v else null;
}

/// Any promote gate (pending, approved or rejected) for this version: a human decides once.
fn gateExists(gates: []const model.HumanGate, project_id: []const u8, version: []const u8) bool {
    for (gates) |g| {
        if (g.category != .promote_live or !std.mem.eql(u8, g.project_id, project_id)) continue;
        if (std.mem.eql(u8, gateVersion(g.prompt) orelse "", version)) return true;
    }
    return false;
}

/// Opens a `promote_live` gate (no ticket: approving it moves no stage) for every venture whose
/// paper deploy just became eligible. Returns gates opened.
pub fn openGates(l: *ledger_mod.Ledger) !u32 {
    var opened: u32 = 0;
    for (l.projects.items) |p| {
        const paper = currentPaper(l.releases.items, p.id) orelse continue;
        if (evaluate(paper, l.incidents.items, p.id, p.promote_after_days, l.nowUnix()) != .eligible) continue;
        if (gateExists(l.gates.items, p.id, paper.version)) continue;
        var buf: [256]u8 = undefined;
        const prompt = try std.fmt.bufPrint(&buf, prompt_fmt, .{ p.id, paper.version, p.promote_after_days });
        limits.assert(std.mem.eql(u8, gateVersion(prompt).?, paper.version));
        _ = try l.openHumanGate(p.id, "", .promote_live, prompt);
        opened += 1;
    }
    return opened;
}

/// An approved promote gate whose live PR is still to be opened. The version must be one paper
/// actually ran: a gate opened by hand (e.g. over MCP) for any other version is never acted on.
pub fn awaitingPr(l: *const ledger_mod.Ledger, g: model.HumanGate) ?[]const u8 {
    if (g.category != .promote_live or g.status != .approved) return null;
    const version = gateVersion(g.prompt) orelse return null;
    var ran = false;
    for (l.releases.items) |r| {
        if (!std.mem.eql(u8, r.project_id, g.project_id)) continue;
        if (std.mem.eql(u8, r.ticket_id, g.id)) return null; // already acted on
        ran = ran or (std.mem.eql(u8, r.ticket_id, paper_marker) and std.mem.eql(u8, r.candidate_sha, version));
    }
    return if (ran) version else null;
}

const testing = std.testing;

fn incident(sev: model.Severity, status: model.IncidentStatus, updated_at: i64) model.Incident {
    return .{ .id = "INC-1", .project_id = "TRADER", .fingerprint = "f", .release_sha = "s", .severity = sev, .status = status, .summary = "x", .updated_at = updated_at };
}

test "paper must run one version for the full window with no P0/P1 incident in it" {
    const paper: Paper = .{ .version = "v0.3.0", .since = 1000 };
    const three_days = 1000 + 3 * day_s;
    try testing.expectEqual(Verdict.no_paper_release, evaluate(null, &.{}, "TRADER", 3, three_days));
    try testing.expectEqual(@as(i64, 1), evaluate(paper, &.{}, "TRADER", 3, three_days - 1).soaking);
    try testing.expectEqual(Verdict.eligible, evaluate(paper, &.{}, "TRADER", 3, three_days));
    try testing.expectEqual(Verdict.eligible, evaluate(paper, &.{}, "TRADER", 1, 1000 + day_s)); // per-project override

    const open_p1 = [_]model.Incident{incident(.p1, .open, 0)};
    try testing.expectEqualStrings("INC-1", evaluate(paper, &open_p1, "TRADER", 3, three_days).incident);
    const resolved_in_window = [_]model.Incident{incident(.p0, .resolved, 2000)};
    try testing.expect(evaluate(paper, &resolved_in_window, "TRADER", 3, three_days) == .incident);
    const harmless = [_]model.Incident{ incident(.p2, .open, 2000), incident(.p0, .resolved, 999) };
    try testing.expectEqual(Verdict.eligible, evaluate(paper, &harmless, "TRADER", 3, three_days));
    var other = incident(.p0, .open, 2000);
    other.project_id = "META";
    try testing.expectEqual(Verdict.eligible, evaluate(paper, &.{other}, "TRADER", 3, three_days));
}

test "one promote gate per version, no ticket touched, acted on once after approval" {
    var l = ledger_mod.Ledger.init(testing.allocator);
    defer l.deinit();
    l.setClock(1000);
    _ = try l.registerProject(.{ .id = "TRADER", .name = "trader", .repo_path = "/w/trader" });
    _ = try l.registerProject(.{ .id = "META", .name = "kobo", .repo_path = "." });
    _ = try l.recordRelease("TRADER", paper_marker, "v0.2.0", "v0.2.0", .released, "paper");
    l.setClock(2000);
    _ = try l.recordRelease("TRADER", paper_marker, "v0.3.0", "v0.3.0", .released, "paper");
    try testing.expectEqualStrings("v0.3.0", currentPaper(l.releases.items, "TRADER").?.version);

    l.setClock(2000 + 3 * day_s - 1);
    try testing.expectEqual(@as(u32, 0), try openGates(&l)); // the new tag restarted the clock
    l.setClock(2000 + 3 * day_s);
    try testing.expectEqual(@as(u32, 1), try openGates(&l));
    try testing.expectEqual(@as(u32, 0), try openGates(&l));
    const g = l.gates.items[0];
    try testing.expectEqualStrings("TRADER 模拟盘已稳定运行 v0.3.0 3 天，批准后将上线实盘（真实资金）", g.prompt);
    try testing.expectEqualStrings("", g.ticket_id);
    try testing.expect(awaitingPr(&l, g) == null); // pending

    _ = try l.resolveHumanGate(g.id, false, "not yet", 0);
    try testing.expectEqual(@as(u32, 0), try openGates(&l)); // a rejection is a decision too
    try testing.expect(awaitingPr(&l, l.gates.items[0]) == null);

    l.gates.items[0].status = .approved;
    try testing.expectEqualStrings("v0.3.0", awaitingPr(&l, l.gates.items[0]).?);
    _ = try l.recordRelease("TRADER", g.id, "v0.3.0", "v0.3.0", .queued, "https://github.com/x/pull/1");
    try testing.expect(awaitingPr(&l, l.gates.items[0]) == null);
}

test "a promote gate for a version paper never ran is not acted on" {
    var l = ledger_mod.Ledger.init(testing.allocator);
    defer l.deinit();
    const g = try l.openHumanGate("TRADER", "", .promote_live, "TRADER 模拟盘已稳定运行 v9.9.9 3 天，批准后将上线实盘（真实资金）");
    g.status = .approved;
    try testing.expect(awaitingPr(&l, g.*) == null);
    try testing.expect(gateVersion("no version here") == null);
    try testing.expect(gateVersion("稳定运行 v1;rm 3 天") == null);
    try testing.expect(validVersion("v0.10.1-rc.1") and !validVersion("v1/../x") and !validVersion(""));
}
