const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const db_mod = @import("db.zig");

/// Kobo's small mutable state outside the ledger, once files in the state dir: key/value JSON
/// (`gateway` profiles and routing, `self_upgrade` canary state), the agent `usage` log, and the
/// nightly `audits`. Same database as the store (tables in `schema.zig`), reached through
/// the store's side connection (`db.SideDb`, every statement under its mutex): the gateway writes
/// from pool worker threads while the store's main connection is in use, or inside a
/// transaction, on another thread.
pub const StateDb = struct {
    side: *db_mod.SideDb,
    /// When set (`kobo serve` under Kubernetes or `KOBO_LOOP_MODE=wake`), the API asks the
    /// workers for a loop cycle through `requestWake` instead of spawning one in its own process.
    wake_only: bool = false,
    /// Set by `kobo serve` inside a cluster: the namespace where the API writes agent credential
    /// secrets (`agent_credentials_io`). Null elsewhere, where that API refuses.
    agent_secrets_namespace: ?[]const u8 = null,
    /// Set with it: where the shared volume is mounted, for signing agents in (`agent/login_io`).
    agent_homes_root: ?[]const u8 = null,

    /// `kv` keys: the gateway's `GatewaySnapshot`, the self-upgrade `UpgradeState`, and a pending
    /// loop wake request (`requestWake`).
    pub const gateway_key = "gateway";
    pub const upgrade_key = "self_upgrade";
    pub const wake_key = "loop_wake";

    /// Asks the next idle loop process for a cycle now (API writes: new intake, resolved gate).
    pub fn requestWake(self: *StateDb, reason: []const u8) !void {
        limits.assert(reason.len > 0);
        try self.put(wake_key, reason);
    }

    /// True once per wake request: the first poller takes it, so one cycle answers it.
    pub fn takeWake(self: *StateDb) !bool {
        self.lock();
        defer self.unlock();
        const n = try self.side.db.run("DELETE FROM kv WHERE key = ?1", .{wake_key});
        limits.assert(n >= 0 and n <= 1);
        return n == 1;
    }

    fn lock(self: *StateDb) void {
        self.side.lock();
    }

    fn unlock(self: *StateDb) void {
        self.side.unlock();
    }

    fn nowUnix(self: *const StateDb) i64 {
        return @intCast(@divTrunc(Io.Timestamp.now(self.side.io, .real).nanoseconds, std.time.ns_per_s));
    }

    /// The JSON stored under `key`, or null. Caller frees.
    pub fn getAlloc(self: *StateDb, gpa: Allocator, key: []const u8) !?[]u8 {
        limits.assert(key.len > 0);
        self.lock();
        defer self.unlock();
        return self.getLocked(gpa, key);
    }

    fn getLocked(self: *StateDb, gpa: Allocator, key: []const u8) !?[]u8 {
        var q = try self.side.db.query(struct { v: []const u8 }, "SELECT value FROM kv WHERE key = ?1", .{key});
        defer q.deinit();
        const row = try q.next() orelse return null;
        return try gpa.dupe(u8, row.v);
    }

    pub fn put(self: *StateDb, key: []const u8, value: []const u8) !void {
        limits.assert(key.len > 0);
        self.lock();
        defer self.unlock();
        try self.putLocked(key, value);
    }

    /// Read-modify-write of one key in a write transaction, which excludes other writers in this
    /// process and in others: `merger.merge(stored)` gets the stored value (null when absent) and
    /// returns the value to store.
    pub fn update(self: *StateDb, gpa: Allocator, key: []const u8, merger: anytype) !void {
        limits.assert(key.len > 0);
        self.lock();
        defer self.unlock();
        try self.side.db.begin();
        errdefer self.side.db.rollback() catch {};
        const stored = try self.getLocked(gpa, key);
        defer if (stored) |v| gpa.free(v);
        const next = try merger.merge(stored);
        limits.assert(next.len > 0);
        try self.putLocked(key, next);
        try self.side.db.commit();
    }

    fn putLocked(self: *StateDb, key: []const u8, value: []const u8) !void {
        _ = try self.side.db.run(
            \\INSERT INTO kv(key, value, updated_at) VALUES(?1, ?2, ?3)
            \\ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
        , .{ key, value, self.nowUnix() });
    }

    /// One agent attempt (`gateway.UsageRecord` as JSON).
    pub fn appendUsage(self: *StateDb, doc: []const u8) !void {
        limits.assert(doc.len >= 2 and doc[0] == '{');
        self.lock();
        defer self.unlock();
        _ = try self.side.db.run("INSERT INTO usage(doc) VALUES(?1)", .{doc});
    }

    /// Newest `limit` usage records, oldest first, as a JSON array.
    pub fn usageTailJsonAlloc(self: *StateDb, gpa: Allocator, limit: u32) ![]u8 {
        limits.assert(limit > 0);
        self.lock();
        defer self.unlock();
        var q = try self.side.db.query(struct { doc: []const u8 }, "SELECT doc FROM (SELECT id, doc FROM usage ORDER BY id DESC LIMIT ?1) u ORDER BY id", .{limit});
        defer q.deinit();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.append(gpa, '[');
        var n: u32 = 0;
        while (try q.next()) |row| : (n += 1) {
            limits.assert(n < limit);
            if (n > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, row.doc);
        }
        try out.append(gpa, ']');
        return out.toOwnedSlice(gpa);
    }

    /// Feeds usage docs to `sink.add(doc) !bool`, newest first, until it returns false or
    /// `limit` rows were read.
    pub fn scanUsageNewestFirst(self: *StateDb, limit: u32, sink: anytype) !void {
        limits.assert(limit > 0);
        self.lock();
        defer self.unlock();
        var q = try self.side.db.query(struct { doc: []const u8 }, "SELECT doc FROM usage ORDER BY id DESC LIMIT ?1", .{limit});
        defer q.deinit();
        for (0..limit) |_| {
            const row = try q.next() orelse return;
            if (!try sink.add(row.doc)) return;
        }
    }

    /// Imports a legacy JSONL usage log in one transaction. `marker_key` records `digest` with
    /// the rows, so a rerun on the same content (crash before the file was renamed) adds nothing.
    /// Returns the rows inserted.
    pub fn importUsageJsonl(self: *StateDb, jsonl: []const u8, marker_key: []const u8, digest: []const u8) !u32 {
        self.lock();
        defer self.unlock();
        try self.side.db.begin();
        errdefer self.side.db.rollback() catch {};
        const seen = try self.side.db.scalarInt("SELECT count(*) FROM kv WHERE key = ?1 AND value = ?2", .{ marker_key, digest });
        var n: u32 = 0;
        if (seen == 0) {
            var ins = try self.side.db.prepare("INSERT INTO usage(doc) VALUES(?1)");
            defer ins.deinit();
            var lines = std.mem.splitScalar(u8, jsonl, '\n');
            while (lines.next()) |line| {
                const t = std.mem.trim(u8, line, " \r\t");
                if (t.len < 2 or t[0] != '{' or t[t.len - 1] != '}') continue;
                try ins.run(.{t});
                n += 1;
            }
            try self.putLocked(marker_key, digest);
        }
        try self.side.db.commit();
        return n;
    }

    /// Stores (or replaces) the nightly audit report numbered `seq`.
    pub fn putAudit(self: *StateDb, seq: u64, created_at: i64, markdown: []const u8) !void {
        self.lock();
        defer self.unlock();
        _ = try self.side.db.run(
            \\INSERT INTO audits(seq, created_at, markdown) VALUES(?1, ?2, ?3)
            \\ON CONFLICT(seq) DO UPDATE SET created_at = excluded.created_at, markdown = excluded.markdown
        , .{ @as(i64, @intCast(seq)), created_at, markdown });
    }

    /// When the newest audit was written (unix seconds); 0 when there is none.
    pub fn lastAuditAt(self: *StateDb) !i64 {
        self.lock();
        defer self.unlock();
        return self.side.db.scalarInt("SELECT coalesce(max(created_at), 0) FROM audits", .{});
    }
};

