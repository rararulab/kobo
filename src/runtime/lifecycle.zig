const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const audit_mod = @import("../engine/audit.zig");
const ci_watch = @import("../engine/ci_watch.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const templates = @import("../engine/templates.zig");
const blueprint = @import("../engine/blueprint.zig");
const store_mod = @import("store.zig");
const runner = @import("runner.zig");
const holdout_io = @import("holdout_io.zig");
const driver = @import("driver.zig");
const daemon_ops = @import("daemon_ops.zig");

/// Imperative I/O Shell for Lifecycle Services:
/// Nightly Audit, GitHub Actions CI Sync, A/B Binary Canary Self-Upgrade,
/// Paved-Road Quality Pack Materialization, and Self-Bootstrap verification.
pub const AuditReport = struct {
    total_events: u32,
    graduation_candidates: u32,
    patterns: [6]audit_mod.PatternCount,
    report_path: []u8,

    pub fn deinit(self: *AuditReport, gpa: Allocator) void {
        gpa.free(self.report_path);
    }
};

pub const UpgradeOptions = struct {
    repo_path: []const u8 = ".",
    state_dir: []const u8 = ".factory",
    build_cmd: []const u8 = "zig build",
    built_binary_rel: []const u8 = "zig-out/bin/kobo",
    canary_cmd: []const u8 = "./holdout/verify.sh",
    candidate_sha: []const u8 = "",
    api_daemon: daemon_ops.ApiDaemonConfig = .{},
};

pub const UpgradeOutcome = struct {
    promoted: bool,
    rolled_back: bool,
    frozen: bool,
    consecutive_failures: u32,
    live_binary_path: []u8,
    prev_binary_path: []u8,
    note: []u8,

    pub fn deinit(self: *UpgradeOutcome, gpa: Allocator) void {
        gpa.free(self.live_binary_path);
        gpa.free(self.prev_binary_path);
        gpa.free(self.note);
    }
};

pub const OwnedUpgradeState = struct {
    state: self_upgrade.UpgradeState,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *OwnedUpgradeState) void {
        self.arena.deinit();
    }
};

pub fn runNightlyAudit(store: *store_mod.Store) !AuditReport {
    var machine: audit_mod.AuditMachine = .{};
    const events_path = try std.fmt.allocPrint(store.gpa, "{s}/ledger.events.jsonl", .{store.state_dir});
    defer store.gpa.free(events_path);

    if (readFileAlloc(store.gpa, store.io, events_path, limits.max_subprocess_output_bytes)) |raw| {
        defer store.gpa.free(raw);
        machine.ingestJsonl(raw);
    } else |_| {}

    const audits_dir = try std.fmt.allocPrint(store.gpa, "{s}/audits", .{store.state_dir});
    defer store.gpa.free(audits_dir);
    try Io.Dir.cwd().createDirPath(store.io, audits_dir);

    const path = try std.fmt.allocPrint(store.gpa, "{s}/audit-{d}.md", .{ audits_dir, store.ledger.next_seq });
    errdefer store.gpa.free(path);
    const md = try machine.renderMarkdownAlloc(store.gpa);
    defer store.gpa.free(md);
    try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = path, .data = md });

    try store.ledger.appendEvent("audit.nightly_completed", "audit-engine", "META", "AUDIT", path);
    try store.save();
    return .{ .total_events = machine.total_events, .graduation_candidates = machine.graduationCandidates(), .patterns = machine.patterns, .report_path = path };
}

pub fn syncGitHubCi(store: *store_mod.Store, project_id: []const u8, repo_slug: ?[]const u8, override_json: ?[]const u8) !ci_watch.CiSyncSummary {
    const raw_json = if (override_json) |raw| try store.gpa.dupe(u8, raw) else try fetchGhRuns(store.gpa, store.io, repo_slug);
    defer store.gpa.free(raw_json);
    const sum = try ci_watch.applyCiRunsJson(&store.ledger, project_id, raw_json);
    try store.save();
    return sum;
}

