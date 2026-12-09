const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../../core/model.zig");

/// 100% Sans-I/O Acceptance, Tamper Guard & Red-Green Falsification Policies.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO `std.process`, ZERO file paths.
/// Concrete git/holdout execution lives in `src/runtime/holdout_io.zig`.
pub const protected_prefixes = [_][]const u8{
    "holdout/",
    "tools/",
    "src/tools/",
    ".agents/skills/",
    ".github/workflows/",
    "INVARIANTS.md",
    "docs/ZIG_STANDARDS.md",
};

pub const DiffAuditResult = struct {
    passed: bool,
    summary: []u8,

    pub fn deinit(self: *DiffAuditResult, gpa: Allocator) void {
        gpa.free(self.summary);
    }
};

pub fn isProtectedPath(rel_path: []const u8) bool {
    const trimmed = std.mem.trim(u8, rel_path, " \t\r\n");
    if (trimmed.len == 0) return false;
    for (protected_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

pub fn ticketMayModifyProtected(kind: model.TicketKind) bool {
    return kind == .maintenance or kind == .bootstrap;
}

pub fn countProtectedViolations(changed_paths: []const u8, kind: model.TicketKind) u32 {
    if (ticketMayModifyProtected(kind)) return 0;
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, changed_paths, '\n');
    while (lines.next()) |line| {
        if (isProtectedPath(line)) count += 1;
    }
    return count;
}

pub fn auditChangedPathList(gpa: Allocator, changed_paths: []const u8, kind: model.TicketKind) !DiffAuditResult {
    if (ticketMayModifyProtected(kind)) {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Maintenance/bootstrap ticket allowed") };
    }

    var hits: std.ArrayList([]const u8) = .empty;
    defer hits.deinit(gpa);

    var lines = std.mem.splitScalar(u8, changed_paths, '\n');
    while (lines.next()) |line| {
        const clean = std.mem.trim(u8, line, " \t\r");
        if (clean.len > 0 and isProtectedPath(clean)) try hits.append(gpa, clean);
    }

    if (hits.items.len == 0) {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "No protected governance/gate paths modified") };
    }
    const joined = try std.mem.join(gpa, ", ", hits.items);
    defer gpa.free(joined);
    return .{
        .passed = false,
        .summary = try std.fmt.allocPrint(gpa, "Protected gate/governance paths modified by {s} ticket: {s}", .{ @tagName(kind), joined }),
    };
}

pub fn shouldRunScenario(filename: []const u8, ticket_filename: []const u8) bool {
    return std.mem.eql(u8, filename, "suite.sh") or
        std.mem.eql(u8, filename, ticket_filename) or
        std.mem.startsWith(u8, filename, "reg-");
}

pub fn sanitizeScenarioName(gpa: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (raw) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
        try out.append(gpa, if (ok) ch else '-');
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "scenario");
    return out.toOwnedSlice(gpa);
}

pub fn wrapShellScript(gpa: Allocator, script_body: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, script_body, " \t\r\n"), "#!")) {
        return gpa.dupe(u8, script_body);
    }
    return std.fmt.allocPrint(gpa, "#!/bin/sh\nset -eu\n{s}\n", .{script_body});
}

/// Pure Magpie Red-Green Falsification verdict:
/// A bug/incident holdout is valid ONLY if it fails on unmodified base and passes on candidate.
pub fn evaluateRedGreen(gpa: Allocator, ticket_id: []const u8, base_passed: bool) !DiffAuditResult {
    if (base_passed) {
        return .{
            .passed = false,
            .summary = try std.fmt.allocPrint(gpa, "Red-Green falsification failed: holdout {s}.sh already passes on unmodified origin/HEAD (vacuous test)", .{ticket_id}),
        };
    }
    return .{
        .passed = true,
        .summary = try gpa.dupe(u8, "Red-Green proof verified: holdout fails on base and passes on candidate"),
    };
}

test "Sans-I/O acceptance policy enforces tamper guard, scenario matching, and Red-Green verdict" {
    const gpa = std.testing.allocator;
    var bad = try auditChangedPathList(gpa, "src/engine/ops.zig\nsrc/tools/lint.zig\nholdout/verify.sh\n", .feature);
    defer bad.deinit(gpa);
    try std.testing.expect(!bad.passed);

    var ok = try auditChangedPathList(gpa, "src/tools/lint.zig\n", .maintenance);
    defer ok.deinit(gpa);
    try std.testing.expect(ok.passed);

    try std.testing.expect(shouldRunScenario("suite.sh", "P1-T1.sh"));
    try std.testing.expect(shouldRunScenario("reg-INC-1.sh", "P1-T1.sh"));
    try std.testing.expect(!shouldRunScenario("P1-T2.sh", "P1-T1.sh"));

    var vacuous = try evaluateRedGreen(gpa, "P1-T1", true);
    defer vacuous.deinit(gpa);
    try std.testing.expect(!vacuous.passed);
}
