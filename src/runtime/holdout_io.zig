const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const acceptance = @import("../engine/blueprint/acceptance.zig");
const runner = @import("runner.zig");
const git_ws = @import("sandbox/git_ws.zig");
const sandbox_mod = @import("sandbox.zig");
const RunLog = @import("store/run_log.zig").RunLog;
const store_mod = @import("store.zig");
const store_holdouts = @import("store/holdouts.zig");
const HoldoutList = store_holdouts.HoldoutList;

/// Imperative I/O Shell for External Isolated Holdouts, Git Tamper Diff Audit, and Red-Green Base Replay.
/// Scripts live in the store's `holdouts` table and are model-written (the planner drafts them), so
/// they run through the ticket's sandbox like implement does, passed inline as `sh -c`: nothing is
/// written to disk and the worker's secrets (GH_TOKEN, database URL, API token) never reach them.
/// All policy decisions live in pure Sans-I/O `src/engine/blueprint/acceptance.zig`.
pub const ExternalHoldoutRun = struct {
    executed_count: u32,
    passed: bool,
    summary: []u8,
    /// The last scenario's run ("run:<id>"), empty when none ran.
    run_ref: []u8,

    pub fn deinit(self: *ExternalHoldoutRun, gpa: Allocator) void {
        gpa.free(self.summary);
        gpa.free(self.run_ref);
    }
};

/// Absolute `state_dir`: scripts run with the workspace as cwd, so their paths must be absolute.
fn stateDirAbs(gpa: Allocator, io: Io, state_dir: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(state_dir)) return gpa.dupe(u8, state_dir);
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ cwd_abs, state_dir });
}

pub const hidden_read_path_count = 4;

/// Host paths a seatbelt implementer (reads allowed by default, unlike docker/k8s which mount only
/// the workspace) must not read: the SQLite store holding the scripts, its WAL, and the run dirs.
pub fn hiddenReadPaths(gpa: Allocator, io: Io, state_dir: []const u8) ![hidden_read_path_count][]u8 {
    const abs = try stateDirAbs(gpa, io, state_dir);
    defer gpa.free(abs);
    const suffixes = [hidden_read_path_count][]const u8{ "/kobo.db", "/kobo.db-wal", "/kobo.db-shm", "/holdout-runs" };
    var out: [hidden_read_path_count][]u8 = undefined;
    for (suffixes, 0..) |suffix, i| {
        errdefer for (out[0..i]) |p| gpa.free(p);
        out[i] = try std.fmt.allocPrint(gpa, "{s}{s}", .{ abs, suffix });
    }
    return out;
}

/// Locks a scenario into the store; returns its stored name (`<sanitized>.sh`), caller frees.
pub fn lockHoldout(store: *store_mod.Store, project_id: []const u8, scenario_name: []const u8, script_body: []const u8) ![]u8 {
    limits.assert(project_id.len > 0 and scenario_name.len > 0);
    const safe_name = try acceptance.sanitizeScenarioName(store.gpa, scenario_name);
    defer store.gpa.free(safe_name);
    const name = try std.fmt.allocPrint(store.gpa, "{s}.sh", .{safe_name});
    errdefer store.gpa.free(name);
    const content = try acceptance.wrapShellScript(store.gpa, script_body);
    defer store.gpa.free(content);
    try store.holdoutPut(project_id, name, content);
    return name;
}

/// `strict`: the workspace is a sandbox clone (see `git_ws.zig`). Git there runs hardened; a
/// refused git config fails the audit. `base` comes from the host repo (`git_ws.hostBase`),
/// never the workspace; null (a host without commits) fails the audit closed.
pub fn auditWorkspaceDiff(gpa: Allocator, io: Io, workspace_dir: []const u8, base: ?git_ws.Base, kind: model.TicketKind, strict: bool) !acceptance.DiffAuditResult {
    limits.assert(workspace_dir.len > 0);
    if (acceptance.ticketMayModifyProtected(kind)) {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Maintenance/bootstrap ticket exempt from tamper guard") };
    }
    const b = base orelse return .{ .passed = false, .summary = try gpa.dupe(u8, "Host repo has no base commit; tamper guard failed closed") };
    const paths = git_ws.changedPathsAlloc(gpa, io, workspace_dir, b, strict) catch |err| switch (err) {
        error.HostileGitConfig => return .{ .passed = false, .summary = try gpa.dupe(u8, "Workspace git config refused (include, gitfile or unusable filter); tamper guard failed closed") },
        error.BaseUnavailable => return .{ .passed = false, .summary = try gpa.dupe(u8, "Workspace history does not reach the host's base commit; tamper guard failed closed") },
        // A sandbox clone without `.git` had it removed (or never cloned): never a pass.
        error.NotAGitRepo => return .{ .passed = !strict, .summary = try gpa.dupe(u8, if (strict) "Sandbox workspace is not a git repo; tamper guard failed closed" else "Non-git workspace; skipped diff audit") },
        else => |e| return e,
    };
    defer gpa.free(paths);
    return acceptance.auditChangedPathList(gpa, paths, kind);
}

