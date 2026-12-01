const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const self_upgrade_io = @import("self_upgrade_io.zig");
const daemon_io = @import("daemon_io.zig");
const MockHealthServer = @import("daemon_io_test.zig").MockHealthServer;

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

fn countLines(raw: []const u8) u32 {
    var count: u32 = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
    }
    return count;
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
    try self_upgrade_io.saveUpgradeState(gpa, io, state_dir, .{ .last_good_sha = "sha-v1" });

    var promoted = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v2\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v2",
        .api_daemon = .{ .enabled = false },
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

    var failed = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v3\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "false",
        .candidate_sha = "sha-v3",
        .api_daemon = .{ .enabled = false },
    });
    defer failed.deinit(gpa);
    try std.testing.expect(!failed.promoted);
    try std.testing.expect(failed.rolled_back);
    try std.testing.expectEqual(@as(u32, 1), failed.consecutive_failures);

    try self_upgrade_io.saveUpgradeState(gpa, io, state_dir, .{ .frozen = true, .consecutive_failures = 3, .last_good_sha = "sha-v2" });
    try self_upgrade_io.unfreezeUpgradeState(gpa, io, state_dir);
    var loaded = try self_upgrade_io.loadUpgradeState(gpa, io, state_dir);
    defer loaded.deinit();
    try std.testing.expect(!loaded.state.frozen);
    try std.testing.expectEqual(@as(u32, 0), loaded.state.consecutive_failures);
    try std.testing.expectEqualStrings("sha-v2", loaded.state.last_good_sha);

    // Fail-closed invariant: corrupt upgrade state JSON freezes self-upgrade instead of resetting.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = state_dir ++ "/self_upgrade.state.json", .data = "{corrupt" });
    var corrupt = try self_upgrade_io.loadUpgradeState(gpa, io, state_dir);
    defer corrupt.deinit();
    try std.testing.expect(corrupt.state.frozen);
}

