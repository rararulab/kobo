const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const metrics = @import("../engine/metrics.zig");
const spend = @import("../engine/spend.zig");
const store_mod = @import("store.zig");
const agent_connect_io = @import("agent_connect_io.zig");
const gateway_mod = @import("gateway.zig");
const housekeeping = @import("housekeeping.zig");

/// `GET /metrics`: gathers what the ledger alone does not hold (agent availability from the gateway,
/// the last loop cycle from `kv`, today's spend from `usage`) and renders `engine/metrics.zig`.
pub fn renderAlloc(s: *store_mod.Store, gpa: Allocator) ![]u8 {
    s.syncClock();
    const now = s.ledger.clock_unix;
    limits.assert(now > 0);

    var gw = try gateway_mod.Gateway.init(gpa, s.io, s.state_dir, &s.state);
    defer gw.deinit();

    var report = spend.Spend.init(gpa, now, 1);
    defer report.deinit();
    try s.state.scanUsageNewestFirst(limits.max_spend_scan_rows, &report);
    const today = try gpa.alloc(metrics.ProjectCents, report.by_day.items.len);
    defer gpa.free(today);
    for (report.by_day.items, today) |e, *o| o.* = .{ .project_id = e.project_id, .cents = e.cents };

    return metrics.renderAlloc(gpa, &s.ledger, .{
        .now = now,
        .agents = try agent_connect_io.countAvailability(gpa, &gw, now),
        .last_loop_at = try housekeeping.lastLoopCycleAt(&s.db),
        .spend_today = today,
    });
}

test "/metrics gathers agents, the last loop cycle and today's spend from the store" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-metrics-io";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    _ = try s.ledger.registerProject(.{ .id = "M", .name = "M", .repo_path = "." });
    s.syncClock();
    const now = s.ledger.clock_unix;
    {
        var gw = try gateway_mod.Gateway.init(gpa, io, dir, &s.state);
        defer gw.deinit();
        gw.findProfile("codex-impl").?.cooldown_until = now + 600;
        gw.findProfile("codex-impl").?.unavailable_reason = "quota: Resets in 10m";
        gw.findProfile("claude-impl").?.unavailable_reason = "auth: Not logged in";
        try gw.save();
    }
    try housekeeping.recordLoopCycle(&s.db, now - 30);
    try gateway_mod.appendUsageRecord(gpa, &s.state, .{
        .timestamp = now,
        .run_id = "r",
        .group = "implement",
        .profile_id = "x",
        .agent_kind = "shell",
        .model = "",
        .attempt = 1,
        .exit_code = 0,
        .passed = true,
        .rate_limited = false,
        .duration_ms = 1,
        .run_ref = "",
        .cost_cents = 77,
        .project_id = "M",
    });

    const body = try renderAlloc(&s, gpa);
    defer gpa.free(body);
    // No saved report yet: claude is logged out, and both agy profiles (unsupported) do not count.
    try std.testing.expect(std.mem.indexOf(u8, body, "factory_agents{state=\"available\"} 2\nfactory_agents{state=\"cooling\"} 1\nfactory_agents{state=\"not_connected\"} 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "factory_spend_today_cents{project=\"M\"} 77\n") != null);
    const age_at = std.mem.indexOf(u8, body, "\nfactory_loop_last_cycle_age_seconds ").? + 1;
    const age_line = body[age_at..][0..std.mem.indexOfScalar(u8, body[age_at..], '\n').?];
    const age = try std.fmt.parseInt(i64, age_line["factory_loop_last_cycle_age_seconds ".len..], 10);
    try std.testing.expect(age >= 30 and age < 90);

    // Production: secrets are unreadable, one gemini has a stale "missing" reason and one never
    // ran, codex and claude failed to log in. Nothing is connected.
    const none: agent_connect_io.ProfileReport = .{
        .id = "",
        .kind = "gemini",
        .bin = "gemini",
        .binary = true,
        .secret_name = "",
        .secret = .unknown,
        .home = "",
        .home_login = false,
        .credentials = .unknown,
        .state = .unknown,
        .unavailable_reason = "",
        .cooldown_until = 0,
    };
    var profiles = [_]agent_connect_io.ProfileReport{none} ** 4;
    for (&profiles, [_][]const u8{ "gemini-impl", "gemini-plan", "codex-impl", "claude-impl" }) |*p, id| p.id = id;
    try agent_connect_io.save(gpa, &s.state, .{ .checked_at = now, .in_cluster = true, .profiles = &profiles });
    {
        var gw = try gateway_mod.Gateway.init(gpa, io, dir, &s.state);
        defer gw.deinit();
        gw.findProfile("gemini-impl").?.unavailable_reason = "missing: agent binary not found";
        gw.findProfile("codex-impl").?.unavailable_reason = "auth: unexpected status 401 Unauthorized";
        try gw.save();
    }
    const unconnected = try renderAlloc(&s, gpa);
    defer gpa.free(unconnected);
    try std.testing.expect(std.mem.indexOf(u8, unconnected, "factory_agents{state=\"available\"} 0\nfactory_agents{state=\"cooling\"} 0\nfactory_agents{state=\"not_connected\"} 4\n") != null);
}
