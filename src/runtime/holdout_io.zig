const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const acceptance = @import("../engine/acceptance.zig");
const runner = @import("runner.zig");
const RunLog = @import("run_log.zig").RunLog;
const store_mod = @import("store.zig");
const store_holdouts = @import("store_holdouts.zig");
const HoldoutList = store_holdouts.HoldoutList;

/// Imperative I/O Shell for External Isolated Holdouts, Git Tamper Diff Audit, and Red-Green Base Replay.
/// Scripts live in the store's `holdouts` table; a run writes the ones it needs to a fresh
/// `<state_dir>/holdout-runs/<run_id>/` and deletes them afterwards.
/// All policy decisions live in pure Sans-I/O `src/engine/acceptance.zig`.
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

/// Where one run's scripts are written: under the state dir, which no sandbox mounts (docker and
/// k8s pods see only their ticket workspace), and deleted when the run ends.
fn runDirAbs(gpa: Allocator, io: Io, state_dir: []const u8, run_id: []const u8) ![]u8 {
    limits.assert(run_id.len > 0);
    const abs = try stateDirAbs(gpa, io, state_dir);
    defer gpa.free(abs);
    return std.fmt.allocPrint(gpa, "{s}/holdout-runs/{s}", .{ abs, run_id });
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

/// Writes one script into `run_dir`; returns its absolute path. Caller frees (and deletes the file).
fn materialize(gpa: Allocator, io: Io, run_dir: []const u8, h: store_holdouts.Holdout) ![]u8 {
    limits.assert(h.name.len > 0 and std.mem.indexOfScalar(u8, h.name, '/') == null);
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ run_dir, h.name });
    errdefer gpa.free(path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = h.script });
    return path;
}

fn freshDir(io: Io, path: []const u8) !void {
    Io.Dir.cwd().deleteTree(io, path) catch {};
    try Io.Dir.cwd().createDirPath(io, path);
}

pub fn auditWorkspaceDiff(gpa: Allocator, io: Io, workspace_dir: []const u8, kind: model.TicketKind) !acceptance.DiffAuditResult {
    limits.assert(workspace_dir.len > 0);
    if (acceptance.ticketMayModifyProtected(kind)) {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Maintenance/bootstrap ticket exempt from tamper guard") };
    }
    const diff_cmd =
        \\if git rev-parse --verify origin/HEAD >/dev/null 2>&1; then
        \\  git diff --name-only origin/HEAD..HEAD
        \\fi
        \\git status --porcelain | awk '{print $NF}'
    ;
    const res = std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", diff_cmd }, .cwd = .{ .path = workspace_dir } }) catch {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Non-git workspace; skipped diff audit") };
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return acceptance.auditChangedPathList(gpa, res.stdout, kind);
}