test "self_upgrade_io restarts API daemon on healthy healthz and rolls back kobo.live on failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade-daemon";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    const state_dir = base ++ "/state";
    const bin_dir = state_dir ++ "/bin";
    const repo_dir = base ++ "/repo";
    const log_path = base ++ "/restarts.log";
    try Io.Dir.cwd().createDirPath(io, bin_dir);
    try Io.Dir.cwd().createDirPath(io, repo_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = bin_dir ++ "/kobo.live", .data = "#!/bin/sh\necho v1\n" });
    try self_upgrade_io.saveUpgradeState(gpa, io, state_dir, .{ .last_good_sha = "sha-v1" });

    const restart_cmd = try std.fmt.allocPrint(gpa, "echo restart >> {s}", .{log_path});
    defer gpa.free(restart_cmd);

    // 1. Healthy restart: swaps kobo.live -> v2, runs restart hook once, verifies HTTP 200 /healthz.
    var ok_srv: MockHealthServer = undefined;
    try ok_srv.init(io, .ok, "{\"status\":\"ok\"}");
    defer ok_srv.stop(io);

    const ok_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{ok_srv.port});
    defer gpa.free(ok_url);

    var promoted = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v2\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v2",
        .api_daemon = .{
            .enabled = true,
            .healthz_url = ok_url,
            .healthz_timeout_ms = 5_000,
            .poll_interval_ms = 25,
            .restart_cmd_override = restart_cmd,
        },
    });
    defer promoted.deinit(gpa);
    try std.testing.expect(promoted.promoted);
    try std.testing.expect(!promoted.rolled_back);
    try std.testing.expectEqual(daemon_io.RestartStatus.restarted_healthy, promoted.api_daemon_status);

    const live_v2 = try readFileAlloc(gpa, io, bin_dir ++ "/kobo.live", 1024);
    defer gpa.free(live_v2);
    try std.testing.expect(std.mem.indexOf(u8, live_v2, "echo v2") != null);

    // 2. Unhealthy /healthz (503): swaps v3, restarts (2nd call), fails healthz, rolls back kobo.live -> v2,
    //    and restarts again (3rd call) while preserving last_good_sha == "sha-v2".
    var bad_srv: MockHealthServer = undefined;
    try bad_srv.init(io, .service_unavailable, "{\"status\":\"unhealthy\"}");
    defer bad_srv.stop(io);

    const bad_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{bad_srv.port});
    defer gpa.free(bad_url);

    var rolled = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v3\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v3",
        .api_daemon = .{
            .enabled = true,
            .healthz_url = bad_url,
            .healthz_timeout_ms = 120,
            .poll_interval_ms = 25,
            .restart_cmd_override = restart_cmd,
        },
    });
    defer rolled.deinit(gpa);
    try std.testing.expect(!rolled.promoted);
    try std.testing.expect(rolled.rolled_back);
    try std.testing.expect(!rolled.frozen);
    try std.testing.expectEqual(@as(u32, 1), rolled.consecutive_failures);
    try std.testing.expectEqual(daemon_io.RestartStatus.healthcheck_failed, rolled.api_daemon_status);

    const live_after_rollback = try readFileAlloc(gpa, io, bin_dir ++ "/kobo.live", 1024);
    defer gpa.free(live_after_rollback);
    try std.testing.expect(std.mem.indexOf(u8, live_after_rollback, "echo v2") != null);

    var state_after = try self_upgrade_io.loadUpgradeState(gpa, io, state_dir);
    defer state_after.deinit();
    try std.testing.expectEqualStrings("sha-v2", state_after.state.last_good_sha);
    try std.testing.expectEqual(@as(u32, 1), state_after.state.upgrades_rolled_back);

    const restart_log = try readFileAlloc(gpa, io, log_path, 4096);
    defer gpa.free(restart_log);
    // 1 restart for healthy v2 + 1 restart for unhealthy v3 + 1 restart after rollback to v2 = 3.
    try std.testing.expectEqual(@as(u32, 3), countLines(restart_log));

    // 3. Restart failure on 2nd consecutive upgrade: rolls back kobo.live -> v2 and trips freeze breaker.
    var restart_fail = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v4\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v4",
        .api_daemon = .{
            .enabled = true,
            .healthz_url = ok_url,
            .healthz_timeout_ms = 120,
            .poll_interval_ms = 25,
            .restart_cmd_override = "false",
        },
    });
    defer restart_fail.deinit(gpa);
    try std.testing.expect(!restart_fail.promoted);
    try std.testing.expect(restart_fail.rolled_back);
    try std.testing.expect(restart_fail.frozen);
    try std.testing.expectEqual(@as(u32, 2), restart_fail.consecutive_failures);
    try std.testing.expectEqual(daemon_io.RestartStatus.restart_failed, restart_fail.api_daemon_status);

    const live_after_freeze = try readFileAlloc(gpa, io, bin_dir ++ "/kobo.live", 1024);
    defer gpa.free(live_after_freeze);
    try std.testing.expect(std.mem.indexOf(u8, live_after_freeze, "echo v2") != null);

    var state_frozen = try self_upgrade_io.loadUpgradeState(gpa, io, state_dir);
    defer state_frozen.deinit();
    try std.testing.expect(state_frozen.state.frozen);
    try std.testing.expectEqualStrings("sha-v2", state_frozen.state.last_good_sha);
    try std.testing.expectEqual(@as(u32, 2), state_frozen.state.upgrades_rolled_back);
}

test "self_upgrade_io initial install healthcheck failure removes kobo.live without double restart" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade-initial-fail";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    const state_dir = base ++ "/state";
    const bin_dir = state_dir ++ "/bin";
    const repo_dir = base ++ "/repo";
    const log_path = base ++ "/restarts.log";
    try Io.Dir.cwd().createDirPath(io, bin_dir);
    try Io.Dir.cwd().createDirPath(io, repo_dir);

    var bad_srv: MockHealthServer = undefined;
    try bad_srv.init(io, .service_unavailable, "{\"status\":\"unhealthy\"}");
    defer bad_srv.stop(io);

    const bad_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{bad_srv.port});
    defer gpa.free(bad_url);
    const restart_cmd = try std.fmt.allocPrint(gpa, "echo restart >> {s}", .{log_path});
    defer gpa.free(restart_cmd);

    var res = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v1\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v1",
        .api_daemon = .{
            .enabled = true,
            .healthz_url = bad_url,
            .healthz_timeout_ms = 120,
            .poll_interval_ms = 25,
            .restart_cmd_override = restart_cmd,
        },
    });
    defer res.deinit(gpa);
    try std.testing.expect(!res.promoted);
    try std.testing.expect(res.rolled_back);
    try std.testing.expectEqual(daemon_io.RestartStatus.healthcheck_failed, res.api_daemon_status);

    // Without a previous kobo.live, rollback removes kobo.live and skips a second restart.
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, bin_dir ++ "/kobo.live", .{}));
    const restart_log = try readFileAlloc(gpa, io, log_path, 4096);
    defer gpa.free(restart_log);
    try std.testing.expectEqual(@as(u32, 1), countLines(restart_log));
}

