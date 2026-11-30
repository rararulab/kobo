const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const ledger_mod = @import("../core/ledger.zig");

/// Magpie-inspired Nightly Postmortem & 3-Strikes Graduation Engine.
/// Scans durable event logs (`ledger.events.jsonl`) for recurring failure patterns
/// (verify retries, review rejections, tamper attempts, holdout failures, P0 rollbacks).
/// Any failure class seen >= 3 times is flagged for mechanical graduation into
/// `docs/ZIG_STANDARDS.md`, `src/tools/lint.zig`, or external Holdout suites.
pub const graduation_threshold: u32 = 3;

pub const PatternCount = struct {
    event_kind: []const u8,
    label: []const u8,
    remediation: []const u8,
    count: u32 = 0,
};

pub const AuditReport = struct {
    total_events: u32,
    graduation_candidates: u32,
    patterns: [6]PatternCount,
    report_path: []u8,

    pub fn deinit(self: *AuditReport, gpa: Allocator) void {
        gpa.free(self.report_path);
    }
};

fn defaultPatterns() [6]PatternCount {
    return .{
        .{ .event_kind = "blueprint.verify_failed", .label = "Deterministic verification failed", .remediation = "Tighten pre-commit skills or add focused AST lint check" },
        .{ .event_kind = "blueprint.review_rejected", .label = "Independent review rejected candidate", .remediation = "Promote repeated review comment into src/tools/lint.zig" },
        .{ .event_kind = "blueprint.tamper_blocked", .label = "Protected-path tamper attempt blocked", .remediation = "Audit agent prompt isolation and keep gate read-only" },
        .{ .event_kind = "blueprint.holdout_failed", .label = "External black-box holdout failed", .remediation = "Clarify SPEC.md contract and subsystem docs" },
        .{ .event_kind = "blueprint.sha_drift_blocked", .label = "Candidate SHA drift across gates", .remediation = "Enforce single-session isolated checkout per ticket" },
        .{ .event_kind = "ops.incident_opened", .label = "Production incident / rollback triggered", .remediation = "Verify regression ratchet reg-INC-*.sh covers root cause" },
    };
}

pub fn runNightlyAudit(l: *ledger_mod.Ledger) !AuditReport {
    limits.assert(l.state_dir.len > 0);
    var patterns = defaultPatterns();
    var total_events: u32 = 0;

    const events_path = try std.fmt.allocPrint(l.gpa, "{s}/ledger.events.jsonl", .{l.state_dir});
    defer l.gpa.free(events_path);

    if (readFileAlloc(l.gpa, l.io, events_path)) |raw| {
        defer l.gpa.free(raw);
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            const clean = std.mem.trim(u8, line, " \t\r");
            if (clean.len == 0) continue;
            total_events += 1;
            tallyEventLine(&patterns, clean);
        }
    } else |_| {}

    var grads: u32 = 0;
    for (patterns) |p| {
        if (p.count >= graduation_threshold) grads += 1;
    }

    const report_path = try writeAuditMarkdown(l, total_events, grads, &patterns);
    errdefer l.gpa.free(report_path);
    try l.appendEvent("audit.nightly_completed", "audit-engine", "META", "AUDIT", report_path);
    try l.save();

    return .{
        .total_events = total_events,
        .graduation_candidates = grads,
        .patterns = patterns,
        .report_path = report_path,
    };
}

fn tallyEventLine(patterns: *[6]PatternCount, json_line: []const u8) void {
    for (patterns) |*p| {
        if (std.mem.indexOf(u8, json_line, p.event_kind) != null) {
            p.count += 1;
        }
    }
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
