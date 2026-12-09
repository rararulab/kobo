const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");

/// 100% Sans-I/O argv building for git commands the worker runs on a model-written workspace.
///
/// Threat model: a sandboxed agent controls everything under its workspace, including `.git/`.
/// The worker that later runs `git status` / `add` / `commit` / `clone` there holds GH_TOKEN, the
/// database URL, the API token and pod-create RBAC. Repo-controlled git config can make git
/// execute arbitrary commands in the worker: hooks (`.git/hooks`, `core.hooksPath`),
/// `core.fsmonitor`, clean/smudge/process filters, `gpg.program` via `commit.gpgSign`, auto-gc,
/// and `core.worktree` can point git at worker files. Every such command therefore runs with:
/// - system and global config skipped (`GIT_CONFIG_NOSYSTEM`, `GIT_CONFIG_GLOBAL=/dev/null`);
/// - command-line overrides (which beat repo config) for every executing key above, plus one
///   set of empty `filter.<name>.*` overrides per filter the repo config names (read first with
///   `git config --list --name-only -z`, which executes nothing);
/// - an explicit `--git-dir` / `--work-tree`, so `core.worktree` cannot redirect it;
/// - a refusal (`error.HostileGitConfig`) when the config uses `include` / `includeIf` (its
///   content could change between the listing and the command) or a filter name `-c` cannot
///   carry. Commits also pass `--no-verify`.
/// The tamper audit diffs the workspace against a base sha read from the host repo, so the
/// commit graph it walks must be the real one: replace refs, an `info/grafts` file and a
/// commit-graph file (all model-writable) could each give the base a forged ancestry and an
/// empty diff, so all three are ignored.
pub const git_env = [_][]const u8{ "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0", "GIT_NO_REPLACE_OBJECTS=1", "GIT_GRAFT_FILE=/dev/null" };

pub const hardening_flags = [_][]const u8{
    "--no-pager",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.untrackedCache=false",
    "-c",
    "commit.gpgSign=false",
    "-c",
    "tag.gpgSign=false",
    "-c",
    "gc.auto=0",
    "-c",
    "maintenance.auto=false",
    "-c",
    "diff.ignoreSubmodules=all",
    "-c",
    "submodule.recurse=false",
    // receive-pack (the refresh push) runs this when the repo has alternates; `true` lists none.
    "-c",
    "core.alternateRefsCommand=true",
    "-c",
    "core.commitGraph=false",
};

const filter_vars = [_][]const u8{ "clean", "smudge", "process" };
pub const max_filters: u32 = 16;

pub const Spec = struct {
    /// The repository the command runs on, passed as `--git-dir=<dir>/.git --work-tree=<dir>`.
    /// Null for commands on a trusted repo (the host checkout) that only touch the workspace
    /// as a fetch/clone source.
    workspace: ?[]const u8 = null,
    /// Filter names from `filterNames`; each gets empty clean/smudge/process overrides.
    filters: []const []const u8 = &.{},
};

/// Full argv: `/usr/bin/env <git_env> git <hardening> [--git-dir --work-tree] [filters] <sub>`.
/// Every string is allocated in `arena` (callers pass an arena and free it whole).
pub fn argvAlloc(arena: Allocator, spec: Spec, sub: []const []const u8) ![]const []const u8 {
    limits.assert(sub.len > 0);
    limits.assert(spec.filters.len <= max_filters);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "/usr/bin/env");
    try argv.appendSlice(arena, &git_env);
    try argv.append(arena, "git");
    try argv.appendSlice(arena, &hardening_flags);
    if (spec.workspace) |ws| {
        limits.assert(ws.len > 0);
        try argv.append(arena, try std.fmt.allocPrint(arena, "--git-dir={s}/.git", .{ws}));
        try argv.append(arena, try std.fmt.allocPrint(arena, "--work-tree={s}", .{ws}));
    }
    for (spec.filters) |name| {
        limits.assert(safeFilterName(name));
        try argv.append(arena, "-c");
        try argv.append(arena, try std.fmt.allocPrint(arena, "filter.{s}.required=false", .{name}));
        for (filter_vars) |v| {
            try argv.append(arena, "-c");
            try argv.append(arena, try std.fmt.allocPrint(arena, "filter.{s}.{s}=", .{ name, v }));
        }
    }
    try argv.appendSlice(arena, sub);
    return argv.items;
}

