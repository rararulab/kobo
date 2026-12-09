const std = @import("std");
const Io = std.Io;
const store_mod = @import("../store.zig");
const runParallelPool = @import("../pool.zig").runParallelPool;
const gateway_mod = @import("../gateway.zig");

test "runtime pool claims an erroring ticket once per run instead of hot-looping to max_tickets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-pool-claim-once";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    {
        // Only agent is out of quota -> every implement dispatch fails with AllAgentsUnavailable.
        var gw = try gateway_mod.Gateway.init(gpa, io, tmp_dir, &store.state);
        defer gw.deinit();
        const a = gw.arena.allocator();
        gw.profiles.clearRetainingCapacity();
        try gw.profiles.append(gpa, .{ .id = try a.dupe(u8, "dead"), .kind = .shell, .shell_cmd = try a.dupe(u8, "echo 'quota reached' >&2; exit 3") });
        gw.groups.clearRetainingCapacity();
        try gw.groups.append(gpa, .{ .name = try a.dupe(u8, "implement"), .members = try a.dupe([]const u8, &.{try a.dupe(u8, "dead")}) });
        try gw.save();
    }
    _ = try store.ledger.registerProject(.{ .id = "ONCE", .name = "Once", .repo_path = ".", .budget_cents = 5000 });
    _ = try store.ledger.createTicket("ONCE", "Task", "T", .feature, 1, 300);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const summary = try runParallelPool(&store, .{ .project_filter = "ONCE", .concurrency = 2 }, &out.writer);

    try std.testing.expectEqual(@as(usize, 1), summary.tickets_processed);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "AllAgentsUnavailable") != null);

    // Next cycle: the only agent is cooling down, so the ticket is left alone without a dispatch.
    var out2: Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    const again = try runParallelPool(&store, .{ .project_filter = "ONCE", .concurrency = 2 }, &out2.writer);
    try std.testing.expectEqual(@as(usize, 0), again.tickets_processed);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), "cooling-down agents") != null);
}