test "self_upgrade_io skips uninstalled launchd service and reports rollback failure truthfully" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade-edge";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    const state_dir = base ++ "/state";
    const bin_dir = state_dir ++ "/bin";
    const repo_dir = base ++ "/repo";
    try Io.Dir.cwd().createDirPath(io, bin_dir);
    try Io.Dir.cwd().createDirPath(io, repo_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = bin_dir ++ "/kobo.live", .data = "#!/bin/sh\necho v1\n" });

    // 1. Uninstalled launchd service label returns `.not_installed` and still promotes cleanly.
    var promoted = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v2\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v2",
        .api_daemon = .{
            .enabled = true,
            .service_label = "com.rararulab.kobo-nonexistent-test",
            .healthz_timeout_ms = 200,
            .poll_interval_ms = 25,
        },
    });
    defer promoted.deinit(gpa);
    try std.testing.expect(promoted.promoted);
    try std.testing.expectEqual(daemon_io.RestartStatus.not_installed, promoted.api_daemon_status);

    // 2. If kobo.prev vanishes before rollback, outcome reports rolled_back=false truthfully.
    const corrupt_prev_cmd = try std.fmt.allocPrint(gpa, "rm -f {s}/kobo.prev && false", .{bin_dir});
    defer gpa.free(corrupt_prev_cmd);
    var failed = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = "printf '#!/bin/sh\\necho v3\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v3",
        .api_daemon = .{
            .enabled = true,
            .healthz_timeout_ms = 100,
            .poll_interval_ms = 25,
            .restart_cmd_override = corrupt_prev_cmd,
        },
    });
    defer failed.deinit(gpa);
    try std.testing.expect(!failed.promoted);
    try std.testing.expect(!failed.rolled_back);
    try std.testing.expectEqual(daemon_io.RestartStatus.restart_failed, failed.api_daemon_status);
    try std.testing.expect(std.mem.indexOf(u8, failed.note, "failed to roll back") != null);

    // 3. Invalid API daemon config fails closed before building, swapping, or mutating state.
    const marker = base ++ "/invalid-cfg-marker";
    const bad_cfg_cmd = try std.fmt.allocPrint(gpa, "touch {s}", .{marker});
    defer gpa.free(bad_cfg_cmd);
    try self_upgrade_io.unfreezeUpgradeState(gpa, io, state_dir);
    var state_before_invalid = try self_upgrade_io.loadUpgradeState(gpa, io, state_dir);
    defer state_before_invalid.deinit();
    var invalid_cfg = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = state_dir,
        .build_cmd = bad_cfg_cmd,
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v4",
        .api_daemon = .{
            .enabled = true,
            .healthz_url = "file:///etc/passwd",
            .restart_cmd_override = bad_cfg_cmd,
        },
    });
    defer invalid_cfg.deinit(gpa);
    try std.testing.expect(!invalid_cfg.promoted);
    try std.testing.expect(!invalid_cfg.rolled_back);
    try std.testing.expect(!invalid_cfg.frozen);
    try std.testing.expectEqual(@as(u32, 0), invalid_cfg.consecutive_failures);
    try std.testing.expectEqual(daemon_io.RestartStatus.healthcheck_failed, invalid_cfg.api_daemon_status);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, marker, .{}));
    var state_after_invalid = try self_upgrade_io.loadUpgradeState(gpa, io, state_dir);
    defer state_after_invalid.deinit();
    try std.testing.expect(!state_after_invalid.state.frozen);
    try std.testing.expectEqual(@as(u32, 0), state_after_invalid.state.consecutive_failures);
    try std.testing.expectEqual(state_before_invalid.state.upgrades_rolled_back, state_after_invalid.state.upgrades_rolled_back);

    // 4. Fresh state dir: invalid config or frozen state must not create bin/ before aborting.
    const fresh_state = base ++ "/fresh-abort-state";
    const fresh_bin = fresh_state ++ "/bin";
    var fresh_invalid = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = fresh_state,
        .api_daemon = .{ .enabled = true, .healthz_url = "file:///etc/passwd" },
    });
    defer fresh_invalid.deinit(gpa);
    try std.testing.expect(!fresh_invalid.promoted);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, fresh_bin, .{}));

    try self_upgrade_io.saveUpgradeState(gpa, io, fresh_state, .{ .frozen = true, .consecutive_failures = 2 });
    var fresh_frozen = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = fresh_state,
        .api_daemon = .{ .enabled = false },
    });
    defer fresh_frozen.deinit(gpa);
    try std.testing.expect(!fresh_frozen.promoted);
    try std.testing.expect(fresh_frozen.frozen);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, fresh_bin, .{}));

    // 5. If kobo.next cannot be unlinked (e.g. a directory sits at kobo.next), staging fails closed
    //    without copying the candidate binary inside the directory or touching kobo.live.
    const dir_obstacle_state = base ++ "/dir-obstacle-state";
    const dir_obstacle_next = dir_obstacle_state ++ "/bin/kobo.next";
    try Io.Dir.cwd().createDirPath(io, dir_obstacle_next);
    var dir_obstacle = try self_upgrade_io.runSelfUpgrade(gpa, io, .{
        .repo_path = repo_dir,
        .state_dir = dir_obstacle_state,
        .build_cmd = "printf '#!/bin/sh\\necho v5\\n' > candidate.bin",
        .built_binary_rel = "candidate.bin",
        .canary_cmd = "true",
        .candidate_sha = "sha-v5",
        .api_daemon = .{ .enabled = false },
    });
    defer dir_obstacle.deinit(gpa);
    try std.testing.expect(!dir_obstacle.promoted);
    try std.testing.expectError(
        error.FileNotFound,
        Io.Dir.cwd().access(io, dir_obstacle_next ++ "/candidate.bin", .{}),
    );
}

