const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const daemon_io = @import("daemon_io.zig");
const runner = @import("runner.zig");

/// Imperative I/O Shell for A/B Binary Canary Self-Upgrade (`kobo.next -> kobo.live`,
/// preserving `kobo.prev`, restarting `com.rararulab.kobo-api` on macOS with `/healthz` rollback,
/// and persisting fail-closed `self_upgrade.state.json`).
pub const UpgradeOptions = struct {
    repo_path: []const u8 = ".",
    state_dir: []const u8 = ".factory",
    build_cmd: []const u8 = "zig build",
    built_binary_rel: []const u8 = "zig-out/bin/kobo",
    canary_cmd: []const u8 = "./holdout/verify.sh",
    candidate_sha: []const u8 = "",
    api_daemon: daemon_io.ApiDaemonConfig = .{},
};

pub const UpgradeOutcome = struct {
    promoted: bool,
    rolled_back: bool,
    frozen: bool,
    consecutive_failures: u32,
    api_daemon_status: daemon_io.RestartStatus = .not_installed,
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

pub fn loadUpgradeState(gpa: Allocator, io: Io, state_dir: []const u8) !OwnedUpgradeState {
    limits.assert(state_dir.len > 0);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const path = try std.fmt.allocPrint(gpa, "{s}/self_upgrade.state.json", .{state_dir});
    defer gpa.free(path);
    const raw = readFileAlloc(gpa, io, path, 64 * 1024) catch |err| switch (err) {
        error.FileNotFound => return .{ .state = .{}, .arena = arena },
        else => return err,
    };
    defer gpa.free(raw);
    return .{
        .state = self_upgrade.parseStateFailClosed(arena.allocator(), raw),
        .arena = arena,
    };
}

pub fn saveUpgradeState(
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    st: self_upgrade.UpgradeState,
) !void {
    limits.assert(state_dir.len > 0);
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
    limits.assert(state_dir.len > 0);
    var owned = try loadUpgradeState(gpa, io, state_dir);
    defer owned.deinit();
    var m = self_upgrade.SelfUpgradeMachine.fromState(owned.state);
    _ = m.step(.unfreeze);
    const next_state = m.toState(owned.state.last_good_sha, owned.state.last_attempt_sha);
    try saveUpgradeState(gpa, io, state_dir, next_state);
}

const FailParams = struct {
    opts: UpgradeOptions,
    last_good_sha: []const u8,
    live_path: []u8,
    prev_path: []u8,
    next_path: []const u8,
    rolled_back: bool = true,
    api_daemon_status: daemon_io.RestartStatus = .not_installed,
    note: []const u8,
};

pub fn runSelfUpgrade(gpa: Allocator, io: Io, opts: UpgradeOptions) !UpgradeOutcome {
    limits.assert(opts.repo_path.len > 0);
    limits.assert(opts.state_dir.len > 0);
    var owned = try loadUpgradeState(gpa, io, opts.state_dir);
    defer owned.deinit();
    var m = self_upgrade.SelfUpgradeMachine.fromState(owned.state);

    const bin_dir = try resolveAbsPath(gpa, io, opts.state_dir, "bin");
    defer gpa.free(bin_dir);

    const live_path = try std.fmt.allocPrint(gpa, "{s}/kobo.live", .{bin_dir});
    errdefer gpa.free(live_path);
    const prev_path = try std.fmt.allocPrint(gpa, "{s}/kobo.prev", .{bin_dir});
    errdefer gpa.free(prev_path);
    const next_path = try std.fmt.allocPrint(gpa, "{s}/kobo.next", .{bin_dir});
    defer gpa.free(next_path);

    if (daemon_io.validateConfig(opts.api_daemon)) |bad_status| {
        return makeUpgradeOutcome(gpa, false, false, m, bad_status, live_path, prev_path, "Invalid API daemon config; aborted upgrade and preserved kobo.live");
    }
    if (m.step(.begin) == .emit_freeze_alert) {
        return makeUpgradeOutcome(gpa, false, false, m, .not_installed, live_path, prev_path, "Self-evolution frozen; run 'kobo self-upgrade --unfreeze' after review");
    }

    try Io.Dir.cwd().createDirPath(io, bin_dir);
    errdefer Io.Dir.cwd().deleteFile(io, next_path) catch {};

    if (!try stageCandidateBinary(gpa, io, opts, next_path)) {
        _ = m.step(.build_fail);
        return recordUpgradeFailure(gpa, io, &m, .{ .opts = opts, .last_good_sha = owned.state.last_good_sha, .live_path = live_path, .prev_path = prev_path, .next_path = next_path, .note = "Candidate build/stage failed; live binary untouched" });
    }
    limits.assert(m.step(.build_ok) == .run_canary);

    if (!try runCanaryCheck(gpa, io, opts, next_path)) {
        _ = m.step(.canary_fail);
        return recordUpgradeFailure(gpa, io, &m, .{ .opts = opts, .last_good_sha = owned.state.last_good_sha, .live_path = live_path, .prev_path = prev_path, .next_path = next_path, .note = "Canary holdout failed on kobo.next; preserved kobo.live/kobo.prev" });
    }

    return promoteAndVerifyLive(gpa, io, opts, &m, owned.state.last_good_sha, live_path, prev_path, next_path);
}

fn promoteAndVerifyLive(
    gpa: Allocator,
    io: Io,
    opts: UpgradeOptions,
    m: *self_upgrade.SelfUpgradeMachine,
    last_good_sha: []const u8,
    live_path: []u8,
    prev_path: []u8,
    next_path: []const u8,
) !UpgradeOutcome {
    limits.assert(daemon_io.validateConfig(opts.api_daemon) == null);
    const had_prev_live = try pathExistsStrict(io, live_path);
    if (had_prev_live and !snapshotExecutableAtomic(gpa, io, live_path, prev_path)) {
        _ = m.step(.canary_fail);
        return recordUpgradeFailure(gpa, io, m, .{
            .opts = opts,
            .last_good_sha = last_good_sha,
            .live_path = live_path,
            .prev_path = prev_path,
            .next_path = next_path,
            .note = "Failed to snapshot kobo.live -> kobo.prev; aborted swap",
        });
    }
    try Io.Dir.cwd().rename(next_path, Io.Dir.cwd(), live_path, io);

    const status = daemon_io.restartAndVerify(gpa, io, opts.api_daemon);
    switch (status) {
        .not_installed, .restarted_healthy => {
            limits.assert(m.step(.canary_ok) == .promote_atomic);
            const good_sha = if (opts.candidate_sha.len > 0) opts.candidate_sha else last_good_sha;
            try saveUpgradeState(gpa, io, opts.state_dir, m.toState(good_sha, opts.candidate_sha));
            return makeUpgradeOutcome(gpa, true, false, m.*, status, live_path, prev_path, daemon_io.formatPromoteNote(status));
        },
        .restart_failed, .healthcheck_failed => {
            const restored = rollbackLiveBinary(gpa, io, had_prev_live, prev_path, live_path, next_path);
            const restarted = if (restored and had_prev_live)
                daemon_io.restartBestEffort(gpa, io, opts.api_daemon)
            else
                false;
            _ = m.step(.healthcheck_fail);
            return recordUpgradeFailure(gpa, io, m, .{
                .opts = opts,
                .last_good_sha = last_good_sha,
                .live_path = live_path,
                .prev_path = prev_path,
                .next_path = next_path,
                .rolled_back = restored,
                .api_daemon_status = status,
                .note = daemon_io.formatRollbackNote(status, restored, restarted),
            });
        },
    }
}

fn rollbackLiveBinary(
    gpa: Allocator,
    io: Io,
    had_prev_live: bool,
    prev_path: []const u8,
    live_path: []const u8,
    stage_path: []const u8,
) bool {
    if (!had_prev_live) {
        Io.Dir.cwd().deleteFile(io, live_path) catch return false;
        return true;
    }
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

fn pathExistsStrict(io: Io, path: []const u8) !bool {
    Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn stageCandidateBinary(gpa: Allocator, io: Io, opts: UpgradeOptions, next_path: []const u8) !bool {
    var build_out = try runner.runShell(gpa, io, opts.repo_path, opts.build_cmd, opts.state_dir, "self-upgrade-build");
    defer build_out.deinit(gpa);
    const built_bin = try resolveAbsPath(gpa, io, opts.repo_path, opts.built_binary_rel);
    defer gpa.free(built_bin);
    return build_out.passed and copyExecutable(gpa, io, built_bin, next_path);
}

fn runCanaryCheck(gpa: Allocator, io: Io, opts: UpgradeOptions, next_path: []const u8) !bool {
    const env = [_]runner.EnvKV{
        .{ .key = "FACTORY_BIN", .value = next_path },
        .{ .key = "KOBO_BIN", .value = next_path },
    };
    var canary = try runner.runArgv(gpa, io, &.{ "/bin/sh", "-c", opts.canary_cmd }, opts.repo_path, opts.state_dir, "self-upgrade-canary", opts.canary_cmd, &env);
    defer canary.deinit(gpa);
    return canary.passed;
}

fn recordUpgradeFailure(
    gpa: Allocator,
    io: Io,
    m: *const self_upgrade.SelfUpgradeMachine,
    p: FailParams,
) !UpgradeOutcome {
    Io.Dir.cwd().deleteFile(io, p.next_path) catch {};
    const st = m.toState(p.last_good_sha, p.opts.candidate_sha);
    try saveUpgradeState(gpa, io, p.opts.state_dir, st);
    return makeUpgradeOutcome(gpa, false, p.rolled_back, m.*, p.api_daemon_status, p.live_path, p.prev_path, p.note);
}

fn makeUpgradeOutcome(
    gpa: Allocator,
    promoted: bool,
    rolled_back: bool,
    m: self_upgrade.SelfUpgradeMachine,
    api_daemon_status: daemon_io.RestartStatus,
    live: []u8,
    prev: []u8,
    note: []const u8,
) !UpgradeOutcome {
    return .{
        .promoted = promoted,
        .rolled_back = rolled_back,
        .frozen = m.frozen,
        .consecutive_failures = m.consecutive_failures,
        .api_daemon_status = api_daemon_status,
        .live_binary_path = live,
        .prev_binary_path = prev,
        .note = try gpa.dupe(u8, note),
    };
}

fn snapshotExecutableAtomic(gpa: Allocator, io: Io, src: []const u8, dst: []const u8) bool {
    const tmp_path = std.fmt.allocPrint(gpa, "{s}.tmp", .{dst}) catch return false;
    defer gpa.free(tmp_path);
    if (!copyExecutable(gpa, io, src, tmp_path)) {
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        return false;
    }
    Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), dst, io) catch {
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        return false;
    };
    return true;
}

fn runProcOk(gpa: Allocator, io: Io, argv: []const []const u8) bool {
    limits.assert(argv.len > 0);
    const res = std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(limits.max_subprocess_output_bytes),
        .stderr_limit = .limited(limits.max_subprocess_output_bytes),
    }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

fn copyExecutable(gpa: Allocator, io: Io, src: []const u8, dst: []const u8) bool {
    limits.assert(src.len > 0);
    limits.assert(dst.len > 0);
    limits.assert(!std.mem.eql(u8, src, dst));
    // Unlink any stale destination first so macOS arm64 never overwrites an existing binary inode in-place.
    Io.Dir.cwd().deleteFile(io, dst) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return false,
    };
    if (!runProcOk(gpa, io, &.{ "/bin/cp", "-f", "--", src, dst })) {
        Io.Dir.cwd().deleteFile(io, dst) catch {};
        return false;
    }
    // Place `--` before the mode operand for POSIX/BSD chmod compatibility on macOS and Linux.
    if (!runProcOk(gpa, io, &.{ "/bin/chmod", "--", "+x", dst })) {
        Io.Dir.cwd().deleteFile(io, dst) catch {};
        return false;
    }
    return true;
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
