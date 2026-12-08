const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const commands = @import("../engine/commands.zig");
const store_mod = @import("store.zig");
const intake_io = @import("intake_io.zig");
const sandbox_mod = @import("sandbox.zig");

/// Persists console/API commands (pure logic in `engine/commands.zig`). The store's versioned,
/// field-merged saves keep these safe next to a worker mid-step, so no queue is needed. Planner
/// intake runs an agent for minutes, so it becomes an `intake_jobs` row the loop executes.
pub const Op = commands.Op;

/// Applies one command and saves. On an id collision (another process created the same id first)
/// it reloads and re-applies. Returns the affected entity id (borrowed from the ledger).
pub fn apply(store: *store_mod.Store, op: Op, body: []const u8) ![]const u8 {
    for (0..3) |_| {
        store.syncClock();
        try store.syncCounters();
        const id = try commands.apply(store.gpa, &store.ledger, op, body);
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