fn fetchGhRuns(gpa: Allocator, io: Io, repo_slug: ?[]const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "gh", "run", "list", "--limit", "5", "--json", "databaseId,workflowName,headSha,headBranch,conclusion,url" });
    if (repo_slug) |slug| if (slug.len > 0) try argv.appendSlice(gpa, &.{ "-R", slug });

    const res = try std.process.run(gpa, io, .{ .argv = argv.items });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return error.GhCliFailed;
    return res.stdout;
}

pub fn loadUpgradeState(gpa: Allocator, io: Io, state_dir: []const u8) !OwnedUpgradeState {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const path = try std.fmt.allocPrint(gpa, "{s}/self_upgrade.state.json", .{state_dir});
    defer gpa.free(path);
    const raw = readFileAlloc(gpa, io, path, 64 * 1024) catch return .{ .state = .{}, .arena = arena };
    defer gpa.free(raw);
    return .{ .state = self_upgrade.parseStateFailClosed(arena.allocator(), raw), .arena = arena };
}

pub fn saveUpgradeState(gpa: Allocator, io: Io, state_dir: []const u8, st: self_upgrade.UpgradeState) !void {
    try Io.Dir.cwd().createDirPath(io, state_dir);
    const path = try std.fmt.allocPrint(gpa, "{s}/self_upgrade.state.json", .{state_dir});
    defer gpa.free(path);
    const raw = try self_upgrade.serializeStateJsonAlloc(gpa, st);
    defer gpa.free(raw);
    const with_nl = try std.fmt.allocPrint(gpa, "{s}\n", .{raw});
    defer gpa.free(with_nl);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = with_nl });
}

pub fn unfreezeUpgradeState(gpa: Allocator, io: Io, state_dir: []const u8) !void {
    var owned = try loadUpgradeState(gpa, io, state_dir);
    defer owned.deinit();
    var m = self_upgrade.SelfUpgradeMachine.fromState(owned.state);
    _ = m.step(.unfreeze);
    try saveUpgradeState(gpa, io, state_dir, m.toState(owned.state.last_good_sha, owned.state.last_attempt_sha));
}

pub fn runSelfUpgrade(gpa: Allocator, io: Io, opts: UpgradeOptions) !UpgradeOutcome {
    var owned = try loadUpgradeState(gpa, io, opts.state_dir);
    defer owned.deinit();
    var m = self_upgrade.SelfUpgradeMachine.fromState(owned.state);

    const bin_dir = try resolveAbsPath(gpa, io, opts.state_dir, "bin");
    defer gpa.free(bin_dir);
    try Io.Dir.cwd().createDirPath(io, bin_dir);

    const live_path = try std.fmt.allocPrint(gpa, "{s}/kobo.live", .{bin_dir});
    errdefer gpa.free(live_path);
    const prev_path = try std.fmt.allocPrint(gpa, "{s}/kobo.prev", .{bin_dir});
    errdefer gpa.free(prev_path);
    const next_path = try std.fmt.allocPrint(gpa, "{s}/kobo.next", .{bin_dir});
    defer gpa.free(next_path);

    if (m.step(.begin) == .emit_freeze_alert) {
        return makeUpgradeOutcome(gpa, false, false, m, live_path, prev_path, "Self-evolution frozen; run 'kobo self-upgrade --unfreeze' after review");
    }

    var build_out = try runner.runShell(gpa, io, opts.repo_path, opts.build_cmd, opts.state_dir, "self-upgrade-build");
    defer build_out.deinit(gpa);
    const built_bin = try resolveAbsPath(gpa, io, opts.repo_path, opts.built_binary_rel);
    defer gpa.free(built_bin);
    if (!build_out.passed or !copyExecutable(gpa, io, built_bin, next_path)) {
        _ = m.step(.build_fail);
        Io.Dir.cwd().deleteFile(io, next_path) catch {};
        try saveUpgradeState(gpa, io, opts.state_dir, m.toState(owned.state.last_good_sha, opts.candidate_sha));
        return makeUpgradeOutcome(gpa, false, true, m, live_path, prev_path, "Candidate build/stage failed; live binary untouched");
    }
    limits.assert(m.step(.build_ok) == .run_canary);

    const env = [_]runner.EnvKV{ .{ .key = "FACTORY_BIN", .value = next_path }, .{ .key = "KOBO_BIN", .value = next_path } };
    var canary = try runner.runArgv(gpa, io, &.{ "/bin/sh", "-c", opts.canary_cmd }, opts.repo_path, opts.state_dir, "self-upgrade-canary", opts.canary_cmd, &env);
    defer canary.deinit(gpa);
    if (!canary.passed) {
        _ = m.step(.canary_fail);
        Io.Dir.cwd().deleteFile(io, next_path) catch {};
        try saveUpgradeState(gpa, io, opts.state_dir, m.toState(owned.state.last_good_sha, opts.candidate_sha));
        return makeUpgradeOutcome(gpa, false, true, m, live_path, prev_path, "Canary holdout failed on kobo.next; preserved kobo.live/kobo.prev");
    }

    limits.assert(m.step(.canary_ok) == .promote_atomic);
    return promoteAndVerifyDaemon(gpa, io, opts, &m, owned.state.last_good_sha, live_path, prev_path, next_path);
}