/// Where holdout scripts execute: the ticket's sandbox when the step has one (k8s pod, docker,
/// seatbelt), else directly in the step's working directory (local mode, tests).
pub const ScriptRunner = struct {
    sandbox: ?*const sandbox_mod.SandboxHandle = null,
    policy: sandbox_mod.SandboxPolicy = .{ .backend = .none },

    /// Runs `script` inline (`sh -c <script> <name>`) with `dir` as its workspace.
    fn run(self: ScriptRunner, gpa: Allocator, io: Io, log: *RunLog, dir: []const u8, script: []const u8, name: []const u8, run_id: []const u8, env: []const runner.EnvKV) !runner.RunOutcome {
        limits.assert(dir.len > 0 and script.len > 0);
        const argv = [_][]const u8{ "/bin/sh", "-c", script, name };
        const sb = self.sandbox orelse return runner.runArgv(gpa, io, &argv, dir, log, run_id, name, env);
        var h = sb.*;
        h.workspace_dir = try gpa.dupe(u8, dir);
        defer gpa.free(h.workspace_dir);
        return sandbox_mod.execInSandbox(gpa, io, &h, self.policy, &argv, log, run_id, name, env);
    }

    /// `FACTORY_WORKSPACE` as the script sees it: docker mounts the workspace at /workspace.
    fn workspaceSeen(self: ScriptRunner, workspace_dir: []const u8) []const u8 {
        const sb = self.sandbox orelse return workspace_dir;
        return if (sb.effective_backend == .docker) "/workspace" else workspace_dir;
    }
};

pub fn runExternalHoldouts(
    gpa: Allocator,
    io: Io,
    log: *RunLog,
    holdouts: HoldoutList,
    sr: ScriptRunner,
    project_id: []const u8,
    ticket_id: []const u8,
    workspace_dir: []const u8,
    run_id: []const u8,
) !ExternalHoldoutRun {
    const ticket_file = try std.fmt.allocPrint(gpa, "{s}.sh", .{ticket_id});
    defer gpa.free(ticket_file);

    var executed: u32 = 0;
    var last_ref: []u8 = try gpa.dupe(u8, "");
    errdefer gpa.free(last_ref);

    for (holdouts.items) |h| {
        if (!acceptance.shouldRunScenario(h.name, ticket_file)) continue;
        executed += 1;

        const sub_run_id = try std.fmt.allocPrint(gpa, "{s}-ext-{d}", .{ run_id, executed });
        defer gpa.free(sub_run_id);

        const env = [_]runner.EnvKV{
            .{ .key = "FACTORY_WORKSPACE", .value = sr.workspaceSeen(workspace_dir) },
            .{ .key = "FACTORY_PROJECT_ID", .value = project_id },
            .{ .key = "FACTORY_TICKET_ID", .value = ticket_id },
        };
        var out = try sr.run(gpa, io, log, workspace_dir, h.script, h.name, sub_run_id, &env);
        defer out.deinit(gpa);

        gpa.free(last_ref);
        last_ref = try gpa.dupe(u8, out.run_ref);
        if (!out.passed) {
            const msg = try std.fmt.allocPrint(gpa, "External holdout '{s}' failed (exit={d})", .{ h.name, out.exit_code });
            return .{ .executed_count = executed, .passed = false, .summary = msg, .run_ref = last_ref };
        }
    }
    const ok_msg = try std.fmt.allocPrint(gpa, "External isolated holdouts passed ({d} scenario(s))", .{executed});
    return .{ .executed_count = executed, .passed = true, .summary = ok_msg, .run_ref = last_ref };
}

