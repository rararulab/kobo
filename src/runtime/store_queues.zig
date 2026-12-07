const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const db_mod = @import("db.zig");
const entity_tables = @import("store_schema.zig").entity_tables;

/// SQL for the two non-ledger tables (`leases`, `intake_jobs`). Only `store.zig` calls these, so
/// every query against kobo.db lives in the store files.
pub fn leaseAcquire(db: *db_mod.Db, ticket_id: []const u8, owner: []const u8, now: i64, ttl_s: i64) !bool {
    limits.assert(ttl_s > 0);
    var st = try db.prepare(
        \\INSERT INTO leases(ticket_id, owner, expires_at) VALUES(?1, ?2, ?3)
        \\ON CONFLICT(ticket_id) DO UPDATE SET owner = excluded.owner, expires_at = excluded.expires_at
        \\WHERE leases.owner = excluded.owner OR leases.expires_at <= ?4
    );
    defer st.deinit();
    try st.bindText(1, ticket_id);
    try st.bindText(2, owner);
    try st.bindInt(3, now + ttl_s);
    try st.bindInt(4, now);
    _ = try st.step();
    return db.changes() == 1;
}

pub fn leaseRelease(db: *db_mod.Db, ticket_id: []const u8, owner: []const u8) !void {
    var st = try db.prepare("DELETE FROM leases WHERE ticket_id = ?1 AND owner = ?2");
    defer st.deinit();
    try st.bindText(1, ticket_id);
    try st.bindText(2, owner);
    _ = try st.step();
}

pub fn leasesActiveJsonAlloc(db: *db_mod.Db, gpa: Allocator, now: i64) ![]u8 {
    var st = try db.prepare(db.pick(
        \\SELECT coalesce(json_group_array(json_object('ticket_id', ticket_id, 'owner', owner, 'expires_at', expires_at)), '[]')
        \\FROM (SELECT * FROM leases WHERE expires_at > ?1 ORDER BY ticket_id)
    ,
        \\SELECT coalesce(json_agg(json_build_object('ticket_id', ticket_id, 'owner', owner, 'expires_at', expires_at)
        \\  ORDER BY ticket_id), '[]')::text FROM leases WHERE expires_at > ?1
    ));
    defer st.deinit();
    try st.bindInt(1, now);
    _ = try st.step();
    return gpa.dupe(u8, st.columnText(0));
}

pub fn intakeInsert(db: *db_mod.Db, project_id: []const u8, requirement: []const u8, actor: []const u8, now: i64) !i64 {
    var st = try db.prepare("INSERT INTO intake_jobs(project_id, requirement, actor, created_at, updated_at) VALUES(?1, ?2, ?3, ?4, ?4) RETURNING id");
    defer st.deinit();
    try st.bindText(1, project_id);
    try st.bindText(2, requirement);
    try st.bindText(3, actor);
    try st.bindInt(4, now);
    if (!try st.step()) return error.IntakeInsertFailed;
    return st.columnInt(0);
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
    var st = try db.prepare(
        \\UPDATE intake_jobs SET status = 'running', updated_at = ?1
        \\WHERE id = (SELECT id FROM intake_jobs
        \\  WHERE status = 'pending' OR (status = 'running' AND updated_at <= ?2) ORDER BY id LIMIT 1)
        \\RETURNING id, project_id, requirement
    );
    defer st.deinit();
    try st.bindInt(1, now);
    try st.bindInt(2, now - stale_s);
    if (!try st.step()) return null;
    const pid = try gpa.dupe(u8, st.columnText(1));
    errdefer gpa.free(pid);
    return .{ .id = st.columnInt(0), .project_id = pid, .requirement = try gpa.dupe(u8, st.columnText(2)) };
}

pub fn intakeFinish(db: *db_mod.Db, id: i64, status: []const u8, result: []const u8, now: i64) !void {
    var st = try db.prepare("UPDATE intake_jobs SET status = ?1, result = ?2, updated_at = ?3 WHERE id = ?4");
    defer st.deinit();
    try st.bindText(1, status);
    try st.bindText(2, result);
    try st.bindInt(3, now);
    try st.bindInt(4, id);
    _ = try st.step();
}

/// Newest 20 jobs as a JSON array.
pub fn intakeRecentJsonAlloc(db: *db_mod.Db, gpa: Allocator) ![]u8 {
    var st = try db.prepare(db.pick(
        \\SELECT coalesce(json_group_array(json_object('id', id, 'project_id', project_id, 'requirement', requirement,
        \\  'actor', actor, 'status', status, 'result', result, 'created_at', created_at)), '[]')
        \\FROM (SELECT * FROM intake_jobs ORDER BY id DESC LIMIT 20)
    ,
        \\SELECT coalesce(json_agg(json_build_object('id', id, 'project_id', project_id, 'requirement', requirement,
        \\  'actor', actor, 'status', status, 'result', result, 'created_at', created_at) ORDER BY id DESC), '[]')::text
        \\FROM (SELECT * FROM intake_jobs ORDER BY id DESC LIMIT 20) j
    ));
    defer st.deinit();
    _ = try st.step();
    return gpa.dupe(u8, st.columnText(0));
}

/// One entity's newest `limit` events, oldest first, as a JSON array (uses `events_by_entity`).
pub fn entityEventsJsonAlloc(db: *db_mod.Db, gpa: Allocator, entity_id: []const u8, limit: u32) ![]u8 {
    var st = try db.prepare(db.pick(
        \\SELECT coalesce(json_group_array(json(doc)), '[]')
        \\FROM (SELECT id, doc FROM (SELECT id, doc FROM events WHERE entity_id = ?1 ORDER BY id DESC LIMIT ?2) ORDER BY id)
    ,
        \\SELECT coalesce(json_agg(doc::json ORDER BY id), '[]')::text
        \\FROM (SELECT id, doc FROM events WHERE entity_id = ?1 ORDER BY id DESC LIMIT ?2) e
    ));
    defer st.deinit();
    try st.bindText(1, entity_id);
    try st.bindInt(2, limit);
    _ = try st.step();
    return gpa.dupe(u8, st.columnText(0));
}

/// "projects=1 tickets=3 ... events=12" for `kobo db stats`.
pub fn statsAlloc(db: *db_mod.Db, gpa: Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    inline for (entity_tables ++ .{.{ "events", "" }}) |et| {
        var st = try db.prepare("SELECT count(*) FROM " ++ et[0]);
        defer st.deinit();
        _ = try st.step();
        try out.print(gpa, "{s}{s}={d}", .{ if (out.items.len > 0) " " else "", et[0], st.columnInt(0) });
    }
    return out.toOwnedSlice(gpa);
}
