//! `GET /api/v1/runs/steps?run=<id>&after=<seq>`: what an agent did during a run, oldest first.
const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const steps_mod = @import("../../engine/agent/steps.zig");
const store_mod = @import("../../runtime/store.zig");

const Row = struct { seq: i64, at: i64, step: steps_mod.Step };

/// `{"steps":[{seq, at, step}]}`, at most `max_run_steps_page`; null when the query has no run.
pub fn stepsJsonAlloc(s: *store_mod.Store, gpa: Allocator, query: []const u8) !?[]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = std.Uri.percentDecodeInPlace(try arena.dupe(u8, param(query, "run")));
    if (run.len == 0) return null;
    const after = std.fmt.parseInt(u32, param(query, "after"), 10) catch 0;

    const found = try s.runs.steps(arena, run, after, limits.max_run_steps_page);
    const rows = try arena.alloc(Row, found.len);
    for (found, rows) |f, *r| r.* = .{ .seq = f.seq, .at = f.at, .step = try std.json.parseFromSliceLeaky(steps_mod.Step, arena, f.doc, .{ .ignore_unknown_fields = true }) };
    return try std.json.Stringify.valueAlloc(gpa, .{ .steps = rows }, .{});
}

fn param(query: []const u8, name: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], name)) return kv[eq + 1 ..];
    }
    return "";
}

test "a run's steps are served after a cursor" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-http-runs";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    s.runs.addStep("impl-1", 1, 10, "{\"kind\":\"tool\",\"name\":\"Bash\"}");
    s.runs.addStep("impl-1", 2, 11, "{\"kind\":\"text\",\"text\":\"done\"}");

    const body = (try stepsJsonAlloc(&s, gpa, "run=impl%2D1&after=1")).?;
    defer gpa.free(body);
    try std.testing.expectEqualStrings("{\"steps\":[{\"seq\":2,\"at\":11,\"step\":{\"kind\":\"text\",\"id\":\"\",\"name\":\"\",\"text\":\"done\",\"failed\":false,\"sub\":false}}]}", body);
    try std.testing.expect(try stepsJsonAlloc(&s, gpa, "after=1") == null);
}
