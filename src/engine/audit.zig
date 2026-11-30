const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const machines = @import("../core/machines.zig");
const ledger_mod = @import("../core/ledger.zig");

/// Thin I/O Shell driving the pure Sans-I/O `core/machines.AuditMachine`.
/// All counting and 3-strikes graduation logic lives in `src/core/machines.zig` (zero I/O).
pub const graduation_threshold: u32 = machines.audit_graduation_threshold;
pub const PatternCount = machines.PatternCount;

pub const AuditReport = struct {
    total_events: u32,
    graduation_candidates: u32,
    patterns: [6]PatternCount,
    report_path: []u8,

    pub fn deinit(self: *AuditReport, gpa: Allocator) void {
        gpa.free(self.report_path);
    }
};

pub fn runNightlyAudit(l: *ledger_mod.Ledger) !AuditReport {
    limits.assert(l.state_dir.len > 0);
    var machine: machines.AuditMachine = .{};

    const events_path = try std.fmt.allocPrint(l.gpa, "{s}/ledger.events.jsonl", .{l.state_dir});
    defer l.gpa.free(events_path);

    if (readFileAlloc(l.gpa, l.io, events_path)) |raw| {
        defer l.gpa.free(raw);
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| machine.ingestRecord(line);
    } else |_| {}

    const grads = machine.graduationCandidates();
    const report_path = try writeAuditMarkdown(l, machine.total_events, grads, &machine.patterns);
    errdefer l.gpa.free(report_path);
    try l.appendEvent("audit.nightly_completed", "audit-engine", "META", "AUDIT", report_path);
    try l.save();

    return .{
        .total_events = machine.total_events,
        .graduation_candidates = grads,
        .patterns = machine.patterns,
        .report_path = report_path,
    };
}

fn writeAuditMarkdown(l: *ledger_mod.Ledger, total_events: u32, grads: u32, patterns: *const [6]PatternCount) ![]u8 {
    const audits_dir = try std.fmt.allocPrint(l.gpa, "{s}/audits", .{l.state_dir});
    defer l.gpa.free(audits_dir);
    try Io.Dir.cwd().createDirPath(l.io, audits_dir);

    const path = try std.fmt.allocPrint(l.gpa, "{s}/audit-{d}.md", .{ audits_dir, l.next_seq });
    errdefer l.gpa.free(path);

    var aw: Io.Writer.Allocating = .init(l.gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try w.print("# Meta-Factory Audit Report\n\n- Total events scanned: {d}\n- 3-Strikes graduation candidates: {d}\n\n| Pattern | Seen | Status | Mechanical Action |\n| --- | ---: | --- | --- |\n", .{ total_events, grads });
    for (patterns) |p| {
        const status = if (p.count >= graduation_threshold) "GRADUATE" else if (p.count > 0) "WATCH" else "OK";
        try w.print("| `{s}` ({s}) | {d}x | **{s}** | {s} |\n", .{ p.event_kind, p.label, p.count, status, p.remediation });
    }
    try Io.Dir.cwd().writeFile(l.io, .{ .sub_path = path, .data = aw.written() });
    return path;
}

fn readFileAlloc(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size: usize = @intCast(@min(stat.size, limits.max_subprocess_output_bytes));
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    return buf[0..n];
}

test "nightly audit aggregates recurring failure patterns and flags 3-strikes graduation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-audit";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();
    try l.appendEvent("blueprint.verify_failed", "verifier", "META", "T1", "lint fail");
    try l.appendEvent("blueprint.verify_failed", "verifier", "META", "T2", "lint fail");
    try l.appendEvent("blueprint.verify_failed", "verifier", "META", "T3", "lint fail");
    try l.appendEvent("blueprint.tamper_blocked", "tamper-guard", "META", "T4", "holdout edit");

    var rep = try runNightlyAudit(&l);
    defer rep.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 4), rep.total_events);
    try std.testing.expectEqual(@as(u32, 1), rep.graduation_candidates);
    try std.testing.expectEqual(@as(u32, 3), rep.patterns[0].count);
    try Io.Dir.cwd().access(io, rep.report_path, .{});
}
