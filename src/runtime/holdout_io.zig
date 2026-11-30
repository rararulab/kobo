const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const acceptance = @import("../engine/acceptance.zig");
const runner = @import("runner.zig");

/// Imperative I/O Shell for External Isolated Holdouts, Git Tamper Diff Audit, and Red-Green Base Replay.
/// All policy decisions live in pure Sans-I/O `src/engine/acceptance.zig`.
pub const ExternalHoldoutRun = struct {
    executed_count: u32,
    passed: bool,
    summary: []u8,
    receipt_path: []u8,

    pub fn deinit(self: *ExternalHoldoutRun, gpa: Allocator) void {
        gpa.free(self.summary);
        gpa.free(self.receipt_path);
    }
};

pub fn holdoutRootAbs(gpa: Allocator, io: Io, state_dir: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(state_dir)) {
        return std.fmt.allocPrint(gpa, "{s}/holdouts", .{state_dir});
    }
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    return std.fmt.allocPrint(gpa, "{s}/{s}/holdouts", .{ cwd_abs, state_dir });
}

pub fn projectHoldoutDir(gpa: Allocator, state_dir: []const u8, project_id: []const u8) ![]u8 {
    limits.assert(project_id.len > 0);
    return std.fmt.allocPrint(gpa, "{s}/holdouts/{s}", .{ state_dir, project_id });
}

pub fn writeHoldoutScript(
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    project_id: []const u8,
    scenario_name: []const u8,
    script_body: []const u8,
) ![]u8 {
    limits.assert(project_id.len > 0 and scenario_name.len > 0);
    const dir = try projectHoldoutDir(gpa, state_dir, project_id);
    defer gpa.free(dir);
    try Io.Dir.cwd().createDirPath(io, dir);

    const safe_name = try acceptance.sanitizeScenarioName(gpa, scenario_name);
    defer gpa.free(safe_name);
    const script_path = try std.fmt.allocPrint(gpa, "{s}/{s}.sh", .{ dir, safe_name });
    errdefer gpa.free(script_path);

    const content = try acceptance.wrapShellScript(gpa, script_body);
    defer gpa.free(content);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = content });
    return script_path;
}

pub fn listProjectHoldouts(gpa: Allocator, io: Io, state_dir: []const u8, project_id: []const u8) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }

    const dir_path = try projectHoldoutDir(gpa, state_dir, project_id);
    defer gpa.free(dir_path);

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return names;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".sh")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    return names;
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
    state_dir: []const u8,
    project_id: []const u8,
    ticket_id: []const u8,
    workspace_dir: []const u8,
    run_id: []const u8,
) !ExternalHoldoutRun {
    var all_scripts = try listProjectHoldouts(gpa, io, state_dir, project_id);
    defer {
        for (all_scripts.items) |s| gpa.free(s);
        all_scripts.deinit(gpa);
    }

    const ticket_file = try std.fmt.allocPrint(gpa, "{s}.sh", .{ticket_id});
    defer gpa.free(ticket_file);
    const holdout_dir_abs = try holdoutRootAbs(gpa, io, state_dir);
    defer gpa.free(holdout_dir_abs);
    const proj_dir_abs = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ holdout_dir_abs, project_id });
    defer gpa.free(proj_dir_abs);

    var executed: u32 = 0;
    var last_receipt: []u8 = try gpa.dupe(u8, "");
    errdefer gpa.free(last_receipt);

    for (all_scripts.items) |fname| {
        if (!acceptance.shouldRunScenario(fname, ticket_file)) continue;
        executed += 1;

        const script_abs = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ proj_dir_abs, fname });
        defer gpa.free(script_abs);
        const sub_run_id = try std.fmt.allocPrint(gpa, "{s}-ext-{d}", .{ run_id, executed });
        defer gpa.free(sub_run_id);

        // Clear FACTORY_API_TOKEN so ephemeral holdout servers stay isolated from host auth secrets.
        const env = [_]runner.EnvKV{
            .{ .key = "FACTORY_WORKSPACE", .value = workspace_dir },
            .{ .key = "FACTORY_PROJECT_ID", .value = project_id },
            .{ .key = "FACTORY_TICKET_ID", .value = ticket_id },
            .{ .key = "FACTORY_API_TOKEN", .value = "" },
        };
        var out = try runner.runArgv(gpa, io, &.{ "/bin/sh", script_abs }, workspace_dir, state_dir, sub_run_id, fname, &env);
        defer out.deinit(gpa);

        gpa.free(last_receipt);
        last_receipt = try gpa.dupe(u8, out.receipt_path);
        if (!out.passed) {
            const msg = try std.fmt.allocPrint(gpa, "External holdout '{s}' failed (exit={d})", .{ fname, out.exit_code });
            return .{ .executed_count = executed, .passed = false, .summary = msg, .receipt_path = last_receipt };
        }
    }
    const ok_msg = try std.fmt.allocPrint(gpa, "External isolated holdouts passed ({d} scenario(s))", .{executed});
    return .{ .executed_count = executed, .passed = true, .summary = ok_msg, .receipt_path = last_receipt };
}

pub fn verifyRedGreenOnBase(
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    project_id: []const u8,
    ticket_id: []const u8,
    workspace_dir: []const u8,
    run_id: []const u8,
) !acceptance.DiffAuditResult {
    const holdout_root = try holdoutRootAbs(gpa, io, state_dir);
    defer gpa.free(holdout_root);
    const ticket_script = try std.fmt.allocPrint(gpa, "{s}/{s}/{s}.sh", .{ holdout_root, project_id, ticket_id });
    defer gpa.free(ticket_script);

    Io.Dir.cwd().access(io, ticket_script, .{}) catch {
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
    // Clear FACTORY_API_TOKEN so base Red-Green holdouts do not inherit host tunnel credentials.
    const rg_env = [_]runner.EnvKV{.{ .key = "FACTORY_API_TOKEN", .value = "" }};
    var base_out = try runner.runArgv(gpa, io, &.{ "/bin/sh", ticket_script }, base_dir, state_dir, rg_run_id, "red-green-base", &rg_env);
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

    const p_fake = try writeHoldoutScript(gpa, io, state_dir, "P1", "P1-T1", "test -f app.txt");
    defer gpa.free(p_fake);
    var rg_fake = try verifyRedGreenOnBase(gpa, io, state_dir, "P1", "P1-T1", clone_dir, "rg-1");
    defer rg_fake.deinit(gpa);
    try std.testing.expect(!rg_fake.passed);

    const p_real = try writeHoldoutScript(gpa, io, state_dir, "P1", "P1-T2", "grep -q fixed app.txt");
    defer gpa.free(p_real);
    var rg_real = try verifyRedGreenOnBase(gpa, io, state_dir, "P1", "P1-T2", clone_dir, "rg-2");
    defer rg_real.deinit(gpa);
    try std.testing.expect(rg_real.passed);
}
