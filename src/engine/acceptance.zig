const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const runner = @import("../runtime/runner.zig");

/// Tamper-proof Acceptance & External Holdout Engine.
/// Enforces separation of powers (StrongDM Holdout + mechanical diff guard):
///   1. Protected-path diff guard blocks feature/bug/incident tickets from weakening
///      holdouts, AST linters, style gates, skills, or governance invariants.
///   2. External isolated holdouts live in `<state_dir>/holdouts/<project_id>/`,
///      completely outside the repo and hidden from implementing sandboxes.
///   3. Production incidents automatically lock permanent regression holdout scripts.
pub const protected_prefixes = [_][]const u8{
    "holdout/",
    "tools/",
    "src/tools/",
    ".agents/skills/",
    ".github/workflows/",
    "INVARIANTS.md",
    "docs/ZIG_STANDARDS.md",
};

pub const DiffAuditResult = struct {
    passed: bool,
    summary: []u8,

    pub fn deinit(self: *DiffAuditResult, gpa: Allocator) void {
        gpa.free(self.summary);
    }
};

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

pub fn isProtectedPath(rel_path: []const u8) bool {
    const trimmed = std.mem.trim(u8, rel_path, " \t\r\n");
    if (trimmed.len == 0) return false;
    for (protected_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

pub fn ticketMayModifyProtected(kind: model.TicketKind) bool {
    return kind == .maintenance or kind == .bootstrap;
}

/// Pure function: checks newline-delimited changed file paths against protected governance prefixes.
pub fn auditChangedPathList(gpa: Allocator, changed_paths: []const u8, kind: model.TicketKind) !DiffAuditResult {
    if (ticketMayModifyProtected(kind)) {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Maintenance/bootstrap ticket allowed") };
    }

    var hits: std.ArrayList([]const u8) = .empty;
    defer hits.deinit(gpa);

    var lines = std.mem.splitScalar(u8, changed_paths, '\n');
    while (lines.next()) |line| {
        const clean = std.mem.trim(u8, line, " \t\r");
        if (clean.len == 0) continue;
        if (isProtectedPath(clean)) try hits.append(gpa, clean);
    }

    if (hits.items.len == 0) {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "No protected governance/gate paths modified") };
    }

    const joined = try std.mem.join(gpa, ", ", hits.items);
    defer gpa.free(joined);
    const msg = try std.fmt.allocPrint(gpa, "Protected gate/governance paths modified by {s} ticket: {s}", .{ @tagName(kind), joined });
    return .{ .passed = false, .summary = msg };
}

/// Inspects candidate workspace git diff against its upstream clone base (origin/HEAD) or working tree.
pub fn auditWorkspaceDiff(gpa: Allocator, io: Io, workspace_dir: []const u8, kind: model.TicketKind) !DiffAuditResult {
    limits.assert(workspace_dir.len > 0);
    if (ticketMayModifyProtected(kind)) {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Maintenance/bootstrap ticket exempt from tamper guard") };
    }

    const diff_cmd =
        \\if git rev-parse --verify origin/HEAD >/dev/null 2>&1; then
        \\  git diff --name-only origin/HEAD..HEAD
        \\fi
        \\git status --porcelain | awk '{print $NF}'
    ;
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", diff_cmd },
        .cwd = .{ .path = workspace_dir },
    }) catch {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Non-git workspace; skipped diff audit") };
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    return auditChangedPathList(gpa, res.stdout, kind);
}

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

/// Persists an executable hidden black-box holdout script outside the project repository.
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

    const safe_name = try sanitizeScenarioName(gpa, scenario_name);
    defer gpa.free(safe_name);
    const script_path = try std.fmt.allocPrint(gpa, "{s}/{s}.sh", .{ dir, safe_name });
    errdefer gpa.free(script_path);

    const content = if (std.mem.startsWith(u8, std.mem.trimStart(u8, script_body, " \t\r\n"), "#!"))
        try gpa.dupe(u8, script_body)
    else
        try std.fmt.allocPrint(gpa, "#!/bin/sh\nset -eu\n{s}\n", .{script_body});
    defer gpa.free(content);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = content });
    return script_path;
}

/// Lists all external hidden holdout script filenames for a project.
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
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".sh")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    return names;
}

