const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const ledger_mod = @import("../core/ledger.zig");
const db_mod = @import("store/db.zig");
const row_merge = @import("../engine/row_merge.zig");
const schema = @import("store/schema.zig");
const queues = @import("store/queues.zig");
const run_log = @import("store/run_log.zig");
const holdouts = @import("store/holdouts.zig");
const store_side = @import("store/side.zig");
pub const IntakeJob = queues.IntakeJob;
const entity_tables = schema.entity_tables;
const counter_fields = schema.counter_fields;

/// Imperative persistence shell for the pure Sans-I/O `core/ledger.Ledger`: SQLite by default, or
/// Postgres when `KOBO_DATABASE_URL` is set (`db.zig`; same SQL, a few dialect `pick`s).
/// `<state_dir>/kobo.db` (WAL) holds one table per entity (`id`, JSON `doc`, `version`, generated
/// query columns), `meta` counters, an append-only `events` table, `leases`, `intake_jobs`,
/// `holdouts`, and the tables worker threads write through the one side connection (`side`):
/// `runs` (via `runs`, a `RunLog`) and `kv`, `usage`, `audits` (via `state`, a `StateDb`).
/// `save` writes, in one transaction, only rows this process changed. Each write is guarded by the
/// row version it loaded; if another process (the API, another worker) changed the row meanwhile,
/// the two edits are merged per field (`row_merge.merge3`, theirs wins a true conflict) and the
/// merged row is patched back into memory. A legacy `ledger.state.json`, a legacy `holdouts/`
/// script tree, and legacy state files (`state_import.zig`) are imported when found.
pub const Store = struct {
    gpa: Allocator,
    io: Io,
    state_dir: []u8,
    ledger: ledger_mod.Ledger,
    db: db_mod.Db,
    /// The side connection (`store/side.zig`), and the two stores on it, safe from worker threads:
    /// subprocess runs (pass `runs` to the runner) and gateway/upgrade state, usage, audits.
    side: *db_mod.SideDb,
    runs: *run_log.RunLog,
    state: @import("store/state_db.zig").StateDb,
    /// "<table>\x00<id>" -> the row as this process last loaded or wrote it.
    saved: std.StringHashMapUnmanaged(SavedRow) = .empty,
    merge_conflicts: u32 = 0,
    /// This node's name in telemetry (`KOBO_NODE_NAME`); set by the CLI.
    node_name: []const u8 = "local",
    const SavedRow = struct { doc: []u8, version: i64 };
    const MetaRow = struct { key: []const u8, value: i64 };
    const EntityRow = struct { id: []const u8, doc: []const u8, version: i64 };

    pub fn init(gpa: Allocator, io: Io, state_dir: []const u8) !Store {
        return initWith(gpa, io, state_dir, null);
    }

    /// `database_url` (postgres://...) selects Postgres; null keeps `<state_dir>/kobo.db`.
    pub fn initWith(gpa: Allocator, io: Io, state_dir: []const u8, database_url: ?[]const u8) !Store {
        try Io.Dir.cwd().createDirPath(io, state_dir);
        const db_path = try std.fmt.allocPrintSentinel(gpa, "{s}/kobo.db", .{state_dir}, 0);
        defer gpa.free(db_path);

        var main_db = if (database_url) |u| try db_mod.Db.openPg(io, gpa, u) else try db_mod.Db.open(db_path);
        const side = store_side.Side.open(gpa, io, db_path, database_url) catch |err| {
            main_db.close();
            return err;
        };
        var self: Store = .{
            .gpa = gpa,
            .io = io,
            .state_dir = gpa.dupe(u8, state_dir) catch |err| {
                side.close();
                main_db.close();
                return err;
            },
            .ledger = ledger_mod.Ledger.init(gpa),
            .db = main_db,
            .side = side.db,
            .runs = side.runs,
            .state = side.state,
        };
        errdefer self.deinit();
        try schema.ensure(&self.db);
        self.syncClock();
        try self.migrateLegacyJson();
        _ = try self.importLegacyHoldouts();
        _ = try @import("store/state_import.zig").importFiles(gpa, io, state_dir, &self.state);
        try self.reload();
        return self;
    }

    pub fn deinit(self: *Store) void {
        self.clearSaved();
        self.saved.deinit(self.gpa);
        self.runs.deinit();
        self.side.close();
        self.db.close();
        self.ledger.deinit();
        self.gpa.free(self.state_dir);
    }

    // Lease and intake-job rows (SQL in `store/queues.zig`); times come from the ledger clock.
    pub fn leaseAcquire(self: *Store, ticket_id: []const u8, owner: []const u8, ttl_s: i64) !bool {
        self.syncClock();
        return queues.leaseAcquire(&self.db, ticket_id, owner, self.ledger.clock_unix, ttl_s);
    }
    pub fn leaseRelease(self: *Store, ticket_id: []const u8, owner: []const u8) !void {
        return queues.leaseRelease(&self.db, ticket_id, owner);
    }
    pub fn leasesActiveJsonAlloc(self: *Store, gpa: Allocator) ![]u8 {
        self.syncClock();
        return queues.leasesActiveJsonAlloc(&self.db, gpa, self.ledger.clock_unix);
    }
    pub fn intakeInsert(self: *Store, project_id: []const u8, requirement: []const u8, actor: []const u8) !i64 {
        self.syncClock();
        return queues.intakeInsert(&self.db, project_id, requirement, actor, self.ledger.clock_unix);
    }
    pub fn intakeClaim(self: *Store, stale_s: i64) !?IntakeJob {
        self.syncClock();
        return queues.intakeClaim(&self.db, self.gpa, self.ledger.clock_unix, stale_s);
    }
    pub fn intakeFinish(self: *Store, id: i64, status: []const u8, result: []const u8) !void {
        self.syncClock();
        return queues.intakeFinish(&self.db, id, status, result, self.ledger.clock_unix);
    }
    // Holdout scripts (SQL in `store/holdouts.zig`): never on disk outside a holdout run.
    pub fn holdoutPut(self: *Store, project_id: []const u8, name: []const u8, script: []const u8) !void {
        self.syncClock();
        return holdouts.put(&self.db, project_id, name, script, self.ledger.clock_unix);
    }
    pub fn holdoutsLoad(self: *Store, gpa: Allocator, project_id: []const u8) !holdouts.HoldoutList {
        return holdouts.list(&self.db, gpa, project_id);
    }
    pub fn importLegacyHoldouts(self: *Store) !u32 {
        self.syncClock();
        return holdouts.importLegacyDir(&self.db, self.gpa, self.io, self.state_dir, self.ledger.clock_unix);
    }
    pub fn entityEventsJsonAlloc(self: *Store, gpa: Allocator, entity_id: []const u8, limit: u32) ![]u8 {
        return queues.entityEventsJsonAlloc(&self.db, gpa, entity_id, limit);
    }
    pub fn intakeRecentJsonAlloc(self: *Store, gpa: Allocator) ![]u8 {
        return queues.intakeRecentJsonAlloc(&self.db, gpa);
    }
    pub fn eventsSseAlloc(self: *Store, gpa: Allocator, after_id: i64, limit: u32) !queues.SseBatch {
        return queues.eventsSseAlloc(&self.db, gpa, after_id, limit);
    }
    pub fn syncClock(self: *Store) void {
        const ts = Io.Timestamp.now(self.io, .real);
        const secs: i64 = @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
        self.ledger.setClock(secs);
    }

    pub fn loadIfExists(self: *Store) !void {
        return self.reload();
    }

    /// Rebuilds the in-memory ledger from the database (picks up other processes' commits).
    pub fn reload(self: *Store) !void {
        var json: std.ArrayList(u8) = .empty;
        defer json.deinit(self.gpa);
        self.clearSaved();
        const rows = try self.readSnapshotJson(&json);

        var fresh = ledger_mod.Ledger.init(self.gpa);
        errdefer fresh.deinit();
        if (rows > 0) try fresh.loadSnapshotBytes(json.items);
        self.ledger.deinit();
        self.ledger = fresh;
        self.syncClock();
    }

    pub fn save(self: *Store) !void {
        self.syncClock();
        try self.db.begin();
        errdefer self.db.rollback() catch {};
        try self.insertPendingEvents();
        try self.writeChanges();
        try self.db.commit();
        self.ledger.pending_events.clearRetainingCapacity();
    }

    /// Raises in-memory id counters to the database's, so ids allocated next do not collide with
    /// rows another process created. Integers only: safe while worker threads hold ledger pointers.
    pub fn syncCounters(self: *Store) !void {
        var q = try self.db.query(MetaRow, "SELECT key, value FROM meta", .{});
        defer q.deinit();
        while (try q.next()) |m| {
            const v: u64 = @intCast(@max(m.value, 0));
            inline for (counter_fields) |f| {
                if (std.mem.eql(u8, m.key, f)) @field(self.ledger, f) = @max(@field(self.ledger, f), v);
            }
        }
    }

    /// Newest `limit` events, oldest first, one JSON object per line.
    pub fn recentEventsJsonlAlloc(self: *Store, gpa: Allocator, limit: u32) ![]u8 {
        return self.recentEventsJoined(gpa, limit, 0, "", "\n", "\n");
    }

    /// Like `recentEventsJsonlAlloc`, restricted to events at or after `since_unix`.
    pub fn eventsSinceJsonlAlloc(self: *Store, gpa: Allocator, limit: u32, since_unix: i64) ![]u8 {
        return self.recentEventsJoined(gpa, limit, since_unix, "", "\n", "\n");
    }

    /// Newest `limit` events, oldest first, as a JSON array.
    pub fn recentEventsJsonArrayAlloc(self: *Store, gpa: Allocator, limit: u32) ![]u8 {
        return self.recentEventsJoined(gpa, limit, 0, "[", ",", "]");
    }

    /// Consistent online copy of the whole database (`VACUUM INTO`). Postgres: use pg_dump/CNPG.
    pub fn backupTo(self: *Store, dest_path: []const u8) !void {
        if (self.db.isPg()) return error.BackupUnsupportedOnPostgres;
        _ = try self.db.run("VACUUM INTO ?1", .{dest_path});
    }

    /// "projects=1 tickets=3 ... events=12" for `kobo db stats`.
    pub fn statsAlloc(self: *Store, gpa: Allocator) ![]u8 {
        return queues.statsAlloc(&self.db, gpa);
    }

    fn recentEventsJoined(self: *Store, gpa: Allocator, limit: u32, since_unix: i64, open: []const u8, sep: []const u8, close: []const u8) ![]u8 {
        var q = try self.db.query(struct { doc: []const u8 }, self.db.pick(
            "SELECT doc FROM (SELECT id, doc FROM events WHERE json_extract(doc, '$.timestamp') >= ?2 ORDER BY id DESC LIMIT ?1) ORDER BY id",
            "SELECT doc FROM (SELECT id, doc FROM events WHERE (doc::jsonb->>'timestamp')::bigint >= ?2 ORDER BY id DESC LIMIT ?1) e ORDER BY id",
        ), .{ limit, since_unix });
        defer q.deinit();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, open);
        var n: u32 = 0;
        while (try q.next()) |ev| : (n += 1) {
            limits.assert(n < limit);
            if (n > 0) try out.appendSlice(gpa, sep);
            try out.appendSlice(gpa, ev.doc);
        }
        // JSONL (no opener) ends with a newline only when it has lines; an array always closes.
        if (n > 0 or open.len > 0) try out.appendSlice(gpa, close);
        return out.toOwnedSlice(gpa);
    }

    /// Assembles the `LedgerSnapshot` JSON from the tables and records each row's hash.
    /// Returns the number of rows read (0 = empty database).
    fn readSnapshotJson(self: *Store, json: *std.ArrayList(u8)) !usize {
        const gpa = self.gpa;
        var rows: usize = 0;
        try json.append(gpa, '{');
        {
            var q = try self.db.query(MetaRow, "SELECT key, value FROM meta", .{});
            defer q.deinit();
            while (try q.next()) |m| {
                rows += 1;
                try json.print(gpa, "\"{s}\":{d},", .{ m.key, m.value });
            }
        }
        inline for (entity_tables, 0..) |t, i| {
            var q = try self.db.query(EntityRow, "SELECT id, doc, version FROM " ++ t.name ++ " ORDER BY rowid", .{});
            defer q.deinit();
            try json.print(gpa, "\"{s}\":[", .{t.name});
            var first = true;
            while (try q.next()) |row| {
                rows += 1;
                if (!first) try json.append(gpa, ',');
                first = false;
                try json.appendSlice(gpa, row.doc);
                try self.remember(t.name, row.id, row.doc, row.version);
            }
            try json.appendSlice(gpa, if (i + 1 < entity_tables.len) "]," else "]");
        }
        try json.append(gpa, '}');
        return rows;
    }

    fn writeChanges(self: *Store) !void {
        {
            const snap = self.ledger.snapshot();
            var st = try self.db.prepare(self.db.pick(
                "INSERT INTO meta(key, value) VALUES(?1, ?2) ON CONFLICT(key) DO UPDATE SET value = max(value, excluded.value)",
                "INSERT INTO meta(key, value) VALUES(?1, ?2) ON CONFLICT(key) DO UPDATE SET value = GREATEST(meta.value, excluded.value)",
            ));
            defer st.deinit();
            inline for (counter_fields) |f| try st.run(.{ f, @as(i64, @intCast(@field(snap, f))) });
        }
        inline for (entity_tables) |t| {
            for (@field(self.ledger, t.name).items) |*item| try self.writeRow(t, item);
        }
    }

    fn writeRow(self: *Store, comptime t: schema.DocTable, item: anytype) !void {
        const doc = try std.json.Stringify.valueAlloc(self.gpa, item.*, .{});
        defer self.gpa.free(doc);
        const id = @field(item.*, t.key);
        const prev = self.lookup(t.name, id) orelse {
            const created = try self.db.run("INSERT INTO " ++ t.name ++ "(id, doc, version) VALUES(?1, ?2, 1) ON CONFLICT(id) DO NOTHING", .{ id, doc });
            // Another process created the same id: two different entities, never merge them.
            if (created == 0) return error.IdCollision;
            return self.remember(t.name, id, doc, 1);
        };
        if (std.mem.eql(u8, prev.doc, doc)) return;
        const updated = try self.db.run("UPDATE " ++ t.name ++ " SET doc = ?1, version = version + 1 WHERE id = ?2 AND version = ?3", .{ doc, id, prev.version });
        if (updated == 1) return self.remember(t.name, id, doc, prev.version + 1);
        try self.mergeRow(t, item, prev.doc, doc);
    }

    /// The row moved under us: merge field-wise with the database copy, write it, and patch memory.
    fn mergeRow(self: *Store, comptime t: schema.DocTable, item: anytype, base: []const u8, mine: []const u8) !void {
        const id = try self.gpa.dupe(u8, @field(item.*, t.key));
        defer self.gpa.free(id);
        var q = try self.db.query(struct { doc: []const u8, version: i64 }, "SELECT doc, version FROM " ++ t.name ++ " WHERE id = ?1", .{id});
        defer q.deinit();
        const theirs = try q.next() orelse return error.RowVanished;
        const theirs_version = theirs.version;
        const merged = try row_merge.merge3(self.gpa, base, mine, theirs.doc);
        defer self.gpa.free(merged.doc);
        _ = try self.db.run("UPDATE " ++ t.name ++ " SET doc = ?1, version = ?2 WHERE id = ?3", .{ merged.doc, theirs_version + 1, id });
        // Patch in place: the slot stays put and old strings stay in the arena, so pointers other
        // worker threads hold remain valid.
        item.* = try std.json.parseFromSliceLeaky(@TypeOf(item.*), self.ledger.arena.allocator(), merged.doc, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
        try self.remember(t.name, id, merged.doc, theirs_version + 1);
        if (merged.conflicts > 0) {
            self.merge_conflicts += merged.conflicts;
            const msg = try std.fmt.allocPrint(self.gpa, "{d} field(s) changed by both sides; kept the database copy", .{merged.conflicts});
            defer self.gpa.free(msg);
            // save() already inserted the earlier pending events; insert just this one. All are
            // cleared together after COMMIT.
            try self.ledger.appendEvent("store.merge_conflict", "store", "", id, msg);
            const ev = self.ledger.pending_events.items[self.ledger.pending_events.items.len - 1];
            const line = try std.json.Stringify.valueAlloc(self.gpa, ev, .{});
            defer self.gpa.free(line);
            try self.insertEventLines(line);
        }
    }

    fn insertPendingEvents(self: *Store) !void {
        if (self.ledger.pending_events.items.len == 0) return;
        const jsonl = try self.ledger.pendingEventsJsonlAlloc(self.gpa);
        defer self.gpa.free(jsonl);
        try self.insertEventLines(jsonl);
    }

    fn insertEventLines(self: *Store, jsonl: []const u8) !void {
        var st = try self.db.prepare("INSERT INTO events(doc) VALUES(?1)");
        defer st.deinit();
        var lines = std.mem.splitScalar(u8, jsonl, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            try st.run(.{trimmed});
        }
    }

    /// One-time import of the pre-SQLite JSON files into an empty database.
    fn migrateLegacyJson(self: *Store) !void {
        const gpa = self.gpa;
        const state_path = try std.fmt.allocPrint(gpa, "{s}/ledger.state.json", .{self.state_dir});
        defer gpa.free(state_path);
        const events_path = try std.fmt.allocPrint(gpa, "{s}/ledger.events.jsonl", .{self.state_dir});
        defer gpa.free(events_path);
        // Checked inside the write lock: `kobo serve` and `kobo loop` may start together.
        try self.db.begin();
        var committed = false;
        defer if (!committed) self.db.rollback() catch {};
        if (try self.hasAnyMeta()) return;
        const raw = Io.Dir.cwd().readFileAlloc(self.io, state_path, gpa, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer gpa.free(raw);
        try self.ledger.loadSnapshotBytes(raw);
        if (Io.Dir.cwd().readFileAlloc(self.io, events_path, gpa, .limited(256 * 1024 * 1024))) |ev| {
            defer gpa.free(ev);
            try self.insertEventLines(ev);
        } else |_| {}
        try self.writeChanges();
        try self.db.commit();
        committed = true;
        try renameMigrated(gpa, self.io, state_path);
        renameMigrated(gpa, self.io, events_path) catch {};
    }

    fn hasAnyMeta(self: *Store) !bool {
        return try self.db.scalarInt("SELECT count(*) FROM meta", .{}) > 0;
    }

    fn lookup(self: *Store, table: []const u8, id: []const u8) ?SavedRow {
        var key_buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}\x00{s}", .{ table, id }) catch return null;
        return self.saved.get(key);
    }

    fn remember(self: *Store, table: []const u8, id: []const u8, doc: []const u8, version: i64) !void {
        const owned_doc = try self.gpa.dupe(u8, doc);
        errdefer self.gpa.free(owned_doc);
        const key = try std.fmt.allocPrint(self.gpa, "{s}\x00{s}", .{ table, id });
        const gop = try self.saved.getOrPut(self.gpa, key);
        if (gop.found_existing) {
            self.gpa.free(key);
            self.gpa.free(gop.value_ptr.doc);
        }
        gop.value_ptr.* = .{ .doc = owned_doc, .version = version };
    }

    fn clearSaved(self: *Store) void {
        var it = self.saved.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            self.gpa.free(kv.value_ptr.doc);
        }
        self.saved.clearRetainingCapacity();
    }
};

