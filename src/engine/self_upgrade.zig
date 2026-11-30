const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const machines = @import("../core/machines.zig");
const runner = @import("../runtime/runner.zig");

/// Thin I/O Shell driving the pure Sans-I/O `core/machines.SelfUpgradeMachine`.
/// All state transitions and freeze-breaker invariants live in `src/core/machines.zig` (zero I/O);
/// this shell only executes concrete OS effects (`run_build`, `run_canary`, `promote_atomic`, `discard_candidate`).
pub const max_consecutive_failures: u32 = machines.max_consecutive_upgrade_failures;

pub const UpgradeState = struct {
    consecutive_failures: u32 = 0,
    frozen: bool = false,
    upgrades_succeeded: u32 = 0,
    upgrades_rolled_back: u32 = 0,
    last_good_sha: []const u8 = "",
    last_attempt_sha: []const u8 = "",
};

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
    state: UpgradeState,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *OwnedUpgradeState) void {
        self.arena.deinit();
    }
};

pub fn loadState(gpa: Allocator, io: Io, state_dir: []const u8) !OwnedUpgradeState {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();

    const path = try std.fmt.allocPrint(gpa, "{s}/self_upgrade.state.json", .{state_dir});
    defer gpa.free(path);

    const raw = readSmallFile(gpa, io, path) catch {
        return .{ .state = .{}, .arena = arena };
    };
    defer gpa.free(raw);

    const parsed = std.json.parseFromSlice(UpgradeState, arena.allocator(), raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch {
        // Magpie Fail-Closed lesson: corrupt self-upgrade state freezes rather than allowing blind self-edits.
        return .{ .state = .{ .frozen = true, .consecutive_failures = max_consecutive_failures }, .arena = arena };
    };
    return .{ .state = parsed.value, .arena = arena };
}

pub fn saveState(gpa: Allocator, io: Io, state_dir: []const u8, st: UpgradeState) !void {
    try Io.Dir.cwd().createDirPath(io, state_dir);
    const path = try std.fmt.allocPrint(gpa, "{s}/self_upgrade.state.json", .{state_dir});
    defer gpa.free(path);

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.value(st, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = aw.written() });
}

pub fn unfreezeState(gpa: Allocator, io: Io, state_dir: []const u8) !void {
    var owned = try loadState(gpa, io, state_dir);
    defer owned.deinit();
    var m = toMachine(owned.state);
    _ = m.step(.unfreeze);
    applyMachine(&owned.state, m);
    try saveState(gpa, io, state_dir, owned.state);
}

fn toMachine(st: UpgradeState) machines.SelfUpgradeMachine {
    return .{
        .consecutive_failures = st.consecutive_failures,
        .frozen = st.frozen,
        .upgrades_succeeded = st.upgrades_succeeded,
        .upgrades_rolled_back = st.upgrades_rolled_back,
    };
}

fn applyMachine(st: *UpgradeState, m: machines.SelfUpgradeMachine) void {
    st.consecutive_failures = m.consecutive_failures;
    st.frozen = m.frozen;
    st.upgrades_succeeded = m.upgrades_succeeded;
    st.upgrades_rolled_back = m.upgrades_rolled_back;
}

