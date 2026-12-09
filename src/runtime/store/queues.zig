const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const requirements = @import("../../engine/intake/requirements.zig");
const db_mod = @import("db.zig");
const schema = @import("schema.zig");

/// SQL for the two non-ledger tables (`leases`, `intake_jobs`). Only `store.zig` and
/// `platform_ops.zig` call these, so every query against kobo.db lives in the store files.
pub fn leaseAcquire(db: *db_mod.Db, ticket_id: []const u8, owner: []const u8, now: i64, ttl_s: i64) !bool {
    limits.assert(ttl_s > 0);
    return try db.run(
        \\INSERT INTO leases(ticket_id, owner, expires_at) VALUES(?1, ?2, ?3)
        \\ON CONFLICT(ticket_id) DO UPDATE SET owner = excluded.owner, expires_at = excluded.expires_at
        \\WHERE leases.owner = excluded.owner OR leases.expires_at <= ?4
    , .{ ticket_id, owner, now + ttl_s, now }) == 1;
}

pub fn leaseRelease(db: *db_mod.Db, ticket_id: []const u8, owner: []const u8) !void {
    _ = try db.run("DELETE FROM leases WHERE ticket_id = ?1 AND owner = ?2", .{ ticket_id, owner });
}

pub fn leasesActiveJsonAlloc(db: *db_mod.Db, gpa: Allocator, now: i64) ![]u8 {
    return db.scalarTextAlloc(gpa, db.pick(
        \\SELECT coalesce(json_group_array(json_object('ticket_id', ticket_id, 'owner', owner, 'expires_at', expires_at)), '[]')
        \\FROM (SELECT * FROM leases WHERE expires_at > ?1 ORDER BY ticket_id)
    ,
        \\SELECT coalesce(json_agg(json_build_object('ticket_id', ticket_id, 'owner', owner, 'expires_at', expires_at)
        \\  ORDER BY ticket_id), '[]')::text FROM leases WHERE expires_at > ?1
    ), .{now});
}

pub fn intakeInsert(db: *db_mod.Db, project_id: []const u8, requirement: []const u8, actor: []const u8, now: i64) !i64 {
    return db.scalarInt(
        "INSERT INTO intake_jobs(project_id, requirement, actor, created_at, updated_at) VALUES(?1, ?2, ?3, ?4, ?4) RETURNING id",
        .{ project_id, requirement, actor, now },
    );
}

pub const IntakeJob = struct {
    id: i64,
    project_id: []u8,
    requirement: []u8,

    pub fn deinit(self: IntakeJob, gpa: Allocator) void {
        gpa.free(self.project_id);
        gpa.free(self.requirement);
    }
};

/// Atomically claims the oldest runnable job (pending, or `running` but untouched for
/// `stale_s` because its worker died) so two workers never run the same intake. Caller frees.
pub fn intakeClaim(db: *db_mod.Db, gpa: Allocator, now: i64, stale_s: i64) !?IntakeJob {
    var q = try db.query(struct { id: i64, project_id: []const u8, requirement: []const u8 },
        \\UPDATE intake_jobs SET status = 'running', updated_at = ?1
        \\WHERE id = (SELECT id FROM intake_jobs
        \\  WHERE status = 'pending' OR (status = 'running' AND updated_at <= ?2) ORDER BY id LIMIT 1)
        \\RETURNING id, project_id, requirement
    , .{ now, now - stale_s });
    defer q.deinit();
    const row = try q.next() orelse return null;
    const pid = try gpa.dupe(u8, row.project_id);
    errdefer gpa.free(pid);
    return .{ .id = row.id, .project_id = pid, .requirement = try gpa.dupe(u8, row.requirement) };
}

pub fn intakeFinish(db: *db_mod.Db, id: i64, status: []const u8, result: []const u8, now: i64) !void {
    _ = try db.run("UPDATE intake_jobs SET status = ?1, result = ?2, updated_at = ?3 WHERE id = ?4", .{ status, result, now, id });
}

/// Newest 20 jobs as a JSON array.
pub fn intakeRecentJsonAlloc(db: *db_mod.Db, gpa: Allocator) ![]u8 {
    return db.scalarTextAlloc(gpa, db.pick(
        \\SELECT coalesce(json_group_array(json_object('id', id, 'project_id', project_id, 'requirement', requirement,
        \\  'actor', actor, 'status', status, 'result', result, 'created_at', created_at)), '[]')
        \\FROM (SELECT * FROM intake_jobs ORDER BY id DESC LIMIT 20)
    ,
        \\SELECT coalesce(json_agg(json_build_object('id', id, 'project_id', project_id, 'requirement', requirement,
        \\  'actor', actor, 'status', status, 'result', result, 'created_at', created_at) ORDER BY id DESC), '[]')::text
        \\FROM (SELECT * FROM intake_jobs ORDER BY id DESC LIMIT 20) j
    ), .{});
}

