const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");

/// 100% Sans-I/O Day-2 Ops Alert Deduplication, Rollback & Incident State Machine.
/// ZERO `std.Io`, ZERO subprocesses, ZERO file paths.
pub const AlertInput = struct {
    project_id: []const u8,
    fingerprint: []const u8,
    release_sha: []const u8,
    severity: model.Severity,
    summary: []const u8,
};

pub const AlertPlan = struct {
    deduplicated: bool,
    should_run_rollback: bool,
    rollback_cmd: []const u8,
    previous_good_sha: []const u8,
    existing_incident_id: []const u8 = "",
    existing_ticket_id: []const u8 = "",
    existing_rollback_release_id: []const u8 = "",
    occurrences: u32 = 1,
    ticket_priority: u8 = 1,
};

pub const AlertIngestResult = struct {
    incident_id: []const u8,
    deduplicated: bool,
    rolled_back: bool,
    rollback_release_id: []const u8,
    ticket_id: []const u8,
    occurrences: u32,
};

pub const RegressionSpec = struct {
    scenario_name: []u8,
    script_body: []u8,

    pub fn deinit(self: *RegressionSpec, gpa: Allocator) void {
        gpa.free(self.scenario_name);
        gpa.free(self.script_body);
    }
};

pub fn decidePriority(severity: model.Severity) u8 {
    return switch (severity) {
        .p0 => 0,
        .p1 => 1,
        .p2 => 2,
    };
}

/// Step 1 (Pure): inspect ledger for existing incident storm & decide whether P0 rollback is required.
pub fn beginAlert(l: *ledger_mod.Ledger, alert: AlertInput) !AlertPlan {
    limits.assert(alert.project_id.len > 0 and alert.fingerprint.len > 0);
    const proj = l.findProject(alert.project_id) orelse return error.ProjectNotFound;
    const prio = decidePriority(alert.severity);

    if (l.findOpenIncident(alert.project_id, alert.fingerprint, alert.release_sha)) |existing| {
        existing.occurrences += 1;
        existing.updated_at = l.nowUnix();
        try l.appendEvent("ops.alert_deduplicated", "alert-router", proj.id, existing.id, alert.summary);
        return .{
            .deduplicated = true,
            .should_run_rollback = false,
            .rollback_cmd = "",
            .previous_good_sha = "",
            .existing_incident_id = existing.id,
            .existing_ticket_id = existing.ticket_id,
            .existing_rollback_release_id = existing.rollback_release_id,
            .occurrences = existing.occurrences,
            .ticket_priority = prio,
        };
    }

    const need_rb = alert.severity == .p0 and proj.previous_good_sha.len > 0;
    return .{
        .deduplicated = false,
        .should_run_rollback = need_rb,
        .rollback_cmd = proj.gitops_rollback_cmd,
        .previous_good_sha = proj.previous_good_sha,
        .ticket_priority = prio,
    };
}

