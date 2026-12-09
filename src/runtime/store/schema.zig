const std = @import("std");
const db_mod = @import("db.zig");

/// The store's tables, declared once. Both dialects' DDL is derived at comptime from these
/// declarations (TigerBeetle's groove idea at our scale: say which fields are queryable, let comptime
/// build the columns and indexes), so SQLite and Postgres cannot drift apart.
pub const DocTable = struct {
    /// Table name, also the `LedgerSnapshot` field holding its rows.
    name: [:0]const u8,
    /// Entity field stored in the `id` column.
    key: []const u8 = "id",
    /// JSON fields exposed as generated (queryable) columns.
    columns: []const []const u8 = &.{},
    /// One indexed generated column.
    index: ?struct { column: []const u8, name: []const u8 } = null,
};

/// Ledger entities: `id`, JSON `doc`, optimistic `version`, insertion order.
pub const entity_tables = [_]DocTable{
    .{ .name = "projects" },
    .{ .name = "tickets", .columns = &.{ "project_id", "stage" }, .index = .{ .column = "stage", .name = "tickets_by_stage" } },
    .{ .name = "research" },
    .{ .name = "knowledge" },
    .{ .name = "releases", .key = "release_id" },
    .{ .name = "incidents" },
    .{ .name = "gates", .columns = &.{ "ticket_id", "status" } },
};

/// The append-only ledger log: integer `id` gives the order.
pub const events_table: DocTable = .{ .name = "events", .columns = &.{ "kind", "entity_id" }, .index = .{ .column = "entity_id", .name = "events_by_entity" } };

pub const counter_fields = .{ "next_seq", "next_ticket_num", "next_research_num", "next_knowledge_num", "next_release_num", "next_incident_num", "next_gate_num" };

const Dialect = struct {
    int: []const u8,
    serial: []const u8,
    /// `{c}`-free template prefix/suffix around the JSON field name of a generated column.
    json_pre: []const u8,
    json_post: []const u8,
    rowid: []const u8,
};

const sqlite: Dialect = .{
    .int = "INTEGER",
    .serial = "INTEGER PRIMARY KEY AUTOINCREMENT",
    .json_pre = "json_extract(doc, '$.",
    .json_post = "')) VIRTUAL",
    .rowid = "", // implicit
};

const pg: Dialect = .{
    .int = "BIGINT",
    .serial = "BIGSERIAL PRIMARY KEY",
    // Docs stay TEXT so stored bytes round-trip exactly.
    .json_pre = "doc::jsonb->>'",
    .json_post = "') STORED",
    .rowid = "rowid BIGSERIAL, ",
};

fn docTableDdl(comptime d: Dialect, comptime t: DocTable, comptime entity: bool) []const u8 {
    comptime {
        var sql: []const u8 = "CREATE TABLE IF NOT EXISTS " ++ t.name ++ "(";
        sql = sql ++ if (entity)
            d.rowid ++ "id TEXT PRIMARY KEY, doc TEXT NOT NULL, version " ++ d.int ++ " NOT NULL DEFAULT 0"
        else
            "id " ++ d.serial ++ ", doc TEXT NOT NULL";
        for (t.columns) |c| sql = sql ++ ", " ++ c ++ " TEXT GENERATED ALWAYS AS (" ++ d.json_pre ++ c ++ d.json_post;
        sql = sql ++ ");\n";
        if (t.index) |ix| sql = sql ++ "CREATE INDEX IF NOT EXISTS " ++ ix.name ++ " ON " ++ t.name ++ "(" ++ ix.column ++ ");\n";
        return sql;
    }
}

