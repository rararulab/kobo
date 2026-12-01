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
    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{ .state = .{}, .arena = arena },
        error.StreamTooLong => return .{
            .state = .{ .frozen = true, .consecutive_failures = self_upgrade.max_consecutive_failures },
            .arena = arena,
        },
        else => return err,
    };
    defer gpa.free(raw);
    return .{ .state = self_upgrade.parseStateFailClosed(arena.allocator(), raw), .arena = arena };
}

pub fn saveUpgradeState(gpa: Allocator, io: Io, state_dir: []const u8, st: self_upgrade.UpgradeState) !void {
    limits.assert(state_dir.len > 0);
    const path = try std.fmt.allocPrint(gpa, "{s}/self_upgrade.state.json", .{state_dir});
    defer gpa.free(path);
    const raw = try self_upgrade.serializeStateJsonAlloc(gpa, st);
    defer gpa.free(raw);
    const with_nl = try std.fmt.allocPrint(gpa, "{s}\n", .{raw});
    defer gpa.free(with_nl);
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, with_nl);
    try atomic.replace(io);
}

pub fn unfreezeUpgradeState(gpa: Allocator, io: Io, state_dir: []const u8) !void {
    limits.assert(state_dir.len > 0);
    var owned = try loadUpgradeState(gpa, io, state_dir);
    defer owned.deinit();
    var m = self_upgrade.SelfUpgradeMachine.fromState(owned.state);
    _ = m.step(.unfreeze);
    const last_good = self_upgrade.normalizeCandidateSha(owned.state.last_good_sha);
    const last_attempt = self_upgrade.normalizeCandidateSha(owned.state.last_attempt_sha);
    try saveUpgradeState(gpa, io, state_dir, m.toState(last_good, last_attempt));
}

const SlotPaths = struct {
    live: []u8,
    prev: []u8,
    next: []const u8,
};

const FailDetails = struct {
    last_good_sha: []const u8,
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
    errdefer Io.Dir.cwd().deleteFile(io, next_path) catch {};
    const paths: SlotPaths = .{ .live = live_path, .prev = prev_path, .next = next_path };

    if (self_upgrade.shouldSkipUpgrade(owned.state, opts.candidate_sha) and isExecutableFile(io, live_path)) {
        return makeUpgradeOutcome(gpa, false, false, m, paths, self_upgrade.already_verified_note);
    }
    if (m.step(.begin) == .emit_freeze_alert) {
        return makeUpgradeOutcome(gpa, false, false, m, paths, "Self-evolution frozen; run 'kobo self-upgrade --unfreeze' after review");
    }

    if (!try stageCandidateBinary(gpa, io, opts, next_path)) {
        _ = m.step(.build_fail);
        return recordUpgradeFailure(gpa, io, &m, opts, paths, .{
            .last_good_sha = owned.state.last_good_sha,
            .note = "Candidate build/stage failed; live binary untouched",
        });
    }
    limits.assert(m.step(.build_ok) == .run_canary);

    if (!try runCanaryCheck(gpa, io, opts, next_path)) {
        _ = m.step(.canary_fail);
        return recordUpgradeFailure(gpa, io, &m, opts, paths, .{
            .last_good_sha = owned.state.last_good_sha,
            .note = "Canary holdout failed on kobo.next; preserved kobo.live/kobo.prev",
        });
    }

    limits.assert(m.step(.canary_ok) == .promote_atomic);
    return promoteBinaryAtomic(gpa, io, opts, &m, paths);
}

fn backupLiveToPrevAtomic(gpa: Allocator, io: Io, live_path: []const u8, prev_path: []const u8) void {
    const prev_tmp = std.fmt.allocPrint(gpa, "{s}.tmp", .{prev_path}) catch return;
    defer gpa.free(prev_tmp);
    defer Io.Dir.cwd().deleteFile(io, prev_tmp) catch {};
    Io.Dir.cwd().deleteFile(io, prev_tmp) catch {};
    if (copyExecutable(gpa, io, live_path, prev_tmp) and isExecutableFile(io, prev_tmp)) {
        Io.Dir.cwd().rename(prev_tmp, Io.Dir.cwd(), prev_path, io) catch {};
    }
}

