const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const feedback = @import("../engine/feedback.zig");
const store_mod = @import("store.zig");
const driver = @import("driver.zig");

/// Console/API commands, applied straight to the database. The store's versioned, field-merged
/// saves keep these from clobbering (or being clobbered by) a worker mid-step, so no queue is
/// needed. The one exception is planner intake: it runs an agent for minutes, so it is recorded as
/// an `intake_jobs` row that the loop executes.
pub const CreateTicketReq = struct {
    project_id: []const u8,
    title: []const u8,
    brief: []const u8 = "",
    kind: []const u8 = "feature",
    priority: u8 = 2,
    budget_cents: ?u64 = null,
    blocked_by: []const []const u8 = &.{},
};
pub const IntakeReq = struct { project_id: []const u8, requirement: []const u8, actor: []const u8 = "" };
pub const ResolveGateReq = struct { gate_id: []const u8, approve: bool, note: []const u8 = "Resolved via platform", extra_budget_cents: u64 = 0 };
pub const CommentReq = struct { ticket_id: []const u8, body: []const u8, actor: []const u8 = "platform" };

pub const Op = enum { create_ticket, resolve_gate, comment };

/// Applies one command and saves. Retries on an id collision (another process created the same id
/// first) by reloading and re-applying. Returns the affected entity id (borrowed from the ledger).
pub fn apply(store: *store_mod.Store, op: Op, body: []const u8) ![]const u8 {
    for (0..3) |_| {
        const id = applyOnce(store, op, body) catch |err| switch (err) {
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

fn applyOnce(store: *store_mod.Store, op: Op, body: []const u8) ![]const u8 {
    const gpa = store.gpa;
    store.syncClock();
    try store.syncCounters();
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const id: []const u8 = switch (op) {
        .create_ticket => blk: {
            var p = try std.json.parseFromSlice(CreateTicketReq, gpa, body, opts);
            defer p.deinit();
            const v = p.value;
            if (v.title.len == 0 or v.blocked_by.len > limits.max_ticket_deps) return error.InvalidRequest;
            const t = try store.ledger.createTicket(v.project_id, v.title, if (v.brief.len > 0) v.brief else v.title, model.ticketKindFromString(v.kind) orelse .feature, @min(@as(u8, 3), v.priority), v.budget_cents);
            if (v.blocked_by.len > 0) try store.ledger.setBlockedBy(t.id, v.blocked_by);
            break :blk t.id;
        },
        .resolve_gate => blk: {
            var p = try std.json.parseFromSlice(ResolveGateReq, gpa, body, opts);
            defer p.deinit();
            const g = try store.ledger.resolveHumanGate(p.value.gate_id, p.value.approve, p.value.note, p.value.extra_budget_cents);
            break :blk g.id;
        },
        .comment => blk: {
            var p = try std.json.parseFromSlice(CommentReq, gpa, body, opts);
            defer p.deinit();
            if (std.mem.trim(u8, p.value.body, " \t\r\n").len == 0) return error.InvalidRequest;
            try feedback.applyPlatformComment(&store.ledger, p.value.ticket_id, p.value.actor, p.value.body);
            break :blk store.ledger.findTicket(p.value.ticket_id).?.id;
        },
    };
    try store.save();
    return id;
}

pub fn enqueueIntake(store: *store_mod.Store, body: []const u8) !i64 {
    var p = try std.json.parseFromSlice(IntakeReq, store.gpa, body, .{ .ignore_unknown_fields = true });
    defer p.deinit();
    if (p.value.requirement.len == 0 or store.ledger.findProjectConst(p.value.project_id) == null) return error.InvalidRequest;
    store.syncClock();
    var st = try store.db.prepare("INSERT INTO intake_jobs(project_id, requirement, actor, created_at, updated_at) VALUES(?1, ?2, ?3, ?4, ?4) RETURNING id");
    defer st.deinit();
    try st.bindText(1, p.value.project_id);
    try st.bindText(2, p.value.requirement);
    try st.bindText(3, p.value.actor);
    try st.bindInt(4, store.ledger.clock_unix);
    if (!try st.step()) return error.IntakeInsertFailed;
    return st.columnInt(0);
}

pub const IntakeRunSummary = struct { done: u32 = 0, failed: u32 = 0, waiting: u32 = 0 };
const max_jobs_per_cycle: u32 = 8;

/// Runs pending planner intakes oldest first. No available agent leaves the job pending.
pub fn runIntakeJobs(store: *store_mod.Store) !IntakeRunSummary {
    const Job = struct { id: i64, project_id: []u8, requirement: []u8 };
    var jobs: std.ArrayList(Job) = .empty;
    defer {
        for (jobs.items) |j| {
            store.gpa.free(j.project_id);
            store.gpa.free(j.requirement);
        }
        jobs.deinit(store.gpa);
    }
    {
        var st = try store.db.prepare("SELECT id, project_id, requirement FROM intake_jobs WHERE status = 'pending' ORDER BY id LIMIT ?1");
        defer st.deinit();
        try st.bindInt(1, max_jobs_per_cycle);
        while (try st.step()) try jobs.append(store.gpa, .{ .id = st.columnInt(0), .project_id = try store.gpa.dupe(u8, st.columnText(1)), .requirement = try store.gpa.dupe(u8, st.columnText(2)) });
    }
    var sum: IntakeRunSummary = .{};
    for (jobs.items) |j| {
        var res = driver.intakeRequirement(store, j.project_id, j.requirement, null) catch |err| {
            if (err == error.AllAgentsUnavailable or err == error.NoEnabledProfiles) {
                sum.waiting += 1;
                continue;
            }
            sum.failed += 1;
            try finishJob(store, j.id, "failed", @errorName(err));
            continue;
        };
        defer res.deinit(store.gpa);
        const ids = try std.mem.join(store.gpa, ",", res.created_ticket_ids.items);
        defer store.gpa.free(ids);
        try finishJob(store, j.id, "done", ids);
        sum.done += 1;
    }
    limits.assert(sum.done + sum.failed + sum.waiting == jobs.items.len);
    return sum;
}

fn finishJob(store: *store_mod.Store, id: i64, status: []const u8, result: []const u8) !void {
    store.syncClock();
    var st = try store.db.prepare("UPDATE intake_jobs SET status = ?1, result = ?2, updated_at = ?3 WHERE id = ?4");
    defer st.deinit();
    try st.bindText(1, status);
    try st.bindText(2, result);
    try st.bindInt(3, store.ledger.clock_unix);
    try st.bindInt(4, id);
    _ = try st.step();
}

/// Newest 20 intake jobs as a JSON array (console shows queued/done/failed requests).
pub fn recentIntakeJobsJsonAlloc(store: *store_mod.Store, gpa: Allocator) ![]u8 {
    var st = try store.db.prepare(
        \\SELECT coalesce(json_group_array(json_object('id', id, 'project_id', project_id, 'requirement', requirement,
        \\  'actor', actor, 'status', status, 'result', result, 'created_at', created_at)), '[]')
        \\FROM (SELECT * FROM intake_jobs ORDER BY id DESC LIMIT 20)
    );
    defer st.deinit();
    _ = try st.step();
    return gpa.dupe(u8, st.columnText(0));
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
    const recent = try recentIntakeJobsJsonAlloc(&api, gpa);
    defer gpa.free(recent);
    try std.testing.expect(std.mem.indexOf(u8, recent, "\"status\":\"pending\"") != null);
}