fn schemaSql(comptime d: Dialect) [:0]const u8 {
    comptime {
        var sql: []const u8 = "CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value " ++ d.int ++ " NOT NULL);\n";
        for (entity_tables) |t| sql = sql ++ docTableDdl(d, t, true);
        sql = sql ++ docTableDdl(d, events_table, false);
        sql = sql ++ "CREATE TABLE IF NOT EXISTS leases(ticket_id TEXT PRIMARY KEY, owner TEXT NOT NULL, expires_at " ++ d.int ++ " NOT NULL);\n";
        sql = sql ++ "CREATE TABLE IF NOT EXISTS intake_jobs(id " ++ d.serial ++ ", project_id TEXT NOT NULL, " ++
            "requirement TEXT NOT NULL, actor TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending', " ++
            "result TEXT NOT NULL DEFAULT '', created_at " ++ d.int ++ " NOT NULL, updated_at " ++ d.int ++ " NOT NULL);\n";
        // Subprocess runs (`run_log.zig`): finished_at = 0 while running; stdout/stderr are bounded tails.
        sql = sql ++ "CREATE TABLE IF NOT EXISTS runs(id TEXT PRIMARY KEY, command TEXT NOT NULL DEFAULT '', " ++
            "started_at " ++ d.int ++ " NOT NULL, finished_at " ++ d.int ++ " NOT NULL DEFAULT 0, exit_code " ++ d.int ++ " NOT NULL DEFAULT 0, " ++
            "duration_ms " ++ d.int ++ " NOT NULL DEFAULT 0, stdout TEXT NOT NULL DEFAULT '', stderr TEXT NOT NULL DEFAULT '', node TEXT NOT NULL DEFAULT '');\n";
        sql = sql ++ "CREATE INDEX IF NOT EXISTS runs_by_started ON runs(started_at);\n";
        // What an agent did during a run, one readable step per row (`engine/agent/steps.zig`).
        sql = sql ++ "CREATE TABLE IF NOT EXISTS run_steps(run_id TEXT NOT NULL, seq " ++ d.int ++ " NOT NULL, " ++
            "at " ++ d.int ++ " NOT NULL, doc TEXT NOT NULL, PRIMARY KEY(run_id, seq));\n";
        sql = sql ++ "CREATE INDEX IF NOT EXISTS run_steps_by_at ON run_steps(at);\n";
        sql = sql ++ "CREATE TABLE IF NOT EXISTS holdouts(project_id TEXT NOT NULL, name TEXT NOT NULL, script TEXT NOT NULL, " ++
            "created_at " ++ d.int ++ " NOT NULL, PRIMARY KEY(project_id, name));\n";
        // Small state that used to be files in the state dir (`state_db.zig`).
        sql = sql ++ "CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at " ++ d.int ++ " NOT NULL);\n";
        sql = sql ++ "CREATE TABLE IF NOT EXISTS usage(id " ++ d.serial ++ ", doc TEXT NOT NULL);\n";
        sql = sql ++ "CREATE TABLE IF NOT EXISTS audits(seq " ++ d.int ++ " PRIMARY KEY, created_at " ++ d.int ++ " NOT NULL, markdown TEXT NOT NULL);\n";
        return std.fmt.comptimePrint("{s}", .{sql});
    }
}

pub const sqlite_schema_sql = schemaSql(sqlite);
pub const pg_schema_sql = schemaSql(pg);

/// Creates the schema for either backend (under the writer lock: concurrent first starts).
pub fn ensure(db: *db_mod.Db) !void {
    try db.begin();
    errdefer db.rollback() catch {};
    if (db.isPg()) {
        try db.exec(pg_schema_sql);
    } else {
        try upgradeV1(db);
        try db.exec(sqlite_schema_sql);
        try db.exec("PRAGMA user_version = 2;");
    }
    try db.commit();
}

/// A v1 SQLite file (before row versions, leases and intake jobs) gains `version` columns; the
/// new tables then come from the schema itself.
fn upgradeV1(db: *db_mod.Db) !void {
    if (try db.scalarInt("PRAGMA user_version", .{}) >= 2) return;
    const v1 = try db.scalarInt("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'projects'", .{});
    if (v1 == 0) return;
    inline for (entity_tables) |t| {
        try db.exec("ALTER TABLE " ++ t.name ++ " ADD COLUMN version INTEGER NOT NULL DEFAULT 0;");
    }
}

test "both dialects come from one declaration" {
    try std.testing.expect(std.mem.indexOf(u8, sqlite_schema_sql, "stage TEXT GENERATED ALWAYS AS (json_extract(doc, '$.stage')) VIRTUAL") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg_schema_sql, "stage TEXT GENERATED ALWAYS AS (doc::jsonb->>'stage') STORED") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg_schema_sql, "CREATE TABLE IF NOT EXISTS releases(rowid BIGSERIAL, id TEXT PRIMARY KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, sqlite_schema_sql, "events(id INTEGER PRIMARY KEY AUTOINCREMENT, doc TEXT NOT NULL") != null);
    inline for (.{ sqlite_schema_sql, pg_schema_sql }) |sql| {
        try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, sql, "CREATE INDEX"));
        try std.testing.expectEqual(@as(usize, entity_tables.len + 10), std.mem.count(u8, sql, "CREATE TABLE"));
    }
}

test "a v1 sqlite file is upgraded in place" {
    const io = std.testing.io;
    const dir = ".factory/test-schema-v1";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    var db = try db_mod.Db.open(dir ++ "/k.db");
    defer db.close();
    // The v1 schema: no version column, no leases/intake_jobs.
    inline for (entity_tables) |t| {
        if (comptime !std.mem.eql(u8, t.name, "tickets")) try db.exec("CREATE TABLE " ++ t.name ++ "(id TEXT PRIMARY KEY, doc TEXT NOT NULL);");
    }
    try db.exec("CREATE TABLE tickets(id TEXT PRIMARY KEY, doc TEXT NOT NULL, project_id TEXT GENERATED ALWAYS AS (json_extract(doc, '$.project_id')) VIRTUAL, stage TEXT GENERATED ALWAYS AS (json_extract(doc, '$.stage')) VIRTUAL);");
    _ = try db.run("INSERT INTO tickets(id, doc) VALUES(?1, ?2)", .{ "T1", "{\"stage\":\"intake\"}" });
    try ensure(&db);
    try ensure(&db); // idempotent
    try std.testing.expectEqual(@as(i64, 0), try db.scalarInt("SELECT version FROM tickets WHERE stage = ?1", .{"intake"}));
    try std.testing.expectEqual(@as(i64, 2), try db.scalarInt("PRAGMA user_version", .{}));
}
