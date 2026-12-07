const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const ledger_mod = @import("../core/ledger.zig");
const db_mod = @import("db.zig");

/// Imperative SQLite persistence shell for the pure Sans-I/O `core/ledger.Ledger`.
/// `<state_dir>/kobo.db` (WAL) holds one table per entity (`id`, JSON `doc`, generated query
/// columns), `meta` counters, and an append-only `events` table. `save` writes, in one
/// transaction, only rows this process changed since it loaded them, so a long-running loop
/// cannot clobber rows another process wrote meanwhile. A legacy `ledger.state.json` /
/// `ledger.events.jsonl` pair is imported once and renamed to `*.migrated`.
pub const Store = struct {
    gpa: Allocator,
    io: Io,
    state_dir: []u8,
    ledger: ledger_mod.Ledger,
    db: db_mod.Db,
    /// "<table>\x00<id>" -> hash of the doc as last loaded or written by this process.
    saved: std.StringHashMapUnmanaged(u64) = .empty,

    pub fn init(gpa: Allocator, io: Io, state_dir: []const u8) !Store {
        try Io.Dir.cwd().createDirPath(io, state_dir);
        const runs_dir = try std.fmt.allocPrint(gpa, "{s}/runs", .{state_dir});
        defer gpa.free(runs_dir);
        try Io.Dir.cwd().createDirPath(io, runs_dir);
        const db_path = try std.fmt.allocPrintSentinel(gpa, "{s}/kobo.db", .{state_dir}, 0);
        defer gpa.free(db_path);

        var self: Store = .{
            .gpa = gpa,
            .io = io,
            .state_dir = try gpa.dupe(u8, state_dir),
            .ledger = ledger_mod.Ledger.init(gpa),
            .db = try db_mod.Db.open(db_path),
        };
        errdefer self.deinit();
        try self.db.exec(schema_sql);
        self.syncClock();
        try self.migrateLegacyJson();
        try self.reload();
        return self;
    }

    pub fn deinit(self: *Store) void {
        self.clearSaved();
        self.saved.deinit(self.gpa);
        self.db.close();
        self.ledger.deinit();
        self.gpa.free(self.state_dir);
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
        try self.db.exec("BEGIN IMMEDIATE;");
        errdefer self.db.exec("ROLLBACK;") catch {};
        try self.flushPendingEvents();
        try self.writeChanges();
        try self.db.exec("COMMIT;");
    }

    /// Newest `limit` events, oldest first, one JSON object per line.
    pub fn recentEventsJsonlAlloc(self: *Store, gpa: Allocator, limit: u32) ![]u8 {
        return self.recentEventsJoined(gpa, limit, "", "\n", "\n");
    }

    /// Newest `limit` events, oldest first, as a JSON array.
    pub fn recentEventsJsonArrayAlloc(self: *Store, gpa: Allocator, limit: u32) ![]u8 {
        return self.recentEventsJoined(gpa, limit, "[", ",", "]");
    }

    /// Consistent online copy of the whole database (`VACUUM INTO`).
    pub fn backupTo(self: *Store, dest_path: []const u8) !void {
        var st = try self.db.prepare("VACUUM INTO ?1");
        defer st.deinit();
        try st.bindText(1, dest_path);
        _ = try st.step();
    }

    /// "projects=1 tickets=3 ... events=12" for `kobo db stats`.
    pub fn statsAlloc(self: *Store, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        inline for (entity_tables ++ .{.{ "events", "" }}) |et| {
            var st = try self.db.prepare("SELECT count(*) FROM " ++ et[0]);
            defer st.deinit();
            _ = try st.step();
            try out.print(gpa, "{s}{s}={d}", .{ if (out.items.len > 0) " " else "", et[0], st.columnInt(0) });
        }
        return out.toOwnedSlice(gpa);
    }

    fn recentEventsJoined(self: *Store, gpa: Allocator, limit: u32, open: []const u8, sep: []const u8, close: []const u8) ![]u8 {
        var st = try self.db.prepare("SELECT doc FROM (SELECT id, doc FROM events ORDER BY id DESC LIMIT ?1) ORDER BY id");
        defer st.deinit();
        try st.bindInt(1, limit);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, open);
        var n: u32 = 0;
        while (try st.step()) : (n += 1) {
            limits.assert(n < limit);
            if (n > 0) try out.appendSlice(gpa, sep);
            try out.appendSlice(gpa, st.columnText(0));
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
            var st = try self.db.prepare("SELECT key, value FROM meta");
            defer st.deinit();
            while (try st.step()) {
                rows += 1;
                try json.print(gpa, "\"{s}\":{d},", .{ st.columnText(0), st.columnInt(1) });
            }
        }
        inline for (entity_tables, 0..) |et, i| {
            var st = try self.db.prepare("SELECT id, doc FROM " ++ et[0] ++ " ORDER BY rowid");
            defer st.deinit();
            try json.print(gpa, "\"{s}\":[", .{et[0]});
            var first = true;
            while (try st.step()) {
                rows += 1;
                if (!first) try json.append(gpa, ',');
                first = false;
                const doc = st.columnText(1);
                try json.appendSlice(gpa, doc);
                try self.remember(et[0], st.columnText(0), doc);
            }
            try json.appendSlice(gpa, if (i + 1 < entity_tables.len) "]," else "]");
        }
        try json.append(gpa, '}');
        return rows;
    }

    fn writeChanges(self: *Store) !void {
        const snap = self.ledger.snapshot();
        {
            var st = try self.db.prepare("INSERT INTO meta(key, value) VALUES(?1, ?2) ON CONFLICT(key) DO UPDATE SET value = max(value, excluded.value)");
            defer st.deinit();
            inline for (counter_fields) |f| {
                try st.bindText(1, f);
                try st.bindInt(2, @intCast(@field(snap, f)));
                _ = try st.step();
                st.reset();
            }
        }
        inline for (entity_tables) |et| {
            var st = try self.db.prepare("INSERT INTO " ++ et[0] ++ "(id, doc) VALUES(?1, ?2) ON CONFLICT(id) DO UPDATE SET doc = excluded.doc");
            defer st.deinit();
            for (@field(snap, et[0])) |item| {
                const doc = try std.json.Stringify.valueAlloc(self.gpa, item, .{});
                defer self.gpa.free(doc);
                const id = @field(item, et[1]);
                if (self.unchanged(et[0], id, doc)) continue;
                try st.bindText(1, id);
                try st.bindText(2, doc);
                _ = try st.step();
                st.reset();
                try self.remember(et[0], id, doc);
            }
        }
    }

    fn flushPendingEvents(self: *Store) !void {
        if (self.ledger.pending_events.items.len == 0) return;
        const jsonl = try self.ledger.drainPendingEventsJsonlAlloc(self.gpa);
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
            try st.bindText(1, trimmed);
            _ = try st.step();
            st.reset();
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
        try self.db.exec("BEGIN IMMEDIATE;");
        var committed = false;
        defer if (!committed) self.db.exec("ROLLBACK;") catch {};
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
        try self.db.exec("COMMIT;");
        committed = true;
        try renameMigrated(gpa, self.io, state_path);
        renameMigrated(gpa, self.io, events_path) catch {};
    }

    fn hasAnyMeta(self: *Store) !bool {
        var st = try self.db.prepare("SELECT 1 FROM meta LIMIT 1");
        defer st.deinit();
        return st.step();
    }

    fn unchanged(self: *Store, table: []const u8, id: []const u8, doc: []const u8) bool {
        var key_buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}\x00{s}", .{ table, id }) catch return false;
        const prev = self.saved.get(key) orelse return false;
        return prev == std.hash.Wyhash.hash(0, doc);
    }

    fn remember(self: *Store, table: []const u8, id: []const u8, doc: []const u8) !void {
        const h = std.hash.Wyhash.hash(0, doc);
        const key = try std.fmt.allocPrint(self.gpa, "{s}\x00{s}", .{ table, id });
        const gop = try self.saved.getOrPut(self.gpa, key);
        if (gop.found_existing) self.gpa.free(key);
        gop.value_ptr.* = h;
    }

    fn clearSaved(self: *Store) void {
        var it = self.saved.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.saved.clearRetainingCapacity();
    }
};

