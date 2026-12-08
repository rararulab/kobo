const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const git_guard = @import("../engine/git_guard.zig");

/// Git commands the worker runs on a model-written workspace (commit, tamper audit, Red-Green
/// base clone, fetch to the host), every one through `engine/git_guard.zig`'s hardened argv.
/// The threat model is documented there. `strict` (sandbox workspaces) also requires `.git`
/// to be a real directory: a gitfile or symlink could point git at the host checkout's
/// repository. A git worktree (local `--worktree` mode) legitimately has a gitfile.
pub const zero_sha = "0000000000000000000000000000000000000000";

const Captured = struct { ok: bool, stdout: []const u8 };

/// Runs one hardened git command; stdout lives in `arena`.
fn run(gpa: Allocator, io: Io, arena: Allocator, cwd: []const u8, spec: git_guard.Spec, sub: []const []const u8) !Captured {
    const argv = try git_guard.argvAlloc(arena, spec, sub);
    const res = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = cwd } });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    return .{ .ok = ok, .stdout = try arena.dupe(u8, res.stdout) };
}

/// `p` made absolute: commands run with the repo as cwd and an explicit `--git-dir`.
fn absPath(io: Io, arena: Allocator, p: []const u8) ![]const u8 {
    limits.assert(p.len > 0);
    if (std.fs.path.isAbsolute(p)) return p;
    const cwd = try std.process.currentPathAlloc(io, arena);
    return std.fs.path.join(arena, &.{ cwd, p });
}

/// The spec every command on `rel_dir` uses: explicit (absolute) repo plus one override set per
/// config filter. `spec.workspace.?` is the cwd for its commands.
fn openSpec(gpa: Allocator, io: Io, arena: Allocator, rel_dir: []const u8, strict: bool) !git_guard.Spec {
    const dir = try absPath(io, arena, rel_dir);
    if (strict) {
        const dot_git = try std.fmt.allocPrint(arena, "{s}/.git", .{dir});
        const st = Io.Dir.cwd().statFile(io, dot_git, .{ .follow_symlinks = false }) catch return error.NotAGitRepo;
        if (st.kind != .directory) return error.HostileGitConfig;
    }
    const listing = try run(gpa, io, arena, dir, .{ .workspace = dir }, &git_guard.config_list_args);
    if (!listing.ok) return error.NotAGitRepo;
    return .{ .workspace = dir, .filters = try git_guard.filterNames(arena, listing.stdout) };
}

/// Commits any changes in `dir` as the factory and returns HEAD (caller frees).
pub fn commitIfDirty(gpa: Allocator, io: Io, dir: []const u8, message: []const u8, strict: bool) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spec = try openSpec(gpa, io, arena, dir, strict);
    const cwd = spec.workspace.?;

    const status = try run(gpa, io, arena, cwd, spec, &git_guard.status_args);
    if (std.mem.trim(u8, status.stdout, " \r\n\t").len > 0) {
        _ = try run(gpa, io, arena, cwd, spec, &git_guard.add_all_args);
        _ = try run(gpa, io, arena, cwd, spec, &git_guard.commitArgs(message));
    }
    const head = try run(gpa, io, arena, cwd, spec, &git_guard.head_args);
    if (!head.ok) return error.NoHead;
    return gpa.dupe(u8, std.mem.trim(u8, head.stdout, " \r\n\t"));
}

/// HEAD of `dir`, or the zero sha. `rev-parse` runs no hooks, filters or fsmonitor, so it needs
/// no filter listing, but it still gets the hardened argv.
pub fn headSha(gpa: Allocator, io: Io, dir: []const u8) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const abs = absPath(io, arena, dir) catch return gpa.dupe(u8, zero_sha);
    const head = run(gpa, io, arena, abs, .{ .workspace = abs }, &git_guard.head_args) catch return gpa.dupe(u8, zero_sha);
    const sha = std.mem.trim(u8, head.stdout, " \r\n\t");
    return gpa.dupe(u8, if (head.ok and sha.len > 0) sha else zero_sha);
}