const BackupResult = enum { none, backed_up, backup_failed, inspect_failed };

fn backupLiveBinary(gpa: Allocator, io: Io, live_path: []const u8, prev_path: []const u8) BackupResult {
    if (Io.Dir.cwd().access(io, live_path, .{})) |_| {
        const tmp_path = std.fmt.allocPrint(gpa, "{s}.tmp", .{prev_path}) catch return .backup_failed;
        defer gpa.free(tmp_path);
        if (!copyExecutable(gpa, io, live_path, tmp_path)) {
            Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            return .backup_failed;
        }
        Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), prev_path, io) catch {
            Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            return .backup_failed;
        };
        return .backed_up;
    } else |err| switch (err) {
        error.FileNotFound => return .none,
        else => return .inspect_failed,
    }
}

fn promoteAndVerifyDaemon(
    gpa: Allocator,
    io: Io,
    opts: UpgradeOptions,
    m: *self_upgrade.SelfUpgradeMachine,
    last_good_sha: []const u8,
    live_path: []u8,
    prev_path: []u8,
    next_path: []const u8,
) !UpgradeOutcome {
    const backup = backupLiveBinary(gpa, io, live_path, prev_path);
    if (backup == .backup_failed or backup == .inspect_failed) {
        Io.Dir.cwd().deleteFile(io, next_path) catch {};
        _ = m.step(.restart_fail);
        try saveUpgradeState(gpa, io, opts.state_dir, m.toState(last_good_sha, opts.candidate_sha));
        const note = if (backup == .backup_failed)
            "Failed to back up existing kobo.live to kobo.prev; aborted atomic swap"
        else
            "Failed to inspect existing kobo.live; aborted atomic swap";
        return makeUpgradeOutcome(gpa, false, true, m.*, live_path, prev_path, note);
    }
    const had_prev_live = backup == .backed_up;
    Io.Dir.cwd().rename(next_path, Io.Dir.cwd(), live_path, io) catch {
        Io.Dir.cwd().deleteFile(io, next_path) catch {};
        _ = m.step(.restart_fail);
        try saveUpgradeState(gpa, io, opts.state_dir, m.toState(last_good_sha, opts.candidate_sha));
        return makeUpgradeOutcome(
            gpa,
            false,
            true,
            m.*,
            live_path,
            prev_path,
            "Failed to atomically swap kobo.next -> kobo.live; preserved existing kobo.live",
        );
    };

    const restart_res = daemon_ops.restartAndVerify(gpa, io, opts.api_daemon) catch .restart_failed;
    if (restart_res == .restart_failed or restart_res == .healthz_failed) {
        const restored = rollbackLiveBinary(gpa, io, live_path, prev_path, next_path, had_prev_live);
        const rollback_restarted = if (had_prev_live and restored)
            (daemon_ops.kickstartOnly(gpa, io, opts.api_daemon) catch false)
        else
            false;
        _ = m.step(.restart_fail);
        try saveUpgradeState(gpa, io, opts.state_dir, m.toState(last_good_sha, opts.candidate_sha));
        const rb_note = formatRollbackNote(had_prev_live, restored, rollback_restarted);
        return makeUpgradeOutcome(gpa, false, true, m.*, live_path, prev_path, rb_note);
    }

    const good_sha = if (opts.candidate_sha.len > 0) opts.candidate_sha else last_good_sha;
    try saveUpgradeState(gpa, io, opts.state_dir, m.toState(good_sha, opts.candidate_sha));
    const note = if (restart_res == .healthy)
        "Canary passed; atomically promoted kobo.next -> kobo.live and verified com.rararulab.kobo-api /healthz"
    else
        "Canary passed; atomically promoted kobo.next -> kobo.live";
    return makeUpgradeOutcome(gpa, true, false, m.*, live_path, prev_path, note);
}