pub fn runExternalHoldouts(
    gpa: Allocator,
    io: Io,
    log: *RunLog,
    holdouts: HoldoutList,
    state_dir: []const u8,
    project_id: []const u8,
    ticket_id: []const u8,
    workspace_dir: []const u8,
    run_id: []const u8,
) !ExternalHoldoutRun {
    const ticket_file = try std.fmt.allocPrint(gpa, "{s}.sh", .{ticket_id});
    defer gpa.free(ticket_file);
    const run_dir = try runDirAbs(gpa, io, state_dir, run_id);
    defer gpa.free(run_dir);
    try freshDir(io, run_dir);
    defer Io.Dir.cwd().deleteTree(io, run_dir) catch {};

    var executed: u32 = 0;
    var last_ref: []u8 = try gpa.dupe(u8, "");
    errdefer gpa.free(last_ref);

    for (holdouts.items) |h| {
        if (!acceptance.shouldRunScenario(h.name, ticket_file)) continue;
        executed += 1;

        const script_abs = try materialize(gpa, io, run_dir, h);
        defer gpa.free(script_abs);
        defer Io.Dir.cwd().deleteFile(io, script_abs) catch {};
        const sub_run_id = try std.fmt.allocPrint(gpa, "{s}-ext-{d}", .{ run_id, executed });
        defer gpa.free(sub_run_id);

        const env = [_]runner.EnvKV{
            .{ .key = "FACTORY_WORKSPACE", .value = workspace_dir },
            .{ .key = "FACTORY_PROJECT_ID", .value = project_id },
            .{ .key = "FACTORY_TICKET_ID", .value = ticket_id },
        };
        var out = try runner.runArgv(gpa, io, &.{ "/bin/sh", script_abs }, workspace_dir, log, sub_run_id, h.name, &env);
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

pub fn verifyRedGreenOnBase(
    gpa: Allocator,
    io: Io,
    log: *RunLog,
    holdouts: HoldoutList,
    state_dir: []const u8,
    ticket_id: []const u8,
    workspace_dir: []const u8,
    run_id: []const u8,
) !acceptance.DiffAuditResult {
    const ticket_file = try std.fmt.allocPrint(gpa, "{s}.sh", .{ticket_id});
    defer gpa.free(ticket_file);
    const holdout = holdouts.find(ticket_file) orelse {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "No dedicated ticket holdout for Red-Green check") };
    };

    const base_dir = if (std.fs.path.isAbsolute(state_dir))
        try std.fmt.allocPrint(gpa, "{s}/red-green-{s}", .{ state_dir, run_id })
    else blk: {
        const cwd_abs = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd_abs);
        break :blk try std.fmt.allocPrint(gpa, "{s}/{s}/red-green-{s}", .{ cwd_abs, state_dir, run_id });
    };
    defer gpa.free(base_dir);
    Io.Dir.cwd().deleteTree(io, base_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, base_dir) catch {};

    const prep_cmd = try std.fmt.allocPrint(
        gpa,
        "BASE_SHA=\"$(git rev-parse --verify origin/HEAD 2>/dev/null)\" && git clone --no-hardlinks . '{s}' >/dev/null 2>&1 && git -C '{s}' checkout --detach \"$BASE_SHA\" >/dev/null 2>&1",
        .{ base_dir, base_dir },
    );
    defer gpa.free(prep_cmd);
    const prep = std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", prep_cmd }, .cwd = .{ .path = workspace_dir } }) catch {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Base checkout unavailable; skipped Red-Green check") };
    };
    defer gpa.free(prep.stdout);
    defer gpa.free(prep.stderr);
    const prep_ok = switch (prep.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!prep_ok) return .{ .passed = true, .summary = try gpa.dupe(u8, "No origin/HEAD in workspace; skipped Red-Green check") };

    const rg_run_id = try std.fmt.allocPrint(gpa, "{s}-base-red", .{run_id});
    defer gpa.free(rg_run_id);
    const run_dir = try runDirAbs(gpa, io, state_dir, rg_run_id);
    defer gpa.free(run_dir);
    try freshDir(io, run_dir);
    defer Io.Dir.cwd().deleteTree(io, run_dir) catch {};
    const ticket_script = try materialize(gpa, io, run_dir, holdout);
    defer gpa.free(ticket_script);
    var base_out = try runner.runArgv(gpa, io, &.{ "/bin/sh", ticket_script }, base_dir, log, rg_run_id, "red-green-base", &.{});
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

    var tamper = try auditWorkspaceDiff(gpa, io, clone_dir, .feature);
    defer tamper.deinit(gpa);
    try std.testing.expect(!tamper.passed);

    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    gpa.free(try lockHoldout(&store, "P1", "P1-T1", "test -f app.txt"));
    gpa.free(try lockHoldout(&store, "P1", "P1-T2", "grep -q fixed app.txt"));
    const hs = try store.holdoutsLoad(gpa, "P1");
    defer hs.deinit(gpa);

    var rg_fake = try verifyRedGreenOnBase(gpa, io, store.runs, hs, state_dir, "P1-T1", clone_dir, "rg-1");
    defer rg_fake.deinit(gpa);
    try std.testing.expect(!rg_fake.passed);
    var rg_real = try verifyRedGreenOnBase(gpa, io, store.runs, hs, state_dir, "P1-T2", clone_dir, "rg-2");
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

    var run = try runExternalHoldouts(gpa, io, store.runs, hs, state_dir, "P1", "P1-T1", ws, "h-1");
    defer run.deinit(gpa);
    try std.testing.expect(run.passed);
    try std.testing.expectEqual(@as(u32, 2), run.executed_count);
    const ran = try Io.Dir.cwd().readFileAlloc(io, ws ++ "/ran.txt", gpa, .limited(1024));
    defer gpa.free(ran);
    try std.testing.expectEqualStrings("t1\nsuite\n", ran);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, state_dir ++ "/holdout-runs/h-1", .{}));
}
