const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const k8s_sandbox = @import("../engine/k8s_sandbox.zig");
const workspace_refresh = @import("../engine/workspace_refresh.zig");
const runner = @import("runner.zig");
const RunLog = @import("run_log.zig").RunLog;
const model = @import("../core/model.zig");
const remote = @import("remote.zig");

/// Pluggable Sandbox Driver Interface (docker / k8s / seatbelt / ssh / none).
/// Subagents run inside an independent `git clone --no-hardlinks` workspace + OS/container/SSH boundary,
/// with zero write access to the host repo or host `.git` hooks.
pub const SandboxBackend = enum {
    auto,
    docker,
    k8s,
    seatbelt,
    ssh,
    none,
};

pub const SandboxPolicy = struct {
    backend: SandboxBackend = .auto,
    docker_image: []const u8 = "ubuntu:24.04",
    // k8s: one pod per run (engine/k8s_sandbox.zig). The worker shares `k8s_pvc` (mounted at
    // `k8s_pvc_root`) with the sandbox pods; set from KOBO_SANDBOX_* env by the CLI.
    k8s_namespace: []const u8 = "kobo",
    k8s_image: []const u8 = "",
    k8s_pvc: []const u8 = "kobo-work",
    k8s_pvc_root: []const u8 = "/work",
    k8s_runtime_class: []const u8 = "",
    ssh_host: []const u8 = "",
    ssh_remote_dir: []const u8 = "~/code/rararulab/kobo",
    memory_limit: []const u8 = "4g",
    cpu_limit: []const u8 = "2",
    pids_limit: u32 = 256,
    allow_network: bool = true,
    /// Absolute host paths (the store holding holdout scripts, their run dirs) kernel-denied for
    /// reads during implementation. Only seatbelt needs it: docker/k8s mount just the workspace.
    hidden_read_paths: []const []const u8 = &.{},
    /// Explicit caller-injected home directory (avoids libc `getenv` for static zero-libc Linux builds).
    home_dir: []const u8 = "/tmp",
    /// The agent profile this run is for ("" for verify/holdout runs). k8s mounts that profile's own
    /// home (`agent-homes/<id>`) when the volume has one, so a pod sees only its own agent login.
    agent_profile: []const u8 = "",

    /// k8s sandbox settings from KOBO_NAMESPACE / KOBO_SANDBOX_{IMAGE,PVC,PVC_ROOT,RUNTIME_CLASS}.
    pub fn withK8sEnv(self: SandboxPolicy, env: ?*const std.process.Environ.Map) SandboxPolicy {
        const m = env orelse return self;
        var p = self;
        p.k8s_namespace = m.get("KOBO_NAMESPACE") orelse p.k8s_namespace;
        p.k8s_image = m.get("KOBO_SANDBOX_IMAGE") orelse p.k8s_image;
        p.k8s_pvc = m.get("KOBO_SANDBOX_PVC") orelse p.k8s_pvc;
        p.k8s_pvc_root = m.get("KOBO_SANDBOX_PVC_ROOT") orelse p.k8s_pvc_root;
        p.k8s_runtime_class = m.get("KOBO_SANDBOX_RUNTIME_CLASS") orelse p.k8s_runtime_class;
        return p;
    }
};

pub const SandboxHandle = struct {
    ticket_id: []u8,
    root_dir: []u8,
    workspace_dir: []u8,
    effective_backend: SandboxBackend,
    isolated_clone: bool,
    /// The workspace existed before this provision (a retry or a later step), so it may be stale.
    reused: bool = false,

    pub fn deinit(self: *SandboxHandle, gpa: Allocator) void {
        gpa.free(self.ticket_id);
        gpa.free(self.root_dir);
        gpa.free(self.workspace_dir);
    }
};

pub const ExecRequest = struct {
    handle: *const SandboxHandle,
    policy: SandboxPolicy,
    argv: []const []const u8,
    log: *RunLog,
    run_id: []const u8,
    summary_cmd: []const u8,
    extra_env: []const runner.EnvKV,
};

pub const BackendDriver = struct {
    execFn: *const fn (gpa: Allocator, io: Io, req: ExecRequest) anyerror!runner.RunOutcome,
};

pub fn driverFor(backend: SandboxBackend) BackendDriver {
    return switch (backend) {
        .docker => .{ .execFn = execDocker },
        .seatbelt => .{ .execFn = execSeatbelt },
        .k8s => .{ .execFn = execK8s },
        .ssh => .{ .execFn = execSsh },
        .none, .auto => .{ .execFn = execDirect },
    };
}