fn formatRollbackNote(had_prev_live: bool, restored: bool, restarted: bool) []const u8 {
    if (!had_prev_live) {
        if (restored) {
            return "API daemon restart/healthcheck failed after initial swap; removed kobo.live";
        }
        return "API daemon restart/healthcheck failed after initial swap; failed to remove kobo.live";
    }
    if (!restored) {
        return "API daemon restart/healthcheck failed after swap; failed to restore kobo.live from kobo.prev";
    }
    if (restarted) {
        return "API daemon restart/healthcheck failed after swap; rolled back kobo.live and restarted daemon";
    }
    return "API daemon restart/healthcheck failed after swap; rolled back kobo.live (rollback restart failed)";
}

fn rollbackLiveBinary(
    gpa: Allocator,
    io: Io,
    live_path: []const u8,
    prev_path: []const u8,
    stage_path: []const u8,
    had_prev_live: bool,
) bool {
    limits.assert(live_path.len > 0);
    limits.assert(prev_path.len > 0);
    limits.assert(stage_path.len > 0);
    if (had_prev_live) {
        if (!copyExecutable(gpa, io, prev_path, stage_path)) {
            Io.Dir.cwd().deleteFile(io, stage_path) catch {};
            return false;
        }
        Io.Dir.cwd().rename(stage_path, Io.Dir.cwd(), live_path, io) catch {
            Io.Dir.cwd().deleteFile(io, stage_path) catch {};
            return false;
        };
        return true;
    }
    Io.Dir.cwd().deleteFile(io, live_path) catch return false;
    return true;
}

