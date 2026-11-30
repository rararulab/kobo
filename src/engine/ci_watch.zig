const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const machines = @import("../core/machines.zig");
const ledger_mod = @import("../core/ledger.zig");
const ops = @import("ops.zig");

/// Thin I/O Shell connecting GitHub Actions CI status (`gh run list --json`)
/// to Kobo's Sans-I/O `core/machines.decideCiRun` and Day-2 Ops incident pipeline.
/// Enables Kobo to automatically detect red CI on `main`, block self-upgrade,
/// deduplicate repeated polls, and open a high-priority fix ticket.
pub const GhRun = struct {
    databaseId: u64 = 0,
    workflowName: []const u8 = "",
    headSha: []const u8 = "",
    headBranch: []const u8 = "",
    conclusion: []const u8 = "",
    url: []const u8 = "",
};

pub const CiSyncSummary = struct {
    runs_checked: u32 = 0,
    failures_detected: u32 = 0,
    incidents_opened: u32 = 0,
    main_ci_red: bool = false,
};

pub fn syncGitHubCi(
    l: *ledger_mod.Ledger,
    project_id: []const u8,
    repo_slug: ?[]const u8,
    override_json: ?[]const u8,
) !CiSyncSummary {
    limits.assert(project_id.len > 0);
    const raw_json = try fetchRunsJson(l.gpa, l.io, repo_slug, override_json);
    defer l.gpa.free(raw_json);

    var parsed = std.json.parseFromSlice([]const GhRun, l.gpa, raw_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidCiJson;
    defer parsed.deinit();

    var sum: CiSyncSummary = .{};
    for (parsed.value) |run| {
        sum.runs_checked += 1;
        const dec = machines.decideCiRun(run.headBranch, run.conclusion);
        if (!dec.should_alert) continue;
        sum.failures_detected += 1;
        if (dec.blocks_self_upgrade) sum.main_ci_red = true;

        const fp = try std.fmt.allocPrint(l.gpa, "ci:{s}", .{if (run.workflowName.len > 0) run.workflowName else "default"});
        defer l.gpa.free(fp);
        const sha = if (run.headSha.len > 0) run.headSha else "HEAD";
        const msg = try std.fmt.allocPrint(l.gpa, "GitHub Actions CI failed on {s} ({s}): {s}", .{ run.headBranch, run.workflowName, run.url });
        defer l.gpa.free(msg);

        const res = try ops.ingestAlert(l, .{
            .project_id = project_id,
            .fingerprint = fp,
            .release_sha = sha,
            .severity = dec.severity,
            .summary = msg,
        });
        if (!res.deduplicated) sum.incidents_opened += 1;
    }
    return sum;
}

fn fetchRunsJson(gpa: Allocator, io: Io, repo_slug: ?[]const u8, override_json: ?[]const u8) ![]u8 {
    if (override_json) |raw| return gpa.dupe(u8, raw);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "gh", "run", "list", "--limit", "5", "--json", "databaseId,workflowName,headSha,headBranch,conclusion,url" });
    if (repo_slug) |slug| {
        if (slug.len > 0) try argv.appendSlice(gpa, &.{ "-R", slug });
    }

    const res = try std.process.run(gpa, io, .{ .argv = argv.items });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return error.GhCliFailed;
    return res.stdout;
}

test "syncGitHubCi detects failed main CI, opens deduplicated incident, and flags main_ci_red" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-ci-watch";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });

    const sample =
        \\[
        \\  {"databaseId":101,"workflowName":"Kobo CI","headSha":"b259c0f","headBranch":"main","conclusion":"failure","url":"https://github.com/rararulab/kobo/actions/runs/101"},
        \\  {"databaseId":100,"workflowName":"Kobo CI","headSha":"d2ea705","headBranch":"main","conclusion":"success","url":"https://github.com/rararulab/kobo/actions/runs/100"}
        \\]
    ;

    const s1 = try syncGitHubCi(&l, "META", "rararulab/kobo", sample);
    try std.testing.expect(s1.main_ci_red);
    try std.testing.expectEqual(@as(u32, 1), s1.failures_detected);
    try std.testing.expectEqual(@as(u32, 1), s1.incidents_opened);

    // Second poll on same failing SHA deduplicates instead of spamming duplicate tickets
    const s2 = try syncGitHubCi(&l, "META", "rararulab/kobo", sample);
    try std.testing.expect(s2.main_ci_red);
    try std.testing.expectEqual(@as(u32, 0), s2.incidents_opened);
}