fn renameMigrated(gpa: Allocator, io: Io, path: []const u8) !void {
    const dest = try std.fmt.allocPrint(gpa, "{s}.migrated", .{path});
    defer gpa.free(dest);
    try Io.Dir.cwd().rename(path, Io.Dir.cwd(), dest, io);
}

test "runtime Store persists and reloads Sans-I/O core Ledger atomically" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-store-roundtrip";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    {
        var s = try Store.init(gpa, io, tmp_dir);
        defer s.deinit();
        _ = try s.ledger.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = ".", .budget_cents = 1000 });
        const t = try s.ledger.createTicket("META", "Boot", "Boot", .bootstrap, 1, 200);
        _ = try s.ledger.openHumanGate("META", t.id, .billing_budget, "Approve");
        _ = try s.ledger.resolveHumanGate("GATE-1", true, "Approved", 500);
        try s.save();
    }
    {
        var reloaded = try Store.init(gpa, io, tmp_dir);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 1), reloaded.ledger.projects.items.len);
        try std.testing.expectEqual(@as(u64, 700), reloaded.ledger.findTicket("META-T1").?.budget_cents);
        const ev = try reloaded.recentEventsJsonArrayAlloc(gpa, 10);
        defer gpa.free(ev);
        try std.testing.expect(std.mem.indexOf(u8, ev, "human_gate.approved") != null);
        const stats = try reloaded.statsAlloc(gpa);
        defer gpa.free(stats);
        try std.testing.expect(std.mem.indexOf(u8, stats, "tickets=1") != null);
    }
}

