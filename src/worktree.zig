const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const WorktreeHandle = struct {
    path: []u8,
    branch: []u8,
    isolated: bool,

    pub fn deinit(self: *WorktreeHandle, gpa: Allocator) void {
        gpa.free(self.path);
        gpa.free(self.branch);
    }
};

/// Ensures an isolated git worktree exists at `<state_dir>/worktrees/<ticket_id>` on branch `factory/<ticket_id>`.
/// If `repo_path` has no git commits yet (or is not a git repo), safely falls back to `repo_path` (`isolated = false`).
pub fn ensureWorktree(
    gpa: Allocator,
    io: Io,
    repo_path: []const u8,
    state_dir: []const u8,
    ticket_id: []const u8,
) !WorktreeHandle {
    // Check if repo has a valid HEAD commit
    const head_check = std.process.run(gpa, io, .{
        .argv = &.{ "git", "rev-parse", "--verify", "HEAD" },
        .cwd = .{ .path = repo_path },
    }) catch {
        return .{
            .path = try gpa.dupe(u8, repo_path),
            .branch = try gpa.dupe(u8, "HEAD"),
            .isolated = false,
        };
    };
    defer gpa.free(head_check.stdout);
    defer gpa.free(head_check.stderr);
    const has_head = switch (head_check.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!has_head) {
        return .{
            .path = try gpa.dupe(u8, repo_path),
            .branch = try gpa.dupe(u8, "HEAD"),
            .isolated = false,
        };
    }

    const wt_root = try std.fmt.allocPrint(gpa, "{s}/worktrees", .{state_dir});
    defer gpa.free(wt_root);
    try Io.Dir.cwd().createDirPath(io, wt_root);

    // Resolve absolute worktree path so `git -C repo_path worktree add` never nests inside repo_path inconsistently.
    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);

    const wt_path = if (std.fs.path.isAbsolute(state_dir))
        try std.fmt.allocPrint(gpa, "{s}/worktrees/{s}", .{ state_dir, ticket_id })
    else
        try std.fmt.allocPrint(gpa, "{s}/{s}/worktrees/{s}", .{ cwd_abs, state_dir, ticket_id });
    errdefer gpa.free(wt_path);

    const branch = try std.fmt.allocPrint(gpa, "factory/{s}", .{ticket_id});
    errdefer gpa.free(branch);

    // If worktree already exists, reuse it!
    if (Io.Dir.cwd().access(io, wt_path, .{})) |_| {
        return .{
            .path = wt_path,
            .branch = branch,
            .isolated = true,
        };
    } else |_| {}

    // Create new worktree + branch (or attach to existing branch if retrying)
    const add_new = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "worktree", "add", "-B", branch, wt_path, "HEAD" },
        .cwd = .{ .path = repo_path },
    });
    defer gpa.free(add_new.stdout);
    defer gpa.free(add_new.stderr);

    const ok = switch (add_new.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        gpa.free(wt_path);
        gpa.free(branch);
        return .{
            .path = try gpa.dupe(u8, repo_path),
            .branch = try gpa.dupe(u8, "HEAD"),
            .isolated = false,
        };
    }

    return .{
        .path = wt_path,
        .branch = branch,
        .isolated = true,
    };
}

/// Commits any dirty changes inside an isolated worktree and returns the resulting HEAD commit SHA.
pub fn commitIfDirty(gpa: Allocator, io: Io, worktree_path: []const u8, message: []const u8) ![]u8 {
    const status = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "status", "--porcelain" },
        .cwd = .{ .path = worktree_path },
    });
    defer gpa.free(status.stdout);
    defer gpa.free(status.stderr);

    if (std.mem.trim(u8, status.stdout, " \r\n\t").len > 0) {
        const add_res = try std.process.run(gpa, io, .{
            .argv = &.{ "git", "add", "-A" },
            .cwd = .{ .path = worktree_path },
        });
        defer gpa.free(add_res.stdout);
        defer gpa.free(add_res.stderr);

        const commit_res = try std.process.run(gpa, io, .{
            .argv = &.{
                "git",
                "-c",
                "user.name=Meta-Factory Agent",
                "-c",
                "user.email=agent@meta-factory.local",
                "commit",
                "-m",
                message,
            },
            .cwd = .{ .path = worktree_path },
        });
        defer gpa.free(commit_res.stdout);
        defer gpa.free(commit_res.stderr);
    }

    const head = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "rev-parse", "HEAD" },
        .cwd = .{ .path = worktree_path },
    });
    defer gpa.free(head.stdout);
    defer gpa.free(head.stderr);
    return gpa.dupe(u8, std.mem.trim(u8, head.stdout, " \r\n\t"));
}

pub fn removeWorktree(gpa: Allocator, io: Io, repo_path: []const u8, worktree_path: []const u8) void {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "worktree", "remove", "--force", worktree_path },
        .cwd = .{ .path = repo_path },
    }) catch return;
    gpa.free(res.stdout);
    gpa.free(res.stderr);
}

test "worktree isolates agent edits from main branch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base_dir = ".factory/test-worktree";
    const repo_dir = ".factory/test-worktree/repo";
    const state_dir = ".factory/test-worktree/state";

    Io.Dir.cwd().deleteTree(io, base_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, base_dir) catch {};

    try Io.Dir.cwd().createDirPath(io, repo_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-worktree/repo/hello.txt", .data = "v1\n" });

    // Initialize temp git repo with 1 commit
    const init_cmd = "git init && git -c user.name=Test -c user.email=t@t add . && git -c user.name=Test -c user.email=t@t commit -m init";
    const init_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", init_cmd },
        .cwd = .{ .path = repo_dir },
    });
    defer gpa.free(init_res.stdout);
    defer gpa.free(init_res.stderr);

    const orig_sha = try commitIfDirty(gpa, io, repo_dir, "noop");
    defer gpa.free(orig_sha);

    var wt = try ensureWorktree(gpa, io, repo_dir, state_dir, "META-T99");
    defer wt.deinit(gpa);
    try std.testing.expect(wt.isolated);

    // Edit file inside isolated worktree and commit
    const wt_file = try std.fmt.allocPrint(gpa, "{s}/hello.txt", .{wt.path});
    defer gpa.free(wt_file);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = wt_file, .data = "v2-from-agent\n" });

    const new_sha = try commitIfDirty(gpa, io, wt.path, "agent update");
    defer gpa.free(new_sha);
    try std.testing.expect(!std.mem.eql(u8, orig_sha, new_sha));

    // Verify original main repo is completely untouched!
    const main_sha = try commitIfDirty(gpa, io, repo_dir, "noop");
    defer gpa.free(main_sha);
    try std.testing.expectEqualStrings(orig_sha, main_sha);

    removeWorktree(gpa, io, repo_dir, wt.path);
}
