const db_mod = @import("db.zig");

/// SQLite schema for `runtime/store.zig`: v1 tables plus forward-only migrations (`user_version`).
/// (snapshot field == table name, primary-key field)
pub const entity_tables = .{
    .{ "projects", "id" },
    .{ "tickets", "id" },
    .{ "research", "id" },
    .{ "knowledge", "id" },
    .{ "releases", "release_id" },
    .{ "incidents", "id" },
    .{ "gates", "id" },
};

pub const counter_fields = .{ "next_seq", "next_ticket_num", "next_research_num", "next_knowledge_num", "next_release_num", "next_incident_num", "next_gate_num" };

pub const schema_sql =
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

/// Postgres schema: the SQLite v2 schema in one step. Docs stay TEXT so stored bytes round-trip
/// exactly; `rowid` keeps insertion order for snapshots; all integers are BIGINT (store binds i64).
pub const pg_schema_sql =
    \\CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value BIGINT NOT NULL);
    \\CREATE TABLE IF NOT EXISTS projects(rowid BIGSERIAL, id TEXT PRIMARY KEY, doc TEXT NOT NULL, version BIGINT NOT NULL DEFAULT 0);
    \\CREATE TABLE IF NOT EXISTS tickets(rowid BIGSERIAL, id TEXT PRIMARY KEY, doc TEXT NOT NULL, version BIGINT NOT NULL DEFAULT 0,
    \\  project_id TEXT GENERATED ALWAYS AS (doc::jsonb->>'project_id') STORED,
    \\  stage TEXT GENERATED ALWAYS AS (doc::jsonb->>'stage') STORED);
    \\CREATE INDEX IF NOT EXISTS tickets_by_stage ON tickets(stage);
    \\CREATE TABLE IF NOT EXISTS research(rowid BIGSERIAL, id TEXT PRIMARY KEY, doc TEXT NOT NULL, version BIGINT NOT NULL DEFAULT 0);
    \\CREATE TABLE IF NOT EXISTS knowledge(rowid BIGSERIAL, id TEXT PRIMARY KEY, doc TEXT NOT NULL, version BIGINT NOT NULL DEFAULT 0);
    \\CREATE TABLE IF NOT EXISTS releases(rowid BIGSERIAL, id TEXT PRIMARY KEY, doc TEXT NOT NULL, version BIGINT NOT NULL DEFAULT 0);
    \\CREATE TABLE IF NOT EXISTS incidents(rowid BIGSERIAL, id TEXT PRIMARY KEY, doc TEXT NOT NULL, version BIGINT NOT NULL DEFAULT 0);
    \\CREATE TABLE IF NOT EXISTS gates(rowid BIGSERIAL, id TEXT PRIMARY KEY, doc TEXT NOT NULL, version BIGINT NOT NULL DEFAULT 0,
    \\  ticket_id TEXT GENERATED ALWAYS AS (doc::jsonb->>'ticket_id') STORED,
    \\  status TEXT GENERATED ALWAYS AS (doc::jsonb->>'status') STORED);
    \\CREATE TABLE IF NOT EXISTS events(id BIGSERIAL PRIMARY KEY, doc TEXT NOT NULL,
    \\  kind TEXT GENERATED ALWAYS AS (doc::jsonb->>'kind') STORED,
    \\  entity_id TEXT GENERATED ALWAYS AS (doc::jsonb->>'entity_id') STORED);
    \\CREATE INDEX IF NOT EXISTS events_by_entity ON events(entity_id);
    \\CREATE TABLE IF NOT EXISTS leases(ticket_id TEXT PRIMARY KEY, owner TEXT NOT NULL, expires_at BIGINT NOT NULL);
    \\CREATE TABLE IF NOT EXISTS intake_jobs(id BIGSERIAL PRIMARY KEY, project_id TEXT NOT NULL,
    \\  requirement TEXT NOT NULL, actor TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending',
    \\  result TEXT NOT NULL DEFAULT '', created_at BIGINT NOT NULL, updated_at BIGINT NOT NULL);
;

/// Creates the schema for either backend (Postgres under the writer lock: concurrent first starts).
pub fn ensure(db: *db_mod.Db) !void {
    if (!db.isPg()) {
        try db.exec(schema_sql);
        return migrate(db);
    }
    try db.begin();
    errdefer db.rollback() catch {};
    try db.exec(pg_schema_sql);
    try db.commit();
}

/// v2: optimistic row versions, worker leases, and planner intake jobs.
fn migrate(db: *db_mod.Db) !void {
    var st = try db.prepare("PRAGMA user_version");
    defer st.deinit();
    _ = try st.step();
    const v = st.columnInt(0);
    st.reset();
    if (v >= 2) return;
    try db.exec("BEGIN IMMEDIATE;");
    errdefer db.exec("ROLLBACK;") catch {};
    inline for (entity_tables) |et| {
        try db.exec("ALTER TABLE " ++ et[0] ++ " ADD COLUMN version INTEGER NOT NULL DEFAULT 0;");
    }
    try db.exec(
        \\CREATE TABLE leases(ticket_id TEXT PRIMARY KEY, owner TEXT NOT NULL, expires_at INTEGER NOT NULL);
        \\CREATE TABLE intake_jobs(id INTEGER PRIMARY KEY AUTOINCREMENT, project_id TEXT NOT NULL,
        \\  requirement TEXT NOT NULL, actor TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending',
        \\  result TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
        \\PRAGMA user_version = 2;
        \\COMMIT;
    );
}
