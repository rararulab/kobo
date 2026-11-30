const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const blueprint = @import("blueprint.zig");
const ops = @import("ops.zig");

pub const BootstrapSummary = struct {
    meta_project_id: []const u8,
    venture_project_id: []const u8,
    bootstrap_ticket_id: []const u8,
    incident_id: []const u8,
    human_gate_id: []const u8,
    research_records: usize,
    knowledge_entries: usize,
    releases_recorded: usize,
    all_invariants_passed: bool,
};

pub fn spawnPavedRoadService(gpa: Allocator, io: Io, target_dir: []const u8, service_name: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, target_dir);
    for ([_][]const u8{ "gitops", "infra", "holdout", "docs/adr" }) |sub| {
        const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ target_dir, sub });
        defer gpa.free(full);
        try Io.Dir.cwd().createDirPath(io, full);
    }

    try writeTemplate(gpa, io, target_dir, "SPEC.md",
        \\# {s} Living Specification
        \\- Exposes `/healthz` and `/metrics` (OpenTelemetry / Prometheus).
        \\- Deployed declaratively via `gitops/deployment.yaml` and `infra/main.tf`.
        \\- Verified by external black-box suite `holdout/verify.sh`.
        \\
    , .{service_name});

    try writeTemplate(gpa, io, target_dir, "gitops/deployment.yaml",
        \\apiVersion: apps/v1
        \\kind: Deployment
        \\metadata:
        \\  name: {s}
        \\spec:
        \\  replicas: 2
        \\  template:
        \\    spec:
        \\      containers:
        \\        - name: {s}
        \\          env:
        \\            - name: OTEL_SERVICE_NAME
        \\              value: "{s}"
        \\          livenessProbe:
        \\            httpGet:
        \\              path: /healthz
        \\              port: 8080
        \\
    , .{ service_name, service_name, service_name });

    try writeTemplate(gpa, io, target_dir, "infra/main.tf",
        \\variable "cloud_provider" {{
        \\  type    = string
        \\  default = "kubernetes"
        \\}}
        \\output "service" {{
        \\  value = "{s}"
        \\}}
        \\
    , .{service_name});

    try writeTemplate(gpa, io, target_dir, "holdout/verify.sh",
        \\#!/bin/sh
        \\set -eu
        \\test -f SPEC.md && test -f gitops/deployment.yaml && test -f infra/main.tf
        \\grep -q "/healthz" gitops/deployment.yaml
        \\grep -q "OTEL_SERVICE_NAME" gitops/deployment.yaml
        \\echo "holdout passed for {s}"
        \\
    , .{service_name});
}

fn writeTemplate(gpa: Allocator, io: Io, dir: []const u8, rel: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, rel });
    defer gpa.free(path);
    const data = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(data);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn driveToTerminal(l: *ledger_mod.Ledger, tid: []const u8, hooks: blueprint.StepHooks) !void {
    for (0..16) |_| {
        if (!l.findTicket(tid).?.stage.isRunnable()) break;
        _ = try blueprint.tickTicket(l, tid, hooks);
    }
}

pub fn runSelfBootstrap(l: *ledger_mod.Ledger, out: *Io.Writer) !BootstrapSummary {
    const adr_dir = try std.fmt.allocPrint(l.gpa, "{s}/bootstrap-adrs", .{l.state_dir});
    defer l.gpa.free(adr_dir);
    const venture_dir = try std.fmt.allocPrint(l.gpa, "{s}/ventures/v1-demo", .{l.state_dir});
    defer l.gpa.free(venture_dir);

    try out.print("=== Meta-Factory Self-Bootstrap (Factory of Factories) ===\n", .{});
    try phaseRegisterProjects(l, venture_dir, out);
    const iter_tid = try phaseVerifyRetryAndResearch(l, adr_dir, out);
    const inc_id = try phaseVerifyOpsAndRollback(l, adr_dir, out);
    const gate_id = try phaseVerifyNonBlockingGate(l, adr_dir, out);

    try out.print("[5/5] Self-Bootstrap COMPLETE: projects={d} tickets={d} research={d} knowledge={d} releases={d}\n", .{
        l.projects.items.len, l.tickets.items.len, l.research.items.len, l.knowledge.items.len, l.releases.items.len,
    });
    return .{
        .meta_project_id = "META",
        .venture_project_id = "V1",
        .bootstrap_ticket_id = iter_tid,
        .incident_id = inc_id,
        .human_gate_id = gate_id,
        .research_records = l.research.items.len,
        .knowledge_entries = l.knowledge.items.len,
        .releases_recorded = l.releases.items.len,
        .all_invariants_passed = true,
    };
}

fn phaseRegisterProjects(l: *ledger_mod.Ledger, venture_dir: []const u8, out: *Io.Writer) !void {
    _ = try l.registerProject(.{
        .id = "META",
        .name = "Meta-Factory Control Plane",
        .repo_path = ".",
        .verify_cmd = "test -f SPEC.md && test -f INVARIANTS.md",
        .holdout_cmd = "test -f build.zig && test -f src/engine/blueprint.zig",
        .gitops_deploy_cmd = "echo '[gitops] reconciled META'",
        .gitops_rollback_cmd = "echo '[gitops] rolled back META'",
    });
    try spawnPavedRoadService(l.gpa, l.io, venture_dir, "opc-venture-1");
    _ = try l.registerProject(.{
        .id = "V1",
        .name = "OPC Child Venture #1",
        .repo_path = venture_dir,
        .budget_cents = 1000,
        .verify_cmd = "test -f SPEC.md && test -f infra/main.tf",
        .holdout_cmd = "sh holdout/verify.sh",
        .gitops_deploy_cmd = "echo '[gitops] reconciled V1'",
        .gitops_rollback_cmd = "echo '[gitops] rolled back V1'",
    });
    try out.print("[1/5] Registered self (META) and spawned Paved-Road child venture (V1 at {s})\n", .{venture_dir});
}

