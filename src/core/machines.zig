const std = @import("std");
const limits = @import("limits.zig");
const model = @import("model.zig");

/// Pure Sans-I/O State Machines & Decision Policies (matklad / TigerStyle).
/// ZERO `std.Io`, ZERO `std.fs`, ZERO `std.process`, ZERO file paths.
/// Mechanically verified by `src/tools/lint.zig` (Rule #9: Sans-I/O Core).
/// Every state transition is a pure function suitable for 10,000+ step zero-I/O DST.
pub const max_consecutive_upgrade_failures: u32 = 2;
pub const audit_graduation_threshold: u32 = 3;

// ---------------------------------------------------------------------------
// 1. Sans-I/O A/B Canary Self-Upgrade State Machine
// ---------------------------------------------------------------------------

pub const UpgradePhase = enum {
    idle,
    building,
    canary_testing,
    promoted,
    rolled_back,
    frozen,
};

pub const UpgradeEvent = enum {
    begin,
    build_ok,
    build_fail,
    canary_ok,
    canary_fail,
    unfreeze,
};

pub const UpgradeEffect = enum {
    none,
    run_build,
    run_canary,
    promote_atomic,
    discard_candidate,
    emit_freeze_alert,
};

pub const SelfUpgradeMachine = struct {
    phase: UpgradePhase = .idle,
    consecutive_failures: u32 = 0,
    frozen: bool = false,
    upgrades_succeeded: u32 = 0,
    upgrades_rolled_back: u32 = 0,

    pub fn step(self: *SelfUpgradeMachine, ev: UpgradeEvent) UpgradeEffect {
        switch (ev) {
            .unfreeze => {
                self.frozen = false;
                self.consecutive_failures = 0;
                self.phase = .idle;
                limits.assert(!self.frozen and self.consecutive_failures == 0);
                return .none;
            },
            .begin => {
                if (self.frozen) {
                    self.phase = .frozen;
                    return .emit_freeze_alert;
                }
                self.phase = .building;
                return .run_build;
            },
            .build_ok => {
                limits.assert(self.phase == .building);
                self.phase = .canary_testing;
                return .run_canary;
            },
            .build_fail => {
                limits.assert(self.phase == .building);
                return self.onFailure();
            },
            .canary_ok => {
                limits.assert(self.phase == .canary_testing and !self.frozen);
                self.consecutive_failures = 0;
                self.upgrades_succeeded += 1;
                self.phase = .promoted;
                return .promote_atomic;
            },
            .canary_fail => {
                limits.assert(self.phase == .canary_testing);
                return self.onFailure();
            },
        }
    }

    fn onFailure(self: *SelfUpgradeMachine) UpgradeEffect {
        self.consecutive_failures += 1;
        self.upgrades_rolled_back += 1;
        if (self.consecutive_failures >= max_consecutive_upgrade_failures) {
            self.frozen = true;
            self.phase = .frozen;
            limits.assert(self.frozen);
            return .emit_freeze_alert;
        }
        self.phase = .rolled_back;
        return .discard_candidate;
    }
};

// ---------------------------------------------------------------------------
// 2. Sans-I/O Nightly Audit & 3-Strikes Graduation Aggregator
// ---------------------------------------------------------------------------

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
            if (std.mem.indexOf(u8, clean, p.event_kind) != null) {
                p.count += 1;
            }
        }
    }

    pub fn graduationCandidates(self: *const AuditMachine) u32 {
        var n: u32 = 0;
        for (self.patterns) |p| {
            if (p.count >= audit_graduation_threshold) n += 1;
        }
        return n;
    }
};

// ---------------------------------------------------------------------------
// 3. Sans-I/O Tamper Protection & Ops Alert Decisions
// ---------------------------------------------------------------------------