fn promoteBinaryAtomic(gpa: Allocator, io: Io, opts: UpgradeOptions, m: *const self_upgrade.SelfUpgradeMachine, paths: SlotPaths) !UpgradeOutcome {
    if (isExecutableFile(io, paths.live)) backupLiveToPrevAtomic(gpa, io, paths.live, paths.prev);
    try Io.Dir.cwd().rename(paths.next, Io.Dir.cwd(), paths.live, io);
    // Fail-closed: never retain a stale prior SHA after overwriting kobo.live with an unknown build.
    const clean_sha = self_upgrade.normalizeCandidateSha(opts.candidate_sha);
    try saveUpgradeState(gpa, io, opts.state_dir, m.toState(clean_sha, clean_sha));
    return makeUpgradeOutcome(gpa, true, false, m.*, paths, "Canary passed; atomically promoted kobo.next -> kobo.live");
}

fn stageCandidateBinary(gpa: Allocator, io: Io, opts: UpgradeOptions, next_path: []const u8) !bool {
    var build_out = try runner.runShell(gpa, io, opts.repo_path, opts.build_cmd, opts.state_dir, "self-upgrade-build");
    defer build_out.deinit(gpa);
    const built_bin = try resolveAbsPath(gpa, io, opts.repo_path, opts.built_binary_rel);
    defer gpa.free(built_bin);
    Io.Dir.cwd().deleteFile(io, next_path) catch {};
    return build_out.passed and copyExecutable(gpa, io, built_bin, next_path) and isExecutableFile(io, next_path);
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

fn recordUpgradeFailure(gpa: Allocator, io: Io, m: *const self_upgrade.SelfUpgradeMachine, opts: UpgradeOptions, paths: SlotPaths, details: FailDetails) !UpgradeOutcome {
    Io.Dir.cwd().deleteFile(io, paths.next) catch {};
    const clean_sha = self_upgrade.normalizeCandidateSha(opts.candidate_sha);
    const st = m.toState(self_upgrade.normalizeCandidateSha(details.last_good_sha), clean_sha);
    try saveUpgradeState(gpa, io, opts.state_dir, st);
    return makeUpgradeOutcome(gpa, false, true, m.*, paths, details.note);
}

fn makeUpgradeOutcome(gpa: Allocator, promoted: bool, rolled_back: bool, m: self_upgrade.SelfUpgradeMachine, paths: SlotPaths, note: []const u8) !UpgradeOutcome {
    return .{
        .promoted = promoted,
        .rolled_back = rolled_back,
        .frozen = m.frozen,
        .consecutive_failures = m.consecutive_failures,
        .live_binary_path = paths.live,
        .prev_binary_path = paths.prev,
        .note = try gpa.dupe(u8, note),
    };
}

fn runCmdOk(gpa: Allocator, io: Io, argv: []const []const u8) bool {
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

fn isExecutableFile(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file or stat.size == 0) return false;
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

fn copyExecutable(gpa: Allocator, io: Io, src: []const u8, dst: []const u8) bool {
    limits.assert(src.len > 0);
    limits.assert(dst.len > 0);
    if (!runCmdOk(gpa, io, &.{ "/bin/cp", "-f", "--", src, dst })) return false;
    // Place `--` before the mode operand for POSIX/BSD chmod compatibility on macOS and Linux.
    return runCmdOk(gpa, io, &.{ "/bin/chmod", "--", "+x", dst });
}

fn resolveAbsPath(gpa: Allocator, io: Io, base: []const u8, sub: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(base)) return std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, sub });
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    return std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ cwd_abs, base, sub });
}

