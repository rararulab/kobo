const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");

/// 100% Sans-I/O Nightly Postmortem, 3-Strikes Graduation & Friction Proposal Engine.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO file paths.
pub const graduation_threshold: u32 = 3;

pub const PatternCount = struct {
    event_kind: []const u8,
    label: []const u8,
    remediation: []const u8,
    count: u32 = 0,
};

pub const ProposalCandidate = struct {
    event_kind: []const u8,
    fingerprint: []u8,
    title: []u8,
    body: []u8,
    seen: u32,

    pub fn deinit(self: *ProposalCandidate, gpa: Allocator) void {
        gpa.free(self.fingerprint);
        gpa.free(self.title);
        gpa.free(self.body);
    }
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
        // Match the record's own kind, not any mention of it (a message quoting a kind must not count).
        const kind = recordKind(clean) orelse return;
        for (&self.patterns) |*p| {
            if (std.mem.eql(u8, kind, p.event_kind)) p.count += 1;
        }
    }

    fn recordKind(record: []const u8) ?[]const u8 {
        const key = "\"kind\":\"";
        const start = (std.mem.indexOf(u8, record, key) orelse return null) + key.len;
        const end = std.mem.indexOfScalarPos(u8, record, start, '"') orelse return null;
        return record[start..end];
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

    pub fn extractProposalsAlloc(
        self: *const AuditMachine,
        gpa: Allocator,
        existing_proposals_blob: []const u8,
    ) !std.ArrayList(ProposalCandidate) {
        var out: std.ArrayList(ProposalCandidate) = .empty;
        errdefer {
            for (out.items) |*item| item.deinit(gpa);
            out.deinit(gpa);
        }

        for (self.patterns) |p| {
            if (p.count < graduation_threshold) continue;
            const fp = try std.fmt.allocPrint(gpa, "[kobo-friction:{s}]", .{p.event_kind});
            errdefer gpa.free(fp);
            if (std.mem.indexOf(u8, existing_proposals_blob, fp) != null) {
                gpa.free(fp);
                continue;
            }
            const title = try std.fmt.allocPrint(gpa, "[Proposal] Graduate 3-strikes guard for `{s}` ({d}x)", .{ p.event_kind, p.count });
            errdefer gpa.free(title);
            const body = try std.fmt.allocPrint(
                gpa,
                "<!-- {s} -->\n## Automated Friction Signal (Magpie 3-Strikes Graduation)\n\n" ++
                    "- **Pattern**: `{s}` ({s})\n" ++
                    "- **Occurrences observed**: {d} (threshold: {d})\n" ++
                    "- **Total ledger events scanned**: {d}\n\n" ++
                    "## Recommended Mechanical Guard\n{s}\n\n" ++
                    "## Founder Action\n" ++
                    "To approve and let Kobo autonomously implement this mechanical guard, replace label `kobo:proposal` with `kobo:auto`.\n",
                .{ fp, p.event_kind, p.label, p.count, graduation_threshold, self.total_events, p.remediation },
            );
            limits.assert(body.len > 0);
            try out.append(gpa, .{
                .event_kind = p.event_kind,
                .fingerprint = fp,
                .title = title,
                .body = body,
                .seen = p.count,
            });
        }
        return out;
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

test "Sans-I/O AuditMachine tallies events, extracts deduplicated 3-strikes proposals, and renders markdown" {
    const gpa = std.testing.allocator;
    var m: AuditMachine = .{};
    m.ingestJsonl(
        "{\"kind\":\"blueprint.verify_failed\"}\n" ++
            "{\"kind\":\"blueprint.verify_failed\"}\n" ++
            "{\"kind\":\"blueprint.verify_failed\"}\n" ++
            "{\"kind\":\"blueprint.holdout_failed\"}\n" ++
            "{\"kind\":\"blueprint.holdout_failed\"}\n" ++
            "{\"kind\":\"blueprint.holdout_failed\"}\n" ++
            "{\"kind\":\"blueprint.tamper_blocked\"}\n" ++
            "{\"kind\":\"ticket.note\",\"message\":\"mentions blueprint.verify_failed\"}\n",
    );
    try std.testing.expectEqual(@as(u32, 8), m.total_events);
    try std.testing.expectEqual(@as(u32, 3), m.patterns[0].count); // the mention did not count
    try std.testing.expectEqual(@as(u32, 2), m.graduationCandidates());

    var proposals = try m.extractProposalsAlloc(gpa, "already open <!-- [kobo-friction:blueprint.verify_failed] -->");
    defer {
        for (proposals.items) |*p| p.deinit(gpa);
        proposals.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 1), proposals.items.len);
    try std.testing.expectEqualStrings("blueprint.holdout_failed", proposals.items[0].event_kind);
    try std.testing.expect(std.mem.indexOf(u8, proposals.items[0].body, "kobo:auto") != null);

    const md = try m.renderMarkdownAlloc(gpa);
    defer gpa.free(md);
    try std.testing.expect(std.mem.indexOf(u8, md, "**GRADUATE**") != null);
}