test "state db keeps key/value JSON, a usage tail, and audits" {
    const store_mod = @import("../store.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-state-db";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    const st = &s.state;

    try std.testing.expect(try st.getAlloc(gpa, "gateway") == null);
    try st.put("gateway", "{\"version\":1}");
    try st.put("gateway", "{\"version\":2}");
    const v = (try st.getAlloc(gpa, "gateway")).?;
    defer gpa.free(v);
    try std.testing.expectEqualStrings("{\"version\":2}", v);

    for (0..5) |i| {
        const doc = try std.fmt.allocPrint(gpa, "{{\"attempt\":{d}}}", .{i});
        defer gpa.free(doc);
        try st.appendUsage(doc);
    }
    const tail = try st.usageTailJsonAlloc(gpa, 2);
    defer gpa.free(tail);
    try std.testing.expectEqualStrings("[{\"attempt\":3},{\"attempt\":4}]", tail);

    try std.testing.expectEqual(@as(u32, 2), try st.importUsageJsonl("{\"a\":1}\n\n{\"a\":2}\n", "import:u", "h1"));
    try std.testing.expectEqual(@as(u32, 0), try st.importUsageJsonl("{\"a\":1}\n\n{\"a\":2}\n", "import:u", "h1"));

    try std.testing.expectEqual(@as(i64, 0), try st.lastAuditAt());
    try st.putAudit(7, 1000, "# audit");
    try st.putAudit(7, 2000, "# audit v2");
    try std.testing.expectEqual(@as(i64, 2000), try st.lastAuditAt());

    // Wake requests coalesce, and exactly one poller takes each.
    try std.testing.expect(!try st.takeWake());
    try st.requestWake("intake");
    try st.requestWake("gate");
    try std.testing.expect(try st.takeWake());
    try std.testing.expect(!try st.takeWake());
}
