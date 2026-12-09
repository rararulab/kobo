const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const commands = @import("../engine/commands.zig");
const requirements = @import("../engine/intake/requirements.zig");
const store_mod = @import("store.zig");
const queues = @import("store/queues.zig");
const intake_io = @import("intake_io.zig");
const sandbox_mod = @import("sandbox.zig");

/// Persists console/API commands (pure logic in `engine/commands.zig`). The store's versioned,
/// field-merged saves keep these safe next to a worker mid-step, so no queue is needed. Planner
/// intake runs an agent for minutes, so it becomes an `intake_jobs` row the loop executes.
pub const Op = commands.Op;

/// Applies one command and saves. On an id collision (another process created the same id first)
/// it reloads and re-applies. Returns the affected entity id (borrowed from the ledger).
pub fn apply(store: *store_mod.Store, op: Op, body: []const u8) ![]const u8 {
    return saved(store, commands.apply, .{ store.gpa, &store.ledger, op, body });
}

/// `apply` for a typed command: `f(&store.ledger, req)`, such as `commands.createTicket`.
pub fn applyTyped(store: *store_mod.Store, comptime f: anytype, req: anytype) ![]const u8 {
    return saved(store, f, .{ &store.ledger, req });
}

fn saved(store: *store_mod.Store, comptime f: anytype, args: anytype) ![]const u8 {
    for (0..3) |_| {
        store.syncClock();
        try store.syncCounters();
        const id = try @call(.auto, f, args);
        store.save() catch |err| switch (err) {
            error.IdCollision => {
                try store.reload();
                continue;
            },
            else => |e| return e,
        };
        return id;
    }
    return error.IdCollision;
}

pub fn enqueueIntake(store: *store_mod.Store, body: []const u8) !i64 {
    var p = try commands.parseIntake(store.gpa, &store.ledger, body);
    defer p.deinit();
    return store.intakeInsert(p.value.project_id, p.value.requirement, p.value.actor);
}

pub const IntakeRunSummary = struct { done: u32 = 0, failed: u32 = 0, waiting: u32 = 0 };
const max_jobs_per_cycle: u32 = 8;
/// A `running` job untouched this long belongs to a dead worker and is retried.
const intake_stale_s: i64 = 60 * 60;

/// Runs pending planner intakes oldest first. No available agent leaves the job pending.
pub fn runIntakeJobs(store: *store_mod.Store, policy: sandbox_mod.SandboxPolicy) !IntakeRunSummary {
    var sum: IntakeRunSummary = .{};
    for (0..max_jobs_per_cycle) |_| {
        const j = (try store.intakeClaim(intake_stale_s)) orelse break;
        defer j.deinit(store.gpa);
        var res = intake_io.intakeRequirement(store, j.project_id, j.requirement, null, policy) catch |err| {
            if (err == error.AllAgentsUnavailable or err == error.NoEnabledProfiles) {
                // Hand it back; no point trying the rest of the queue this cycle either.
                try store.intakeFinish(j.id, "pending", "");
                sum.waiting += 1;
                break;
            }
            sum.failed += 1;
            try store.intakeFinish(j.id, "failed", @errorName(err));
            continue;
        };
        defer res.deinit(store.gpa);
        const ids = try std.mem.join(store.gpa, ",", res.created_ticket_ids.items);
        defer store.gpa.free(ids);
        try store.intakeFinish(j.id, "done", ids);
        sum.done += 1;
    }
    return sum;
}

pub fn recentIntakeJobsJsonAlloc(store: *store_mod.Store, gpa: Allocator) ![]u8 {
    return store.intakeRecentJsonAlloc(gpa);
}

/// Per-project counts over all planner requests (the jobs above are only the newest 20).
pub fn requirementCountsJsonAlloc(store: *store_mod.Store, gpa: Allocator) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tally = try requirements.Tally.init(arena.allocator(), &store.ledger);
    try queues.intakeTally(&store.db, &tally);
    return std.json.Stringify.valueAlloc(gpa, tally.counts, .{});
}

/// `GET /api/v1/intake?project=<id>`: that project's planner requests.
pub fn projectIntakeJsonAlloc(store: *store_mod.Store, gpa: Allocator, project_id: []const u8) ![]u8 {
    if (store.ledger.findProjectConst(project_id) == null) return error.ProjectNotFound;
    const jobs = try queues.intakeProjectJsonAlloc(&store.db, gpa, project_id);
    defer gpa.free(jobs);
    return std.fmt.allocPrint(gpa, "{{\"jobs\":{s}}}\n", .{jobs});
}

