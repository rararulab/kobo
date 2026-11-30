const std = @import("std");
const model = @import("model.zig");
const ledger_mod = @import("ledger.zig");
const runner = @import("runner.zig");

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

/// Day-2 Ops Alert Router:
/// 1. Deduplicates storms by (project_id, fingerprint, release_sha).
/// 2. On P0, deterministically rolls back via GitOps BEFORE waking SRE agents.
/// 3. Opens a priority-0/1 Incident Ticket wired into the main Blueprint pipeline.
pub fn ingestAlert(l: *ledger_mod.Ledger, alert: AlertInput) !AlertIngestResult {
    const proj = l.findProject(alert.project_id) orelse return error.ProjectNotFound;

    // 1. Deduplication check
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

    // 2. Deterministic P0 Rollback FIRST (stop bleeding before agent investigation!)
    var rolled_back = false;
    var rollback_rel_id: []const u8 = "";

    if (alert.severity == .p0 and proj.previous_good_sha.len > 0) {
        const prev_good = proj.previous_good_sha;
        const bad_sha = alert.release_sha;

        var rollback_ok = true;
        if (proj.gitops_rollback_cmd.len > 0) {
            const run_id = try std.fmt.allocPrint(l.gpa, "rollback-{s}-{d}", .{ proj.id, l.next_seq });
            defer l.gpa.free(run_id);
            var out = try runner.runShell(l.gpa, l.io, proj.repo_path, proj.gitops_rollback_cmd, l.state_dir, run_id);
            defer out.deinit(l.gpa);
            rollback_ok = out.passed;
        }

        if (rollback_ok) {
            proj.active_sha = prev_good;
            const note = try std.fmt.allocPrint(l.gpa, "Auto-rollback on P0 ({s}): {s} -> {s}", .{
                alert.fingerprint,
                bad_sha,
                prev_good,
            });
            defer l.gpa.free(note);
            const rel = try l.recordRelease(proj.id, "AUTO-ROLLBACK", bad_sha, prev_good, .rolled_back, note);
            rolled_back = true;
            rollback_rel_id = rel.release_id;
        } else {
            _ = try l.recordRelease(proj.id, "AUTO-ROLLBACK", bad_sha, "", .rollback_failed, "Rollback hook failed");
        }
    }

    // 3. Create high-priority SRE Incident Ticket
    const t_title = try std.fmt.allocPrint(l.gpa, "[{s}] {s}", .{ @tagName(alert.severity), alert.fingerprint });
    defer l.gpa.free(t_title);
    const t_brief = try std.fmt.allocPrint(
        l.gpa,
        "Production alert on release {s}: {s}. Reproduce in sandbox, add permanent regression test to Holdout, fix via GitOps PR.",
        .{ alert.release_sha, alert.summary },
    );
    defer l.gpa.free(t_brief);

    const prio: u8 = switch (alert.severity) {
        .p0 => 0,
        .p1 => 1,
        .p2 => 2,
    };
    const ticket = try l.createTicket(alert.project_id, t_title, t_brief, .incident, prio, null);
    const ticket_id = ticket.id;

    // 4. Persist Incident record
    const inc_id = try l.fmtStr("INC-{d}", .{l.next_incident_num});
    l.next_incident_num += 1;
    const now = l.nowUnix();

    const inc: model.Incident = .{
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
    };
    try l.incidents.append(l.gpa, inc);
    try l.appendEvent("ops.incident_opened", "alert-router", inc.project_id, inc.id, inc.summary);
    try l.save();

    return .{
        .incident_id = inc.id,
        .deduplicated = false,
        .rolled_back = rolled_back,
        .rollback_release_id = rollback_rel_id,
        .ticket_id = ticket_id,
        .occurrences = 1,
    };
}

pub fn resolveIncident(l: *ledger_mod.Ledger, incident_id: []const u8, regression_note: []const u8) !*model.Incident {
    const inc = l.findIncident(incident_id) orelse return error.IncidentNotFound;
    inc.status = .resolved;
    inc.updated_at = l.nowUnix();

    const title = try std.fmt.allocPrint(l.gpa, "Postmortem & Regression Ratchet: {s}", .{inc.id});
    defer l.gpa.free(title);
    _ = try l.recordKnowledge(inc.project_id, title, regression_note, inc.ticket_id);

    try l.appendEvent("ops.incident_resolved", "sre-agent", inc.project_id, inc.id, regression_note);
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

    const p = try l.registerProject(.{
        .id = "SVC",
        .name = "Demo Service",
        .repo_path = ".",
        .active_sha = "sha-bad-2",
        .previous_good_sha = "sha-good-1",
        .gitops_rollback_cmd = "echo rolling-back-to-good",
    });
    try std.testing.expectEqualStrings("sha-bad-2", p.active_sha);

    // First P0 alert triggers deterministic rollback immediately
    const r1 = try ingestAlert(&l, .{
        .project_id = "SVC",
        .fingerprint = "http_500_checkout",
        .release_sha = "sha-bad-2",
        .severity = .p0,
        .summary = "500 error spike after release",
    });
    try std.testing.expect(!r1.deduplicated);
    try std.testing.expect(r1.rolled_back);
    try std.testing.expectEqualStrings("sha-good-1", l.findProject("SVC").?.active_sha);
    try std.testing.expectEqual(@as(usize, 1), l.tickets.items.len);

    // Duplicate alert storm is deduplicated into the same incident without spawning new tickets
    const r2 = try ingestAlert(&l, .{
        .project_id = "SVC",
        .fingerprint = "http_500_checkout",
        .release_sha = "sha-bad-2",
        .severity = .p0,
        .summary = "500 error spike after release",
    });
    try std.testing.expect(r2.deduplicated);
    try std.testing.expectEqual(@as(u32, 2), r2.occurrences);
    try std.testing.expectEqual(@as(usize, 1), l.tickets.items.len);
}
