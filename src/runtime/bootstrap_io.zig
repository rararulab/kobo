const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const templates = @import("../engine/templates.zig");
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
    state_dir: ?[]const u8,
    project_id: ?[]const u8,
) !templates.QualityPackConfig {
    limits.assert(target_dir.len > 0);
    limits.assert(service_name.len > 0);
    const lint_src = readFileAlloc(gpa, io, "src/tools/lint.zig", 512 * 1024) catch null;
    defer if (lint_src) |s| gpa.free(s);
    const zig_sk = readFileAlloc(gpa, io, ".agents/skills/zig-0-16/SKILL.md", 512 * 1024) catch null;
    defer if (zig_sk) |s| gpa.free(s);
    const tiger_sk = readFileAlloc(gpa, io, ".agents/skills/zig-tiger-style/SKILL.md", 512 * 1024) catch null;
    defer if (tiger_sk) |s| gpa.free(s);

    var bp = try templates.generateProjectBlueprint(gpa, .{ .service_name = service_name, .stack = stack }, .{
        .lint_zig = lint_src,
        .zig_0_16_skill = zig_sk,
        .tiger_style_skill = tiger_sk,
    });
    defer bp.deinit(gpa);

    for (bp.files.items) |f| {
        const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ target_dir, f.rel_path });
        defer gpa.free(full);
        if (std.fs.path.dirname(full)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = f.content });
    }
    if (state_dir) |sd| {
        if (project_id) |pid| {
            const hp = try holdout_io.writeHoldoutScript(gpa, io, sd, pid, "suite", bp.external_holdout_suite);
            gpa.free(hp);
        }
    }
    return bp.config;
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
    _ = try spawnQualityProject(store.gpa, store.io, venture_dir, "opc-venture-1", .zig, store.state_dir, "V1");
    _ = try store.ledger.registerProject(.{
        .id = "V1",
        .name = "OPC Child Venture #1",
        .repo_path = venture_dir,
        .budget_cents = 1000,
        .verify_cmd = "test -f SPEC.md && test -f infra/main.tf && test -f src/tools/lint.zig",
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

fn verifyBootstrapLifecycle(store: *store_mod.Store, adr_dir: []const u8, out: *Io.Writer) !void {
    const t_base = (try store.ledger.createTicket("META", "Baseline v1", "Initial", .bootstrap, 1, 300)).id;
    try driveToTerminal(store, t_base, .{ .implement_cmd = "true", .review_cmd = "true", .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v1" });

    const t_iter = (try store.ledger.createTicket("META", "Self-bootstrap v2", "Verify breaker", .feature, 1, 400)).id;
    _ = try driver.tickTicket(store, t_iter, .{ .adr_dir = adr_dir });
    _ = try driver.tickTicket(store, t_iter, .{ .implement_cmd = "true", .candidate_sha_override = "meta-sha-v2-rc1" });
    _ = try driver.tickTicket(store, t_iter, .{ .verify_cmd = "false" });
    _ = try driver.tickTicket(store, t_iter, .{ .implement_cmd = "true", .candidate_sha_override = "meta-sha-v2-rc2" });
    if ((try driver.tickTicket(store, t_iter, .{ .verify_cmd = "false" })).new_stage != .researching) return error.CircuitBreakerInvariantFailed;
    if ((try driver.tickTicket(store, t_iter, .{ .research_poc_cmd = "zig version", .adr_dir = adr_dir })).new_stage != .implementing) return error.ResearchUnblockFailed;
    try driveToTerminal(store, t_iter, .{ .implement_cmd = "true", .review_cmd = "true", .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v2" });

    const a1 = try driver.ingestAlert(store, .{ .project_id = "META", .fingerprint = "otel_p0_spike", .release_sha = "meta-sha-v2", .severity = .p0, .summary = "5xx spike" });
    const a2 = try driver.ingestAlert(store, .{ .project_id = "META", .fingerprint = "otel_p0_spike", .release_sha = "meta-sha-v2", .severity = .p0, .summary = "5xx spike" });
    if (!a1.rolled_back or !a2.deduplicated or a2.occurrences != 2) return error.OpsInvariantFailed;
    try driveToTerminal(store, a1.ticket_id, .{ .implement_cmd = "true", .review_cmd = "true", .adr_dir = adr_dir, .candidate_sha_override = "meta-sha-v3" });
    _ = try driver.resolveIncident(store, a1.incident_id, "Patched on meta-sha-v3");

    const t_gate = (try store.ledger.createTicket("META", "Provision GPU", "Billing", .feature, 1, 0)).id;
    if ((try driver.tickTicket(store, t_gate, .{})).new_stage != .waiting_human) return error.BudgetGateInvariantFailed;

    const t_v1 = (try store.ledger.createTicket("V1", "Launch V1", "Ship", .feature, 2, 300)).id;
    for (0..16) |_| {
        const next_t = blueprint.pickNextRunnable(&store.ledger, null) orelse break;
        _ = try driver.tickTicket(store, next_t.id, .{ .implement_cmd = "true", .review_cmd = "true", .adr_dir = adr_dir, .candidate_sha_override = "v1-sha-1" });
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

test "runtime bootstrap_io runs self-bootstrap and materializes Zig Quality Pack passing zig build check" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-lifecycle";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    var store = try store_mod.Store.init(gpa, io, ".factory/test-lifecycle/state");
    defer store.deinit();
    var sink: Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    try runSelfBootstrap(&store, &sink.writer);
    try std.testing.expectEqualStrings("meta-sha-v3", store.ledger.findProject("META").?.active_sha);
    try std.testing.expectEqualStrings("v1-sha-1", store.ledger.findProject("V1").?.active_sha);

    const check_res = try std.process.run(gpa, io, .{
        .argv = &.{ "zig", "build", "check" },
        .cwd = .{ .path = ".factory/test-lifecycle/state/ventures/v1-demo" },
    });
    defer gpa.free(check_res.stdout);
    defer gpa.free(check_res.stderr);
    const ok = switch (check_res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    try std.testing.expect(ok);
}