/// The `--receive-pack=` / `--upload-pack=` command for a transport whose other end is the
/// workspace. Git clears `GIT_CONFIG_PARAMETERS` for a local transport, so the `-c` overrides of
/// the outer command never reach the workspace's receive-pack/upload-pack: they are repeated in
/// the command itself (run through the shell, hence the plain-token flags).
pub fn packCommandAlloc(arena: Allocator, service: []const u8) ![]const u8 {
    limits.assert(std.mem.eql(u8, service, "receive-pack") or std.mem.eql(u8, service, "upload-pack"));
    var cmd: std.ArrayList(u8) = .empty;
    try cmd.appendSlice(arena, "git");
    for (hardening_flags) |f| {
        try cmd.append(arena, ' ');
        try cmd.appendSlice(arena, f);
    }
    try cmd.append(arena, ' ');
    try cmd.appendSlice(arena, service);
    return cmd.items;
}

/// Lists the config keys git would read; executes nothing.
pub const config_list_args = [_][]const u8{ "config", "--list", "--name-only", "-z" };
pub const status_args = [_][]const u8{ "status", "--porcelain", "-z", "--ignore-submodules=all" };
pub const add_all_args = [_][]const u8{ "add", "-A" };
pub const head_args = [_][]const u8{ "rev-parse", "--verify", "HEAD" };

/// A full lowercase hex object id (sha1 or sha256). A base sha handed to git in the workspace is
/// always one, so it can never parse as an option or a revision expression.
pub fn isFullSha(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// `commit` with the factory identity; `--no-verify` on top of the null hooks path.
pub fn commitArgs(message: []const u8) [9][]const u8 {
    limits.assert(message.len > 0);
    return .{ "-c", "user.name=Meta-Factory Agent", "-c", "user.email=agent@meta-factory.local", "commit", "-q", "--no-verify", "-m", message };
}

/// Filter names defined by the NUL-separated key list of `config --list --name-only -z`, or
/// `error.HostileGitConfig` for includes, unusable filter names, or too many filters.
pub fn filterNames(arena: Allocator, config_keys: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, config_keys, 0);
    while (it.next()) |raw| {
        const key = std.mem.trim(u8, raw, "\n");
        if (key.len == 0) continue;
        if (std.ascii.startsWithIgnoreCase(key, "include.") or std.ascii.startsWithIgnoreCase(key, "includeif.")) return error.HostileGitConfig;
        if (!std.ascii.startsWithIgnoreCase(key, "filter.")) continue;
        const last_dot = std.mem.lastIndexOfScalar(u8, key, '.').?;
        if (last_dot <= "filter.".len) continue; // `filter.<var>`: names no driver
        const name = key["filter.".len..last_dot];
        if (!safeFilterName(name)) return error.HostileGitConfig;
        if (contains(names.items, name)) continue;
        if (names.items.len == max_filters) return error.HostileGitConfig;
        try names.append(arena, name);
    }
    return names.items;
}

/// A name `-c filter.<name>.clean=` round-trips: no `=` (it ends the key) and no control bytes.
fn safeFilterName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| if (c == '=' or c < 0x20 or c == 0x7f) return false;
    return true;
}