pub fn runSelfUpgrade(gpa: Allocator, io: Io, opts: UpgradeOptions) !UpgradeOutcome {
    limits.assert(opts.state_dir.len > 0 and opts.repo_path.len > 0);
    var owned = try loadState(gpa, io, opts.state_dir);
    defer owned.deinit();
    var st = owned.state;
    var machine = toMachine(st);

    const bin_dir = try resolveAbsPath(gpa, io, opts.state_dir, "bin");
    defer gpa.free(bin_dir);
    try Io.Dir.cwd().createDirPath(io, bin_dir);

    const live_path = try std.fmt.allocPrint(gpa, "{s}/kobo.live", .{bin_dir});
    errdefer gpa.free(live_path);
    const prev_path = try std.fmt.allocPrint(gpa, "{s}/kobo.prev", .{bin_dir});
    errdefer gpa.free(prev_path);
    const next_path = try std.fmt.allocPrint(gpa, "{s}/kobo.next", .{bin_dir});
    defer gpa.free(next_path);

    if (machine.step(.begin) == .emit_freeze_alert) {
        return makeOutcome(gpa, false, false, machine, live_path, prev_path, "Self-evolution frozen after consecutive failures; run 'kobo self-upgrade --unfreeze' after review");
    }

    st.last_attempt_sha = opts.candidate_sha;
    const built_ok = try executeBuildAndStage(gpa, io, opts, next_path);
    if (!built_ok) {
        _ = machine.step(.build_fail);
        return finalizeFailure(gpa, io, opts.state_dir, &st, machine, live_path, prev_path, next_path, "Candidate build/stage failed; live binary untouched");
    }
    limits.assert(machine.step(.build_ok) == .run_canary);

    const canary_ok = try executeCanary(gpa, io, opts, next_path);
    if (!canary_ok) {
        _ = machine.step(.canary_fail);
        return finalizeFailure(gpa, io, opts.state_dir, &st, machine, live_path, prev_path, next_path, "Canary holdout failed on kobo.next; preserved kobo.live/kobo.prev");
    }

    limits.assert(machine.step(.canary_ok) == .promote_atomic);
    if (Io.Dir.cwd().access(io, live_path, .{})) |_| _ = copyExecutable(gpa, io, live_path, prev_path) else |_| {}
    try Io.Dir.cwd().rename(next_path, Io.Dir.cwd(), live_path, io);

    applyMachine(&st, machine);
    if (opts.candidate_sha.len > 0) st.last_good_sha = opts.candidate_sha;
    try saveState(gpa, io, opts.state_dir, st);
    return makeOutcome(gpa, true, false, machine, live_path, prev_path, "Canary passed; atomically promoted kobo.next -> kobo.live");
}

fn executeBuildAndStage(gpa: Allocator, io: Io, opts: UpgradeOptions, next_path: []const u8) !bool {
    var build_out = try runner.runShell(gpa, io, opts.repo_path, opts.build_cmd, opts.state_dir, "self-upgrade-build");
    defer build_out.deinit(gpa);
    if (!build_out.passed) return false;

    const built_bin = try resolveAbsPath(gpa, io, opts.repo_path, opts.built_binary_rel);
    defer gpa.free(built_bin);
    return copyExecutable(gpa, io, built_bin, next_path);
}

fn executeCanary(gpa: Allocator, io: Io, opts: UpgradeOptions, next_path: []const u8) !bool {
    const env = [_]runner.EnvKV{
        .{ .key = "FACTORY_BIN", .value = next_path },
        .{ .key = "KOBO_BIN", .value = next_path },
    };
    var canary = try runner.runArgv(gpa, io, &.{ "/bin/sh", "-c", opts.canary_cmd }, opts.repo_path, opts.state_dir, "self-upgrade-canary", opts.canary_cmd, &env);
    defer canary.deinit(gpa);
    return canary.passed;
}

fn finalizeFailure(
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    st: *UpgradeState,
    machine: machines.SelfUpgradeMachine,
    live_path: []u8,
    prev_path: []u8,
    next_path: []const u8,
    reason: []const u8,
) !UpgradeOutcome {
    Io.Dir.cwd().deleteFile(io, next_path) catch {};
    applyMachine(st, machine);
    try saveState(gpa, io, state_dir, st.*);
    return makeOutcome(gpa, false, true, machine, live_path, prev_path, reason);
}

fn makeOutcome(
    gpa: Allocator,
    promoted: bool,
    rolled_back: bool,
    m: machines.SelfUpgradeMachine,
    live_path: []u8,
    prev_path: []u8,
    reason: []const u8,
) !UpgradeOutcome {
    return .{
        .promoted = promoted,
        .rolled_back = rolled_back,
        .frozen = m.frozen,
        .consecutive_failures = m.consecutive_failures,
        .live_binary_path = live_path,
        .prev_binary_path = prev_path,
        .note = try gpa.dupe(u8, reason),
    };
}

