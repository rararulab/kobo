const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const RunLog = @import("store/run_log.zig").RunLog;

pub const RunOutcome = struct {
    exit_code: u8,
    passed: bool,
    duration_ms: i64,
    stdout: []u8,
    stderr: []u8,
    /// "run:<run_id>": the run's row in the `runs` table.
    run_ref: []u8,
    /// Billed cost reported by the agent CLI, when it reports one (see `engine/agent/usage.zig`).
    cost_cents: ?u64 = null,

    pub fn deinit(self: *RunOutcome, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
        gpa.free(self.run_ref);
    }
};

pub const EnvKV = struct {
    key: []const u8,
    value: []const u8,
};

pub const AgentRequest = struct {
    runner: model.RunnerKind,
    cwd: []const u8,
    prompt: []const u8,
    shell_cmd: ?[]const u8 = null,
    run_id: []const u8,
};

pub fn runShell(
    gpa: Allocator,
    io: Io,
    cwd: []const u8,
    cmd: []const u8,
    log: *RunLog,
    run_id: []const u8,
) !RunOutcome {
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", cmd };
    return runArgv(gpa, io, argv, cwd, log, run_id, cmd, &.{});
}

pub fn runArgv(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    log: *RunLog,
    run_id: []const u8,
    summary_cmd: []const u8,
    extra_env: []const EnvKV,
) !RunOutcome {
    limits.assert(argv.len > 0);
    if (extra_env.len == 0) {
        return executeSubprocess(gpa, io, argv, cwd, log, run_id, summary_cmd);
    }

    var effective_argv: std.ArrayList([]const u8) = .empty;
    defer effective_argv.deinit(gpa);

    var env_allocs: std.ArrayList([]u8) = .empty;
    defer {
        for (env_allocs.items) |s| gpa.free(s);
        env_allocs.deinit(gpa);
    }

    try effective_argv.append(gpa, "/usr/bin/env");
    for (extra_env) |kv| {
        const pair = try std.fmt.allocPrint(gpa, "{s}={s}", .{ kv.key, kv.value });
        try env_allocs.append(gpa, pair);
        try effective_argv.append(gpa, pair);
    }
    try effective_argv.appendSlice(gpa, argv);
    return executeSubprocess(gpa, io, effective_argv.items, cwd, log, run_id, summary_cmd);
}

fn executeSubprocess(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    log: *RunLog,
    run_id: []const u8,
    summary_cmd: []const u8,
) !RunOutcome {
    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    log.start(run_id, summary_cmd, nowUnix(io));

    const result = runStreaming(gpa, io, argv, cwd, log, run_id, limits.max_subprocess_seconds) catch |err| {
        const dur_ms = elapsedMs(io, start_ns);
        const timed_out = err == error.Timeout;
        const msg = if (timed_out)
            try std.fmt.allocPrint(gpa, "killed {s}: exceeded {d}s wall-clock limit", .{ argv[0], limits.max_subprocess_seconds })
        else
            try std.fmt.allocPrint(gpa, "failed to spawn {s}: {s}", .{ argv[0], @errorName(err) });
        const empty_out = gpa.dupe(u8, "") catch |e| {
            gpa.free(msg);
            return e;
        };
        return finishRun(gpa, io, log, run_id, if (timed_out) 124 else 127, dur_ms, empty_out, msg);
    };

    const dur_ms = elapsedMs(io, start_ns);
    const exit_code: u8 = switch (result.term) {
        .exited => |c| c,
        .signal => 128,
        .stopped => 129,
        .unknown => 130,
    };
    return finishRun(gpa, io, log, run_id, exit_code, dur_ms, result.stdout, result.stderr);
}

