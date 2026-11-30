const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");

pub const RunOutcome = struct {
    exit_code: u8,
    passed: bool,
    duration_ms: i64,
    stdout: []u8,
    stderr: []u8,
    receipt_path: []u8,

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
    // If extra_env is specified, pass via `/usr/bin/env KEY=VAL ... argv...` so we preserve
    // the full inherited environment (PATH, HOME, auth tokens) while cleanly overriding specific keys
    // such as OPENAI_BASE_URL / ANTHROPIC_BASE_URL for yetone/magpie routing.
    var effective_argv: std.ArrayList([]const u8) = .empty;
    defer effective_argv.deinit(gpa);

    var env_allocs: std.ArrayList([]u8) = .empty;
    defer {
        for (env_allocs.items) |s| gpa.free(s);
        env_allocs.deinit(gpa);
    }

    if (extra_env.len > 0) {
        try effective_argv.append(gpa, "/usr/bin/env");
        for (extra_env) |kv| {
            const pair = try std.fmt.allocPrint(gpa, "{s}={s}", .{ kv.key, kv.value });
            try env_allocs.append(gpa, pair);
            try effective_argv.append(gpa, pair);
        }
        try effective_argv.appendSlice(gpa, argv);
    } else {
        try effective_argv.appendSlice(gpa, argv);
    }

    return executeSubprocess(gpa, io, effective_argv.items, cwd, state_dir, run_id, summary_cmd);
}

pub fn runAgent(gpa: Allocator, io: Io, req: AgentRequest) !RunOutcome {
    if (req.runner == .shell) {
        const cmd = req.shell_cmd orelse req.prompt;
        return runShell(gpa, io, req.cwd, cmd, req.state_dir, req.run_id);
    }

    if (req.shell_cmd) |custom| {
        if (custom.len > 0) {
            return runShell(gpa, io, req.cwd, custom, req.state_dir, req.run_id);
        }
    }

    const argv: []const []const u8 = switch (req.runner) {
        .agy => &.{ "agy", "-p", req.prompt, "--mode", "auto", "--dangerously-skip-permissions", "--output-format", "text" },
        .gemini => &.{ "gemini", "--skip-trust", "-p", req.prompt, "--approval-mode", "yolo", "-o", "text" },
        .codex => &.{ "codex", "exec", req.prompt },
        .claude => &.{ "claude", "-p", req.prompt },
        .magpie => &.{ "agy", "-p", req.prompt, "--mode", "auto", "--dangerously-skip-permissions", "--output-format", "text" },
        .shell => unreachable,
    };

    return runArgv(gpa, io, argv, req.cwd, req.state_dir, req.run_id, req.prompt, &.{});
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

    const result = std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(2 * 1024 * 1024),
        .stderr_limit = .limited(2 * 1024 * 1024),
    }) catch |err| {
        const end_ns = Io.Timestamp.now(io, .awake).nanoseconds;
        const dur_ms: i64 = @intCast(@divTrunc(end_ns - start_ns, std.time.ns_per_ms));
        const err_msg = try std.fmt.allocPrint(gpa, "failed to spawn {s}: {s}", .{ argv[0], @errorName(err) });
        const empty_out = try gpa.dupe(u8, "");
        const receipt = try writeReceipt(gpa, io, state_dir, run_id, summary_cmd, 127, dur_ms, empty_out, err_msg);
        return .{
            .exit_code = 127,
            .passed = false,
            .duration_ms = dur_ms,
            .stdout = empty_out,
            .stderr = err_msg,
            .receipt_path = receipt,
        };
    };

    const end_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const dur_ms: i64 = @intCast(@divTrunc(end_ns - start_ns, std.time.ns_per_ms));

    const exit_code: u8 = switch (result.term) {
        .exited => |c| c,
        .signal => 128,
        .stopped => 129,
        .unknown => 130,
    };

    const receipt = try writeReceipt(
        gpa,
        io,
        state_dir,
        run_id,
        summary_cmd,
        exit_code,
        dur_ms,
        result.stdout,
        result.stderr,
    );

    return .{
        .exit_code = exit_code,
        .passed = exit_code == 0,
        .duration_ms = dur_ms,
        .stdout = result.stdout,
        .stderr = result.stderr,
        .receipt_path = receipt,
    };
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

    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = out.written(),
    });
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
        &.{.{ .key = "FACTORY_TEST_ENV", .value = "magpie-wired" }},
    );
    defer out.deinit(gpa);

    try std.testing.expect(out.passed);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "magpie-wired") != null);
}