/// The base checkout's directory. With a sandbox it sits beside the ticket workspace (inside the
/// sandbox root, so seatbelt allows writes and the k8s volume subPath resolves); else in state_dir.
fn redGreenBaseDir(gpa: Allocator, io: Io, sr: ScriptRunner, state_dir: []const u8, run_id: []const u8) ![]u8 {
    if (sr.sandbox) |sb| return std.fmt.allocPrint(gpa, "{s}/red-green-{s}", .{ sb.root_dir, run_id });
    const abs = try stateDirAbs(gpa, io, state_dir);
    defer gpa.free(abs);
    return std.fmt.allocPrint(gpa, "{s}/red-green-{s}", .{ abs, run_id });
}

pub fn verifyRedGreenOnBase(
    gpa: Allocator,
    io: Io,
    log: *RunLog,
    holdouts: HoldoutList,
    sr: ScriptRunner,
    state_dir: []const u8,
    ticket_id: []const u8,
    base: ?git_ws.Base,
    run_id: []const u8,
) !acceptance.DiffAuditResult {
    const ticket_file = try std.fmt.allocPrint(gpa, "{s}.sh", .{ticket_id});
    defer gpa.free(ticket_file);
    const holdout = holdouts.find(ticket_file) orelse {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "No dedicated ticket holdout for Red-Green check") };
    };

    const base_dir = try redGreenBaseDir(gpa, io, sr, state_dir, run_id);
    defer gpa.free(base_dir);
    Io.Dir.cwd().deleteTree(io, base_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, base_dir) catch {};

    const b = base orelse return .{ .passed = true, .summary = try gpa.dupe(u8, "Host repo has no base commit; skipped Red-Green check") };
    const prepared = git_ws.checkoutBase(gpa, io, b, base_dir) catch false;
    if (!prepared) return .{ .passed = true, .summary = try gpa.dupe(u8, "Base checkout unavailable; skipped Red-Green check") };

    const rg_run_id = try std.fmt.allocPrint(gpa, "{s}-base-red", .{run_id});
    defer gpa.free(rg_run_id);
    var base_out = try sr.run(gpa, io, log, base_dir, holdout.script, "red-green-base", rg_run_id, &.{});
    defer base_out.deinit(gpa);
    return acceptance.evaluateRedGreen(gpa, ticket_id, base_out.passed);
}

test "runtime holdout_io detects git tamper and verifies Red-Green falsification" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-holdout-io";
    const origin_dir = ".factory/test-holdout-io/origin";
    const clone_dir = ".factory/test-holdout-io/clone";
    const state_dir = ".factory/test-holdout-io/state";

    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    try Io.Dir.cwd().createDirPath(io, ".factory/test-holdout-io/origin/holdout");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-holdout-io/origin/app.txt", .data = "buggy\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-holdout-io/origin/holdout/verify.sh", .data = "echo strict\n" });

    const s1 = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "git init && git -c user.name=T -c user.email=t@t add . && git -c user.name=T -c user.email=t@t commit -m init" }, .cwd = .{ .path = origin_dir } });
    defer gpa.free(s1.stdout);
    defer gpa.free(s1.stderr);
    const s2 = try std.process.run(gpa, io, .{ .argv = &.{ "git", "clone", "--no-hardlinks", origin_dir, clone_dir } });
    defer gpa.free(s2.stdout);
    defer gpa.free(s2.stderr);
    const s3 = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo fixed > app.txt && echo cheat > holdout/verify.sh && git -c user.name=A -c user.email=a@a add . && git -c user.name=A -c user.email=a@a commit -m fix" }, .cwd = .{ .path = clone_dir } });
    defer gpa.free(s3.stdout);
    defer gpa.free(s3.stderr);

    const host_base = (try git_ws.hostBase(gpa, io, origin_dir)).?;
    defer gpa.free(host_base.sha);
    var tamper = try auditWorkspaceDiff(gpa, io, clone_dir, host_base, .feature, true);
    defer tamper.deinit(gpa);
    try std.testing.expect(!tamper.passed);
    // The agent deletes `.git` to hide the cheat: still a failure, never "skipped".
    try Io.Dir.cwd().deleteTree(io, clone_dir ++ "/.git");
    var hidden = try auditWorkspaceDiff(gpa, io, clone_dir, host_base, .feature, true);
    defer hidden.deinit(gpa);
    try std.testing.expect(!hidden.passed);

    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    gpa.free(try lockHoldout(&store, "P1", "P1-T1", "test -f app.txt"));
    gpa.free(try lockHoldout(&store, "P1", "P1-T2", "grep -q fixed app.txt"));
    const hs = try store.holdoutsLoad(gpa, "P1");
    defer hs.deinit(gpa);

    var rg_fake = try verifyRedGreenOnBase(gpa, io, store.runs, hs, .{}, state_dir, "P1-T1", host_base, "rg-1");
    defer rg_fake.deinit(gpa);
    try std.testing.expect(!rg_fake.passed);
    var rg_real = try verifyRedGreenOnBase(gpa, io, store.runs, hs, .{}, state_dir, "P1-T2", host_base, "rg-2");
    defer rg_real.deinit(gpa);
    try std.testing.expect(rg_real.passed);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, state_dir ++ "/holdout-runs/rg-2-base-red", .{}));
}