test "tools/self_upgrade.sh fails closed on invalid env vars and arguments" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade-wrapper";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, base);

    const stub_path = base ++ "/stub_kobo.sh";
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = stub_path,
        .data = "#!/bin/sh\nprintf 'Self-upgrade: promoted=true args=%s\\n' \"$*\"\n",
    });
    const chmod_res = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/chmod", "--", "+x", stub_path } });
    defer gpa.free(chmod_res.stdout);
    defer gpa.free(chmod_res.stderr);
    try std.testing.expect(switch (chmod_res.term) {
        .exited => |c| c == 0,
        else => false,
    });

    // Whitespace-only env values use defaults cleanly.
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", "/usr/bin:/bin");
    try env_map.put("KOBO_BIN", stub_path);
    try env_map.put("KOBO_API_SERVICE", "  \t ");
    try env_map.put("KOBO_API_HEALTHZ_URL", "");

    const env_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base },
        .environ_map = &env_map,
    });
    defer gpa.free(env_res.stdout);
    defer gpa.free(env_res.stderr);
    try std.testing.expectEqual(@as(u8, 0), switch (env_res.term) {
        .exited => |c| c,
        else => 255,
    });
    try std.testing.expect(std.mem.indexOf(u8, env_res.stdout, "--api-service com.rararulab.kobo-api") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_res.stdout, "--healthz-url http://127.0.0.1:8787/healthz") != null);

    // Flag-like and malformed env values must fail closed (exit 2) rather than injecting flags or silently targeting defaults.
    var bad_env = std.process.Environ.Map.init(gpa);
    defer bad_env.deinit();
    try bad_env.put("PATH", "/usr/bin:/bin");
    try bad_env.put("KOBO_BIN", stub_path);
    try bad_env.put("KOBO_API_SERVICE", "--no-api-restart");
    try bad_env.put("KOBO_API_HEALTHZ_URL", "--unfreeze");

    const bad_env_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base },
        .environ_map = &bad_env,
    });
    defer gpa.free(bad_env_res.stdout);
    defer gpa.free(bad_env_res.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (bad_env_res.term) {
        .exited => |c| c,
        else => 255,
    });
    try std.testing.expectEqual(@as(usize, 0), bad_env_res.stdout.len);

    // Explicit --no-api-restart bypasses unused malformed env vars.
    const no_restart_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base, "--no-api-restart" },
        .environ_map = &bad_env,
    });
    defer gpa.free(no_restart_res.stdout);
    defer gpa.free(no_restart_res.stderr);
    try std.testing.expectEqual(@as(u8, 0), switch (no_restart_res.term) {
        .exited => |c| c,
        else => 255,
    });
    try std.testing.expect(std.mem.indexOf(u8, no_restart_res.stdout, "--no-api-restart") != null);

    // Unknown arguments and missing option values must exit with status 2.
    const bad_opt = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "-no-api-restart" },
        .environ_map = &env_map,
    });
    defer gpa.free(bad_opt.stdout);
    defer gpa.free(bad_opt.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (bad_opt.term) {
        .exited => |c| c,
        else => 255,
    });

    const missing_val = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--api-service", "--no-api-restart" },
        .environ_map = &env_map,
    });
    defer gpa.free(missing_val.stdout);
    defer gpa.free(missing_val.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (missing_val.term) {
        .exited => |c| c,
        else => 255,
    });

    const bad_svc = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--api-service", "com.evil/api" },
        .environ_map = &env_map,
    });
    defer gpa.free(bad_svc.stdout);
    defer gpa.free(bad_svc.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (bad_svc.term) {
        .exited => |c| c,
        else => 255,
    });

    // Non-ASCII and raw non-UTF-8 bytes in env or CLI must fail closed without silent truncation under UTF-8 locales.
    var utf8_env = std.process.Environ.Map.init(gpa);
    defer utf8_env.deinit();
    try utf8_env.put("PATH", "/usr/bin:/bin");
    try utf8_env.put("LC_ALL", "en_US.UTF-8");
    try utf8_env.put("KOBO_BIN", stub_path);
    try utf8_env.put("KOBO_API_SERVICE", "com.example.\xc3\xa9");
    try utf8_env.put("KOBO_API_HEALTHZ_URL", "http://127.0.0.1:8787/\x80");
    const non_ascii_env_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base },
        .environ_map = &utf8_env,
    });
    defer gpa.free(non_ascii_env_res.stdout);
    defer gpa.free(non_ascii_env_res.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (non_ascii_env_res.term) {
        .exited => |c| c,
        else => 255,
    });

    const utf8_reject_cases = [_][2][]const u8{
        .{ "--api-service", "com.example.\xc3\xa9" },
        .{ "--api-service", "\x0bcom.example.api" },
        .{ "--healthz-url", "http://127.0.0.1:8787/\x80" },
    };
    for (utf8_reject_cases) |case_pair| {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", case_pair[0], case_pair[1] },
            .environ_map = &utf8_env,
        });
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        try std.testing.expectEqual(@as(u8, 2), switch (res.term) {
            .exited => |c| c,
            else => 255,
        });
    }

    const bad_urls = [_][]const u8{
        "file:///etc/passwd",
        "http://:8787/healthz",
        "http://[]/healthz",
        "http://[::1]garbage/healthz",
        "http://127.0.0.1:abc/healthz",
        "http://127.0.0.1:65536/healthz",
        "http://[::1]:0/healthz",
        "http://[1234]/healthz",
        "http://user@127.0.0.1/healthz",
    };
    for (bad_urls) |bad_u| {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--healthz-url", bad_u },
            .environ_map = &env_map,
        });
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        try std.testing.expectEqual(@as(u8, 2), switch (res.term) {
            .exited => |c| c,
            else => 255,
        });
    }

    const valid_ipv6_bracket_query = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base, "--healthz-url", "http://[::1]:8787/healthz?x=[1]" },
        .environ_map = &env_map,
    });
    defer gpa.free(valid_ipv6_bracket_query.stdout);
    defer gpa.free(valid_ipv6_bracket_query.stderr);
    try std.testing.expectEqual(@as(u8, 0), switch (valid_ipv6_bracket_query.term) {
        .exited => |c| c,
        else => 255,
    });
    try std.testing.expect(std.mem.indexOf(u8, valid_ipv6_bracket_query.stdout, "--healthz-url http://[::1]:8787/healthz?x=[1]") != null);

    const bad_state_dir = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", "-bad" },
        .environ_map = &env_map,
    });
    defer gpa.free(bad_state_dir.stdout);
    defer gpa.free(bad_state_dir.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (bad_state_dir.term) {
        .exited => |c| c,
        else => 255,
    });
}
