const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const RunLog = @import("store/run_log.zig").RunLog;
const SessionId = @import("../engine/agent/usage.zig").SessionId;
const steps_mod = @import("../engine/agent/steps.zig");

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
    /// The agent's conversation, when its CLI names it.
    session: ?SessionId = null,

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
    var agent: AgentStream = .{ .gpa = gpa, .io = io, .log = log, .run_id = run_id };
    defer agent.deinit();
    var last_flush_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const flush_interval_ns: i96 = 500 * std.time.ns_per_ms;
    // Hard wall-clock bound: a hung agent must never hold loop.lock forever.
    const deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(timeout_s), .clock = .awake }) };

    while (mr.fill(256, deadline)) |_| {
        try agent.consume(out_r);
        if (out_r.buffered().len > agent.maxBuffered() or err_r.buffered().len > limits.max_subprocess_output_bytes) {
            return error.StreamTooLong;
        }
        const now_ns = Io.Timestamp.now(io, .awake).nanoseconds;
        if (now_ns - last_flush_ns >= flush_interval_ns) {
            last_flush_ns = now_ns;
            log.progress(run_id, if (agent.on) agent.latest.items else out_r.buffered(), err_r.buffered());
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try mr.checkAnyError();
    const term = try child.wait(io);
    const stdout_slice = if (agent.on) try agent.finish(out_r.buffered()) else try mr.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try mr.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

/// A Claude `stream-json` run: each finished line is logged as readable steps and dropped, so a long
/// run never fills the buffer. What stays as stdout is the final envelope, as with plain `json`.
const AgentStream = struct {
    gpa: Allocator,
    io: Io,
    log: *RunLog,
    run_id: []const u8,
    checked: bool = false,
    on: bool = false,
    seq: u32 = 0,
    /// The envelope, or until it arrives whatever the CLI printed that is not JSON.
    out: std.ArrayList(u8) = .empty,
    /// The last thing the agent did, shown while it runs.
    latest: std.ArrayList(u8) = .empty,

    fn deinit(self: *AgentStream) void {
        self.out.deinit(self.gpa);
        self.latest.deinit(self.gpa);
    }

    fn maxBuffered(self: *const AgentStream) usize {
        return if (self.on) limits.max_agent_stream_line_bytes else limits.max_subprocess_output_bytes;
    }

    fn consume(self: *AgentStream, r: *Io.Reader) !void {
        if (!self.checked) {
            if (r.buffered().len < steps_mod.stream_marker.len) return;
            self.checked = true;
            self.on = std.mem.startsWith(u8, r.buffered(), steps_mod.stream_marker);
        }
        if (!self.on) return;
        while (std.mem.indexOfScalar(u8, r.buffered(), '\n')) |end| {
            try self.line(r.buffered()[0..end]);
            r.toss(end + 1);
        }
    }

    fn line(self: *AgentStream, text: []const u8) !void {
        if (text.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const parsed = try steps_mod.parseLine(arena.allocator(), text);
        if (parsed.result) self.out.clearRetainingCapacity();
        if (parsed.result or (parsed.plain and self.out.items.len + text.len < limits.max_subprocess_output_bytes)) {
            try self.out.appendSlice(self.gpa, text);
            try self.out.append(self.gpa, '\n');
        }
        for (parsed.steps) |step| {
            if (self.seq == limits.max_run_steps) return;
            self.seq += 1;
            self.log.addStep(self.run_id, self.seq, nowUnix(self.io), try std.json.Stringify.valueAlloc(arena.allocator(), step, .{}));
            if (step.kind == .output) continue;
            self.latest.clearRetainingCapacity();
            try self.latest.print(self.gpa, "{s}{s}{s}", .{ step.name, if (step.name.len > 0) ": " else "", step.text });
        }
    }

    /// The run's stdout; `rest` is a last line without a newline.
    fn finish(self: *AgentStream, rest: []const u8) ![]u8 {
        limits.assert(self.on);
        try self.line(rest);
        return self.out.toOwnedSlice(self.gpa);
    }
};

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

test "a claude stream is logged as steps and leaves only its envelope as stdout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-runner-steps";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var store = try @import("store.zig").Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    // The middle line alone is larger than a plain run may print.
    const script =
        \\echo '{"type":"system","subtype":"init"}'
        \\printf '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"'
        \\head -c 3000000 /dev/zero | tr '\0' 'x'
        \\echo '"}]}}'
        \\echo '{"type":"assistant","message":{"content":[{"type":"text","text":"All done"}]}}'
        \\echo '{"total_cost_usd":0.5,"type":"result","result":"All done"}'
        \\printf '{"type":"system","subtype":"task_summary"}'
    ;
    for (0..2) |_| { // a repeated run id starts over
        var out = try runShell(gpa, io, ".", script, store.runs, "impl-steps");
        defer out.deinit(gpa);
        try std.testing.expectEqualStrings("{\"total_cost_usd\":0.5,\"type\":\"result\",\"result\":\"All done\"}\n", out.stdout);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const rows = try store.runs.steps(arena.allocator(), "impl-steps", 0, 10);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(rows[0].doc.len < limits.max_run_tool_bytes + 200);
    try std.testing.expect(std.mem.indexOf(u8, rows[1].doc, "All done") != null);
    try std.testing.expectEqual(@as(usize, 1), (try store.runs.steps(arena.allocator(), "impl-steps", 1, 10)).len);
}