fn expectFileContains(gpa: Allocator, io: Io, path: []const u8, needle: []const u8) !void {
    const data = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024));
    defer gpa.free(data);
    try std.testing.expect(std.mem.indexOf(u8, data, needle) != null);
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
    try std.testing.expect(runCmdOk(gpa, io, &.{ "/bin/chmod", "--", "+x", bin_dir ++ "/kobo.live" }));
    try saveUpgradeState(gpa, io, state_dir, .{ .last_good_sha = "sha-v1" });

    const v2_opts: UpgradeOptions = .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v2\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v2",
    };
    var promoted = try runSelfUpgrade(gpa, io, v2_opts);
    defer promoted.deinit(gpa);
    try std.testing.expect(promoted.promoted and !promoted.rolled_back);
    try expectFileContains(gpa, io, bin_dir ++ "/kobo.live", "echo v2");
    try expectFileContains(gpa, io, bin_dir ++ "/kobo.prev", "echo v1");
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, bin_dir ++ "/kobo.prev.tmp", .{}));

    // SHA-dedup: re-running with the already-verified HEAD skips build & canary completely.
    var skip_opts = v2_opts;
    skip_opts.build_cmd = "false";
    skip_opts.canary_cmd = "false";
    var skipped = try runSelfUpgrade(gpa, io, skip_opts);
    defer skipped.deinit(gpa);
    try std.testing.expect(!skipped.promoted and !skipped.rolled_back and !skipped.frozen);
    try std.testing.expectEqualStrings(self_upgrade.already_verified_note, skipped.note);

    // Negative space: missing, empty, or non-executable kobo.live forces rebuild even when SHA matches.
    try Io.Dir.cwd().deleteFile(io, bin_dir ++ "/kobo.live");
    var rebuilt = try runSelfUpgrade(gpa, io, v2_opts);
    defer rebuilt.deinit(gpa);
    try std.testing.expect(rebuilt.promoted and !rebuilt.rolled_back);

    try Io.Dir.cwd().deleteFile(io, bin_dir ++ "/kobo.live");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = bin_dir ++ "/kobo.live", .data = "#!/bin/sh\necho nonexec\n" });
    try std.testing.expect(!isExecutableFile(io, bin_dir ++ "/kobo.live"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = bin_dir ++ "/kobo.live", .data = "" });
    try std.testing.expect(runCmdOk(gpa, io, &.{ "/bin/chmod", "--", "+x", bin_dir ++ "/kobo.live" }));
    try std.testing.expect(!isExecutableFile(io, bin_dir ++ "/kobo.live"));
    var rebuilt_empty = try runSelfUpgrade(gpa, io, v2_opts);
    defer rebuilt_empty.deinit(gpa);
    try std.testing.expect(rebuilt_empty.promoted and isExecutableFile(io, bin_dir ++ "/kobo.live"));
    try expectFileContains(gpa, io, bin_dir ++ "/kobo.prev", "echo v1");

    // Fail-closed: promoting with unknown SHA clears stale last_good_sha.
    var anon_opts = v2_opts;
    anon_opts.candidate_sha = "";
    var anon = try runSelfUpgrade(gpa, io, anon_opts);
    defer anon.deinit(gpa);
    try std.testing.expect(anon.promoted);
    var after_anon = try loadUpgradeState(gpa, io, state_dir);
    defer after_anon.deinit();
    try std.testing.expectEqualStrings("", after_anon.state.last_good_sha);

    var fail_opts = v2_opts;
    fail_opts.canary_cmd = "false";
    fail_opts.candidate_sha = "sha-v3";
    var failed = try runSelfUpgrade(gpa, io, fail_opts);
    defer failed.deinit(gpa);
    try std.testing.expect(!failed.promoted and failed.rolled_back);
    try std.testing.expectEqual(@as(u32, 1), failed.consecutive_failures);

    try saveUpgradeState(gpa, io, state_dir, .{ .frozen = true, .consecutive_failures = 3, .last_good_sha = "sha-v2" });
    var frozen_res = try runSelfUpgrade(gpa, io, skip_opts);
    defer frozen_res.deinit(gpa);
    try std.testing.expect(frozen_res.frozen and !frozen_res.promoted and !frozen_res.rolled_back);
    try unfreezeUpgradeState(gpa, io, state_dir);
    var loaded = try loadUpgradeState(gpa, io, state_dir);
    defer loaded.deinit();
    try std.testing.expect(!loaded.state.frozen and loaded.state.consecutive_failures == 0);
    try std.testing.expectEqualStrings("sha-v2", loaded.state.last_good_sha);

    // Fail-closed invariant: corrupt or truncated state JSON freezes self-upgrade instead of resetting.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = state_dir ++ "/self_upgrade.state.json", .data = "{corrupt" });
    var corrupt = try loadUpgradeState(gpa, io, state_dir);
    defer corrupt.deinit();
    try std.testing.expect(corrupt.state.frozen);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = state_dir ++ "/self_upgrade.state.json", .data = "" });
    var truncated = try loadUpgradeState(gpa, io, state_dir);
    defer truncated.deinit();
    try std.testing.expect(truncated.state.frozen);
}
