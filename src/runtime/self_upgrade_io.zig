const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const runner = @import("runner.zig");

/// Imperative I/O Shell for A/B Binary Canary Self-Upgrade (`kobo.next -> kobo.live`,
/// preserving `kobo.prev` and persisting fail-closed `self_upgrade.state.json`).
/// Split from `src/runtime/lifecycle.zig` so self-upgrade evolution does not collide
/// with unrelated audit/bootstrap changes against the 600-line `arch-lint` gate.
pub const UpgradeOptions = struct {
    repo_path: []const u8 = ".",
    state_dir: []const u8 = ".factory",
    log: *@import("run_log.zig").RunLog,
    build_cmd: []const u8 = "zig build",
    built_binary_rel: []const u8 = "zig-out/bin/kobo",
    canary_cmd: []const u8 = "./holdout/verify.sh",
    candidate_sha: []const u8 = "",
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
    // SHA dedup: HEAD already promoted and kobo.live present -> skip the rebuild + canary every cycle.
    if (opts.candidate_sha.len > 0 and std.mem.eql(u8, opts.candidate_sha, owned.state.last_good_sha)) {
        if (Io.Dir.cwd().access(io, live_path, .{})) |_| {
            return makeUpgradeOutcome(gpa, false, false, m, live_path, prev_path, "kobo.live already built from HEAD; skipped rebuild");
        } else |_| {}
    }

    if (!try stageCandidateBinary(gpa, io, opts, next_path)) {
        _ = m.step(.build_fail);
        return recordUpgradeFailure(gpa, io, &m, .{
            .opts = opts,
            .last_good_sha = owned.state.last_good_sha,
            .live_path = live_path,
            .prev_path = prev_path,
            .next_path = next_path,
            .note = "Candidate build/stage failed; live binary untouched",
        });
    }
    limits.assert(m.step(.build_ok) == .run_canary);

    if (!try runCanaryCheck(gpa, io, opts, next_path)) {
        _ = m.step(.canary_fail);
        return recordUpgradeFailure(gpa, io, &m, .{
            .opts = opts,
            .last_good_sha = owned.state.last_good_sha,
            .live_path = live_path,
            .prev_path = prev_path,
            .next_path = next_path,
            .note = "Canary holdout failed on kobo.next; preserved kobo.live/kobo.prev",
        });
    }

    limits.assert(m.step(.canary_ok) == .promote_atomic);
    return promoteBinaryAtomic(gpa, io, opts, &m, owned.state.last_good_sha, live_path, prev_path, next_path);
}

fn promoteBinaryAtomic(
    gpa: Allocator,
    io: Io,
    opts: UpgradeOptions,
    m: *const self_upgrade.SelfUpgradeMachine,
    last_good_sha: []const u8,
    live_path: []u8,
    prev_path: []u8,
    next_path: []const u8,
) !UpgradeOutcome {
    if (Io.Dir.cwd().access(io, live_path, .{})) |_| {
        _ = copyExecutable(gpa, io, live_path, prev_path);
    } else |_| {}
    try Io.Dir.cwd().rename(next_path, Io.Dir.cwd(), live_path, io);
    const good_sha = if (opts.candidate_sha.len > 0) opts.candidate_sha else last_good_sha;
    try saveUpgradeState(gpa, io, opts.state_dir, m.toState(good_sha, opts.candidate_sha));
    return makeUpgradeOutcome(gpa, true, false, m.*, live_path, prev_path, "Canary passed; atomically promoted kobo.next -> kobo.live");
}

fn stageCandidateBinary(gpa: Allocator, io: Io, opts: UpgradeOptions, next_path: []const u8) !bool {
    var build_out = try runner.runShell(gpa, io, opts.repo_path, opts.build_cmd, opts.log, "self-upgrade-build");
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
    var canary = try runner.runArgv(gpa, io, &.{ "/bin/sh", "-c", opts.canary_cmd }, opts.repo_path, opts.log, "self-upgrade-canary", opts.canary_cmd, &env);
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
    return makeUpgradeOutcome(gpa, false, true, m.*, p.live_path, p.prev_path, p.note);
}

