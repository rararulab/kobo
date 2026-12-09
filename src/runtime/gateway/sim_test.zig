const std = @import("std");
const Io = std.Io;
const model = @import("../../core/model.zig");
const store_mod = @import("../store.zig");
const driver = @import("../driver.zig");
const gateway_mod = @import("../gateway.zig");
const agent_health = @import("../../engine/agent/health.zig");

// A ticket through implement and review with no `--*-cmd` overrides: every agent step goes through
// the gateway, whose profiles are shell-kind fakes (rate-limited, timed-out, approving). The
// runner's real wall-clock kill is tested in `runner.zig`; here a profile reproduces its outcome
// (exit 124, "exceeded ...s wall-clock limit") so the gateway and blueprint see a timeout.

const rate_limited = "echo 'Error: HTTP 429 RESOURCE_EXHAUSTED' >&2; exit 1";
const timed_out = "echo 'killed /bin/sh: exceeded 2700s wall-clock limit' >&2; exit 124";
const approve = "echo 'Looks right.'; echo 'KOBO_VERDICT: APPROVE'";

const Fake = struct { id: []const u8, account: []const u8, cmd: []const u8 };
const Group = struct { name: []const u8, members: []const []const u8 };

/// Replaces the persisted gateway config, as `kobo gateway` would; a profile keeps its health
/// (cooldown, unavailable reason) when it stays.
fn configure(store: *store_mod.Store, fakes: []const Fake, groups: []const Group) !void {
    const gpa = std.testing.allocator;
    var gw = try gateway_mod.Gateway.init(gpa, store.io, store.state_dir, &store.state);
    defer gw.deinit();
    const a = gw.arena.allocator();
    var kept: std.ArrayList(gateway_mod.AgentProfile) = .empty;
    defer kept.deinit(gpa);
    for (fakes) |f| {
        var p: gateway_mod.AgentProfile = .{ .id = try a.dupe(u8, f.id), .kind = .shell, .account_dir = try a.dupe(u8, f.account), .shell_cmd = try a.dupe(u8, f.cmd) };
        if (gw.findProfile(f.id)) |old| {
            p.cooldown_until = old.cooldown_until;
            p.unavailable_reason = old.unavailable_reason;
            p.unavailable_strikes = old.unavailable_strikes;
        }
        try kept.append(gpa, p);
    }
    gw.profiles.clearRetainingCapacity();
    try gw.profiles.appendSlice(gpa, kept.items);
    gw.groups.clearRetainingCapacity();
    for (groups) |g| try gw.addGroup(g.name, g.members);
    try gw.save();
}

fn profile(store: *store_mod.Store, id: []const u8) !struct { cooling_for: i64, reason_prefix: []const u8 } {
    var gw = try gateway_mod.Gateway.init(std.testing.allocator, store.io, store.state_dir, &store.state);
    defer gw.deinit();
    const p = gw.findProfile(id).?;
    const reason = p.unavailable_reason;
    const prefix = if (std.mem.indexOfScalar(u8, reason, ':')) |i| reason[0..i] else reason;
    // `reason` lives in the gateway's arena, freed on return: hand back a static string.
    const kind = std.meta.stringToEnum(agent_health.FailureKind, prefix);
    return .{ .cooling_for = p.cooldown_until - gw.nowUnix(), .reason_prefix = if (kind) |k| @tagName(k) else if (prefix.len == 0) "" else "?" };
}