pub fn backendFromString(s: []const u8) ?SandboxBackend {
    return std.meta.stringToEnum(SandboxBackend, s);
}

pub fn resolveBackend(gpa: Allocator, io: Io, requested: SandboxBackend) SandboxBackend {
    return resolveBackendForPolicy(gpa, io, .{ .backend = requested });
}

pub fn resolveBackendForPolicy(gpa: Allocator, io: Io, policy: SandboxPolicy) SandboxBackend {
    if (policy.backend != .auto) return policy.backend;
    if (probeCommand(gpa, io, &.{ "docker", "info", "--format", "{{.ServerVersion}}" }) and
        probeCommand(gpa, io, &.{ "docker", "image", "inspect", policy.docker_image }))
    {
        return .docker;
    }
    if (builtin.os.tag == .macos and probeCommand(gpa, io, &.{ "/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true" })) {
        return .seatbelt;
    }
    return .none;
}

fn probeCommand(gpa: Allocator, io: Io, argv: []const []const u8) bool {
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

pub fn provision(
    gpa: Allocator,
    io: Io,
    repo_path: []const u8,
    state_dir: []const u8,
    ticket_id: []const u8,
    policy: SandboxPolicy,
) !SandboxHandle {
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);

    const root_dir = if (std.fs.path.isAbsolute(state_dir))
        try std.fmt.allocPrint(gpa, "{s}/sandboxes/{s}", .{ state_dir, ticket_id })
    else
        try std.fmt.allocPrint(gpa, "{s}/{s}/sandboxes/{s}", .{ cwd_abs, state_dir, ticket_id });
    errdefer gpa.free(root_dir);

    const workspace_dir = try std.fmt.allocPrint(gpa, "{s}/workspace", .{root_dir});
    errdefer gpa.free(workspace_dir);
    const effective = resolveBackendForPolicy(gpa, io, policy);

    if (Io.Dir.cwd().access(io, workspace_dir, .{})) |_| {
        return .{ .ticket_id = try gpa.dupe(u8, ticket_id), .root_dir = root_dir, .workspace_dir = workspace_dir, .effective_backend = effective, .isolated_clone = true, .reused = true };
    } else |_| {}

    try Io.Dir.cwd().createDirPath(io, root_dir);
    const src_abs = if (std.fs.path.isAbsolute(repo_path))
        try gpa.dupe(u8, repo_path)
    else
        try std.fmt.allocPrint(gpa, "{s}/{s}", .{ cwd_abs, repo_path });
    defer gpa.free(src_abs);

    const cloned = probeCommand(gpa, io, &.{ "git", "clone", "--no-hardlinks", src_abs, workspace_dir });
    if (!cloned) try Io.Dir.cwd().createDirPath(io, workspace_dir);

    return .{ .ticket_id = try gpa.dupe(u8, ticket_id), .root_dir = root_dir, .workspace_dir = workspace_dir, .effective_backend = effective, .isolated_clone = cloned };
}

/// Deletes sandboxes of terminal tickets (live/failed/cancelled). A ticket parked at a human gate
/// keeps its workspace (an approved gate resumes there) but drops `.zig-cache`: it is rebuildable
/// and is nearly all of a sandbox's size (~4 GB of a 4.2 GB sandbox on local-rara).
pub fn pruneTerminal(gpa: Allocator, io: Io, state_dir: []const u8, tickets: []const model.Ticket) !u32 {
    var pruned: u32 = 0;
    for (tickets) |t| {
        if (!t.stage.isTerminal() and t.stage != .waiting_human) continue;
        const dir = if (t.stage == .waiting_human)
            try std.fmt.allocPrint(gpa, "{s}/sandboxes/{s}/workspace/.zig-cache", .{ state_dir, t.id })
        else
            try std.fmt.allocPrint(gpa, "{s}/sandboxes/{s}", .{ state_dir, t.id });
        defer gpa.free(dir);
        Io.Dir.cwd().access(io, dir, .{}) catch continue;
        try Io.Dir.cwd().deleteTree(io, dir);
        pruned += 1;
    }
    return pruned;
}

