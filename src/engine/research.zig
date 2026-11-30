const std = @import("std");
const Allocator = std.mem.Allocator;
const ledger_mod = @import("../core/ledger.zig");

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
    receipt_path: []const u8,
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
        \\- **Run Receipt**: `{s}`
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
    , .{ adr_num, req.ticket_id, req.project_id, req.ticket_id, if (poc_passed) "PASSED" else "FAILED", exit_code, duration_ms, receipt_path, req.question, req.hypothesis, decision });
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
    _ = try l.chargeCost(req.project_id, req.ticket_id, req.cost_cents);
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
