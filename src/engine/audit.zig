const std = @import("std");
const Allocator = std.mem.Allocator;

/// 100% Sans-I/O Nightly Postmortem & 3-Strikes Graduation Machine.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO file paths.
pub const graduation_threshold: u32 = 3;

pub const PatternCount = struct {
    event_kind: []const u8,
    label: []const u8,
    remediation: []const u8,
    count: u32 = 0,
};

pub const AuditMachine = struct {
    total_events: u32 = 0,
    patterns: [6]PatternCount = defaultPatterns(),

    pub fn defaultPatterns() [6]PatternCount {
        return .{
            .{ .event_kind = "blueprint.verify_failed", .label = "Deterministic verification failed", .remediation = "Tighten pre-commit skills or add focused AST lint check" },
            .{ .event_kind = "blueprint.review_rejected", .label = "Independent review rejected candidate", .remediation = "Promote repeated review comment into src/tools/lint.zig" },
            .{ .event_kind = "blueprint.tamper_blocked", .label = "Protected-path tamper attempt blocked", .remediation = "Audit agent prompt isolation and keep gate read-only" },
            .{ .event_kind = "blueprint.holdout_failed", .label = "External black-box holdout failed", .remediation = "Clarify SPEC.md contract and subsystem docs" },
            .{ .event_kind = "blueprint.sha_drift_blocked", .label = "Candidate SHA drift across gates", .remediation = "Enforce single-session isolated checkout per ticket" },
            .{ .event_kind = "ops.incident_opened", .label = "Production incident / rollback triggered", .remediation = "Verify regression ratchet reg-INC-*.sh covers root cause" },
        };
    }

    pub fn ingestRecord(self: *AuditMachine, record_text: []const u8) void {
        const clean = std.mem.trim(u8, record_text, " \t\r\n");
        if (clean.len == 0) return;
        self.total_events += 1;
        for (&self.patterns) |*p| {
            if (std.mem.indexOf(u8, clean, p.event_kind) != null) p.count += 1;
        }
    }

    pub fn ingestJsonl(self: *AuditMachine, jsonl_bytes: []const u8) void {
        var lines = std.mem.splitScalar(u8, jsonl_bytes, '\n');
        while (lines.next()) |line| self.ingestRecord(line);
    }

    pub fn graduationCandidates(self: *const AuditMachine) u32 {
        var n: u32 = 0;
        for (self.patterns) |p| if (p.count >= graduation_threshold) {
            n += 1;
        };
        return n;
    }

    pub fn renderMarkdownAlloc(self: *const AuditMachine, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        const header = try std.fmt.allocPrint(
            gpa,
            "# Kobo Nightly Audit Report\n\n- Total events scanned: {d}\n- 3-Strikes graduation candidates: {d}\n\n| Pattern | Seen | Status | Mechanical Action |\n| --- | ---: | --- | --- |\n",
            .{ self.total_events, self.graduationCandidates() },
        );
        defer gpa.free(header);
        try out.appendSlice(gpa, header);

        for (self.patterns) |p| {
            const status = if (p.count >= graduation_threshold) "GRADUATE" else if (p.count > 0) "WATCH" else "OK";
            const row = try std.fmt.allocPrint(gpa, "| `{s}` ({s}) | {d}x | **{s}** | {s} |\n", .{ p.event_kind, p.label, p.count, status, p.remediation });
            defer gpa.free(row);
            try out.appendSlice(gpa, row);
        }
        return out.toOwnedSlice(gpa);
    }
};

test "Sans-I/O AuditMachine tallies events, flags 3-strikes graduation, and renders markdown" {
    const gpa = std.testing.allocator;
    var m: AuditMachine = .{};
    m.ingestJsonl("{\"kind\":\"blueprint.verify_failed\"}\n{\"kind\":\"blueprint.verify_failed\"}\n{\"kind\":\"blueprint.verify_failed\"}\n{\"kind\":\"blueprint.tamper_blocked\"}\n");
    try std.testing.expectEqual(@as(u32, 4), m.total_events);
    try std.testing.expectEqual(@as(u32, 1), m.graduationCandidates());
    const md = try m.renderMarkdownAlloc(gpa);
    defer gpa.free(md);
    try std.testing.expect(std.mem.indexOf(u8, md, "**GRADUATE**") != null);
}