test "platform commands write straight to the ledger and survive a concurrent stale writer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-platform-ops";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    {
        var seed = try store_mod.Store.init(gpa, io, tmp_dir);
        defer seed.deinit();
        _ = try seed.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
        _ = try seed.ledger.createTicket("P", "Schema", "S", .feature, 1, null);
        try seed.save();
    }
    var loop = try store_mod.Store.init(gpa, io, tmp_dir); // a worker that loaded before the API
    defer loop.deinit();
    var api = try store_mod.Store.init(gpa, io, tmp_dir);
    defer api.deinit();

    const created = try apply(&api, .create_ticket, "{\"project_id\":\"P\",\"title\":\"API\",\"blocked_by\":[\"P-T1\"]}");
    try std.testing.expectEqualStrings("P-T2", created);
    _ = try apply(&api, .comment, "{\"ticket_id\":\"P-T1\",\"body\":\"Use v2 routes\",\"actor\":\"boss\"}");
    try std.testing.expectError(error.InvalidRequest, apply(&api, .comment, "{\"ticket_id\":\"P-T1\",\"body\":\"  \"}"));

    // The stale worker advances T1 and creates its own ticket: nothing the API wrote is lost.
    loop.ledger.findTicket("P-T1").?.stage = .implementing;
    try loop.syncCounters();
    _ = try loop.ledger.createTicket("P", "Worker", "W", .feature, 2, null);
    try loop.save();

    var check = try store_mod.Store.init(gpa, io, tmp_dir);
    defer check.deinit();
    const t1 = check.ledger.findTicket("P-T1").?;
    try std.testing.expectEqual(model.Stage.implementing, t1.stage);
    try std.testing.expectEqualStrings("- @boss: Use v2 routes", t1.human_feedback);
    try std.testing.expectEqualStrings("P-T1", check.ledger.findTicket("P-T2").?.blocked_by[0]);
    try std.testing.expect(check.ledger.findTicket("P-T3") != null);

    const job = try enqueueIntake(&api, "{\"project_id\":\"P\",\"requirement\":\"Add auth\",\"actor\":\"boss\"}");
    try std.testing.expect(job > 0);
    // Two workers: the first claims the job, the second finds nothing to run.
    const claimed = (try loop.intakeClaim(intake_stale_s)).?;
    defer claimed.deinit(gpa);
    try std.testing.expectEqual(job, claimed.id);
    try std.testing.expect((try api.intakeClaim(intake_stale_s)) == null);
    try loop.intakeFinish(claimed.id, "pending", ""); // handed back when no agent is free
    const recent = try recentIntakeJobsJsonAlloc(&api, gpa);
    defer gpa.free(recent);
    try std.testing.expect(std.mem.indexOf(u8, recent, "\"status\":\"pending\"") != null);
}

test "requirement counts and the per-project list go past the snapshot's newest 20 jobs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-requirements";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var s = try store_mod.Store.init(gpa, io, tmp_dir);
    defer s.deinit();
    for ([_][]const u8{ "OLD", "BUSY" }) |id| _ = try s.ledger.registerProject(.{ .id = id, .name = id, .repo_path = "." });
    const tid = (try s.ledger.createTicket("OLD", "T", "b", .feature, 1, null)).id;
    s.ledger.findTicket(tid).?.stage = .live;
    const first = try s.intakeInsert("OLD", "first " ++ "x" ** 1000, "boss");
    try s.intakeFinish(first, "done", tid);
    for (0..25) |_| _ = try s.intakeInsert("BUSY", "more", "boss");

    const recent = try recentIntakeJobsJsonAlloc(&s, gpa);
    defer gpa.free(recent);
    try std.testing.expect(std.mem.indexOf(u8, recent, "OLD") == null);
    const counts = try requirementCountsJsonAlloc(&s, gpa);
    defer gpa.free(counts);
    try std.testing.expectEqualStrings(
        \\[{"project_id":"OLD","total":1,"done":1,"planning":0},{"project_id":"BUSY","total":25,"done":0,"planning":25}]
    , counts);

    const Listed = struct { jobs: []const struct { id: i64, requirement: []const u8, result: []const u8 } };
    const raw = try projectIntakeJsonAlloc(&s, gpa, "OLD");
    defer gpa.free(raw);
    const old = try std.json.parseFromSlice(Listed, gpa, raw, .{ .ignore_unknown_fields = true });
    defer old.deinit();
    try std.testing.expectEqual(@as(usize, 1), old.value.jobs.len);
    try std.testing.expectEqualStrings("OLD-T1", old.value.jobs[0].result);
    try std.testing.expectEqual(@as(usize, limits.max_intake_title_chars), old.value.jobs[0].requirement.len);
    const busy = try projectIntakeJsonAlloc(&s, gpa, "BUSY");
    defer gpa.free(busy);
    try std.testing.expectEqual(@as(usize, 25), std.mem.count(u8, busy, "\"requirement\""));
    try std.testing.expectError(error.ProjectNotFound, projectIntakeJsonAlloc(&s, gpa, "NOPE"));
}
