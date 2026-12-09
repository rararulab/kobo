const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const templates = @import("../engine/venture/templates.zig");
const blueprint = @import("../engine/blueprint.zig");
const store_mod = @import("store.zig");
const holdout_io = @import("holdout_io.zig");
const driver = @import("driver.zig");

/// Imperative I/O Shell for Paved-Road Quality Pack Materialization and Self-Bootstrap verification.
/// Split from `src/runtime/lifecycle.zig` to keep each runtime service focused and well under the
/// 600-line `arch-lint` file limit.
pub fn spawnQualityProject(
    gpa: Allocator,
    io: Io,
    target_dir: []const u8,
    service_name: []const u8,
    stack: templates.Stack,
    store: *store_mod.Store,
    project_id: []const u8,
) !templates.QualityPackConfig {
    limits.assert(target_dir.len > 0);
    limits.assert(service_name.len > 0);
    const assets = readHostAssets(gpa, io);
    defer freeHostAssets(gpa, assets);
    var bp = try templates.generateProjectBlueprint(gpa, .{ .service_name = service_name, .stack = stack }, assets);
    defer bp.deinit(gpa);

    for (bp.files.items) |f| {
        const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ target_dir, f.rel_path });
        defer gpa.free(full);
        if (std.fs.path.dirname(full)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = f.content });
    }
    gpa.free(try holdout_io.lockHoldout(store, project_id, "suite", bp.external_holdout_suite));
    return bp.config;
}

/// Kobo's own arch-lint and Zig skills, handed to every project it spawns or adopts (cwd = Kobo's
/// checkout). Missing files fall back to the template's stubs.
pub fn readHostAssets(gpa: Allocator, io: Io) templates.HostAssets {
    return .{
        .lint_zig = readFileAlloc(gpa, io, "src/tools/lint.zig", 512 * 1024) catch null,
        .zig_0_16_skill = readFileAlloc(gpa, io, ".agents/skills/zig-0-16/SKILL.md", 512 * 1024) catch null,
        .tiger_style_skill = readFileAlloc(gpa, io, ".agents/skills/zig-tiger-style/SKILL.md", 512 * 1024) catch null,
    };
}

pub fn freeHostAssets(gpa: Allocator, a: templates.HostAssets) void {
    inline for (.{ a.lint_zig, a.zig_0_16_skill, a.tiger_style_skill }) |f| if (f) |s| gpa.free(s);
}

pub fn runSelfBootstrap(store: *store_mod.Store, out: *Io.Writer) !void {
    const adr_dir = try std.fmt.allocPrint(store.gpa, "{s}/bootstrap-adrs", .{store.state_dir});
    defer store.gpa.free(adr_dir);
    const venture_dir = try std.fmt.allocPrint(store.gpa, "{s}/ventures/v1-demo", .{store.state_dir});
    defer store.gpa.free(venture_dir);

    try out.print("=== Kobo Self-Bootstrap (Factory of Factories) ===\n", .{});
    _ = try store.ledger.registerProject(.{
        .id = "META",
        .name = "Kobo Control Plane",
        .repo_path = ".",
        .verify_cmd = "test -f SPEC.md && test -f INVARIANTS.md",
        .holdout_cmd = "test -f build.zig && test -f src/engine/blueprint.zig",
        .gitops_deploy_cmd = "echo '[gitops] reconciled META'",
        .gitops_rollback_cmd = "echo '[gitops] rolled back META'",
    });
    _ = try spawnQualityProject(store.gpa, store.io, venture_dir, "opc-venture-1", .zig, store, "V1");
    _ = try store.ledger.registerProject(.{
        .id = "V1",
        .name = "OPC Child Venture #1",
        .repo_path = venture_dir,
        .budget_cents = 1000,
        .verify_cmd = "test -f SPEC.md && test -f Dockerfile && test -f src/tools/lint.zig",
        .holdout_cmd = "sh holdout/verify.sh",
        .gitops_deploy_cmd = "echo '[gitops] reconciled V1'",
        .gitops_rollback_cmd = "echo '[gitops] rolled back V1'",
    });
    try store.save();

    try verifyBootstrapLifecycle(store, adr_dir, out);
    try out.print("[5/5] Self-Bootstrap COMPLETE: projects={d} tickets={d} research={d} knowledge={d} releases={d}\n", .{
        store.ledger.projects.items.len,
        store.ledger.tickets.items.len,
        store.ledger.research.items.len,
        store.ledger.knowledge.items.len,
        store.ledger.releases.items.len,
    });
}

/// A stand-in reviewer: review passes only on an explicit verdict line, never on exit code.
const approve_cmd = "echo 'KOBO_VERDICT: APPROVE'";