test "Store.reload is safe before first save and picks up external updates without leaking" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-store-reload-live";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var server_store = try Store.init(gpa, io, tmp_dir);
    defer server_store.deinit();
    try server_store.reload();
    try std.testing.expectEqual(@as(usize, 0), server_store.ledger.projects.items.len);

    {
        var loop_store = try Store.init(gpa, io, tmp_dir);
        defer loop_store.deinit();
        _ = try loop_store.ledger.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });
        _ = try loop_store.ledger.createTicket("META", "Live sync", "Verify reload", .feature, 1, 100);
        try loop_store.save();
    }
    for (0..3) |_| {
        try server_store.reload();
        try std.testing.expectEqual(@as(usize, 1), server_store.ledger.projects.items.len);
        try std.testing.expect(server_store.ledger.findTicket("META-T1") != null);
    }
}

test "Store writes only rows it changed, so a stale process cannot clobber another's update" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-store-no-clobber";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    {
        var seed = try Store.init(gpa, io, tmp_dir);
        defer seed.deinit();
        _ = try seed.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
        _ = try seed.ledger.createTicket("P", "A", "A", .feature, 1, null);
        _ = try seed.ledger.createTicket("P", "B", "B", .feature, 1, null);
        try seed.save();
    }
    var loop = try Store.init(gpa, io, tmp_dir); // long-running holder of a stale copy
    defer loop.deinit();
    {
        var api = try Store.init(gpa, io, tmp_dir);
        defer api.deinit();
        api.ledger.findTicket("P-T2").?.priority = 0;
        try api.save();
    }
    loop.ledger.findTicket("P-T1").?.stage = .implementing;
    try loop.save();

    var check = try Store.init(gpa, io, tmp_dir);
    defer check.deinit();
    try std.testing.expectEqual(@import("../core/model.zig").Stage.implementing, check.ledger.findTicket("P-T1").?.stage);
    try std.testing.expectEqual(@as(u8, 0), check.ledger.findTicket("P-T2").?.priority);
}