pub fn execInSandbox(
    gpa: Allocator,
    io: Io,
    handle: *const SandboxHandle,
    policy: SandboxPolicy,
    argv: []const []const u8,
    log: *RunLog,
    run_id: []const u8,
    summary_cmd: []const u8,
    extra_env: []const runner.EnvKV,
) !runner.RunOutcome {
    const driver = driverFor(handle.effective_backend);
    return driver.execFn(gpa, io, .{
        .handle = handle,
        .policy = policy,
        .argv = argv,
        .log = log,
        .run_id = run_id,
        .summary_cmd = summary_cmd,
        .extra_env = extra_env,
    });
}

fn execDocker(gpa: Allocator, io: Io, req: ExecRequest) !runner.RunOutcome {
    var docker_argv: std.ArrayList([]const u8) = .empty;
    defer docker_argv.deinit(gpa);

    const mount = try std.fmt.allocPrint(gpa, "{s}:/workspace", .{req.handle.workspace_dir});
    defer gpa.free(mount);
    const pids = try std.fmt.allocPrint(gpa, "{d}", .{req.policy.pids_limit});
    defer gpa.free(pids);

    try docker_argv.appendSlice(gpa, &.{
        "docker",                "run",                                   "--rm",
        "--cap-drop=ALL",        "--security-opt=no-new-privileges:true", "--memory",
        req.policy.memory_limit, "--cpus",                                req.policy.cpu_limit,
        "--pids-limit",          pids,                                    "-v",
        mount,                   "-w",                                    "/workspace",
    });
    if (!req.policy.allow_network) try docker_argv.appendSlice(gpa, &.{ "--network", "none" });

    var env_allocs: std.ArrayList([]u8) = .empty;
    defer {
        for (env_allocs.items) |s| gpa.free(s);
        env_allocs.deinit(gpa);
    }
    for (req.extra_env) |kv| {
        const pair = try std.fmt.allocPrint(gpa, "{s}={s}", .{ kv.key, kv.value });
        try env_allocs.append(gpa, pair);
        try docker_argv.appendSlice(gpa, &.{ "-e", pair });
    }
    try docker_argv.append(gpa, req.policy.docker_image);
    try docker_argv.appendSlice(gpa, req.argv);
    return runner.runArgv(gpa, io, docker_argv.items, req.handle.workspace_dir, req.log, req.run_id, req.summary_cmd, &.{});
}

fn execSeatbelt(gpa: Allocator, io: Io, req: ExecRequest) !runner.RunOutcome {
    const profile = try buildMacosSeatbeltProfile(gpa, req.handle.root_dir, req.policy.allow_network, req.policy.hidden_read_paths, req.policy.home_dir);
    defer gpa.free(profile);

    var sb_argv: std.ArrayList([]const u8) = .empty;
    defer sb_argv.deinit(gpa);
    try sb_argv.appendSlice(gpa, &.{ "/usr/bin/sandbox-exec", "-p", profile });
    try sb_argv.appendSlice(gpa, req.argv);
    return runner.runArgv(gpa, io, sb_argv.items, req.handle.workspace_dir, req.log, req.run_id, req.summary_cmd, req.extra_env);
}

/// One pod per run, attached: output and exit code come back through `kubectl run --rm -i`. The
/// pod gets only `extra_env` (agent account dirs), never the worker's own secrets.
fn execK8s(gpa: Allocator, io: Io, req: ExecRequest) !runner.RunOutcome {
    const p = req.policy;
    if (p.k8s_image.len == 0) return error.MissingSandboxImage;
    const env = try gpa.alloc(k8s_sandbox.EnvVar, req.extra_env.len);
    defer gpa.free(env);
    for (req.extra_env, env) |kv, *e| e.* = .{ .name = kv.key, .value = kv.value };
    var name_buf: [63]u8 = undefined;
    var home_buf: [k8s_sandbox.max_home_sub_path_len]u8 = undefined;
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const spec: k8s_sandbox.PodSpec = .{
        .name = k8s_sandbox.podName(&name_buf, req.handle.ticket_id, req.run_id, nonce),
        .namespace = p.k8s_namespace,
        .image = p.k8s_image,
        .runtime_class = p.k8s_runtime_class,
        .pvc = p.k8s_pvc,
        .pvc_root = p.k8s_pvc_root,
        .workspace = req.handle.workspace_dir,
        .argv = req.argv,
        .env = env,
        .cpu = p.cpu_limit,
        .home_sub_path = agentHomeSubPath(io, &home_buf, p),
    };
    const overrides = try k8s_sandbox.overridesJsonAlloc(gpa, spec);
    defer gpa.free(overrides);
    const argv = try k8s_sandbox.kubectlArgvAlloc(gpa, spec, overrides);
    defer gpa.free(argv);
    return runner.runArgv(gpa, io, argv, req.handle.workspace_dir, req.log, req.run_id, req.summary_cmd, &.{});
}