/// Step 2 (Pure): record rollback receipt, SRE incident ticket, and incident entry after runtime executes rollback hook.
pub fn finalizeAlert(l: *ledger_mod.Ledger, alert: AlertInput, plan: AlertPlan, rollback_passed: bool) !AlertIngestResult {
    if (plan.deduplicated) {
        return .{
            .incident_id = plan.existing_incident_id,
            .deduplicated = true,
            .rolled_back = plan.existing_rollback_release_id.len > 0,
            .rollback_release_id = plan.existing_rollback_release_id,
            .ticket_id = plan.existing_ticket_id,
            .occurrences = plan.occurrences,
        };
    }

    const proj = l.findProject(alert.project_id) orelse return error.ProjectNotFound;
    var rolled_back = false;
    var rollback_rel_id: []const u8 = "";

    if (plan.should_run_rollback) {
        if (rollback_passed) {
            proj.active_sha = plan.previous_good_sha;
            limits.assert(std.mem.eql(u8, proj.active_sha, plan.previous_good_sha));
            const note = try std.fmt.allocPrint(l.gpa, "Auto-rollback on P0 ({s}): {s} -> {s}", .{ alert.fingerprint, alert.release_sha, plan.previous_good_sha });
            defer l.gpa.free(note);
            rollback_rel_id = (try l.recordRelease(proj.id, "AUTO-ROLLBACK", alert.release_sha, plan.previous_good_sha, .rolled_back, note)).release_id;
            rolled_back = true;
        } else {
            _ = try l.recordRelease(proj.id, "AUTO-ROLLBACK", alert.release_sha, "", .rollback_failed, "Rollback hook failed");
        }
    }

    const title = try std.fmt.allocPrint(l.gpa, "[{s}] {s}", .{ @tagName(alert.severity), alert.fingerprint });
    defer l.gpa.free(title);
    const brief = try std.fmt.allocPrint(l.gpa, "Production alert on {s}: {s}. Reproduce in sandbox, add regression test, fix via GitOps PR.", .{ alert.release_sha, alert.summary });
    defer l.gpa.free(brief);
    const ticket_id = (try l.createTicket(alert.project_id, title, brief, .incident, plan.ticket_priority, null)).id;

    const inc_id = try l.fmtStr("INC-{d}", .{l.next_incident_num});
    l.next_incident_num += 1;
    const now = l.nowUnix();
    try l.incidents.append(l.gpa, .{
        .id = inc_id,
        .project_id = try l.dupeStr(alert.project_id),
        .fingerprint = try l.dupeStr(alert.fingerprint),
        .release_sha = try l.dupeStr(alert.release_sha),
        .severity = alert.severity,
        .status = if (rolled_back) .mitigated else .open,
        .summary = try l.dupeStr(alert.summary),
        .occurrences = 1,
        .ticket_id = ticket_id,
        .rollback_release_id = rollback_rel_id,
        .created_at = now,
        .updated_at = now,
    });
    try l.appendEvent("ops.incident_opened", "alert-router", alert.project_id, inc_id, alert.summary);
    return .{ .incident_id = inc_id, .deduplicated = false, .rolled_back = rolled_back, .rollback_release_id = rollback_rel_id, .ticket_id = ticket_id, .occurrences = 1 };
}

/// Pure incident resolution: marks resolved, records Knowledge, returns RegressionSpec for runtime to lock in external holdouts.
pub fn resolveIncident(l: *ledger_mod.Ledger, incident_id: []const u8, regression_note: []const u8) !RegressionSpec {
    const inc = l.findIncident(incident_id) orelse return error.IncidentNotFound;
    inc.status = .resolved;
    inc.updated_at = l.nowUnix();
    const title = try std.fmt.allocPrint(l.gpa, "Postmortem & Regression Ratchet: {s}", .{inc.id});
    defer l.gpa.free(title);
    _ = try l.recordKnowledge(inc.project_id, title, regression_note, inc.ticket_id);
    try l.appendEvent("ops.incident_resolved", "sre-agent", inc.project_id, inc.id, regression_note);

    const scenario_name = try std.fmt.allocPrint(l.gpa, "reg-{s}", .{inc.id});
    errdefer l.gpa.free(scenario_name);
    const script_body = try std.fmt.allocPrint(l.gpa, "# Regression ratchet for {s} ({s})\n# {s}\ntest -f SPEC.md\n", .{ inc.id, inc.fingerprint, regression_note });
    return .{ .scenario_name = scenario_name, .script_body = script_body };
}

test "Sans-I/O ops engine deduplicates storms and triggers P0 rollback purely in memory" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "SVC", .name = "Svc", .repo_path = ".", .active_sha = "bad-2", .previous_good_sha = "good-1" });

    const alert: AlertInput = .{ .project_id = "SVC", .fingerprint = "http_500", .release_sha = "bad-2", .severity = .p0, .summary = "500 spike" };
    const p1 = try beginAlert(&l, alert);
    try std.testing.expect(!p1.deduplicated and p1.should_run_rollback);
    const r1 = try finalizeAlert(&l, alert, p1, true);
    try std.testing.expect(r1.rolled_back);
    try std.testing.expectEqualStrings("good-1", l.findProject("SVC").?.active_sha);

    const p2 = try beginAlert(&l, alert);
    const r2 = try finalizeAlert(&l, alert, p2, false);
    try std.testing.expect(r2.deduplicated and r2.occurrences == 2);
}
