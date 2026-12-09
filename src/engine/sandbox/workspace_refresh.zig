const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");

/// 100% Sans-I/O decisions for refreshing a reused sandbox workspace onto the latest default
/// branch before an implement attempt. A retry otherwise builds on the main it first cloned.
/// The runtime (`runtime/sandbox.zig`) moves the branch ref in and runs `rebaseScriptAlloc`'s
/// script inside the sandbox: the workspace's git config and hooks are model-written.
pub const max_conflict_files_listed: u32 = 20;
const conflict_marker = "KOBO-REBASE-CONFLICT";
const conflict_exit: u8 = 3;

/// Only a workspace that already existed (a retry) and is a real clone needs a refresh.
pub fn shouldRefresh(reused: bool, isolated_clone: bool) bool {
    return reused and isolated_clone;
}

/// A branch name safe to splice into a shell script and a refspec unquoted.
pub fn isSafeBranch(name: []const u8) bool {
    if (name.len == 0 or name.len > 200 or name[0] == '-' or name[0] == '/') return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '/' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

/// Commits leftover edits, then rebases onto `origin/<branch>`. On conflict it prints the marker
/// and the conflicted paths, aborts the rebase and exits 3.
pub fn rebaseScriptAlloc(gpa: Allocator, branch: []const u8) ![]u8 {
    limits.assert(isSafeBranch(branch));
    return std.fmt.allocPrint(gpa,
        \\set -u
        \\id='-c user.name=Kobo -c user.email=agent@meta-factory.local'
        \\if [ -n "$(git status --porcelain)" ]; then
        \\  git add -A && git $id commit -q -m 'kobo: checkpoint before refreshing onto origin/{s}' || exit 2
        \\fi
        \\if git $id rebase -q 'origin/{s}' >/dev/null 2>&1; then exit 0; fi
        \\echo '{s}'
        \\git diff --name-only --diff-filter=U
        \\git rebase --abort >/dev/null 2>&1
        \\exit {d}
        \\
    , .{ branch, branch, conflict_marker, conflict_exit });
}

/// The implementer note for a conflicted refresh, or null when the rebase went through (or failed
/// for a reason the implementer cannot fix, e.g. a missing git). Caller frees.
pub fn conflictNoteAlloc(gpa: Allocator, branch: []const u8, exit_code: u8, stdout: []const u8) !?[]u8 {
    if (exit_code != conflict_exit) return null;
    const at = std.mem.indexOf(u8, stdout, conflict_marker) orelse return null;
    var files: std.ArrayList(u8) = .empty;
    defer files.deinit(gpa);
    var listed: u32 = 0;
    var it = std.mem.tokenizeAny(u8, stdout[at + conflict_marker.len ..], "\r\n");
    while (it.next()) |line| {
        const path = std.mem.trim(u8, line, " \t");
        if (path.len == 0) continue;
        if (listed == max_conflict_files_listed) {
            try files.appendSlice(gpa, ", …");
            break;
        }
        if (listed > 0) try files.appendSlice(gpa, ", ");
        try files.appendSlice(gpa, path);
        listed += 1;
    }
    const list: []const u8 = if (listed > 0) files.items else "(git listed none)";
    return try std.fmt.allocPrint(
        gpa,
        "Rebase onto origin/{s} conflicted in files: {s}. The rebase was aborted, so this workspace is still on the old base. Run `git rebase origin/{s}`, resolve those conflicts and finish the rebase before anything else.",
        .{ branch, list, branch },
    );
}

/// The implement prompt with the refresh note appended as the failure to fix first.
pub fn promptWithNoteAlloc(gpa: Allocator, prompt: []const u8, note: []const u8) ![]u8 {
    limits.assert(note.len > 0);
    return std.fmt.allocPrint(gpa, "{s}\n\n## Workspace is behind main — fix this first\n{s}", .{ prompt, note });
}

test "workspace refresh: retries only, safe branch names, conflict note lists the files" {
    const gpa = std.testing.allocator;
    try std.testing.expect(shouldRefresh(true, true));
    try std.testing.expect(!shouldRefresh(false, true));
    try std.testing.expect(!shouldRefresh(true, false));

    try std.testing.expect(isSafeBranch("main") and isSafeBranch("release/1.x"));
    try std.testing.expect(!isSafeBranch("") and !isSafeBranch("-x") and !isSafeBranch("a..b") and !isSafeBranch("m'; rm -rf /"));

    const script = try rebaseScriptAlloc(gpa, "main");
    defer gpa.free(script);
    try std.testing.expect(std.mem.indexOf(u8, script, "rebase -q 'origin/main'") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "git rebase --abort") != null);

    try std.testing.expect((try conflictNoteAlloc(gpa, "main", 0, "")) == null);
    try std.testing.expect((try conflictNoteAlloc(gpa, "main", 3, "no marker")) == null);
    const note = (try conflictNoteAlloc(gpa, "main", 3, "noise\nKOBO-REBASE-CONFLICT\nsrc/a.zig\nsrc/b.zig\n")).?;
    defer gpa.free(note);
    try std.testing.expect(std.mem.startsWith(u8, note, "Rebase onto origin/main conflicted in files: src/a.zig, src/b.zig."));

    const p = try promptWithNoteAlloc(gpa, "Implement T1", note);
    defer gpa.free(p);
    try std.testing.expect(std.mem.startsWith(u8, p, "Implement T1\n\n## Workspace is behind main"));
}