fn verifyBootstrapLifecycle(store: *store_mod.Store, adr_dir: []const u8, out: *Io.Writer) !void {
    const t_base = (try store.ledger.createTicket("META", "Baseline v1", "Initial", .bootstrap, 1, 300)).id;
    try driveToTerminal(store, t_base, .{ .implement_cmd = "true", .review_cmd = approve_cmd, .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v1" });

    const t_iter = (try store.ledger.createTicket("META", "Self-bootstrap v2", "Verify breaker", .feature, 1, 400)).id;
    _ = try driver.tickTicket(store, t_iter, .{ .adr_dir = adr_dir });
    _ = try driver.tickTicket(store, t_iter, .{ .implement_cmd = "true", .candidate_sha_override = "meta-sha-v2-rc1" });
    _ = try driver.tickTicket(store, t_iter, .{ .verify_cmd = "false" });
    _ = try driver.tickTicket(store, t_iter, .{ .implement_cmd = "true", .candidate_sha_override = "meta-sha-v2-rc2" });
    if ((try driver.tickTicket(store, t_iter, .{ .verify_cmd = "false" })).new_stage != .researching) return error.CircuitBreakerInvariantFailed;
    if ((try driver.tickTicket(store, t_iter, .{ .research_poc_cmd = "zig version >/dev/null && echo 'KOBO_RESEARCH: RESOLVED zig toolchain verified'", .adr_dir = adr_dir })).new_stage != .implementing) return error.ResearchUnblockFailed;
    try driveToTerminal(store, t_iter, .{ .implement_cmd = "true", .review_cmd = approve_cmd, .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v2" });

    const a1 = try driver.ingestAlert(store, .{ .project_id = "META", .fingerprint = "otel_p0_spike", .release_sha = "meta-sha-v2", .severity = .p0, .summary = "5xx spike" });
    const a2 = try driver.ingestAlert(store, .{ .project_id = "META", .fingerprint = "otel_p0_spike", .release_sha = "meta-sha-v2", .severity = .p0, .summary = "5xx spike" });
    if (!a1.rolled_back or !a2.deduplicated or a2.occurrences != 2) return error.OpsInvariantFailed;
    try driveToTerminal(store, a1.ticket_id, .{ .implement_cmd = "true", .review_cmd = approve_cmd, .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v3" });
    _ = try driver.resolveIncident(store, a1.incident_id, "Patched on meta-sha-v3");

    const t_gate = (try store.ledger.createTicket("META", "Provision GPU", "Billing", .feature, 1, 0)).id;
    if ((try driver.tickTicket(store, t_gate, .{})).new_stage != .waiting_human) return error.BudgetGateInvariantFailed;

    const t_v1 = (try store.ledger.createTicket("V1", "Launch V1", "Ship", .feature, 2, 300)).id;
    for (0..16) |_| {
        const next_t = blueprint.pickNextRunnable(&store.ledger, null) orelse break;
        _ = try driver.tickTicket(store, next_t.id, .{ .implement_cmd = "true", .review_cmd = approve_cmd, .adr_dir = adr_dir, .candidate_sha_override = "v1-sha-1" });
    }
    if (store.ledger.findTicket(t_v1).?.stage != .live) return error.NonBlockingScheduleInvariantFailed;
    try out.print("[4/5] Verified Breaker, P0 Rollback, Non-Blocking Gate & V1 Live\n", .{});
}

fn driveToTerminal(store: *store_mod.Store, tid: []const u8, hooks: driver.StepHooks) !void {
    for (0..16) |_| {
        if (!store.ledger.findTicket(tid).?.stage.isRunnable()) break;
        _ = try driver.tickTicket(store, tid, hooks);
    }
}

fn readFileAlloc(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size: usize = @intCast(@min(stat.size, max_bytes));
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    return buf[0..n];
}

test "runtime bootstrap_io materializes Zig Quality Pack and external holdout suite" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-bootstrap-io";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    const target_dir = base ++ "/svc";
    const state_dir = base ++ "/state";
    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    const cfg = try spawnQualityProject(gpa, io, target_dir, "edge-svc", .zig, &store, "P1");
    try std.testing.expect(cfg.verify_cmd.len > 0);
    try Io.Dir.cwd().access(io, target_dir ++ "/SPEC.md", .{});
    try Io.Dir.cwd().access(io, target_dir ++ "/src/tools/lint.zig", .{});
    const hs = try store.holdoutsLoad(gpa, "P1");
    defer hs.deinit(gpa);
    try std.testing.expect(hs.find("suite.sh") != null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, state_dir ++ "/holdouts", .{}));
}
