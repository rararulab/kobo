const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const ledger_mod = @import("../../core/ledger.zig");
const agent_context = @import("../agent/context.zig");
const review = @import("review.zig");
const budget = @import("../billing/budget.zig");

/// 100% Sans-I/O Research-to-Unblock Decision & ADR Formatter.
/// ZERO `std.Io`, ZERO subprocesses, ZERO file writes.
pub const ResearchRequest = struct {
    project_id: []const u8,
    ticket_id: []const u8,
    question: []const u8,
    hypothesis: []const u8,
    poc_cmd: []const u8,
    adr_dir: []const u8,
    cost_cents: u64 = 15,
};

pub const ResearchOutcome = struct {
    record_id: []const u8,
    poc_passed: bool,
    adr_path: []const u8,
    decision: []const u8,
};

pub const RenderedAdr = struct {
    decision: []u8,
    markdown: []u8,

    pub fn deinit(self: *RenderedAdr, gpa: Allocator) void {
        gpa.free(self.decision);
        gpa.free(self.markdown);
    }
};

pub fn renderAdr(
    gpa: Allocator,
    adr_num: u64,
    req: ResearchRequest,
    poc_passed: bool,
    exit_code: i32,
    duration_ms: i64,
    run_ref: []const u8,
) !RenderedAdr {
    const decision = if (poc_passed)
        try std.fmt.allocPrint(gpa, "PoC verified ({d}ms): adopt hypothesis and resume implementation", .{duration_ms})
    else
        try std.fmt.allocPrint(gpa, "PoC failed (exit={d}): hypothesis rejected, escalate or revise", .{exit_code});
    errdefer gpa.free(decision);

    const markdown = try std.fmt.allocPrint(gpa,
        \\# ADR-{d:0>4}: Research for {s}
        \\
        \\- **Project**: {s}
        \\- **Ticket**: {s}
        \\- **PoC Status**: {s} (exit={d}, duration={d}ms)
        \\- **Run**: `{s}`
        \\
        \\## Question
        \\{s}
        \\
        \\## Hypothesis
        \\{s}
        \\
        \\## Decision
        \\{s}
        \\
    , .{ adr_num, req.ticket_id, req.project_id, req.ticket_id, if (poc_passed) "PASSED" else "FAILED", exit_code, duration_ms, run_ref, req.question, req.hypothesis, decision });
    return .{ .decision = decision, .markdown = markdown };
}

/// The blueprint's research step: the `research` agent investigates the blocker in the ticket's
/// workspace and ends with a verdict line. Pass/fail comes from that line, never the exit code.
pub const verdict_marker = "KOBO_RESEARCH:";

pub const Verdict = struct {
    resolved: bool,
    /// Summary (resolved) or reason (blocked); borrowed from the agent output or static.
    text: []const u8,
};

const Keyword = enum { resolved, blocked };
const keywords = std.StaticStringMap(Keyword).initComptime(.{ .{ "RESOLVED", .resolved }, .{ "BLOCKED", .blocked } });

/// `KOBO_RESEARCH: RESOLVED <summary>` or `KOBO_RESEARCH: BLOCKED <reason>`, both with text.
/// Missing, malformed, or a crashed agent: blocked with "no verdict".
pub fn parseVerdict(exit_code: u8, output: []const u8) Verdict {
    const blocked: Verdict = .{ .resolved = false, .text = review.no_verdict };
    if (exit_code != 0) return .{ .resolved = false, .text = "research agent failed (non-zero exit)" };
    const rest = review.lastMarkedLine(output, verdict_marker) orelse return blocked;
    const sp = std.mem.indexOfAny(u8, rest, " \t") orelse return blocked;
    const word = keywords.get(rest[0..sp]) orelse return blocked;
    const text = std.mem.trim(u8, rest[sp..], " \t");
    limits.assert(text.len > 0);
    return .{ .resolved = word == .resolved, .text = text };
}

pub fn buildPrompt(gpa: Allocator, t: *const model.Ticket, p: *const model.Project) ![]u8 {
    limits.assert(t.id.len > 0);
    const ctx = try agent_context.clause(gpa, p);
    defer gpa.free(ctx);
    return std.fmt.allocPrint(gpa,
        \\Research-to-Unblock for ticket {s}: {s}
        \\
        \\## Brief
        \\{s}
        \\
        \\## Blocker (last error)
        \\{s}
        \\
        \\{s} Investigate why the work is blocked: read the code, run small experiments in this workspace, and find a concrete path forward. Do not commit. Report what you found and what the implementer should do next.
        \\
        \\The last line of your reply MUST be `{s} RESOLVED <one-line path forward>` or `{s} BLOCKED <one-line reason a human is needed>`. Any other ending counts as blocked.
    , .{ t.id, t.title, t.brief, if (t.last_error.len > 0) t.last_error else "(none recorded)", ctx, verdict_marker, verdict_marker });
}

/// Bytes of agent output kept in the notes file.
const max_notes_output_bytes: usize = 8 * 1024;

