const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");

pub const RunOutcome = struct {
    exit_code: u8,
    passed: bool,
    duration_ms: i64,
    stdout: []u8,
    stderr: []u8,
    receipt_path: []u8,
    /// Billed cost reported by the agent CLI, when it reports one (see `engine/agent_usage.zig`).
    cost_cents: ?u64 = null,

    pub fn deinit(self: *RunOutcome, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
        gpa.free(self.receipt_path);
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
    state_dir: []const u8,
};

pub fn runShell(
    gpa: Allocator,
    io: Io,
    cwd: []const u8,
    cmd: []const u8,
    state_dir: []const u8,
    run_id: []const u8,
) !RunOutcome {
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", cmd };
    return runArgv(gpa, io, argv, cwd, state_dir, run_id, cmd, &.{});
}

pub fn runArgv(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    state_dir: []const u8,
    run_id: []const u8,
    summary_cmd: []const u8,
    extra_env: []const EnvKV,
) !RunOutcome {
    limits.assert(argv.len > 0);
    if (extra_env.len == 0) {
        return executeSubprocess(gpa, io, argv, cwd, state_dir, run_id, summary_cmd);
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
    return executeSubprocess(gpa, io, effective_argv.items, cwd, state_dir, run_id, summary_cmd);
}

fn executeSubprocess(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    state_dir: []const u8,
    run_id: []const u8,
    summary_cmd: []const u8,
) !RunOutcome {
    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const started_unix: i64 = @intCast(@divTrunc(Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_s));
    const active_path = try std.fmt.allocPrint(gpa, "{s}/runs/active/{s}.json", .{ state_dir, run_id });
    defer gpa.free(active_path);
    writeActiveSnapshotBestEffort(gpa, io, state_dir, active_path, run_id, summary_cmd, started_unix, "", "");
    defer Io.Dir.cwd().deleteFile(io, active_path) catch {};

    const result = runStreaming(gpa, io, argv, cwd, state_dir, active_path, run_id, summary_cmd, started_unix, limits.max_subprocess_seconds) catch |err| {
        const dur_ms = elapsedMs(io, start_ns);
        if (err == error.Timeout) {
            const empty_out = try gpa.dupe(u8, "");
            const msg = try std.fmt.allocPrint(gpa, "killed {s}: exceeded {d}s wall-clock limit", .{ argv[0], limits.max_subprocess_seconds });
            const receipt = try writeReceipt(gpa, io, state_dir, run_id, summary_cmd, 124, dur_ms, empty_out, msg);
            return .{ .exit_code = 124, .passed = false, .duration_ms = dur_ms, .stdout = empty_out, .stderr = msg, .receipt_path = receipt };
        }
        const err_msg = try std.fmt.allocPrint(gpa, "failed to spawn {s}: {s}", .{ argv[0], @errorName(err) });
        const empty_out = try gpa.dupe(u8, "");
        const receipt = try writeReceipt(gpa, io, state_dir, run_id, summary_cmd, 127, dur_ms, empty_out, err_msg);
        return .{ .exit_code = 127, .passed = false, .duration_ms = dur_ms, .stdout = empty_out, .stderr = err_msg, .receipt_path = receipt };
    };

    const dur_ms = elapsedMs(io, start_ns);
    const exit_code: u8 = switch (result.term) {
        .exited => |c| c,
        .signal => 128,
        .stopped => 129,
        .unknown => 130,
    };
    const receipt = try writeReceipt(gpa, io, state_dir, run_id, summary_cmd, exit_code, dur_ms, result.stdout, result.stderr);
    return .{
        .exit_code = exit_code,
        .passed = exit_code == 0,
        .duration_ms = dur_ms,
        .stdout = result.stdout,
        .stderr = result.stderr,
        .receipt_path = receipt,
    };
}

fn runStreaming(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    state_dir: []const u8,
    active_path: []const u8,
    run_id: []const u8,
    summary_cmd: []const u8,
    started_unix: i64,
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
            writeActiveSnapshotBestEffort(gpa, io, state_dir, active_path, run_id, summary_cmd, started_unix, tailSlice(out_r.buffered(), 12 * 1024), tailSlice(err_r.buffered(), 8 * 1024));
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

fn tailSlice(data: []const u8, max_bytes: usize) []const u8 {
    return if (data.len > max_bytes) data[data.len - max_bytes ..] else data;
}

fn writeActiveSnapshotBestEffort(
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    active_path: []const u8,
    run_id: []const u8,
    cmd: []const u8,
    started_at: i64,
    stdout_tail: []const u8,
    stderr_tail: []const u8,
) void {
    const active_dir = std.fmt.allocPrint(gpa, "{s}/runs/active", .{state_dir}) catch return;
    defer gpa.free(active_dir);
    Io.Dir.cwd().createDirPath(io, active_dir) catch return;

    const ActiveJson = struct {
        run_id: []const u8,
        command: []const u8,
        started_at: i64,
        stdout_tail: []const u8,
        stderr_tail: []const u8,
    };
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    std.json.Stringify.value(ActiveJson{
        .run_id = run_id,
        .command = cmd,
        .started_at = started_at,
        .stdout_tail = stdout_tail,
        .stderr_tail = stderr_tail,
    }, .{}, &out.writer) catch return;
    const tmp = std.fmt.allocPrint(gpa, "{s}.tmp", .{active_path}) catch return;
    defer gpa.free(tmp);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = out.written() }) catch return;
    Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), active_path, io) catch {
        Io.Dir.cwd().deleteFile(io, tmp) catch {};
    };
}