pub fn spawnQualityProject(gpa: Allocator, io: Io, target_dir: []const u8, service_name: []const u8, stack: templates.Stack, state_dir: ?[]const u8, project_id: ?[]const u8) !templates.QualityPackConfig {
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
    if (state_dir) |sd| if (project_id) |pid| {
        const hp = try holdout_io.writeHoldoutScript(gpa, io, sd, pid, "suite", bp.external_holdout_suite);
        gpa.free(hp);
    };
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
        store.ledger.projects.items.len, store.ledger.tickets.items.len, store.ledger.research.items.len, store.ledger.knowledge.items.len, store.ledger.releases.items.len,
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

fn makeUpgradeOutcome(gpa: Allocator, promoted: bool, rolled_back: bool, m: self_upgrade.SelfUpgradeMachine, live: []u8, prev: []u8, note: []const u8) !UpgradeOutcome {
    return .{ .promoted = promoted, .rolled_back = rolled_back, .frozen = m.frozen, .consecutive_failures = m.consecutive_failures, .live_binary_path = live, .prev_binary_path = prev, .note = try gpa.dupe(u8, note) };
}

fn copyExecutable(gpa: Allocator, io: Io, src: []const u8, dst: []const u8) bool {
    limits.assert(src.len > 0);
    limits.assert(dst.len > 0);
    const res = std.process.run(gpa, io, .{ .argv = &.{ "/bin/cp", "-f", "--", src, dst } }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return false;
    // Place `--` before the mode operand for POSIX/BSD chmod compatibility on macOS and Linux.
    const ch = std.process.run(gpa, io, .{ .argv = &.{ "/bin/chmod", "--", "+x", dst } }) catch return false;
    defer gpa.free(ch.stdout);
    defer gpa.free(ch.stderr);
    return switch (ch.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

fn resolveAbsPath(gpa: Allocator, io: Io, base: []const u8, sub: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(base)) return std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, sub });
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    return std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ cwd_abs, base, sub });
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

test "runtime lifecycle runs self-bootstrap and materializes Zig Quality Pack passing zig build check" {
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

    const check_res = try std.process.run(gpa, io, .{ .argv = &.{ "zig", "build", "check" }, .cwd = .{ .path = ".factory/test-lifecycle/state/ventures/v1-demo" } });
    defer gpa.free(check_res.stdout);
    defer gpa.free(check_res.stderr);
    const ok = switch (check_res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    try std.testing.expect(ok);
}

fn runTestUpgrade(gpa: Allocator, io: Io, repo_dir: []const u8, state_dir: []const u8, build_cmd: []const u8, sha: []const u8, api_daemon: daemon_ops.ApiDaemonConfig) !UpgradeOutcome {
    return runSelfUpgrade(gpa, io, .{ .repo_path = repo_dir, .state_dir = state_dir, .build_cmd = build_cmd, .built_binary_rel = "candidate.bin", .canary_cmd = "true", .candidate_sha = sha, .api_daemon = api_daemon });
}

fn expectFileContains(gpa: Allocator, io: Io, path: []const u8, needle: []const u8) !void {
    const data = try readFileAlloc(gpa, io, path, 1024);
    defer gpa.free(data);
    try std.testing.expect(std.mem.indexOf(u8, data, needle) != null);
}

fn expectRestartCount(gpa: Allocator, io: Io, log_path: []const u8, expected: usize) !void {
    const data = try readFileAlloc(gpa, io, log_path, 1024);
    defer gpa.free(data);
    try std.testing.expectEqual(expected, std.mem.count(u8, data, "restart"));
}

test "runSelfUpgrade restarts API daemon on promote and rolls back kobo.live on healthz failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade-daemon";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    const state_dir = base ++ "/state";
    const bin_dir = state_dir ++ "/bin";
    const repo_dir = base ++ "/repo";
    try Io.Dir.cwd().createDirPath(io, bin_dir);
    try Io.Dir.cwd().createDirPath(io, repo_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = bin_dir ++ "/kobo.live", .data = "#!/bin/sh\necho v1\n" });
    try saveUpgradeState(gpa, io, state_dir, .{ .last_good_sha = "sha-v1" });

    // Case 1: Healthcheck succeeds -> promotes v2 and restarts daemon once.
    const ok_log = base ++ "/restarts-ok.log";
    var ok_out = try runTestUpgrade(gpa, io, repo_dir, state_dir, "printf '#!/bin/sh\\necho v2\\n' > candidate.bin", "sha-v2", .{
        .check_installed_cmd = "true",
        .restart_cmd = "echo restart >> " ++ ok_log,
        .healthz_probe_cmd = "true",
        .healthz_timeout_secs = 1,
        .healthz_poll_ms = 10,
    });
    defer ok_out.deinit(gpa);
    try std.testing.expect(ok_out.promoted and !ok_out.rolled_back);
    try expectFileContains(gpa, io, bin_dir ++ "/kobo.live", "echo v2");
    try expectRestartCount(gpa, io, ok_log, 1);

    // Case 2: Healthcheck fails on v3 -> rolls back kobo.live to v2 and restarts daemon twice.
    const rb_log = base ++ "/restarts-rb.log";
    var rb_out = try runTestUpgrade(gpa, io, repo_dir, state_dir, "printf '#!/bin/sh\\necho v3-broken\\n' > candidate.bin", "sha-v3-broken", .{
        .check_installed_cmd = "true",
        .restart_cmd = "echo restart >> " ++ rb_log,
        .healthz_probe_cmd = "false",
        .healthz_timeout_secs = 1,
        .healthz_poll_ms = 50,
    });
    defer rb_out.deinit(gpa);
    try std.testing.expect(!rb_out.promoted and rb_out.rolled_back);
    try std.testing.expectEqual(@as(u32, 1), rb_out.consecutive_failures);
    try expectFileContains(gpa, io, bin_dir ++ "/kobo.live", "echo v2");
    try expectRestartCount(gpa, io, rb_log, 2);

    var st = try loadUpgradeState(gpa, io, state_dir);
    defer st.deinit();
    try std.testing.expectEqualStrings("sha-v2", st.state.last_good_sha);
    try std.testing.expectEqual(@as(u32, 1), st.state.upgrades_rolled_back);
    try std.testing.expectEqual(@as(u32, 1), st.state.upgrades_succeeded);
}