/// Paths changed against `origin/HEAD` (committed) plus uncommitted ones, one per line (caller
/// frees), for the tamper audit.
pub fn changedPathsAlloc(gpa: Allocator, io: Io, dir: []const u8, strict: bool) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spec = try openSpec(gpa, io, arena, dir, strict);
    const cwd = spec.workspace.?;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const base = try run(gpa, io, arena, cwd, spec, &.{ "rev-parse", "--verify", "origin/HEAD" });
    if (base.ok) {
        const diff = try run(gpa, io, arena, cwd, spec, &.{ "diff", "--no-ext-diff", "--no-textconv", "--name-only", "origin/HEAD..HEAD" });
        try out.appendSlice(gpa, diff.stdout);
    }
    const status = try run(gpa, io, arena, cwd, spec, &git_guard.status_args);
    const paths = try git_guard.porcelainPathsAlloc(gpa, status.stdout);
    defer gpa.free(paths);
    try out.appendSlice(gpa, paths);
    return out.toOwnedSlice(gpa);
}

/// Clones `dir` into `base_dir` checked out (detached) at `dir`'s `origin/HEAD`. False when the
/// workspace has no `origin/HEAD` or a step fails.
pub fn cloneAtOriginHead(gpa: Allocator, io: Io, dir: []const u8, base_dir: []const u8, strict: bool) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spec = try openSpec(gpa, io, arena, dir, strict);
    const cwd = spec.workspace.?;
    const base_abs = try absPath(io, arena, base_dir);

    const base = try run(gpa, io, arena, cwd, spec, &.{ "rev-parse", "--verify", "origin/HEAD" });
    if (!base.ok) return false;
    const sha = std.mem.trim(u8, base.stdout, " \r\n\t");
    const pack = try packArg(arena, "upload-pack");
    const clone = try run(gpa, io, arena, cwd, .{}, &.{ "clone", "-q", "--no-hardlinks", "--no-checkout", pack, cwd, base_abs });
    if (!clone.ok) return false;
    // A fresh clone: its config is git's own, but the checked-out tree is still model-written.
    const checkout = try run(gpa, io, arena, base_abs, .{ .workspace = base_abs }, &.{ "checkout", "-q", "--detach", sha });
    return checkout.ok;
}

/// Fetches `src_ref` of the workspace into the (trusted) host repo as `dst_ref`; returns the
/// fetched sha from the host repo (caller frees), never reading the workspace's own HEAD.
pub fn fetchToHost(gpa: Allocator, io: Io, host_repo: []const u8, workspace: []const u8, src_ref: []const u8, dst_ref: []const u8) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refspec = try std.fmt.allocPrint(arena, "+{s}:{s}", .{ src_ref, dst_ref });
    const pack = try packArg(arena, "upload-pack");
    const fetched = try run(gpa, io, arena, host_repo, .{}, &.{ "fetch", "-q", "--no-tags", pack, try absPath(io, arena, workspace), refspec });
    if (!fetched.ok) return error.FetchFailed;
    const head = try run(gpa, io, arena, host_repo, .{}, &.{ "rev-parse", "--verify", dst_ref });
    if (!head.ok) return error.FetchFailed;
    return gpa.dupe(u8, std.mem.trim(u8, head.stdout, " \r\n\t"));
}

/// Pushes `refspec` from the host repo into the workspace. Its receive-pack runs on the
/// model-written repo, so it gets the hardening on its own command line.
pub fn pushToWorkspace(gpa: Allocator, io: Io, host_repo: []const u8, workspace: []const u8, refspec: []const u8) bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pack = packArg(arena, "receive-pack") catch return false;
    const ws = absPath(io, arena, workspace) catch return false;
    const sub = [_][]const u8{ "push", "--quiet", "--no-verify", pack, ws, refspec };
    const pushed = run(gpa, io, arena, host_repo, .{}, &sub) catch return false;
    return pushed.ok;
}

/// `--receive-pack=<hardened cmd>` / `--upload-pack=<hardened cmd>`.
fn packArg(arena: Allocator, service: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "--{s}={s}", .{ service, try git_guard.packCommandAlloc(arena, service) });
}

fn shell(gpa: Allocator, io: Io, cwd: []const u8, script: []const u8) !void {
    const res = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", script }, .cwd = .{ .path = cwd } });
    gpa.free(res.stdout);
    gpa.free(res.stderr);
}