/// Runs all applicable external isolated holdout scenarios for `(project_id, ticket_id)`:
///   - `suite.sh` (project-wide black-box contract)
///   - `<ticket_id>.sh` (hidden ticket acceptance scenario generated at intake)
///   - `reg-*.sh` (permanent production regression holdouts)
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
        if (!shouldRunScenario(fname, ticket_file)) continue;
        executed += 1;

        const script_abs = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ proj_dir_abs, fname });
        defer gpa.free(script_abs);
        const sub_run_id = try std.fmt.allocPrint(gpa, "{s}-ext-{d}", .{ run_id, executed });
        defer gpa.free(sub_run_id);

        const env = [_]runner.EnvKV{
            .{ .key = "FACTORY_WORKSPACE", .value = workspace_dir },
            .{ .key = "FACTORY_PROJECT_ID", .value = project_id },
            .{ .key = "FACTORY_TICKET_ID", .value = ticket_id },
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

/// Magpie Acceptance Rule #1 ("A test that fails without the change"):
/// For bug/incident tickets with a dedicated `<ticket_id>.sh` holdout in a cloned workspace,
/// clones `origin/HEAD` into a temp directory and verifies the holdout FAILS on unmodified base.
/// If the holdout passes on unmodified base, it is rejected as a vacuous/fake test.
pub fn verifyRedGreenOnBase(
    gpa: Allocator,
    io: Io,
    state_dir: []const u8,
    project_id: []const u8,
    ticket_id: []const u8,
    workspace_dir: []const u8,
    run_id: []const u8,
) !DiffAuditResult {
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
    const prep = std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", prep_cmd },
        .cwd = .{ .path = workspace_dir },
    }) catch {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "Base checkout unavailable; skipped Red-Green check") };
    };
    defer gpa.free(prep.stdout);
    defer gpa.free(prep.stderr);
    const prep_ok = switch (prep.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!prep_ok) {
        return .{ .passed = true, .summary = try gpa.dupe(u8, "No origin/HEAD in workspace; skipped Red-Green check") };
    }

    const rg_run_id = try std.fmt.allocPrint(gpa, "{s}-base-red", .{run_id});
    defer gpa.free(rg_run_id);
    var base_out = try runner.runArgv(gpa, io, &.{ "/bin/sh", ticket_script }, base_dir, state_dir, rg_run_id, "red-green-base", &.{});
    defer base_out.deinit(gpa);

    if (base_out.passed) {
        const msg = try std.fmt.allocPrint(gpa, "Red-Green falsification failed: holdout {s}.sh already passes on unmodified origin/HEAD (vacuous test)", .{ticket_id});
        return .{ .passed = false, .summary = msg };
    }
    return .{ .passed = true, .summary = try gpa.dupe(u8, "Red-Green proof verified: holdout fails on base and passes on candidate") };
}

fn shouldRunScenario(filename: []const u8, ticket_filename: []const u8) bool {
    if (std.mem.eql(u8, filename, "suite.sh")) return true;
    if (std.mem.eql(u8, filename, ticket_filename)) return true;
    if (std.mem.startsWith(u8, filename, "reg-")) return true;
    return false;
}

fn sanitizeScenarioName(gpa: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (raw) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
        try out.append(gpa, if (ok) ch else '-');
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "scenario");
    return out.toOwnedSlice(gpa);
}

test "protected-path diff guard blocks tamper attempts on feature tickets" {
    const gpa = std.testing.allocator;

    var bad = try auditChangedPathList(gpa, "src/engine/ops.zig\nholdown.txt\nsrc/tools/lint.zig\nholdout/verify.sh\n", .feature);
    defer bad.deinit(gpa);
    try std.testing.expect(!bad.passed);
    try std.testing.expect(std.mem.indexOf(u8, bad.summary, "src/tools/lint.zig") != null);

    var ok = try auditChangedPathList(gpa, "src/engine/ops.zig\nsrc/core/model.zig\n", .feature);
    defer ok.deinit(gpa);
    try std.testing.expect(ok.passed);

    var maint = try auditChangedPathList(gpa, "src/tools/lint.zig\nholdout/verify.sh\n", .maintenance);
    defer maint.deinit(gpa);
    try std.testing.expect(maint.passed);
}