fn makeUpgradeOutcome(
    gpa: Allocator,
    promoted: bool,
    rolled_back: bool,
    m: self_upgrade.SelfUpgradeMachine,
    live: []u8,
    prev: []u8,
    note: []const u8,
) !UpgradeOutcome {
    return .{
        .promoted = promoted,
        .rolled_back = rolled_back,
        .frozen = m.frozen,
        .consecutive_failures = m.consecutive_failures,
        .live_binary_path = live,
        .prev_binary_path = prev,
        .note = try gpa.dupe(u8, note),
    };
}

fn copyExecutable(gpa: Allocator, io: Io, src: []const u8, dst: []const u8) bool {
    limits.assert(src.len > 0);
    limits.assert(dst.len > 0);
    const res = std.process.run(gpa, io, .{ .argv = &.{ "/bin/cp", "-f", "--", src, dst } }) catch {
        return false;
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return false;
    // Place `--` before the mode operand for POSIX/BSD chmod compatibility on macOS and Linux.
    const ch = std.process.run(gpa, io, .{ .argv = &.{ "/bin/chmod", "--", "+x", dst } }) catch {
        return false;
    };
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

test "self_upgrade_io promotes canary, preserves kobo.prev, rolls back on failure, and unfreezes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade-io";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    const state_dir = base ++ "/state";
    const bin_dir = state_dir ++ "/bin";
    const repo_dir = base ++ "/repo";
    try Io.Dir.cwd().createDirPath(io, bin_dir);
    try Io.Dir.cwd().createDirPath(io, repo_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = bin_dir ++ "/kobo.live", .data = "#!/bin/sh\necho v1\n" });
    try saveUpgradeState(gpa, io, state_dir, .{ .last_good_sha = "sha-v1" });
    var store = try @import("store.zig").Store.init(gpa, io, state_dir);
    defer store.deinit();

    var promoted = try runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .log = store.runs,
        .build_cmd = "printf '#!/bin/sh\\necho v2\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v2",
    });
    defer promoted.deinit(gpa);
    try std.testing.expect(promoted.promoted);
    try std.testing.expect(!promoted.rolled_back);

    const live_data = try readFileAlloc(gpa, io, bin_dir ++ "/kobo.live", 1024);
    defer gpa.free(live_data);
    try std.testing.expect(std.mem.indexOf(u8, live_data, "echo v2") != null);

    const prev_data = try readFileAlloc(gpa, io, bin_dir ++ "/kobo.prev", 1024);
    defer gpa.free(prev_data);
    try std.testing.expect(std.mem.indexOf(u8, prev_data, "echo v1") != null);

    var failed = try runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .log = store.runs,
        .build_cmd = "printf '#!/bin/sh\\necho v3\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "false",
        .candidate_sha = "sha-v3",
    });
    defer failed.deinit(gpa);
    try std.testing.expect(!failed.promoted);
    try std.testing.expect(failed.rolled_back);
    try std.testing.expectEqual(@as(u32, 1), failed.consecutive_failures);

    try saveUpgradeState(gpa, io, state_dir, .{ .frozen = true, .consecutive_failures = 3, .last_good_sha = "sha-v2" });
    try unfreezeUpgradeState(gpa, io, state_dir);
    var loaded = try loadUpgradeState(gpa, io, state_dir);
    defer loaded.deinit();
    try std.testing.expect(!loaded.state.frozen);
    try std.testing.expectEqual(@as(u32, 0), loaded.state.consecutive_failures);
    try std.testing.expectEqualStrings("sha-v2", loaded.state.last_good_sha);

    // SHA dedup: re-running on the already-promoted SHA must not rebuild (build_cmd would fail here).
    var same = try runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .log = store.runs,
        .build_cmd = "false",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "false",
        .candidate_sha = "sha-v2",
    });
    defer same.deinit(gpa);
    try std.testing.expect(!same.promoted);
    try std.testing.expect(!same.rolled_back);
    try std.testing.expectEqual(@as(u32, 0), same.consecutive_failures);

    // Fail-closed invariant: corrupt upgrade state JSON freezes self-upgrade instead of resetting.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = state_dir ++ "/self_upgrade.state.json", .data = "{corrupt" });
    var corrupt = try loadUpgradeState(gpa, io, state_dir);
    defer corrupt.deinit();
    try std.testing.expect(corrupt.state.frozen);
}