fn elapsedMs(io: Io, start_ns: i96) i64 {
    const end_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    return @intCast(@divTrunc(end_ns - start_ns, std.time.ns_per_ms));
}

fn writeReceipt(
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    run_id: []const u8,
    cmd: []const u8,
    exit_code: u8,
    duration_ms: i64,
    stdout: []const u8,
    stderr: []const u8,
) ![]u8 {
    const runs_dir = try std.fmt.allocPrint(gpa, "{s}/runs", .{state_dir});
    defer gpa.free(runs_dir);
    try Io.Dir.cwd().createDirPath(io, runs_dir);

    const path = try std.fmt.allocPrint(gpa, "{s}/runs/{s}.json", .{ state_dir, run_id });
    errdefer gpa.free(path);

    const ReceiptJson = struct {
        run_id: []const u8,
        command: []const u8,
        exit_code: u8,
        duration_ms: i64,
        stdout: []const u8,
        stderr: []const u8,
    };

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.json.Stringify.value(ReceiptJson{
        .run_id = run_id,
        .command = cmd,
        .exit_code = exit_code,
        .duration_ms = duration_ms,
        .stdout = stdout,
        .stderr = stderr,
    }, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
    return path;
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

test "shell runner executes with extra env and persists receipt" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-runner";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var out = try runArgv(
        gpa,
        io,
        &.{ "/bin/sh", "-c", "echo $FACTORY_TEST_ENV" },
        ".",
        tmp_dir,
        "run-env-1",
        "echo env",
        &.{.{ .key = "FACTORY_TEST_ENV", .value = "env-wired" }},
    );
    defer out.deinit(gpa);

    try std.testing.expect(out.passed);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "env-wired") != null);
}

test "streaming runner kills a silent hung child at the wall-clock deadline" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-runner-timeout";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp_dir);

    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const res = runStreaming(gpa, io, &.{ "/bin/sh", "-c", "sleep 30" }, ".", tmp_dir, tmp_dir ++ "/active.json", "run-timeout-1", "sleep 30", 0, 1);
    try std.testing.expectError(error.Timeout, res);
    try std.testing.expect(elapsedMs(io, start_ns) < 10_000);
}