test "Store imports a legacy ledger.state.json once and keeps it as *.migrated" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-store-migrate";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp_dir);
    {
        var l = ledger_mod.Ledger.init(gpa);
        defer l.deinit();
        _ = try l.registerProject(.{ .id = "OLD", .name = "Old", .repo_path = "." });
        _ = try l.createTicket("OLD", "Legacy", "L", .feature, 1, null);
        const json = try l.serializeJsonAlloc(gpa);
        defer gpa.free(json);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_dir ++ "/ledger.state.json", .data = json });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_dir ++ "/ledger.events.jsonl", .data = "{\"seq\":1,\"timestamp\":0,\"kind\":\"legacy.event\",\"actor\":\"a\",\"project_id\":\"OLD\",\"entity_id\":\"OLD-T1\",\"message\":\"m\"}\n" });
    }
    for (0..2) |_| {
        var s = try Store.init(gpa, io, tmp_dir);
        defer s.deinit();
        try std.testing.expect(s.ledger.findTicket("OLD-T1") != null);
        try std.testing.expectEqual(@as(u64, 2), s.ledger.next_ticket_num);
        const ev = try s.recentEventsJsonlAlloc(gpa, 10);
        defer gpa.free(ev);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ev, "legacy.event"));
    }
    try Io.Dir.cwd().access(io, tmp_dir ++ "/ledger.state.json.migrated", .{});
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, tmp_dir ++ "/ledger.state.json", .{}));
}