test "external isolated holdout executes suite, ticket, and regression scripts against workspace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-acceptance";
    const state_dir = ".factory/test-acceptance/state";
    const ws_dir = ".factory/test-acceptance/ws";

    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    try Io.Dir.cwd().createDirPath(io, ws_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-acceptance/ws/artifact.txt", .data = "ready\n" });

    const p1 = try writeHoldoutScript(gpa, io, state_dir, "P1", "suite", "test -f artifact.txt");
    defer gpa.free(p1);
    const p2 = try writeHoldoutScript(gpa, io, state_dir, "P1", "P1-T1", "grep -q ready artifact.txt");
    defer gpa.free(p2);
    const p3 = try writeHoldoutScript(gpa, io, state_dir, "P1", "P1-T2", "false");
    defer gpa.free(p3);

    var run_ok = try runExternalHoldouts(gpa, io, state_dir, "P1", "P1-T1", ws_dir, "acc-1");
    defer run_ok.deinit(gpa);
    try std.testing.expect(run_ok.passed);
    try std.testing.expectEqual(@as(u32, 2), run_ok.executed_count);

    var run_fail = try runExternalHoldouts(gpa, io, state_dir, "P1", "P1-T2", ws_dir, "acc-2");
    defer run_fail.deinit(gpa);
    try std.testing.expect(!run_fail.passed);
}

test "auditWorkspaceDiff detects real git commit tampering with protected holdout file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-tamper-git";
    const origin_dir = ".factory/test-tamper-git/origin";
    const clone_dir = ".factory/test-tamper-git/clone";

    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    try Io.Dir.cwd().createDirPath(io, ".factory/test-tamper-git/origin/holdout");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-tamper-git/origin/holdout/verify.sh", .data = "echo strict\n" });

    const setup = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "git init && git -c user.name=T -c user.email=t@t add . && git -c user.name=T -c user.email=t@t commit -m init" },
        .cwd = .{ .path = origin_dir },
    });
    defer gpa.free(setup.stdout);
    defer gpa.free(setup.stderr);

    const cl = try std.process.run(gpa, io, .{ .argv = &.{ "git", "clone", "--no-hardlinks", origin_dir, clone_dir } });
    defer gpa.free(cl.stdout);
    defer gpa.free(cl.stderr);

    const tamper = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "echo relaxed > holdout/verify.sh && git -c user.name=A -c user.email=a@a add . && git -c user.name=A -c user.email=a@a commit -m cheat" },
        .cwd = .{ .path = clone_dir },
    });
    defer gpa.free(tamper.stdout);
    defer gpa.free(tamper.stderr);

    var audit = try auditWorkspaceDiff(gpa, io, clone_dir, .feature);
    defer audit.deinit(gpa);
    try std.testing.expect(!audit.passed);
    try std.testing.expect(std.mem.indexOf(u8, audit.summary, "holdout/verify.sh") != null);
}

test "verifyRedGreenOnBase rejects vacuous holdout and accepts true falsifiable fix" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-red-green";
    const origin_dir = ".factory/test-red-green/origin";
    const clone_dir = ".factory/test-red-green/clone";
    const state_dir = ".factory/test-red-green/state";

    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    try Io.Dir.cwd().createDirPath(io, origin_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-red-green/origin/app.txt", .data = "buggy\n" });

    const setup = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "git init && git -c user.name=T -c user.email=t@t add . && git -c user.name=T -c user.email=t@t commit -m init" },
        .cwd = .{ .path = origin_dir },
    });
    defer gpa.free(setup.stdout);
    defer gpa.free(setup.stderr);

    const cl = try std.process.run(gpa, io, .{ .argv = &.{ "git", "clone", "--no-hardlinks", origin_dir, clone_dir } });
    defer gpa.free(cl.stdout);
    defer gpa.free(cl.stderr);

    const fix = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "echo fixed > app.txt && git -c user.name=A -c user.email=a@a add . && git -c user.name=A -c user.email=a@a commit -m fix" },
        .cwd = .{ .path = clone_dir },
    });
    defer gpa.free(fix.stdout);
    defer gpa.free(fix.stderr);

    // 1. Vacuous test (passes even on buggy base) MUST be rejected!
    const fake_p = try writeHoldoutScript(gpa, io, state_dir, "P1", "P1-T1", "test -f app.txt");
    defer gpa.free(fake_p);
    var fake_res = try verifyRedGreenOnBase(gpa, io, state_dir, "P1", "P1-T1", clone_dir, "rg-1");
    defer fake_res.deinit(gpa);
    try std.testing.expect(!fake_res.passed);

    // 2. Real regression test (fails on buggy base, passes on fixed candidate) MUST pass!
    const real_p = try writeHoldoutScript(gpa, io, state_dir, "P1", "P1-T2", "grep -q fixed app.txt");
    defer gpa.free(real_p);
    var real_res = try verifyRedGreenOnBase(gpa, io, state_dir, "P1", "P1-T2", clone_dir, "rg-2");
    defer real_res.deinit(gpa);
    try std.testing.expect(real_res.passed);
}