pub fn renderLaunchdPlist(
    gpa: Allocator,
    kobo_bin_abs: []const u8,
    repo_abs: []const u8,
    state_dir_abs: []const u8,
    interval_secs: u32,
) ![]u8 {
    limits.assert(interval_secs >= 30);
    return std.fmt.allocPrint(gpa,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>Label</key><string>com.rararulab.kobo</string>
        \\  <key>WorkingDirectory</key><string>{s}</string>
        \\  <key>ProgramArguments</key>
        \\  <array>
        \\    <string>{s}</string>
        \\    <string>--state-dir</string><string>{s}</string>
        \\    <string>loop</string><string>--once</string><string>--audit</string><string>--self-upgrade</string>
        \\  </array>
        \\  <key>StartInterval</key><integer>{d}</integer>
        \\  <key>StandardOutPath</key><string>{s}/kobo-loop.out.log</string>
        \\  <key>StandardErrorPath</key><string>{s}/kobo-loop.err.log</string>
        \\</dict>
        \\</plist>
        \\
    , .{ repo_abs, kobo_bin_abs, state_dir_abs, interval_secs, state_dir_abs, state_dir_abs });
}

fn copyExecutable(gpa: Allocator, io: Io, src: []const u8, dst: []const u8) bool {
    const res = std.process.run(gpa, io, .{ .argv = &.{ "/bin/cp", "-f", src, dst } }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const copied = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!copied) return false;
    const ch = std.process.run(gpa, io, .{ .argv = &.{ "/bin/chmod", "+x", dst } }) catch return true;
    defer gpa.free(ch.stdout);
    defer gpa.free(ch.stderr);
    return true;
}

fn resolveAbsPath(gpa: Allocator, io: Io, base: []const u8, sub: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(base)) {
        return std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, sub });
    }
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    return std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ cwd_abs, base, sub });
}

fn readSmallFile(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size: usize = @intCast(@min(stat.size, 64 * 1024));
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    return buf[0..n];
}

test "A/B canary self-upgrade promotes healthy binary and freezes after 2 consecutive failures" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade";
    const repo = ".factory/test-self-upgrade/repo";
    const state = ".factory/test-self-upgrade/state";

    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    try Io.Dir.cwd().createDirPath(io, ".factory/test-self-upgrade/repo/bin");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-self-upgrade/repo/bin/kobo", .data = "#!/bin/sh\necho kobo-v1\n" });

    // 1. Passing canary promotes kobo.next -> kobo.live
    var ok1 = try runSelfUpgrade(gpa, io, .{
        .repo_path = repo,
        .state_dir = state,
        .build_cmd = "true",
        .built_binary_rel = "bin/kobo",
        .canary_cmd = "\"$KOBO_BIN\" | grep -q kobo-v1",
        .candidate_sha = "sha-v1",
    });
    defer ok1.deinit(gpa);
    try std.testing.expect(ok1.promoted and !ok1.frozen);
    try Io.Dir.cwd().access(io, ok1.live_binary_path, .{});

    // 2. Two consecutive failing canaries preserve kobo.live and freeze self-evolution
    var fail1 = try runSelfUpgrade(gpa, io, .{
        .repo_path = repo,
        .state_dir = state,
        .build_cmd = "true",
        .built_binary_rel = "bin/kobo",
        .canary_cmd = "false",
        .candidate_sha = "sha-bad1",
    });
    defer fail1.deinit(gpa);
    try std.testing.expect(fail1.rolled_back and !fail1.frozen);

    var fail2 = try runSelfUpgrade(gpa, io, .{
        .repo_path = repo,
        .state_dir = state,
        .build_cmd = "true",
        .built_binary_rel = "bin/kobo",
        .canary_cmd = "false",
        .candidate_sha = "sha-bad2",
    });
    defer fail2.deinit(gpa);
    try std.testing.expect(fail2.rolled_back and fail2.frozen);

    // 3. Frozen state blocks further upgrades until unfrozen
    var blocked = try runSelfUpgrade(gpa, io, .{
        .repo_path = repo,
        .state_dir = state,
        .build_cmd = "true",
        .built_binary_rel = "bin/kobo",
        .canary_cmd = "true",
        .candidate_sha = "sha-v2",
    });
    defer blocked.deinit(gpa);
    try std.testing.expect(!blocked.promoted and blocked.frozen);

    try unfreezeState(gpa, io, state);
    const plist = try renderLaunchdPlist(gpa, "/usr/local/bin/kobo", "/repo", "/repo/.factory", 300);
    defer gpa.free(plist);
    try std.testing.expect(std.mem.indexOf(u8, plist, "com.rararulab.kobo") != null);
}
