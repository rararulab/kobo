//! 100% Sans-I/O independent review: builds the reviewer prompt and reads the reviewer's verdict.
//! The verdict is an explicit line in the agent's output, not the CLI's exit code: an agent CLI
//! exits 0 whenever it ran, whatever it concluded.
const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const agent_context = @import("../agent/context.zig");

pub const verdict_marker = "KOBO_VERDICT:";
pub const no_verdict = "no verdict";

pub const Verdict = union(enum) {
    approve,
    /// Borrowed from the agent output (or a static string).
    reject: []const u8,

    pub fn approved(self: Verdict) bool {
        return self == .approve;
    }
};

const Keyword = enum { approve, reject };
const keywords = std.StaticStringMap(Keyword).initComptime(.{ .{ "APPROVE", .approve }, .{ "REJECT", .reject } });

/// Bound on output lines scanned for a marker (the verdict is the last line; noise may trail it).
const max_scan_lines: u32 = 4096;

/// The text after `marker` on the last line that starts with it (after trimming whitespace and
/// markdown emphasis), or null when no line does.
pub fn lastMarkedLine(output: []const u8, marker: []const u8) ?[]const u8 {
    limits.assert(marker.len > 0);
    var it = std.mem.splitBackwardsScalar(u8, output, '\n');
    var n: u32 = 0;
    while (it.next()) |raw| : (n += 1) {
        if (n >= max_scan_lines) return null;
        const line = std.mem.trim(u8, raw, " \t\r`*");
        if (std.mem.startsWith(u8, line, marker)) return std.mem.trim(u8, line[marker.len..], " \t");
    }
    return null;
}

/// `KOBO_VERDICT: APPROVE` approves; `KOBO_VERDICT: REJECT <reason>` rejects with the reason.
/// Anything else — missing line, unknown word, `APPROVE` with trailing text — rejects as "no verdict".
pub fn parseVerdict(output: []const u8) Verdict {
    const rest = lastMarkedLine(output, verdict_marker) orelse return .{ .reject = no_verdict };
    const sp = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    const word = keywords.get(rest[0..sp]) orelse return .{ .reject = no_verdict };
    const tail = std.mem.trim(u8, rest[sp..], " \t");
    return switch (word) {
        .approve => if (tail.len == 0) .approve else .{ .reject = no_verdict },
        .reject => .{ .reject = if (tail.len > 0) tail else "rejected without a reason" },
    };
}

/// A reviewer that crashed cannot approve, whatever it printed.
pub fn verdictFor(exit_code: u8, output: []const u8) Verdict {
    if (exit_code != 0) return .{ .reject = "reviewer process failed (non-zero exit)" };
    return parseVerdict(output);
}

pub fn buildPrompt(gpa: Allocator, t: *const model.Ticket, p: *const model.Project) ![]u8 {
    limits.assert(t.id.len > 0);
    const ctx = try agent_context.clause(gpa, p);
    defer gpa.free(ctx);
    return std.fmt.allocPrint(gpa,
        \\Independently review exact revision {s} for ticket {s} ({s}): {s}
        \\
        \\{s} Reject if the change does not do what the ticket asks, violates the project's architecture or conventions, or weakens its tests or gates. Do not edit files.
        \\
        \\The last line of your reply MUST be exactly `{s} APPROVE` or `{s} REJECT <one-line reason>`. Any other ending counts as a rejection.
    , .{ t.candidate_sha, t.id, t.title, t.brief, ctx, verdict_marker, verdict_marker });
}

test "verdict line decides the review; missing or malformed rejects as no verdict" {
    try std.testing.expect(parseVerdict("looks good\nKOBO_VERDICT: APPROVE\n").approved());
    try std.testing.expect(parseVerdict("**KOBO_VERDICT: APPROVE**").approved());
    // The last marked line wins over an earlier one.
    try std.testing.expect(parseVerdict("KOBO_VERDICT: APPROVE\nwait\nKOBO_VERDICT: REJECT breaks lint").reject.len > 0);
    try std.testing.expectEqualStrings("breaks lint", parseVerdict("x\nKOBO_VERDICT: REJECT breaks lint\n").reject);
    try std.testing.expectEqualStrings("rejected without a reason", parseVerdict("KOBO_VERDICT: REJECT").reject);
    inline for (.{ "", "all good, approved", "KOBO_VERDICT: MAYBE", "KOBO_VERDICT: APPROVE but fix x", "KOBO_VERDICT:", "say KOBO_VERDICT: APPROVE" }) |out| {
        try std.testing.expectEqualStrings(no_verdict, parseVerdict(out).reject);
    }
    try std.testing.expect(!verdictFor(1, "KOBO_VERDICT: APPROVE").approved());
    try std.testing.expect(verdictFor(0, "KOBO_VERDICT: APPROVE").approved());
}

test "review prompt demands the verdict line and carries the project's own context" {
    const gpa = std.testing.allocator;
    const t: model.Ticket = .{ .id = "V-T1", .project_id = "V", .title = "Add fills", .brief = "Record fills", .candidate_sha = "abc123" };
    const prompt = try buildPrompt(gpa, &t, &.{ .id = "V", .name = "v", .repo_path = "/v", .agent_docs = "AGENTS.md", .stack = "rust" });
    defer gpa.free(prompt);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "abc123") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "AGENTS.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "ZIG_STANDARDS") == null);
    try std.testing.expect(std.mem.endsWith(u8, prompt, "`KOBO_VERDICT: REJECT <one-line reason>`. Any other ending counts as a rejection."));
}