/// The profile's own home when `<pvc_root>/agent-homes/<id>` exists on the volume (the worker
/// mounts the whole volume at pvc_root), else the shared `agent-home` every pod used before.
fn agentHomeSubPath(io: Io, buf: *[k8s_sandbox.max_home_sub_path_len]u8, p: SandboxPolicy) []const u8 {
    const sub = k8s_sandbox.profileHomeSubPath(buf, p.agent_profile) orelse return k8s_sandbox.shared_home_sub_path;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ std.mem.trimEnd(u8, p.k8s_pvc_root, "/"), sub }) catch return k8s_sandbox.shared_home_sub_path;
    Io.Dir.cwd().access(io, path, .{}) catch return k8s_sandbox.shared_home_sub_path;
    return sub;
}

fn execSsh(gpa: Allocator, io: Io, req: ExecRequest) !runner.RunOutcome {
    if (req.policy.ssh_host.len == 0) return error.MissingSshHost;
    var cmd_buf: std.ArrayList(u8) = .empty;
    defer cmd_buf.deinit(gpa);
    for (req.argv, 0..) |arg, idx| {
        if (idx > 0) try cmd_buf.append(gpa, ' ');
        const q = try remote.shellSingleQuote(gpa, arg);
        defer gpa.free(q);
        try cmd_buf.appendSlice(gpa, q);
    }
    const remote_cmd = try remote.buildLoginShellCmd(gpa, req.policy.ssh_remote_dir, cmd_buf.items);
    defer gpa.free(remote_cmd);
    return runner.runArgv(
        gpa,
        io,
        &.{ "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", req.policy.ssh_host, remote_cmd },
        req.handle.workspace_dir,
        req.log,
        req.run_id,
        req.summary_cmd,
        req.extra_env,
    );
}

fn execDirect(gpa: Allocator, io: Io, req: ExecRequest) !runner.RunOutcome {
    return runner.runArgv(gpa, io, req.argv, req.handle.workspace_dir, req.log, req.run_id, req.summary_cmd, req.extra_env);
}

pub fn fetchVerifiedCommitToHost(gpa: Allocator, io: Io, host_repo_path: []const u8, handle: *const SandboxHandle) ![]u8 {
    if (!handle.isolated_clone) return runner.gitHeadSha(gpa, io, handle.workspace_dir);
    const refspec = try std.fmt.allocPrint(gpa, "HEAD:refs/heads/factory/{s}", .{handle.ticket_id});
    defer gpa.free(refspec);
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "fetch", "--force", handle.workspace_dir, refspec },
        .cwd = .{ .path = host_repo_path },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return runner.gitHeadSha(gpa, io, handle.workspace_dir);
}

/// Before an implement retry: moves the host repo's current branch (the default branch, which
/// the coordinator keeps pulled) into the reused workspace as `origin/<branch>`, then rebases
/// inside the sandbox, since a rebase runs the workspace's model-written git config, hooks and
/// filters. The worker only pushes a ref, with the workspace's hooks off. Returns the implementer
/// note on a conflict (the rebase is aborted; caller frees), else null.
pub fn refreshWorkspace(gpa: Allocator, io: Io, host_repo_path: []const u8, handle: *const SandboxHandle, policy: SandboxPolicy, log: *RunLog, run_id: []const u8) !?[]u8 {
    if (!workspace_refresh.shouldRefresh(handle.reused, handle.isolated_clone)) return null;
    const head = std.process.run(gpa, io, .{ .argv = &.{ "git", "symbolic-ref", "--short", "HEAD" }, .cwd = .{ .path = host_repo_path } }) catch return null;
    defer gpa.free(head.stdout);
    defer gpa.free(head.stderr);
    const branch = std.mem.trim(u8, head.stdout, " \r\n\t");
    if (!exitedOk(head.term) or !workspace_refresh.isSafeBranch(branch)) return null;

    const refspec = try std.fmt.allocPrint(gpa, "+refs/heads/{s}:refs/remotes/origin/{s}", .{ branch, branch });
    defer gpa.free(refspec);
    const push = std.process.run(gpa, io, .{
        .argv = &.{ "git", "push", "--quiet", "--no-verify", "--receive-pack=git -c core.hooksPath=/dev/null receive-pack", handle.workspace_dir, refspec },
        .cwd = .{ .path = host_repo_path },
    }) catch return null;
    defer gpa.free(push.stdout);
    defer gpa.free(push.stderr);
    if (!exitedOk(push.term)) return null;

    const script = try workspace_refresh.rebaseScriptAlloc(gpa, branch);
    defer gpa.free(script);
    var out = try execInSandbox(gpa, io, handle, policy, &.{ "/bin/sh", "-c", script }, log, run_id, "refresh workspace onto the default branch", &.{});
    defer out.deinit(gpa);
    return workspace_refresh.conflictNoteAlloc(gpa, branch, out.exit_code, out.stdout);
}