fn renameMigrated(gpa: Allocator, io: Io, path: []const u8) !void {
    const dest = try std.fmt.allocPrint(gpa, "{s}.migrated", .{path});
    defer gpa.free(dest);
    try Io.Dir.cwd().rename(path, Io.Dir.cwd(), dest, io);
}

/// (snapshot field == table name, primary-key field)
const entity_tables = .{
    .{ "projects", "id" },
    .{ "tickets", "id" },
    .{ "research", "id" },
    .{ "knowledge", "id" },
    .{ "releases", "release_id" },
    .{ "incidents", "id" },
    .{ "gates", "id" },
};

const counter_fields = .{ "next_seq", "next_ticket_num", "next_research_num", "next_knowledge_num", "next_release_num", "next_incident_num", "next_gate_num" };

const schema_sql =
    \\CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
    \\CREATE TABLE IF NOT EXISTS projects(id TEXT PRIMARY KEY, doc TEXT NOT NULL);
    \\CREATE TABLE IF NOT EXISTS tickets(id TEXT PRIMARY KEY, doc TEXT NOT NULL,
    \\  project_id TEXT GENERATED ALWAYS AS (json_extract(doc, '$.project_id')) VIRTUAL,
    \\  stage TEXT GENERATED ALWAYS AS (json_extract(doc, '$.stage')) VIRTUAL);
    \\CREATE INDEX IF NOT EXISTS tickets_by_stage ON tickets(stage);
    \\CREATE TABLE IF NOT EXISTS research(id TEXT PRIMARY KEY, doc TEXT NOT NULL);
    \\CREATE TABLE IF NOT EXISTS knowledge(id TEXT PRIMARY KEY, doc TEXT NOT NULL);
    \\CREATE TABLE IF NOT EXISTS releases(id TEXT PRIMARY KEY, doc TEXT NOT NULL);
    \\CREATE TABLE IF NOT EXISTS incidents(id TEXT PRIMARY KEY, doc TEXT NOT NULL);
    \\CREATE TABLE IF NOT EXISTS gates(id TEXT PRIMARY KEY, doc TEXT NOT NULL,
    \\  ticket_id TEXT GENERATED ALWAYS AS (json_extract(doc, '$.ticket_id')) VIRTUAL,
    \\  status TEXT GENERATED ALWAYS AS (json_extract(doc, '$.status')) VIRTUAL);
    \\CREATE TABLE IF NOT EXISTS events(id INTEGER PRIMARY KEY AUTOINCREMENT, doc TEXT NOT NULL,
    \\  kind TEXT GENERATED ALWAYS AS (json_extract(doc, '$.kind')) VIRTUAL,
    \\  entity_id TEXT GENERATED ALWAYS AS (json_extract(doc, '$.entity_id')) VIRTUAL);
    \\CREATE INDEX IF NOT EXISTS events_by_entity ON events(entity_id);
;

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
