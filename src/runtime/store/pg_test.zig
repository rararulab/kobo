const std = @import("std");
const model = @import("../../core/model.zig");
const store_mod = @import("../store.zig");
const platform_ops = @import("../platform_ops.zig");
const pg_url = @import("test_config").pg_url;

// The store's concurrency contract on Postgres: optimistic merge, exclusive leases, single intake
// claim. Runs only with `zig build test -Dpg-test-url=...`; wipes that database's public schema.
test "postgres store: stale writer merges, leases exclude, intake is claimed once" {
    if (pg_url.len == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-pg-store";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    {
        var wipe = try store_mod.Store.initWith(gpa, io, dir, pg_url);
        defer wipe.deinit();
        try wipe.db.exec("DROP SCHEMA public CASCADE; CREATE SCHEMA public;");
    }
    {
        var seed = try store_mod.Store.initWith(gpa, io, dir, pg_url);
        defer seed.deinit();
        _ = try seed.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
        _ = try seed.ledger.createTicket("P", "Schema", "S", .feature, 1, null);
        try seed.save();
    }
    var loop = try store_mod.Store.initWith(gpa, io, dir, pg_url);
    defer loop.deinit();
    var api = try store_mod.Store.initWith(gpa, io, dir, pg_url);
    defer api.deinit();

    _ = try platform_ops.apply(&api, .comment, "{\"ticket_id\":\"P-T1\",\"body\":\"Use v2 routes\",\"actor\":\"boss\"}");
    loop.ledger.findTicket("P-T1").?.stage = .implementing;
    try loop.syncCounters();
    _ = try loop.ledger.createTicket("P", "Worker", "W", .feature, 2, null);
    try loop.save();

    var check = try store_mod.Store.initWith(gpa, io, dir, pg_url);
    defer check.deinit();
    const t1 = check.ledger.findTicket("P-T1").?;
    try std.testing.expectEqual(model.Stage.implementing, t1.stage);
    try std.testing.expectEqualStrings("- @boss: Use v2 routes", t1.human_feedback);
    try std.testing.expect(check.ledger.findTicket("P-T2") != null);

    // Optimistic saves and leases rely on the changed-row count.
    try std.testing.expectEqual(@as(i64, 0), try api.db.run("UPDATE intake_jobs SET actor = ?1 WHERE id = ?2", .{ "x", 999 }));
    try api.db.exec("CREATE TEMP TABLE n(v BIGINT);");
    try std.testing.expectEqual(@as(i64, 2), try api.db.run("INSERT INTO n(v) VALUES(?1), (?2)", .{ 1, @as(u32, 2) }));

    try std.testing.expect(try loop.leaseAcquire("P-T1", "host:a", 60));
    try std.testing.expect(!try api.leaseAcquire("P-T1", "host:b", 60));
    try std.testing.expect(try loop.leaseAcquire("P-T1", "host:a", 60));
    const leases = try api.leasesActiveJsonAlloc(gpa);
    defer gpa.free(leases);
    // Serialized in Zig, so the bytes match SQLite's exactly.
    try std.testing.expect(std.mem.startsWith(u8, leases, "[{\"ticket_id\":\"P-T1\",\"owner\":\"host:a\",\"expires_at\":"));

    _ = try api.intakeInsert("P", "build it", "boss");
    const job = (try loop.intakeClaim(3600)).?;
    defer job.deinit(gpa);
    try std.testing.expectEqualStrings("build it", job.requirement);
    try std.testing.expect(try api.intakeClaim(3600) == null);
    const counts = try platform_ops.requirementCountsJsonAlloc(&api, gpa);
    defer gpa.free(counts);
    try std.testing.expectEqualStrings("[{\"project_id\":\"P\",\"total\":1,\"done\":0,\"planning\":1}]", counts);
    const listed = try platform_ops.projectIntakeJsonAlloc(&api, gpa, "P");
    defer gpa.free(listed);
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"requirement\":\"build it\",\"actor\":\"boss\",\"status\":\"running\"") != null);

    try api.holdoutPut("P", "P-T1.sh", "exit 1\n");
    try loop.holdoutPut("P", "P-T1.sh", "exit 0\n");
    const hs = try check.holdoutsLoad(gpa, "P");
    defer hs.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), hs.items.len);
    try std.testing.expectEqualStrings("exit 0\n", hs.items[0].script);

    const events = try check.entityEventsJsonAlloc(gpa, "P-T1", 10);
    defer gpa.free(events);
    try std.testing.expect(events[0] == '[' and events.len > 2);

    // Runs go through the run log's own connection and are read back from another store.
    loop.runs.start("verify-P-T1-1", "zig build", 1_000);
    loop.runs.progress("verify-P-T1-1", "compiling", "");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const live = try api.runs.active(arena.allocator(), 1_010, 16);
    try std.testing.expectEqualStrings("compiling", live[0].stdout);
    try loop.runs.finish(.{ .run_id = "verify-P-T1-1", .finished_at = 1_020, .exit_code = 0, .duration_ms = 20_000, .stdout = "ok", .stderr = "" });
    const done = try api.runs.recentFinished(arena.allocator(), 5);
    try std.testing.expectEqual(@as(usize, 1), done.len);
    try std.testing.expectEqualStrings("ok", done[0].stdout);
    try std.testing.expectEqual(@as(usize, 0), (try api.runs.active(arena.allocator(), 1_030, 16)).len);
}

// The state tables (`state_db.zig`) on Postgres: upserts, the usage tail, the import marker.
test "postgres state db: key/value upsert, usage tail, audits, usage imported once" {
    if (pg_url.len == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-pg-state";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.initWith(gpa, io, dir, pg_url);
    defer s.deinit();
    try s.db.exec("DELETE FROM kv; DELETE FROM usage; DELETE FROM audits;");
    const st = &s.state;

    try st.put("gateway", "{\"version\":1}");
    try st.put("gateway", "{\"version\":2}");
    const v = (try st.getAlloc(gpa, "gateway")).?;
    defer gpa.free(v);
    try std.testing.expectEqualStrings("{\"version\":2}", v);

    try st.appendUsage("{\"n\":1}");
    try std.testing.expectEqual(@as(u32, 2), try st.importUsageJsonl("{\"n\":2}\n{\"n\":3}\n", "import:u", "d1"));
    try std.testing.expectEqual(@as(u32, 0), try st.importUsageJsonl("{\"n\":2}\n{\"n\":3}\n", "import:u", "d1"));
    const tail = try st.usageTailJsonAlloc(gpa, 2);
    defer gpa.free(tail);
    try std.testing.expectEqualStrings("[{\"n\":2},{\"n\":3}]", tail);

    try st.putAudit(4, 10, "# a");
    try st.putAudit(4, 20, "# b");
    try std.testing.expectEqual(@as(i64, 20), try st.lastAuditAt());
}

// The retention sweep's per-dialect SQL (`housekeeping.zig`) and its once-a-day claim on Postgres.
test "postgres retention sweep deletes old rows once a day" {
    if (pg_url.len == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-pg-retention";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.initWith(gpa, io, dir, pg_url);
    defer s.deinit();
    try @import("../ops/housekeeping.zig").expectSweep(&s.db);
}