fn exitedOk(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
}

pub fn buildMacosSeatbeltProfile(gpa: Allocator, sandbox_root: []const u8, allow_network: bool, hidden_read_paths: []const []const u8, home_dir: []const u8) ![]u8 {
    const net_rule = if (allow_network) "(allow network*)" else "(deny network*)";
    const home_str: []const u8 = if (home_dir.len > 0) home_dir else "/tmp";
    var hide: std.ArrayList(u8) = .empty;
    defer hide.deinit(gpa);
    for (hidden_read_paths) |p| try hide.print(gpa, "(deny file-read* (subpath \"{s}\"))\n", .{p});
    const hide_rule = hide.items;

    return std.fmt.allocPrint(gpa,
        \\(version 1)
        \\(allow default)
        \\{s}(deny file-write*)
        \\(allow file-write*
        \\  (subpath "{s}")
        \\  (subpath "/tmp")
        \\  (subpath "/private/tmp")
        \\  (subpath "/private/var/folders")
        \\  (subpath "/dev")
        \\  (subpath "{s}/.cache/zig")
        \\  (subpath "{s}/.bun")
        \\  (subpath "{s}/.gemini")
        \\  (subpath "{s}/.codex")
        \\  (subpath "{s}/.claude")
        \\  (literal "{s}/.claude.json")
        \\  (subpath "{s}/.kobo/accounts"))
        \\{s}
        \\
    , .{ hide_rule, sandbox_root, home_str, home_str, home_str, home_str, home_str, home_str, home_str, net_rule });
}

test "sandbox driver isolates workspace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base_dir = ".factory/test-sandbox";
    const repo_dir = ".factory/test-sandbox/repo";
    const state_dir = ".factory/test-sandbox/state";
    const host_sentinel = ".factory/test-sandbox/host_protected.txt";

    Io.Dir.cwd().deleteTree(io, base_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, base_dir) catch {};

    try Io.Dir.cwd().createDirPath(io, repo_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-sandbox/repo/app.txt", .data = "v1\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = host_sentinel, .data = "untouched\n" });

    const init_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "git init && git -c user.name=T -c user.email=t@t add . && git -c user.name=T -c user.email=t@t commit -m init" },
        .cwd = .{ .path = repo_dir },
    });
    defer gpa.free(init_res.stdout);
    defer gpa.free(init_res.stderr);

    const policy: SandboxPolicy = .{ .backend = .auto, .allow_network = false };
    var store = try @import("store.zig").Store.init(gpa, io, state_dir);
    defer store.deinit();
    var handle = try provision(gpa, io, repo_dir, state_dir, "SBX-T1", policy);
    defer handle.deinit(gpa);
    try std.testing.expect(handle.isolated_clone);

    var ok_run = try execInSandbox(gpa, io, &handle, policy, &.{ "/bin/sh", "-c", "echo inside-ok > app.txt" }, store.runs, "sbx-ok", "write inside", &.{});
    defer ok_run.deinit(gpa);
    try std.testing.expect(ok_run.passed);

    if (handle.effective_backend == .seatbelt) {
        const cwd_abs = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd_abs);
        const attack_cmd = try std.fmt.allocPrint(gpa, "echo pwned > '{s}/{s}'", .{ cwd_abs, host_sentinel });
        defer gpa.free(attack_cmd);
        var blocked = try execInSandbox(gpa, io, &handle, policy, &.{ "/bin/sh", "-c", attack_cmd }, store.runs, "sbx-attack", "host write", &.{});
        defer blocked.deinit(gpa);
        try std.testing.expect(!blocked.passed);
    }
}