test "runSelfUpgrade handles initial-swap rollback, absent daemon, and kickstart failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade-kickstart";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    const state_dir = base ++ "/state";
    const bin_dir = state_dir ++ "/bin";
    const repo_dir = base ++ "/repo";
    try Io.Dir.cwd().createDirPath(io, bin_dir);
    try Io.Dir.cwd().createDirPath(io, repo_dir);

    // Initial swap with no prior kobo.live: healthz failure removes kobo.live without re-kickstart.
    const init_log = base ++ "/restarts-init.log";
    var init_fail = try runTestUpgrade(gpa, io, repo_dir, state_dir, "printf '#!/bin/sh\\necho v0-bad\\n' > candidate.bin", "sha-v0", .{
        .check_installed_cmd = "true",
        .restart_cmd = "echo restart >> " ++ init_log,
        .healthz_probe_cmd = "false",
        .healthz_timeout_secs = 1,
        .healthz_poll_ms = 50,
    });
    defer init_fail.deinit(gpa);
    try std.testing.expect(!init_fail.promoted and init_fail.rolled_back);
    try std.testing.expect(std.mem.indexOf(u8, init_fail.note, "removed kobo.live") != null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, bin_dir ++ "/kobo.live", .{}));
    try expectRestartCount(gpa, io, init_log, 1);

    var skipped_out = try runTestUpgrade(gpa, io, repo_dir, state_dir, "printf '#!/bin/sh\\necho v1\\n' > candidate.bin", "sha-v1", .{
        .check_installed_cmd = "false",
        .restart_cmd = "false",
        .healthz_probe_cmd = "false",
    });
    defer skipped_out.deinit(gpa);
    try std.testing.expect(skipped_out.promoted and !skipped_out.rolled_back);

    var fail_out = try runTestUpgrade(gpa, io, repo_dir, state_dir, "printf '#!/bin/sh\\necho v2-bad\\n' > candidate.bin", "sha-v2-bad", .{
        .check_installed_cmd = "true",
        .restart_cmd = "false",
        .healthz_probe_cmd = "true",
    });
    defer fail_out.deinit(gpa);
    try std.testing.expect(!fail_out.promoted and fail_out.rolled_back);
    try std.testing.expect(std.mem.indexOf(u8, fail_out.note, "rollback restart failed") != null);
    try expectFileContains(gpa, io, bin_dir ++ "/kobo.live", "echo v1");
}
