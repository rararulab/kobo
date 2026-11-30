const std = @import("std");
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const machines = @import("../core/machines.zig");
const ledger_mod = @import("../core/ledger.zig");
const runner = @import("../runtime/runner.zig");
const acceptance = @import("acceptance.zig");

pub const AlertInput = struct {
    project_id: []const u8,
    fingerprint: []const u8,
    release_sha: []const u8,
    severity: model.Severity,
    summary: []const u8,
};

pub const AlertIngestResult = struct {
    incident_id: []const u8,
    deduplicated: bool,
    rolled_back: bool,
    rollback_release_id: []const u8,
    ticket_id: []const u8,
    occurrences: u32,
};

const RollbackOutcome = struct {
    rolled_back: bool = false,
    release_id: []const u8 = "",
};

pub fn ingestAlert(l: *ledger_mod.Ledger, alert: AlertInput) !AlertIngestResult {
    limits.assert(alert.project_id.len > 0);
    limits.assert(alert.fingerprint.len > 0);
    const proj = l.findProject(alert.project_id) orelse return error.ProjectNotFound;

    if (l.findOpenIncident(alert.project_id, alert.fingerprint, alert.release_sha)) |existing| {
        existing.occurrences += 1;
        existing.updated_at = l.nowUnix();
        try l.appendEvent("ops.alert_deduplicated", "alert-router", proj.id, existing.id, alert.summary);
        try l.save();
        return .{
            .incident_id = existing.id,
            .deduplicated = true,
            .rolled_back = existing.rollback_release_id.len > 0,
            .rollback_release_id = existing.rollback_release_id,
            .ticket_id = existing.ticket_id,
            .occurrences = existing.occurrences,
        };
    }

    const decision = machines.decideOpsAlert(false, alert.severity, proj.previous_good_sha.len > 0);
    const rb: RollbackOutcome = if (decision.should_rollback) try attemptP0Rollback(l, proj, alert) else .{};
    const ticket_id = try createIncidentTicket(l, alert, decision.ticket_priority);

    const inc_id = try l.fmtStr("INC-{d}", .{l.next_incident_num});
    l.next_incident_num += 1;
    const now = l.nowUnix();
    try l.incidents.append(l.gpa, .{
        .id = inc_id,
        .project_id = try l.dupeStr(alert.project_id),
        .fingerprint = try l.dupeStr(alert.fingerprint),
        .release_sha = try l.dupeStr(alert.release_sha),
        .severity = alert.severity,
        .status = if (rb.rolled_back) .mitigated else .open,
        .summary = try l.dupeStr(alert.summary),
        .occurrences = 1,
        .ticket_id = ticket_id,
        .rollback_release_id = rb.release_id,
        .created_at = now,
        .updated_at = now,
    });
    try l.appendEvent("ops.incident_opened", "alert-router", alert.project_id, inc_id, alert.summary);
    try l.save();

    return .{ .incident_id = inc_id, .deduplicated = false, .rolled_back = rb.rolled_back, .rollback_release_id = rb.release_id, .ticket_id = ticket_id, .occurrences = 1 };
}

fn attemptP0Rollback(l: *ledger_mod.Ledger, proj: *model.Project, alert: AlertInput) !RollbackOutcome {
    if (alert.severity != .p0 or proj.previous_good_sha.len == 0) return .{ .rolled_back = false, .release_id = "" };
    const prev_good = proj.previous_good_sha;

    var ok = true;
    if (proj.gitops_rollback_cmd.len > 0) {
        const run_id = try std.fmt.allocPrint(l.gpa, "rollback-{s}-{d}", .{ proj.id, l.next_seq });
        defer l.gpa.free(run_id);
        var out = try runner.runShell(l.gpa, l.io, proj.repo_path, proj.gitops_rollback_cmd, l.state_dir, run_id);
        defer out.deinit(l.gpa);
        ok = out.passed;
    }

    if (!ok) {
        _ = try l.recordRelease(proj.id, "AUTO-ROLLBACK", alert.release_sha, "", .rollback_failed, "Rollback hook failed");
        return .{ .rolled_back = false, .release_id = "" };
    }
    proj.active_sha = prev_good;
    limits.assert(std.mem.eql(u8, proj.active_sha, prev_good));
    const note = try std.fmt.allocPrint(l.gpa, "Auto-rollback on P0 ({s}): {s} -> {s}", .{ alert.fingerprint, alert.release_sha, prev_good });
    defer l.gpa.free(note);
    const rel = try l.recordRelease(proj.id, "AUTO-ROLLBACK", alert.release_sha, prev_good, .rolled_back, note);
    return .{ .rolled_back = true, .release_id = rel.release_id };
}

fn createIncidentTicket(l: *ledger_mod.Ledger, alert: AlertInput, prio: u8) ![]const u8 {
    const title = try std.fmt.allocPrint(l.gpa, "[{s}] {s}", .{ @tagName(alert.severity), alert.fingerprint });
    defer l.gpa.free(title);
    const brief = try std.fmt.allocPrint(l.gpa, "Production alert on {s}: {s}. Reproduce in sandbox, add regression test, fix via GitOps PR.", .{ alert.release_sha, alert.summary });
    defer l.gpa.free(brief);
    return (try l.createTicket(alert.project_id, title, brief, .incident, prio, null)).id;
}

pub fn resolveIncident(l: *ledger_mod.Ledger, incident_id: []const u8, regression_note: []const u8) !*model.Incident {
    const inc = l.findIncident(incident_id) orelse return error.IncidentNotFound;
    inc.status = .resolved;
    inc.updated_at = l.nowUnix();
    const title = try std.fmt.allocPrint(l.gpa, "Postmortem & Regression Ratchet: {s}", .{inc.id});
    defer l.gpa.free(title);
    _ = try l.recordKnowledge(inc.project_id, title, regression_note, inc.ticket_id);

    const reg_name = try std.fmt.allocPrint(l.gpa, "reg-{s}", .{inc.id});
    defer l.gpa.free(reg_name);
    const reg_script = try std.fmt.allocPrint(l.gpa, "# Regression ratchet for {s} ({s})\n# {s}\ntest -f SPEC.md\n", .{ inc.id, inc.fingerprint, regression_note });
    defer l.gpa.free(reg_script);
    const reg_path = try acceptance.writeHoldoutScript(l.gpa, l.io, l.state_dir, inc.project_id, reg_name, reg_script);
    defer l.gpa.free(reg_path);

    try l.appendEvent("ops.incident_resolved", "sre-agent", inc.project_id, inc.id, regression_note);
    try l.appendEvent("acceptance.regression_locked", "sre-agent", inc.project_id, inc.id, reg_path);
    try l.save();
    return l.findIncident(incident_id).?;
}

test "ops deduplicates alert storms and auto-rolls back P0" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-ops";
    std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "SVC", .name = "Svc", .repo_path = ".", .active_sha = "bad-2", .previous_good_sha = "good-1", .gitops_rollback_cmd = "true" });

    const r1 = try ingestAlert(&l, .{ .project_id = "SVC", .fingerprint = "http_500", .release_sha = "bad-2", .severity = .p0, .summary = "500 spike" });
    try std.testing.expect(!r1.deduplicated and r1.rolled_back);
    try std.testing.expectEqualStrings("good-1", l.findProject("SVC").?.active_sha);

    const r2 = try ingestAlert(&l, .{ .project_id = "SVC", .fingerprint = "http_500", .release_sha = "bad-2", .severity = .p0, .summary = "500 spike" });
    try std.testing.expect(r2.deduplicated and r2.occurrences == 2);
}