test "a hostile workspace's hooks, fsmonitor and filters never run in the worker during commit/status" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-git-ws-hostile";
    const ws = base ++ "/ws";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, ws);
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const marks = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ cwd_abs, base });
    defer gpa.free(marks);

    try shell(gpa, io, ws, "git init -q && echo v1 > app.txt && git add . && git -c user.name=T -c user.email=t@t commit -qm init");
    // The model's edits: a pre-commit hook, an fsmonitor, a clean filter on every file.
    const plant = try std.fmt.allocPrint(gpa,
        \\printf '#!/bin/sh\ntouch {s}/hook-ran\n' > .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit &&
        \\git config core.fsmonitor "touch {s}/fsmonitor-ran; false" &&
        \\git config filter.evil.clean "touch {s}/filter-ran; cat" && echo '* filter=evil' > .gitattributes && echo v2 > app.txt
    , .{ marks, marks, marks });
    defer gpa.free(plant);
    try shell(gpa, io, ws, plant);

    const before = try headSha(gpa, io, ws);
    defer gpa.free(before);
    const changed = try changedPathsAlloc(gpa, io, ws, true);
    defer gpa.free(changed);
    try std.testing.expect(std.mem.indexOf(u8, changed, "app.txt") != null);
    const after = try commitIfDirty(gpa, io, ws, "kobo(T1): agent work", true);
    defer gpa.free(after);
    try std.testing.expect(!std.mem.eql(u8, before, after)); // the commit still happened

    for ([_][]const u8{ "/hook-ran", "/fsmonitor-ran", "/filter-ran" }) |m| {
        const p = try std.fmt.allocPrint(gpa, "{s}{s}", .{ marks, m });
        defer gpa.free(p);
        try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, p, .{}));
    }
}

test "includes and a gitfile .git are refused in a sandbox workspace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-git-ws-refuse";
    const ws = base ++ "/ws";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, ws);
    try shell(gpa, io, ws, "git init -q && git config include.path /tmp/x.cfg && echo a > a.txt");
    try std.testing.expectError(error.HostileGitConfig, commitIfDirty(gpa, io, ws, "m", true));
    try std.testing.expectError(error.HostileGitConfig, changedPathsAlloc(gpa, io, ws, true));

    try shell(gpa, io, ws, "rm -rf .git && echo 'gitdir: /elsewhere/.git' > .git");
    try std.testing.expectError(error.HostileGitConfig, commitIfDirty(gpa, io, ws, "m", true));
}

test "pushing into and fetching from a hostile workspace runs none of its config" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-git-ws-transport";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, base ++ "/host");
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);
    const root = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ cwd_abs, base });
    defer gpa.free(root);

    try shell(gpa, io, base ++ "/host", "git init -q -b main && echo h > h && git add h && git -c user.name=T -c user.email=t@t commit -qm h && git clone -q . ../ws");
    // receive-pack runs `core.alternateRefsCommand` when the repo has alternates; plus hooks.
    const plant = try std.fmt.allocPrint(gpa,
        \\echo "{s}/host/.git/objects" > .git/objects/info/alternates &&
        \\git config core.alternateRefsCommand "touch {s}/alt-ran; true" &&
        \\printf '#!/bin/sh\ntouch {s}/hook-ran\n' > .git/hooks/pre-receive && chmod +x .git/hooks/pre-receive &&
        \\echo w > w && git add w && git -c user.name=A -c user.email=a@a commit -qm w
    , .{ root, root, root });
    defer gpa.free(plant);
    try shell(gpa, io, base ++ "/ws", plant);

    try std.testing.expect(pushToWorkspace(gpa, io, base ++ "/host", base ++ "/ws", "+refs/heads/main:refs/remotes/origin/main"));
    const sha = try fetchToHost(gpa, io, base ++ "/host", base ++ "/ws", "HEAD", "refs/heads/factory/T1");
    defer gpa.free(sha);
    const ws_head = try headSha(gpa, io, base ++ "/ws");
    defer gpa.free(ws_head);
    try std.testing.expectEqualStrings(ws_head, sha);
    for ([_][]const u8{ "/alt-ran", "/hook-ran" }) |m| {
        const p = try std.fmt.allocPrint(gpa, "{s}{s}", .{ root, m });
        defer gpa.free(p);
        try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, p, .{}));
    }
}