fn phaseVerifyRetryAndResearch(l: *ledger_mod.Ledger, adr_dir: []const u8, out: *Io.Writer) ![]const u8 {
    const t_base_id = (try l.createTicket("META", "Baseline v1", "Initial control plane", .bootstrap, 1, 300)).id;
    try driveToTerminal(l, t_base_id, .{ .implement_cmd = "true", .review_cmd = "true", .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v1" });

    const t_iter_id = (try l.createTicket("META", "Self-bootstrap v2 with blocker", "Verify retry breaker -> research", .feature, 1, 400)).id;
    _ = try blueprint.tickTicket(l, t_iter_id, .{ .adr_dir = adr_dir });
    _ = try blueprint.tickTicket(l, t_iter_id, .{ .implement_cmd = "true", .candidate_sha_override = "meta-sha-v2-rc1" });
    _ = try blueprint.tickTicket(l, t_iter_id, .{ .verify_cmd = "false" });
    _ = try blueprint.tickTicket(l, t_iter_id, .{ .implement_cmd = "true", .candidate_sha_override = "meta-sha-v2-rc2" });
    if ((try blueprint.tickTicket(l, t_iter_id, .{ .verify_cmd = "false" })).new_stage != .researching) return error.CircuitBreakerInvariantFailed;
    if ((try blueprint.tickTicket(l, t_iter_id, .{ .research_poc_cmd = "zig version", .adr_dir = adr_dir })).new_stage != .implementing) return error.ResearchUnblockFailed;
    try driveToTerminal(l, t_iter_id, .{ .implement_cmd = "true", .review_cmd = "true", .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v2" });
    try out.print("[2/5] Verified Retry Breaker -> Research-to-Unblock -> Holdout -> Live ({s}, active={s})\n", .{ t_iter_id, l.findProject("META").?.active_sha });
    return t_iter_id;
}

fn phaseVerifyOpsAndRollback(l: *ledger_mod.Ledger, adr_dir: []const u8, out: *Io.Writer) ![]const u8 {
    const a1 = try ops.ingestAlert(l, .{ .project_id = "META", .fingerprint = "otel_p0_spike", .release_sha = "meta-sha-v2", .severity = .p0, .summary = "5xx spike" });
    const a2 = try ops.ingestAlert(l, .{ .project_id = "META", .fingerprint = "otel_p0_spike", .release_sha = "meta-sha-v2", .severity = .p0, .summary = "5xx spike" });
    if (!a1.rolled_back or !a2.deduplicated or a2.occurrences != 2) return error.OpsInvariantFailed;
    if (!std.mem.eql(u8, l.findProject("META").?.active_sha, "meta-sha-v1")) return error.RollbackInvariantFailed;

    try driveToTerminal(l, a1.ticket_id, .{ .implement_cmd = "true", .review_cmd = "true", .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v3" });
    _ = try ops.resolveIncident(l, a1.incident_id, "Patched on meta-sha-v3; regression test locked.");
    try out.print("[3/5] Verified P0 Storm Dedup (x{d}) + Instant Rollback ({s}) + SRE Self-Heal -> active={s}\n", .{ a2.occurrences, a1.rollback_release_id, l.findProject("META").?.active_sha });
    return a1.incident_id;
}

fn phaseVerifyNonBlockingGate(l: *ledger_mod.Ledger, adr_dir: []const u8, out: *Io.Writer) ![]const u8 {
    const t_gated_id = (try l.createTicket("META", "Provision GPU cluster", "Billing approval needed", .feature, 1, 0)).id;
    if ((try blueprint.tickTicket(l, t_gated_id, .{})).new_stage != .waiting_human) return error.BudgetGateInvariantFailed;
    const gate_id = l.gates.items[l.gates.items.len - 1].id;

    const t_v1_id = (try l.createTicket("V1", "Launch Venture #1 MVP", "Ship via GitOps", .feature, 2, 300)).id;
    for (0..16) |_| {
        const next_t = blueprint.pickNextRunnable(l, null) orelse break;
        _ = try blueprint.tickTicket(l, next_t.id, .{ .implement_cmd = "true", .review_cmd = "true", .adr_dir = adr_dir, .candidate_sha_override = "v1-sha-1" });
    }
    if (l.findTicket(t_v1_id).?.stage != .live) return error.NonBlockingScheduleInvariantFailed;
    try out.print("[4/5] Verified Non-Blocking Human Gate ({s}) while V1 shipped to live!\n", .{gate_id});
    return gate_id;
}

test "full self-bootstrap closed loop verifies all invariants" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-bootstrap";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();
    var sink: Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();

    const summary = try runSelfBootstrap(&l, &sink.writer);
    try std.testing.expect(summary.all_invariants_passed);
    try std.testing.expectEqualStrings("meta-sha-v3", l.findProject("META").?.active_sha);
    try std.testing.expectEqualStrings("v1-sha-1", l.findProject("V1").?.active_sha);
}