/// The ADR/notes file for one agent research round; `decision` is the verdict text.
pub fn renderFindings(gpa: Allocator, adr_num: u64, req: ResearchRequest, verdict: Verdict, output: []const u8, run_ref: []const u8) !RenderedAdr {
    const decision = try gpa.dupe(u8, verdict.text);
    errdefer gpa.free(decision);
    const tail = output[output.len - @min(output.len, max_notes_output_bytes) ..];
    const markdown = try std.fmt.allocPrint(gpa,
        \\# ADR-{d:0>4}: Research for {s}
        \\
        \\- **Project**: {s}
        \\- **Ticket**: {s}
        \\- **Verdict**: {s}
        \\- **Run**: `{s}`
        \\
        \\## Question
        \\{s}
        \\
        \\## Decision
        \\{s}
        \\
        \\## Findings (agent output, tail)
        \\{s}
        \\
    , .{ adr_num, req.ticket_id, req.project_id, req.ticket_id, if (verdict.resolved) "RESOLVED" else "BLOCKED", run_ref, req.question, decision, tail });
    return .{ .decision = decision, .markdown = markdown };
}

pub fn recordResearchOutcome(
    l: *ledger_mod.Ledger,
    req: ResearchRequest,
    poc_passed: bool,
    decision: []const u8,
    adr_path: []const u8,
) !ResearchOutcome {
    const rec = try l.recordResearch(req.project_id, req.ticket_id, req.question, req.hypothesis, req.poc_cmd, poc_passed, decision, adr_path);
    if (poc_passed) {
        const k_title = try std.fmt.allocPrint(l.gpa, "Research {s}: {s}", .{ rec.id, req.ticket_id });
        defer l.gpa.free(k_title);
        _ = try l.recordKnowledge(req.project_id, k_title, decision, adr_path);
    }
    _ = try budget.charge(l, req.project_id, req.ticket_id, req.cost_cents);
    return .{ .record_id = rec.id, .poc_passed = poc_passed, .adr_path = rec.adr_path, .decision = rec.decision };
}

test "Sans-I/O research engine renders ADR and updates ledger without disk I/O" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });
    const t = try l.createTicket("META", "Unblock Zig", "Check", .research, 1, null);

    const req: ResearchRequest = .{ .project_id = "META", .ticket_id = t.id, .question = "Q?", .hypothesis = "H", .poc_cmd = "zig version", .adr_dir = "adrs" };
    var rendered = try renderAdr(gpa, 1, req, true, 0, 12, "r.json");
    defer rendered.deinit(gpa);
    const out = try recordResearchOutcome(&l, req, true, rendered.decision, "adrs/ADR-0001.md");
    try std.testing.expect(out.poc_passed);
    try std.testing.expectEqual(@as(usize, 1), l.knowledge.items.len);
}

test "research verdict: resolved/blocked need text; anything else is blocked with no verdict" {
    const ok = parseVerdict(0, "tried X\nKOBO_RESEARCH: RESOLVED pin zig 0.16 std.Io.Dir API\n");
    try std.testing.expect(ok.resolved);
    try std.testing.expectEqualStrings("pin zig 0.16 std.Io.Dir API", ok.text);
    const b = parseVerdict(0, "KOBO_RESEARCH: BLOCKED needs an API key");
    try std.testing.expect(!b.resolved);
    try std.testing.expectEqualStrings("needs an API key", b.text);
    inline for (.{ "", "done", "KOBO_RESEARCH: RESOLVED", "KOBO_RESEARCH: MAYBE x", "KOBO_RESEARCH:" }) |out| {
        const v = parseVerdict(0, out);
        try std.testing.expect(!v.resolved);
        try std.testing.expectEqualStrings(review.no_verdict, v.text);
    }
    try std.testing.expect(!parseVerdict(2, "KOBO_RESEARCH: RESOLVED fine").resolved);
}

test "research prompt carries title, brief, last error and the project's context" {
    const gpa = std.testing.allocator;
    const t: model.Ticket = .{ .id = "V-T2", .project_id = "V", .title = "Fix fills", .brief = "Fills drop on reconnect", .last_error = "Verification failed (2/2, exit=1)" };
    const prompt = try buildPrompt(gpa, &t, &.{ .id = "V", .name = "v", .repo_path = "/v", .agent_docs = "README.md", .stack = "ts" });
    defer gpa.free(prompt);
    inline for (.{ "Fix fills", "Fills drop on reconnect", "Verification failed (2/2, exit=1)", "README.md", "The stack is ts", "KOBO_RESEARCH: RESOLVED" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, prompt, needle) != null);
    }

    const req: ResearchRequest = .{ .project_id = "V", .ticket_id = t.id, .question = "Q", .hypothesis = "H", .poc_cmd = "agent:research", .adr_dir = "docs/adr" };
    var r = try renderFindings(gpa, 3, req, .{ .resolved = true, .text = "retry on reconnect" }, "notes...", "run:x");
    defer r.deinit(gpa);
    try std.testing.expectEqualStrings("retry on reconnect", r.decision);
    try std.testing.expect(std.mem.indexOf(u8, r.markdown, "ADR-0003") != null and std.mem.indexOf(u8, r.markdown, "notes...") != null);
}