/// One project's newest `max_project_intake_jobs` jobs as a JSON array, newest first. Each
/// `requirement` is cut to `max_intake_title_chars`: the console shows its first line.
pub fn intakeProjectJsonAlloc(db: *db_mod.Db, gpa: Allocator, project_id: []const u8) ![]u8 {
    return db.scalarTextAlloc(gpa, db.pick(
        \\SELECT coalesce(json_group_array(json_object('id', id, 'project_id', project_id, 'requirement', substr(requirement, 1, ?2),
        \\  'actor', actor, 'status', status, 'result', result, 'created_at', created_at)), '[]')
        \\FROM (SELECT * FROM intake_jobs WHERE project_id = ?1 ORDER BY id DESC LIMIT ?3)
    ,
        \\SELECT coalesce(json_agg(json_build_object('id', id, 'project_id', project_id, 'requirement', substr(requirement, 1, ?2::int),
        \\  'actor', actor, 'status', status, 'result', result, 'created_at', created_at) ORDER BY id DESC), '[]')::text
        \\FROM (SELECT * FROM intake_jobs WHERE project_id = ?1 ORDER BY id DESC LIMIT ?3) j
    ), .{ project_id, limits.max_intake_title_chars, limits.max_project_intake_jobs });
}

/// Feeds the newest `max_intake_count_rows` jobs to `tally`.
pub fn intakeTally(db: *db_mod.Db, tally: *requirements.Tally) !void {
    const Row = struct { project_id: []const u8, status: []const u8, result: []const u8 };
    var q = try db.query(Row, "SELECT project_id, status, result FROM intake_jobs ORDER BY id DESC LIMIT ?1", .{limits.max_intake_count_rows});
    defer q.deinit();
    for (0..limits.max_intake_count_rows) |_| {
        const row = try q.next() orelse return;
        tally.add(row.project_id, row.status, row.result);
    }
}

/// One entity's newest `limit` events, oldest first, as a JSON array (uses `events_by_entity`).
pub fn entityEventsJsonAlloc(db: *db_mod.Db, gpa: Allocator, entity_id: []const u8, limit: u32) ![]u8 {
    return db.scalarTextAlloc(gpa, db.pick(
        \\SELECT coalesce(json_group_array(json(doc)), '[]')
        \\FROM (SELECT id, doc FROM (SELECT id, doc FROM events WHERE entity_id = ?1 ORDER BY id DESC LIMIT ?2) ORDER BY id)
    ,
        \\SELECT coalesce(json_agg(doc::json ORDER BY id), '[]')::text
        \\FROM (SELECT id, doc FROM events WHERE entity_id = ?1 ORDER BY id DESC LIMIT ?2) e
    ), .{ entity_id, limit });
}

/// "projects=1 tickets=3 ... events=12" for `kobo db stats`.
pub fn statsAlloc(db: *db_mod.Db, gpa: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    inline for (schema.entity_tables ++ .{schema.events_table}) |t| {
        const n = try db.scalarInt("SELECT count(*) FROM " ++ t.name, .{});
        try out.print(gpa, "{s}{s}={d}", .{ if (out.items.len > 0) " " else "", t.name, n });
    }
    return out.toOwnedSlice(gpa);
}

pub const SseBatch = struct { text: []u8, last_id: i64 };

/// Events after `after_id` as Server-Sent Event frames (`id: N`, `data: <event JSON>`), oldest
/// first, at most `limit`. `after_id < 0` (a new subscriber) sends nothing and returns the current
/// last id, so a stream starts at "now". Caller frees `text`.
pub fn eventsSseAlloc(db: *db_mod.Db, gpa: Allocator, after_id: i64, limit: u32) !SseBatch {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (after_id < 0) {
        return .{ .text = try out.toOwnedSlice(gpa), .last_id = try db.scalarInt("SELECT coalesce(max(id), 0) FROM events", .{}) };
    }
    var q = try db.query(struct { id: i64, doc: []const u8 }, "SELECT id, doc FROM events WHERE id > ?1 ORDER BY id LIMIT ?2", .{ after_id, limit });
    defer q.deinit();
    var last = after_id;
    var n: u32 = 0;
    while (try q.next()) |ev| : (n += 1) {
        limits.assert(n < limit);
        limits.assert(std.mem.indexOfScalar(u8, ev.doc, '\n') == null); // one SSE data line
        last = ev.id;
        try out.print(gpa, "id: {d}\ndata: {s}\n\n", .{ last, ev.doc });
    }
    return .{ .text = try out.toOwnedSlice(gpa), .last_id = last };
}

test "eventsSseAlloc starts a new subscriber at the end and resumes from an event id" {
    const store_mod = @import("../store.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-events-sse";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    _ = try s.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    try s.save();
    const head = try s.eventsSseAlloc(gpa, -1, 10);
    defer gpa.free(head.text);
    try std.testing.expect(head.text.len == 0 and head.last_id == 1);
    _ = try s.ledger.createTicket("P", "T", "T", .feature, 2, null);
    try s.save();
    const next = try s.eventsSseAlloc(gpa, head.last_id, 10);
    defer gpa.free(next.text);
    try std.testing.expectEqual(@as(i64, 2), next.last_id);
    try std.testing.expect(std.mem.startsWith(u8, next.text, "id: 2\ndata: {") and std.mem.endsWith(u8, next.text, "}\n\n"));
}