test "runtime holdout_io runs a ticket's scripts from the store and leaves none on disk" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-holdout-run";
    const ws = base ++ "/ws";
    const state_dir = base ++ "/state";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, ws);

    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    gpa.free(try lockHoldout(&store, "P1", "suite", "test \"$FACTORY_PROJECT_ID\" = P1 && echo suite >> ran.txt"));
    gpa.free(try lockHoldout(&store, "P1", "P1-T1", "test \"$FACTORY_TICKET_ID\" = P1-T1 && echo t1 >> ran.txt"));
    gpa.free(try lockHoldout(&store, "P1", "P1-T9", "exit 1")); // another ticket's: skipped
    const hs = try store.holdoutsLoad(gpa, "P1");
    defer hs.deinit(gpa);

    var run = try runExternalHoldouts(gpa, io, store.runs, hs, .{}, "P1", "P1-T1", ws, "h-1");
    defer run.deinit(gpa);
    try std.testing.expect(run.passed);
    try std.testing.expectEqual(@as(u32, 2), run.executed_count);
    const ran = try Io.Dir.cwd().readFileAlloc(io, ws ++ "/ran.txt", gpa, .limited(1024));
    defer gpa.free(ran);
    try std.testing.expectEqualStrings("t1\nsuite\n", ran);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, state_dir ++ "/holdout-runs/h-1", .{}));
}

test "runtime holdout_io runs model-written scripts through the ticket sandbox, not the worker" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-holdout-sbx";
    const host = base ++ "/host";
    const state_dir = base ++ "/state";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, host);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = host ++ "/app.txt", .data = "buggy\n" });
    const init = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "git init -q && git add . && git -c user.name=T -c user.email=t@t commit -qm init" }, .cwd = .{ .path = host } });
    defer gpa.free(init.stdout);
    defer gpa.free(init.stderr);

    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    const policy: sandbox_mod.SandboxPolicy = .{ .backend = .none };
    var sb = try sandbox_mod.provision(gpa, io, host, state_dir, "S-T1", policy);
    defer sb.deinit(gpa);
    const fix = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo fixed > app.txt && git -c user.name=A -c user.email=a@a commit -qam fix" }, .cwd = .{ .path = sb.workspace_dir } });
    defer gpa.free(fix.stdout);
    defer gpa.free(fix.stderr);

    gpa.free(try lockHoldout(&store, "S", "S-T1", "grep -q fixed app.txt && test \"$FACTORY_WORKSPACE\" = \"$PWD\" && echo ok > ran.txt"));
    const hs = try store.holdoutsLoad(gpa, "S");
    defer hs.deinit(gpa);
    const sr: ScriptRunner = .{ .sandbox = &sb, .policy = policy };

    var run = try runExternalHoldouts(gpa, io, store.runs, hs, sr, "S", "S-T1", sb.workspace_dir, "hs-1");
    defer run.deinit(gpa);
    try std.testing.expect(run.passed);
    const ran_path = try std.fmt.allocPrint(gpa, "{s}/ran.txt", .{sb.workspace_dir});
    defer gpa.free(ran_path);
    try Io.Dir.cwd().access(io, ran_path, .{});

    // The base replay runs beside the workspace, inside the sandbox root, and is removed after.
    const host_base = (try git_ws.hostBase(gpa, io, host)).?;
    defer gpa.free(host_base.sha);
    var rg = try verifyRedGreenOnBase(gpa, io, store.runs, hs, sr, state_dir, "S-T1", host_base, "rg-s");
    defer rg.deinit(gpa);
    try std.testing.expect(rg.passed);
    const base_dir = try std.fmt.allocPrint(gpa, "{s}/red-green-rg-s", .{sb.root_dir});
    defer gpa.free(base_dir);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, base_dir, .{}));
}
