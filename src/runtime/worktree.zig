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

pub fn ensureWorktree(
    gpa: Allocator,
    io: Io,
    repo_path: []const u8,
    state_dir: []const u8,
    ticket_id: []const u8,
) !WorktreeHandle {
    if (!hasGitHead(gpa, io, repo_path)) {
        return .{ .path = try gpa.dupe(u8, repo_path), .branch = try gpa.dupe(u8, "HEAD"), .isolated = false };
    }

    const wt_root = try std.fmt.allocPrint(gpa, "{s}/worktrees", .{state_dir});
    defer gpa.free(wt_root);
    try Io.Dir.cwd().createDirPath(io, wt_root);

    const cwd_abs = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd_abs);

    const wt_path = if (std.fs.path.isAbsolute(state_dir))
        try std.fmt.allocPrint(gpa, "{s}/worktrees/{s}", .{ state_dir, ticket_id })
    else
        try std.fmt.allocPrint(gpa, "{s}/{s}/worktrees/{s}", .{ cwd_abs, state_dir, ticket_id });
    errdefer gpa.free(wt_path);

    const branch = try std.fmt.allocPrint(gpa, "factory/{s}", .{ticket_id});
    errdefer gpa.free(branch);

    if (Io.Dir.cwd().access(io, wt_path, .{})) |_| {
        return .{ .path = wt_path, .branch = branch, .isolated = true };
    } else |_| {}

    const add_res = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "worktree", "add", "-B", branch, wt_path, "HEAD" },
        .cwd = .{ .path = repo_path },
    });
    defer gpa.free(add_res.stdout);
    defer gpa.free(add_res.stderr);

    if (!exitedOk(add_res.term)) {
        gpa.free(wt_path);
        gpa.free(branch);
        return .{ .path = try gpa.dupe(u8, repo_path), .branch = try gpa.dupe(u8, "HEAD"), .isolated = false };
    }
    return .{ .path = wt_path, .branch = branch, .isolated = true };
}

pub fn commitIfDirty(gpa: Allocator, io: Io, worktree_path: []const u8, message: []const u8) ![]u8 {
    const status = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "status", "--porcelain" },
        .cwd = .{ .path = worktree_path },
    });
    defer gpa.free(status.stdout);
    defer gpa.free(status.stderr);

    if (std.mem.trim(u8, status.stdout, " \r\n\t").len > 0) {
        const add_res = try std.process.run(gpa, io, .{ .argv = &.{ "git", "add", "-A" }, .cwd = .{ .path = worktree_path } });
        defer gpa.free(add_res.stdout);
        defer gpa.free(add_res.stderr);

        const commit_res = try std.process.run(gpa, io, .{
            .argv = &.{ "git", "-c", "user.name=Meta-Factory Agent", "-c", "user.email=agent@meta-factory.local", "commit", "-m", message },
            .cwd = .{ .path = worktree_path },
        });
        defer gpa.free(commit_res.stdout);
        defer gpa.free(commit_res.stderr);
    }

    const head = try std.process.run(gpa, io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .path = worktree_path } });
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

fn hasGitHead(gpa: Allocator, io: Io, repo_path: []const u8) bool {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "rev-parse", "--verify", "HEAD" },
        .cwd = .{ .path = repo_path },
    }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return exitedOk(res.term);
}

fn exitedOk(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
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

    const init_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "git init && git -c user.name=Test -c user.email=t@t add . && git -c user.name=Test -c user.email=t@t commit -m init" },
        .cwd = .{ .path = repo_dir },
    });
    defer gpa.free(init_res.stdout);
    defer gpa.free(init_res.stderr);

    const orig_sha = try commitIfDirty(gpa, io, repo_dir, "noop");
    defer gpa.free(orig_sha);

    var wt = try ensureWorktree(gpa, io, repo_dir, state_dir, "META-T99");
    defer wt.deinit(gpa);
    try std.testing.expect(wt.isolated);

    const wt_file = try std.fmt.allocPrint(gpa, "{s}/hello.txt", .{wt.path});
    defer gpa.free(wt_file);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = wt_file, .data = "v2-from-agent\n" });

    const new_sha = try commitIfDirty(gpa, io, wt.path, "agent update");
    defer gpa.free(new_sha);
    try std.testing.expect(!std.mem.eql(u8, orig_sha, new_sha));

    const main_sha = try commitIfDirty(gpa, io, repo_dir, "noop");
    defer gpa.free(main_sha);
    try std.testing.expectEqualStrings(orig_sha, main_sha);
    removeWorktree(gpa, io, repo_dir, wt.path);
}