test "simulation: implement and review through the gateway with rate limits, timeouts and an approval" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp = ".factory/test-gateway-sim";
    Io.Dir.cwd().deleteTree(io, tmp) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp ++ "/repo");
    var store = try store_mod.Store.init(gpa, io, tmp ++ "/state");
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "SIM", .name = "sim", .repo_path = tmp ++ "/repo", .verify_cmd = "true", .holdout_cmd = "true" });
    const hooks: driver.StepHooks = .{ .candidate_sha_override = "sha-sim" };

    try configure(&store, &.{
        .{ .id = "impl-429", .account = "/acct-a", .cmd = rate_limited },
        .{ .id = "impl-ok", .account = "/acct-b", .cmd = "echo implemented" },
        .{ .id = "rev-slow", .account = "/acct-c", .cmd = timed_out },
        .{ .id = "rev-ok", .account = "/acct-d", .cmd = approve },
    }, &.{
        .{ .name = "implement", .members = &.{ "impl-429", "impl-ok" } },
        .{ .name = "review", .members = &.{ "rev-slow", "rev-ok" } },
    });

    // 1. A 429 from the first implement profile cools its account and fails over; the ticket
    //    advances without spending a retry.
    const t1 = (try store.ledger.createTicket("SIM", "Ship", "S", .feature, 1, 1000)).id;
    _ = try driver.tickTicket(&store, t1, hooks); // queued -> implementing
    const impl = try driver.tickTicket(&store, t1, hooks);
    try std.testing.expectEqual(model.Stage.verifying, impl.new_stage);
    try std.testing.expectEqual(@as(u32, 0), store.ledger.findTicket(t1).?.verify_retries);
    const cooled = try profile(&store, "impl-429");
    try std.testing.expectEqualStrings("quota", cooled.reason_prefix);
    try std.testing.expect(cooled.cooling_for > 500);
    const usage = try store.state.usageTailJsonAlloc(gpa, 10);
    defer gpa.free(usage);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, usage, "\"rate_limited\":true"));

    // 2. A timed-out reviewer is a task failure (short cooldown, no unavailable reason); the next
    //    reviewer's `KOBO_VERDICT: APPROVE` moves the ticket on.
    _ = try driver.tickTicket(&store, t1, hooks); // verify
    const rev = try driver.tickTicket(&store, t1, hooks);
    try std.testing.expectEqual(model.Stage.holdout, rev.new_stage);
    try std.testing.expectEqualStrings("sha-sim", store.ledger.findTicket(t1).?.reviewed_sha);
    const slow = try profile(&store, "rev-slow");
    try std.testing.expectEqualStrings("", slow.reason_prefix);
    try std.testing.expect(slow.cooling_for > 0 and slow.cooling_for <= 120);

    // 3. Every implement agent rate-limited: the step errors out and the ticket is untouched (same
    //    stage, no retry spent); the next cycle skips the cooling account without running it.
    try configure(&store, &.{
        .{ .id = "impl-429b", .account = "/acct-e", .cmd = rate_limited },
        .{ .id = "impl-ok", .account = "/acct-b", .cmd = "echo implemented" },
        .{ .id = "rev-timeout", .account = "/acct-f", .cmd = timed_out },
    }, &.{
        .{ .name = "implement", .members = &.{"impl-429b"} },
        .{ .name = "review", .members = &.{"rev-timeout"} },
    });
    const t2 = (try store.ledger.createTicket("SIM", "Fix", "F", .feature, 1, 1000)).id;
    _ = try driver.tickTicket(&store, t2, hooks); // queued -> implementing
    for (0..2) |_| {
        try std.testing.expectError(error.AllAgentsUnavailable, driver.tickTicket(&store, t2, hooks));
        const t = store.ledger.findTicket(t2).?;
        try std.testing.expectEqual(model.Stage.implementing, t.stage);
        try std.testing.expectEqual(@as(u32, 0), t.verify_retries);
    }
    const after = try store.state.usageTailJsonAlloc(gpa, 20);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, after, "\"profile_id\":\"impl-429b\"")); // ran once, then skipped

    // 4. Every reviewer times out: the review is rejected (a failed reviewer approves nothing) and
    //    the ticket goes back to implementation.
    try configure(&store, &.{
        .{ .id = "impl-ok", .account = "/acct-b", .cmd = "echo implemented" },
        .{ .id = "rev-timeout", .account = "/acct-f", .cmd = timed_out },
    }, &.{
        .{ .name = "implement", .members = &.{"impl-ok"} },
        .{ .name = "review", .members = &.{"rev-timeout"} },
    });
    _ = try driver.tickTicket(&store, t2, hooks); // implement
    _ = try driver.tickTicket(&store, t2, hooks); // verify
    const rejected = try driver.tickTicket(&store, t2, hooks);
    try std.testing.expectEqual(model.Stage.implementing, rejected.new_stage);
    try std.testing.expect(std.mem.indexOf(u8, store.ledger.findTicket(t2).?.last_error, "reviewer process failed") != null);

    // 5. Every implementer times out: unlike a rate limit, that is the ticket's failure and spends a retry.
    try configure(&store, &.{.{ .id = "impl-timeout", .account = "/acct-g", .cmd = timed_out }}, &.{
        .{ .name = "implement", .members = &.{"impl-timeout"} },
    });
    const failed = try driver.tickTicket(&store, t2, hooks);
    try std.testing.expectEqual(model.Stage.implementing, failed.new_stage);
    try std.testing.expectEqual(@as(u32, 1), store.ledger.findTicket(t2).?.verify_retries);
    try std.testing.expect(std.mem.startsWith(u8, store.ledger.findTicket(t2).?.last_error, "Implementer failed (exit=124)"));
}
