const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const ledger_mod = @import("../../core/ledger.zig");

/// 100% Sans-I/O: which GitHub repos the coordinator's CI and issue sync visit. The home project
/// (META, Kobo itself) uses the repo given on the command line (null = the current checkout); every
/// other project with a `repo_slug` uses its own, so its incidents and issue tickets land on it.
pub const Target = struct {
    project_id: []const u8,
    /// Passed to `gh -R`; null = the current directory's repo.
    repo_slug: ?[]const u8,
};

/// Home first, then ventures in ledger order. A venture sharing the home repo is skipped: one repo
/// is synced into one project only. Caller frees the slice; strings borrow from the ledger/args.
pub fn targets(gpa: Allocator, l: *const ledger_mod.Ledger, home_project: []const u8, home_repo: ?[]const u8) ![]Target {
    limits.assert(home_project.len > 0);
    var out: std.ArrayList(Target) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, .{ .project_id = home_project, .repo_slug = home_repo });
    for (l.projects.items) |p| {
        if (p.repo_slug.len == 0 or std.mem.eql(u8, p.id, home_project)) continue;
        if (home_repo) |h| if (std.ascii.eqlIgnoreCase(h, p.repo_slug)) continue;
        limits.assert(std.mem.indexOfScalar(u8, p.repo_slug, '/') != null);
        try out.append(gpa, .{ .project_id = p.id, .repo_slug = p.repo_slug });
    }
    limits.assert(out.items.len <= limits.max_projects + 1);
    return out.toOwnedSlice(gpa);
}

/// "owner/name" from a GitHub remote URL (`https://github.com/o/n(.git)`, `git@github.com:o/n.git`,
/// with or without credentials), or null for anything else. Borrows from `url`.
pub fn slugFromRemote(url: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    const host = "github.com";
    const at = std.mem.indexOf(u8, trimmed, host) orelse return null;
    var rest = trimmed[at + host.len ..];
    if (rest.len == 0 or (rest[0] != '/' and rest[0] != ':')) return null;
    rest = rest[1..];
    if (std.mem.endsWith(u8, rest, ".git")) rest = rest[0 .. rest.len - 4];
    rest = std.mem.trimEnd(u8, rest, "/");
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0 or slash + 1 == rest.len or std.mem.indexOfScalarPos(u8, rest, slash + 1, '/') != null) return null;
    return rest;
}

test "sync targets: home repo first, ventures with a slug after, duplicates of home skipped" {
    const gpa = std.testing.allocator;
    var l = ledger_mod.Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });
    _ = try l.registerProject(.{ .id = "SHOP", .name = "shop", .repo_path = "p/shop", .repo_slug = "rararulab/shop" });
    _ = try l.registerProject(.{ .id = "DEMO", .name = "demo", .repo_path = "p/demo" });
    _ = try l.registerProject(.{ .id = "MIRROR", .name = "m", .repo_path = "p/m", .repo_slug = "RaraRuLab/Kobo" });

    const ts = try targets(gpa, &l, "META", "rararulab/kobo");
    defer gpa.free(ts);
    try std.testing.expectEqual(@as(usize, 2), ts.len);
    try std.testing.expectEqualStrings("META", ts[0].project_id);
    try std.testing.expectEqualStrings("rararulab/kobo", ts[0].repo_slug.?);
    try std.testing.expectEqualStrings("SHOP", ts[1].project_id);
    try std.testing.expectEqualStrings("rararulab/shop", ts[1].repo_slug.?);

    const local = try targets(gpa, &l, "META", null);
    defer gpa.free(local);
    try std.testing.expectEqual(@as(usize, 3), local.len);
    try std.testing.expect(local[0].repo_slug == null);
}

test "slugFromRemote reads GitHub https and ssh remotes only" {
    try std.testing.expectEqualStrings("rararulab/shop", slugFromRemote("https://github.com/rararulab/shop.git\n").?);
    try std.testing.expectEqualStrings("rararulab/shop", slugFromRemote("git@github.com:rararulab/shop.git").?);
    try std.testing.expectEqualStrings("o/n", slugFromRemote("https://x-access-token:abc@github.com/o/n").?);
    try std.testing.expect(slugFromRemote("https://gitlab.com/o/n.git") == null);
    try std.testing.expect(slugFromRemote("https://github.com/o") == null);
    try std.testing.expect(slugFromRemote("https://github.com/o/n/tree/main") == null);
}