fn contains(items: []const []const u8, s: []const u8) bool {
    for (items) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Changed paths, one per line, from `status --porcelain -z`: `XY <path>` entries, a rename's or
/// copy's source path in the field after it. `-z` leaves names unquoted, so `"holdout/\303\251.sh"`
/// can't slip past a prefix check. A newline inside a name splits it, which only adds paths.
pub fn porcelainPathsAlloc(gpa: Allocator, porcelain: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var fields = std.mem.splitScalar(u8, porcelain, 0);
    while (fields.next()) |field| {
        if (field.len < 4) continue;
        try out.appendSlice(gpa, field[3..]);
        try out.append(gpa, '\n');
        if (field[0] == 'R' or field[0] == 'C') if (fields.next()) |from| {
            try out.appendSlice(gpa, from);
            try out.append(gpa, '\n');
        };
    }
    return out.toOwnedSlice(gpa);
}

fn indexOfSeq(argv: []const []const u8, needle: []const []const u8) ?usize {
    if (needle.len > argv.len) return null;
    for (0..argv.len - needle.len + 1) |i| {
        var all = true;
        for (needle, 0..) |n, j| if (!std.mem.eql(u8, argv[i + j], n)) {
            all = false;
            break;
        };
        if (all) return i;
    }
    return null;
}

test "every hardened git argv carries the env, the overrides and an explicit repo before the subcommand" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = commitArgs("kobo(T1): x");
    const subs = [_][]const []const u8{ &config_list_args, &status_args, &add_all_args, &head_args, &commit, &.{ "clone", "--no-hardlinks", "/w", "/b" } };
    for (subs) |sub| {
        const argv = try argvAlloc(a, .{ .workspace = "/ws", .filters = &.{"lfs"} }, sub);
        try std.testing.expectEqualStrings("/usr/bin/env", argv[0]);
        for (git_env, 1..) |e, i| try std.testing.expectEqualStrings(e, argv[i]);
        const git_at = indexOfSeq(argv, &.{"git"}).?;
        const flags_at = indexOfSeq(argv, &hardening_flags).?;
        const sub_at = indexOfSeq(argv, sub).?;
        try std.testing.expect(git_at < flags_at and flags_at < sub_at);
        try std.testing.expect(indexOfSeq(argv, &.{"--git-dir=/ws/.git"}).? < sub_at);
        try std.testing.expect(indexOfSeq(argv, &.{"--work-tree=/ws"}).? < sub_at);
        try std.testing.expect(indexOfSeq(argv, &.{ "-c", "filter.lfs.process=" }).? < sub_at);
    }
    try std.testing.expect(indexOfSeq(&commit, &.{"--no-verify"}) != null);
    for ([_][]const u8{ "core.hooksPath=/dev/null", "core.fsmonitor=false", "core.untrackedCache=false", "commit.gpgSign=false" }) |kv| {
        try std.testing.expect(indexOfSeq(&hardening_flags, &.{ "-c", kv }) != null);
    }
    // A trusted-repo command (fetch from the workspace) still gets the env and the overrides.
    const fetch = try argvAlloc(a, .{}, &.{ "fetch", "/ws", "HEAD:refs/heads/x" });
    try std.testing.expect(indexOfSeq(fetch, &hardening_flags) != null);
    try std.testing.expect(indexOfSeq(fetch, &.{"--git-dir=/ws/.git"}) == null);
}

test "the workspace end of a local transport gets the same overrides, as plain shell tokens" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cmd = try packCommandAlloc(arena.allocator(), "receive-pack");
    try std.testing.expect(std.mem.startsWith(u8, cmd, "git --no-pager -c core.hooksPath=/dev/null "));
    try std.testing.expect(std.mem.endsWith(u8, cmd, " receive-pack"));
    for (hardening_flags) |f| {
        try std.testing.expect(std.mem.indexOf(u8, cmd, f) != null);
        try std.testing.expect(std.mem.indexOfAny(u8, f, " \t'\"$`;&|<>()*?\\") == null);
    }
}

test "filter names come from the config listing; includes and unusable names are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const keys = "core.bare\x00filter.evil.clean\x00filter.evil.process\x00filter.My.Odd.smudge\x00user.name\x00";
    const names = try filterNames(a, keys);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("evil", names[0]);
    try std.testing.expectEqualStrings("My.Odd", names[1]);
    try std.testing.expectEqual(@as(usize, 0), (try filterNames(a, "core.bare\x00")).len);
    try std.testing.expectError(error.HostileGitConfig, filterNames(a, "include.path\x00"));
    try std.testing.expectError(error.HostileGitConfig, filterNames(a, "includeIf.gitdir:/w/.path\x00"));
    try std.testing.expectError(error.HostileGitConfig, filterNames(a, "filter.a=b.clean\x00"));
    try std.testing.expectEqual(@as(usize, 0), (try filterNames(a, "filter.clean\x00")).len);
}

test "only a full hex object id counts as a base sha" {
    try std.testing.expect(isFullSha("5b54701d12866c2008aff11f8beda44cdaa98050"));
    try std.testing.expect(isFullSha("a" ** 64));
    for ([_][]const u8{ "", "HEAD", "origin/HEAD", "5b54701", "--output=/tmp/x" ++ "0" ** 25, "5B54701D12866C2008AFF11F8BEDA44CDAA98050" }) |bad| {
        try std.testing.expect(!isFullSha(bad));
    }
}

test "porcelain -z entries reduce to their paths, both sides of a rename" {
    const gpa = std.testing.allocator;
    const out = try porcelainPathsAlloc(gpa, " M src/a.zig\x00?? tools/x y.sh\x00R  holdout/é.sh\x00old.sh\x00");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("src/a.zig\ntools/x y.sh\nholdout/é.sh\nold.sh\n", out);
}
