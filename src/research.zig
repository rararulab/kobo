const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const ledger_mod = @import("ledger.zig");
const runner = @import("runner.zig");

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

/// Executes a time-boxed Research-to-Unblock pass:
/// 1. Runs an empirical PoC / verification command (or agent research command) inside the workspace.
/// 2. Persists a structured ADR Markdown file to `adr_dir` so future sessions inherit the findings.
/// 3. Records a ResearchRecord and a reusable KnowledgeEntry in the Ledger.
pub fn executeResearch(
    l: *ledger_mod.Ledger,
    req: ResearchRequest,
) !ResearchOutcome {
    const proj = l.findProjectConst(req.project_id) orelse return error.ProjectNotFound;
    const run_id = try std.fmt.allocPrint(l.gpa, "research-{s}-{d}", .{ req.ticket_id, l.next_seq });
    defer l.gpa.free(run_id);

    var poc = try runner.runShell(l.gpa, l.io, proj.repo_path, req.poc_cmd, l.state_dir, run_id);
    defer poc.deinit(l.gpa);

    try Io.Dir.cwd().createDirPath(l.io, req.adr_dir);
    const adr_num = l.next_research_num;
    const adr_path = try std.fmt.allocPrint(l.gpa, "{s}/ADR-{d:0>4}-{s}.md", .{
        req.adr_dir,
        adr_num,
        req.ticket_id,
    });
    defer l.gpa.free(adr_path);

    const decision = if (poc.passed)
        try std.fmt.allocPrint(l.gpa, "PoC verified ({d}ms): adopt hypothesis and resume implementation", .{poc.duration_ms})
    else
        try std.fmt.allocPrint(l.gpa, "PoC failed (exit={d}): hypothesis rejected, escalate or revise", .{poc.exit_code});
    defer l.gpa.free(decision);

    const adr_body = try std.fmt.allocPrint(l.gpa,
        \\# ADR-{d:0>4}: Research for {s}
        \\
        \\- **Project**: {s}
        \\- **Ticket**: {s}
        \\- **PoC Status**: {s} (exit={d}, duration={d}ms)
        \\- **Run Receipt**: `{s}`
        \\
        \\## Question
        \\
        \\{s}
        \\
        \\## Hypothesis
        \\
        \\{s}
        \\
        \\## PoC Command
        \\
        \\```sh
        \\{s}
        \\```
        \\
        \\## Decision
        \\
        \\{s}
        \\
    , .{
        adr_num,
        req.ticket_id,
        req.project_id,
        req.ticket_id,
        if (poc.passed) "PASSED" else "FAILED",
        poc.exit_code,
        poc.duration_ms,
        poc.receipt_path,
        req.question,
        req.hypothesis,
        req.poc_cmd,
        decision,
    });
    defer l.gpa.free(adr_body);

    try Io.Dir.cwd().writeFile(l.io, .{
        .sub_path = adr_path,
        .data = adr_body,
    });

    const rec = try l.recordResearch(
        req.project_id,
        req.ticket_id,
        req.question,
        req.hypothesis,
        req.poc_cmd,
        poc.passed,
        decision,
        adr_path,
    );

    if (poc.passed) {
        const k_title = try std.fmt.allocPrint(l.gpa, "Research {s}: {s}", .{ rec.id, req.ticket_id });
        defer l.gpa.free(k_title);
        _ = try l.recordKnowledge(req.project_id, k_title, decision, adr_path);
    }

    _ = try l.chargeCost(req.project_id, req.ticket_id, req.cost_cents);
    try l.save();

    return .{
        .record_id = rec.id,
        .poc_passed = poc.passed,
        .adr_path = rec.adr_path,
        .decision = rec.decision,
    };
}

test "research engine writes ADR and records knowledge" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-research";
    const adr_dir = ".factory/test-research/adr";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();

    _ = try l.registerProject(.{
        .id = "META",
        .name = "Meta Factory",
        .repo_path = ".",
    });
    const t = try l.createTicket("META", "Unblock Zig build", "Verify Zig 0.16 API", .research, 1, null);

    const res = try executeResearch(&l, .{
        .project_id = "META",
        .ticket_id = t.id,
        .question = "Does Zig 0.16 exist in PATH?",
        .hypothesis = "zig version succeeds cleanly",
        .poc_cmd = "zig version",
        .adr_dir = adr_dir,
    });

    try std.testing.expect(res.poc_passed);
    try std.testing.expectEqual(@as(usize, 1), l.research.items.len);
    try std.testing.expectEqual(@as(usize, 1), l.knowledge.items.len);
}
