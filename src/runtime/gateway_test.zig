const std = @import("std");
const Io = std.Io;
const store_mod = @import("store.zig");
const Gateway = @import("gateway.zig").Gateway;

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