/// Records the outcome in the run log; takes ownership of `stdout` and `stderr`.
fn finishRun(
    gpa: Allocator,
    io: Io,
    log: *RunLog,
    run_id: []const u8,
    exit_code: u8,
    duration_ms: i64,
    stdout: []u8,
    stderr: []u8,
) !RunOutcome {
    errdefer gpa.free(stdout);
    errdefer gpa.free(stderr);
    try log.finish(.{
        .run_id = run_id,
        .finished_at = nowUnix(io),
        .exit_code = exit_code,
        .duration_ms = duration_ms,
        .stdout = stdout,
        .stderr = stderr,
    });
    return .{
        .exit_code = exit_code,
        .passed = exit_code == 0,
        .duration_ms = duration_ms,
        .stdout = stdout,
        .stderr = stderr,
        .run_ref = try std.fmt.allocPrint(gpa, "run:{s}", .{run_id}),
    };
}

fn runStreaming(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    log: *RunLog,
    run_id: []const u8,
    timeout_s: i64,
) !std.process.RunResult {
    limits.assert(timeout_s > 0);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var multi_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, multi_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const out_r = mr.reader(0);
    const err_r = mr.reader(1);
    var last_flush_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const flush_interval_ns: i96 = 500 * std.time.ns_per_ms;
    // Hard wall-clock bound: a hung agent must never hold loop.lock forever.
    const deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(timeout_s), .clock = .awake }) };

    while (mr.fill(256, deadline)) |_| {
        if (out_r.buffered().len > limits.max_subprocess_output_bytes or err_r.buffered().len > limits.max_subprocess_output_bytes) {
            return error.StreamTooLong;
        }
        const now_ns = Io.Timestamp.now(io, .awake).nanoseconds;
        if (now_ns - last_flush_ns >= flush_interval_ns) {
            last_flush_ns = now_ns;
            log.progress(run_id, out_r.buffered(), err_r.buffered());
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try mr.checkAnyError();
    const term = try child.wait(io);
    const stdout_slice = try mr.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try mr.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

fn nowUnix(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_s));
}

fn elapsedMs(io: Io, start_ns: i96) i64 {
    const end_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    return @intCast(@divTrunc(end_ns - start_ns, std.time.ns_per_ms));
}

pub fn gitHeadSha(gpa: Allocator, io: Io, repo_path: []const u8) ![]u8 {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "rev-parse", "HEAD" },
        .cwd = .{ .path = repo_path },
    }) catch {
        return gpa.dupe(u8, "0000000000000000000000000000000000000000");
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const trimmed = std.mem.trim(u8, res.stdout, " \r\n\t");
    if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "fatal:")) {
        return gpa.dupe(u8, "0000000000000000000000000000000000000000");
    }
    return gpa.dupe(u8, trimmed);
}

test "shell runner executes with extra env and records the run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-runner";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var store = try @import("store.zig").Store.init(gpa, io, tmp_dir);
    defer store.deinit();

    var out = try runArgv(
        gpa,
        io,
        &.{ "/bin/sh", "-c", "echo $FACTORY_TEST_ENV" },
        ".",
        store.runs,
        "run-env-1",
        "echo env",
        &.{.{ .key = "FACTORY_TEST_ENV", .value = "env-wired" }},
    );
    defer out.deinit(gpa);

    try std.testing.expect(out.passed);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "env-wired") != null);
    try std.testing.expectEqualStrings("run:run-env-1", out.run_ref);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const runs = try store.runs.recentFinished(arena.allocator(), 5);
    try std.testing.expectEqual(@as(usize, 1), runs.len);
    try std.testing.expectEqualStrings("echo env", runs[0].command);
    try std.testing.expectEqualStrings("env-wired\n", runs[0].stdout);
}

test "streaming runner kills a silent hung child at the wall-clock deadline" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-runner-timeout";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var store = try @import("store.zig").Store.init(gpa, io, tmp_dir);
    defer store.deinit();

    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const res = runStreaming(gpa, io, &.{ "/bin/sh", "-c", "sleep 30" }, ".", store.runs, "run-timeout-1", 1);
    try std.testing.expectError(error.Timeout, res);
    try std.testing.expect(elapsedMs(io, start_ns) < 10_000);
}