pub const protected_prefixes = [_][]const u8{
    "holdout/",
    "tools/",
    "src/tools/",
    ".agents/skills/",
    ".github/workflows/",
    "INVARIANTS.md",
    "docs/ZIG_STANDARDS.md",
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

pub const OpsAlertDecision = struct {
    deduplicated: bool,
    should_rollback: bool,
    ticket_priority: u8,
};

pub fn decideOpsAlert(already_open: bool, severity: model.Severity, has_previous_good_sha: bool) OpsAlertDecision {
    const prio: u8 = switch (severity) {
        .p0 => 0,
        .p1 => 1,
        .p2 => 2,
    };
    if (already_open) {
        return .{ .deduplicated = true, .should_rollback = false, .ticket_priority = prio };
    }
    return .{
        .deduplicated = false,
        .should_rollback = severity == .p0 and has_previous_good_sha,
        .ticket_priority = prio,
    };
}

// ---------------------------------------------------------------------------
// 4. Sans-I/O GitHub Actions CI Failure Decision (Kobo CI Self-Awareness)
// ---------------------------------------------------------------------------

pub const CiDecision = struct {
    should_alert: bool,
    severity: model.Severity,
    blocks_self_upgrade: bool,
};

pub fn decideCiRun(branch: []const u8, conclusion: []const u8) CiDecision {
    const is_failed = std.mem.eql(u8, conclusion, "failure") or std.mem.eql(u8, conclusion, "timed_out");
    if (!is_failed) return .{ .should_alert = false, .severity = .p2, .blocks_self_upgrade = false };
    const is_main = std.mem.eql(u8, branch, "main") or std.mem.eql(u8, branch, "master");
    return .{
        .should_alert = true,
        .severity = if (is_main) .p0 else .p1,
        .blocks_self_upgrade = is_main,
    };
}

test "Sans-I/O SelfUpgradeMachine transitions, freeze breaker, and unfreeze without any I/O" {
    var m: SelfUpgradeMachine = .{};
    try std.testing.expectEqual(UpgradeEffect.run_build, m.step(.begin));
    try std.testing.expectEqual(UpgradeEffect.run_canary, m.step(.build_ok));
    try std.testing.expectEqual(UpgradeEffect.promote_atomic, m.step(.canary_ok));
    try std.testing.expectEqual(@as(u32, 1), m.upgrades_succeeded);

    try std.testing.expectEqual(UpgradeEffect.run_build, m.step(.begin));
    try std.testing.expectEqual(UpgradeEffect.run_canary, m.step(.build_ok));
    try std.testing.expectEqual(UpgradeEffect.discard_candidate, m.step(.canary_fail));
    try std.testing.expect(!m.frozen);

    try std.testing.expectEqual(UpgradeEffect.run_build, m.step(.begin));
    try std.testing.expectEqual(UpgradeEffect.emit_freeze_alert, m.step(.build_fail));
    try std.testing.expect(m.frozen);
    try std.testing.expectEqual(UpgradeEffect.emit_freeze_alert, m.step(.begin));

    try std.testing.expectEqual(UpgradeEffect.none, m.step(.unfreeze));
    try std.testing.expect(!m.frozen);
}

test "Sans-I/O AuditMachine, TamperPolicy, and OpsAlertDecision work purely in memory" {
    var a: AuditMachine = .{};
    a.ingestRecord("{\"kind\":\"blueprint.verify_failed\"}");
    a.ingestRecord("{\"kind\":\"blueprint.verify_failed\"}");
    a.ingestRecord("{\"kind\":\"blueprint.verify_failed\"}");
    try std.testing.expectEqual(@as(u32, 1), a.graduationCandidates());

    try std.testing.expectEqual(@as(u32, 2), countProtectedViolations("src/tools/lint.zig\nholdout/verify.sh\nsrc/core/model.zig\n", .feature));
    try std.testing.expectEqual(@as(u32, 0), countProtectedViolations("src/tools/lint.zig\n", .maintenance));

    const d = decideOpsAlert(false, .p0, true);
    try std.testing.expect(!d.deduplicated and d.should_rollback and d.ticket_priority == 0);
}