fn testSh(gpa: Allocator, io: Io, dir: []const u8, cmd: []const u8) !void {
    const res = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", cmd }, .cwd = .{ .path = dir } });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    try std.testing.expect(exitedOk(res.term));
}

test "sandbox refresh rebases a reused workspace onto the latest main and reports conflicts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-sandbox-refresh";
    const host = base ++ "/host";
    const state_dir = base ++ "/state";
    const ws = state_dir ++ "/sandboxes/R-T1/workspace";
    const git_c = "git -c user.name=T -c user.email=t@t ";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, host);
    try testSh(gpa, io, host, "git init -q -b main && echo 1 > a.txt && echo x > b.txt && git add . && " ++ git_c ++ "commit -qm init");

    var store = try @import("store.zig").Store.init(gpa, io, state_dir);
    defer store.deinit();
    const policy: SandboxPolicy = .{ .backend = .none };
    var fresh = try provision(gpa, io, host, state_dir, "R-T1", policy);
    defer fresh.deinit(gpa);
    try std.testing.expect(!fresh.reused);
    try std.testing.expect((try refreshWorkspace(gpa, io, host, &fresh, policy, store.runs, "rf-0")) == null);

    // A first attempt commits in the workspace while main moves on elsewhere: a clean rebase.
    try testSh(gpa, io, ws, "echo ws > a.txt && git add . && " ++ git_c ++ "commit -qm attempt1");
    try testSh(gpa, io, host, "echo y > b.txt && " ++ git_c ++ "commit -qam main2");
    var retry = try provision(gpa, io, host, state_dir, "R-T1", policy);
    defer retry.deinit(gpa);
    try std.testing.expect(retry.reused);
    try std.testing.expect((try refreshWorkspace(gpa, io, host, &retry, policy, store.runs, "rf-1")) == null);
    try testSh(gpa, io, ws, "grep -qx y b.txt && grep -qx ws a.txt");

    // Main now touches the same file as uncommitted workspace edits: aborted, files named.
    try testSh(gpa, io, host, "echo host > a.txt && " ++ git_c ++ "commit -qam main3");
    try testSh(gpa, io, ws, "echo ws2 > a.txt");
    const note = (try refreshWorkspace(gpa, io, host, &retry, policy, store.runs, "rf-2")).?;
    defer gpa.free(note);
    try std.testing.expect(std.mem.startsWith(u8, note, "Rebase onto origin/main conflicted in files: a.txt."));
    try testSh(gpa, io, ws, "test ! -d .git/rebase-merge && test ! -d .git/rebase-apply && grep -qx ws2 a.txt");
}

test "sandbox GC prunes terminal tickets and only the build cache of ones awaiting a human" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const state_dir = ".factory/test-sandbox-gc";
    Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    const tickets = [_]model.Ticket{
        .{ .id = "T-live", .project_id = "P", .title = "", .brief = "", .stage = .live },
        .{ .id = "T-gate", .project_id = "P", .title = "", .brief = "", .stage = .waiting_human },
    };
    try Io.Dir.cwd().createDirPath(io, state_dir ++ "/sandboxes/T-live/workspace");
    try Io.Dir.cwd().createDirPath(io, state_dir ++ "/sandboxes/T-gate/workspace/.zig-cache/o");

    try std.testing.expectEqual(@as(u32, 2), try pruneTerminal(gpa, io, state_dir, &tickets));
    try std.testing.expectEqual(@as(u32, 0), try pruneTerminal(gpa, io, state_dir, &tickets));
    try Io.Dir.cwd().access(io, state_dir ++ "/sandboxes/T-gate/workspace", .{});
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, state_dir ++ "/sandboxes/T-gate/workspace/.zig-cache", .{}));
}

test "seatbelt profile confines writes to the sandbox plus the agent and toolchain caches" {
    const gpa = std.testing.allocator;
    const p = try buildMacosSeatbeltProfile(gpa, "/sb/T1", false, &.{ "/state/kobo.db", "/state/holdout-runs" }, "/Users/u");
    defer gpa.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "(deny file-write*)") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "(subpath \"/sb/T1\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "(subpath \"/Users/u/.bun\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "(subpath \"/Users/u/.cache/zig\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "(deny file-read* (subpath \"/state/kobo.db\"))\n(deny file-read* (subpath \"/state/holdout-runs\"))") != null);
}
