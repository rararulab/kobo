const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const ci_outage = @import("../engine/ci_outage.zig");
const ci_watch = @import("../engine/ci_watch.zig");
const store_mod = @import("store.zig");

/// Looks up the jobs of failed main runs, so `ci_watch` can tell a code failure from a run GitHub
/// never started. One `gh` call per failed run and attempt: results are kept in kv
/// `ci_run_jobs:<project>` for as long as the run is in the polled window.
pub const FetchJobs = *const fn (arena: Allocator, io: Io, repo_slug: ?[]const u8, run_id: u64) ?[]const u8;

/// A run whose jobs cannot be read is left out, and tried again next cycle.
pub fn classify(store: *store_mod.Store, arena: Allocator, project_id: []const u8, repo_slug: ?[]const u8, runs_json: []const u8, fetch: FetchJobs) ![]const ci_outage.ClassifiedRun {
    const runs = std.json.parseFromSliceLeaky([]const ci_watch.GhRun, arena, runs_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidCiJson;
    const key = try std.fmt.allocPrint(arena, "ci_run_jobs:{s}", .{project_id});
    const stored = (try store.state.getAlloc(arena, key)) orelse "[]";
    const known = try std.json.parseFromSliceLeaky([]const ci_outage.ClassifiedRun, arena, stored, .{ .ignore_unknown_fields = true });

    var out: std.ArrayList(ci_outage.ClassifiedRun) = .empty;
    for (runs) |run| {
        if (!ci_watch.decideCiRunEvent(run.headBranch, run.conclusion, run.event).should_alert) continue;
        const class = ci_watch.classOf(known, run) orelse blk: {
            const jobs = fetch(arena, store.io, repo_slug, run.databaseId) orelse continue;
            break :blk ci_outage.classifyJobs(arena, jobs) catch continue;
        };
        try out.append(arena, .{ .id = run.databaseId, .attempt = run.attempt, .class = class });
    }
    limits.assert(out.items.len <= runs.len);
    const next = try std.json.Stringify.valueAlloc(arena, out.items, .{});
    if (!std.mem.eql(u8, next, stored)) try store.state.put(key, next);
    return out.items;
}

pub fn ghJobs(arena: Allocator, io: Io, repo_slug: ?[]const u8, run_id: u64) ?[]const u8 {
    var id_buf: [20]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "{d}", .{run_id}) catch unreachable; // a u64 has at most 20 digits
    const argv = [_][]const u8{ "gh", "run", "view", id, "--json", "jobs", "-R", repo_slug orelse "" };
    const has_slug = argv[argv.len - 1].len > 0;
    const res = std.process.run(arena, io, .{ .argv = if (has_slug) &argv else argv[0 .. argv.len - 2] }) catch return null;
    return switch (res.term) {
        .exited => |c| if (c == 0) res.stdout else null,
        else => null,
    };
}

var test_fetches: u32 = 0;
var test_jobs: ?[]const u8 = null;

fn fakeJobs(_: Allocator, _: Io, _: ?[]const u8, _: u64) ?[]const u8 {
    test_fetches += 1;
    return test_jobs;
}

test "jobs are read once per failed run and attempt, and an unreadable run is retried" {
    const io = std.testing.io;
    const dir = ".factory/test-ci-jobs-io";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var store = try store_mod.Store.init(std.testing.allocator, io, dir);
    defer store.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const runs =
        \\[{"databaseId":3,"attempt":1,"headBranch":"main","conclusion":"failure","event":"push"},
        \\{"databaseId":2,"attempt":1,"headBranch":"main","conclusion":"success","event":"push"},
        \\{"databaseId":1,"attempt":1,"headBranch":"factory/T1","conclusion":"failure","event":"pull_request"}]
    ;
    test_fetches = 0;
    test_jobs = null;
    try std.testing.expectEqual(@as(usize, 0), (try classify(&store, a, "P", null, runs, fakeJobs)).len);
    test_jobs = ci_outage.test_never_started;
    for (0..3) |_| {
        const got = try classify(&store, a, "P", null, runs, fakeJobs);
        try std.testing.expectEqualDeep(&[_]ci_outage.ClassifiedRun{.{ .id = 3, .attempt = 1, .class = .never_started }}, got);
    }
    try std.testing.expectEqual(@as(u32, 2), test_fetches);

    // Re-run after the payment: the same id is a new attempt, and this one really failed.
    test_jobs = ci_outage.test_real_failure;
    const rerun =
        \\[{"databaseId":3,"attempt":2,"headBranch":"main","conclusion":"failure","event":"push"}]
    ;
    try std.testing.expectEqual(ci_outage.RunClass.executed, (try classify(&store, a, "P", null, rerun, fakeJobs))[0].class);
    try std.testing.expectEqual(@as(u32, 3), test_fetches);
}