test "Store merges a row both processes changed and patches memory so the next save keeps it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-store-merge";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    {
        var seed = try Store.init(gpa, io, tmp_dir);
        defer seed.deinit();
        _ = try seed.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
        _ = try seed.ledger.createTicket("P", "A", "A", .feature, 1, null);
        try seed.save();
    }
    var worker = try Store.init(gpa, io, tmp_dir);
    defer worker.deinit();
    {
        var api = try Store.init(gpa, io, tmp_dir);
        defer api.deinit();
        api.ledger.findTicket("P-T1").?.human_feedback = "- @boss: use v2";
        try api.save();
    }
    worker.ledger.findTicket("P-T1").?.stage = .verifying;
    try worker.save();
    try std.testing.expectEqualStrings("- @boss: use v2", worker.ledger.findTicket("P-T1").?.human_feedback);
    worker.ledger.findTicket("P-T1").?.spent_cents = 42;
    try worker.save(); // must not revert the human's feedback

    var check = try Store.init(gpa, io, tmp_dir);
    defer check.deinit();
    const t = check.ledger.findTicket("P-T1").?;
    try std.testing.expectEqual(@import("../core/model.zig").Stage.verifying, t.stage);
    try std.testing.expectEqualStrings("- @boss: use v2", t.human_feedback);
    try std.testing.expectEqual(@as(u64, 42), t.spent_cents);
    try std.testing.expectEqual(@as(u32, 0), worker.merge_conflicts);
}

test "Store refuses to merge two different entities that got the same id, and syncCounters avoids it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-store-idcollision";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    {
        var seed = try Store.init(gpa, io, tmp_dir);
        defer seed.deinit();
        _ = try seed.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
        try seed.save();
    }
    var a = try Store.init(gpa, io, tmp_dir);
    defer a.deinit();
    var b = try Store.init(gpa, io, tmp_dir);
    defer b.deinit();
    _ = try a.ledger.createTicket("P", "From A", "A", .feature, 1, null);
    try a.save();
    _ = try b.ledger.createTicket("P", "From B", "B", .feature, 1, null);
    try std.testing.expectError(error.IdCollision, b.save());

    var c = try Store.init(gpa, io, tmp_dir);
    defer c.deinit();
    var d = try Store.init(gpa, io, tmp_dir);
    defer d.deinit();
    _ = try c.ledger.createTicket("P", "From C", "C", .feature, 1, null);
    try c.save();
    try d.syncCounters();
    const t = try d.ledger.createTicket("P", "From D", "D", .feature, 1, null);
    try std.testing.expectEqualStrings("P-T3", t.id);
    try d.save();
}
