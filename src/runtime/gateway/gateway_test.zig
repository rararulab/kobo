const std = @import("std");
const Io = std.Io;
const store_mod = @import("../store.zig");
const Gateway = @import("../gateway.zig").Gateway;

test "gateway escalates an auth cooldown per repeated strike and clears strikes on success" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-gateway-strikes";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    var gw = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw.deinit();
    const a = gw.arena.allocator();
    gw.profiles.clearRetainingCapacity();
    try gw.profiles.append(gpa, .{ .id = try a.dupe(u8, "auth"), .kind = .shell, .shell_cmd = try a.dupe(u8, "echo 'Not logged in' >&2; exit 1") });
    gw.groups.clearRetainingCapacity();
    try gw.addGroup("implement", &.{"auth"});

    var cooldowns: [3]i64 = undefined;
    for (&cooldowns, 0..) |*c, i| {
        const run_id = try std.fmt.allocPrint(gpa, "gw-strike-{d}", .{i});
        defer gpa.free(run_id);
        try std.testing.expectError(error.AllAgentsUnavailable, gw.dispatch(store.runs, "implement", ".", "fix", run_id));
        const prof = gw.findProfile("auth").?;
        c.* = prof.cooldown_until - gw.nowUnix();
        prof.cooldown_until = 0; // the cooldown elapsed
    }
    try std.testing.expect(cooldowns[0] <= 3600 and cooldowns[0] > 3500);
    try std.testing.expect(cooldowns[1] > 3 * 3600 and cooldowns[2] > 11 * 3600);

    gw.findProfile("auth").?.shell_cmd = try a.dupe(u8, "true");
    var ok = try gw.dispatch(store.runs, "implement", ".", "fix", "gw-strike-ok");
    defer ok.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), gw.findProfile("auth").?.unavailable_strikes);
}

test "two gateways on one store each record a profile's cooldown and both survive" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-gateway-concurrent";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();

    var gw1 = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw1.deinit();
    const a = gw1.arena.allocator();
    gw1.profiles.clearRetainingCapacity();
    try gw1.profiles.appendSlice(gpa, &.{
        .{ .id = try a.dupe(u8, "quota"), .kind = .shell, .account_dir = try a.dupe(u8, "/acct-q"), .shell_cmd = try a.dupe(u8, "echo 'You hit your usage limit (quota). Resets in 5h' >&2; exit 1") },
        .{ .id = try a.dupe(u8, "flaky"), .kind = .shell, .account_dir = try a.dupe(u8, "/acct-f"), .shell_cmd = try a.dupe(u8, "exit 1"), .cooldown_secs = 60 },
    });
    gw1.groups.clearRetainingCapacity();
    try gw1.addGroup("q", &.{"quota"});
    try gw1.addGroup("f", &.{"flaky"});
    try gw1.save();
    // Two more workers load the same state before the first one's dispatch.
    var gw2 = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw2.deinit();
    var gw4 = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw4.deinit();

    try std.testing.expectError(error.AllAgentsUnavailable, gw1.dispatch(store.runs, "q", ".", "fix", "gw-c-1"));
    // gw4 still sees "quota" as healthy; a task failure there must not lift the quota cooldown.
    gw4.findProfile("quota").?.shell_cmd = "exit 1";
    var r4 = try gw4.dispatch(store.runs, "q", ".", "fix", "gw-c-4");
    r4.deinit(gpa);
    // gw2 records another profile's short cooldown and saves its whole (stale) snapshot last.
    var r2 = try gw2.dispatch(store.runs, "f", ".", "fix", "gw-c-2");
    r2.deinit(gpa);

    var gw3 = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw3.deinit();
    const now = gw3.nowUnix();
    const q = gw3.findProfile("quota").?;
    try std.testing.expect(q.cooldown_until > now + 4 * 3600);
    try std.testing.expect(std.mem.startsWith(u8, q.unavailable_reason, "quota: "));
    const f = gw3.findProfile("flaky").?;
    try std.testing.expect(f.cooldown_until > now and f.cooldown_until <= now + 60);
    try std.testing.expect(!gw3.groupAvailable("q"));
}

test "an old snapshot that carries health inline still loads it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-gateway-legacy";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    try store.state.put("gateway",
        \\{"version":1,"profiles":[{"id":"old","kind":"shell","cooldown_until":9999999999,"unavailable_reason":"auth: x","unavailable_strikes":2}],"groups":[{"name":"g","members":["old"]}]}
    );
    var gw = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw.deinit();
    const p = gw.findProfile("old").?;
    try std.testing.expectEqual(@as(i64, 9999999999), p.cooldown_until);
    try std.testing.expectEqualStrings("auth: x", p.unavailable_reason);
    try std.testing.expectEqual(@as(u32, 2), p.unavailable_strikes);
}
