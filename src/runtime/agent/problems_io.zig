const std = @import("std");
const Allocator = std.mem.Allocator;
const problems = @import("../../engine/agent/problems.zig");
const store_mod = @import("../store.zig");

/// State DB kv key holding the kept reports (`[]problems.Problem` as JSON).
pub const kv_key = "agent_problems";

/// Records the problems an agent reported in `output`: a ledger event each, and the kept list the
/// notifier reads. Called with the ledger lock held.
pub fn record(store: *store_mod.Store, project_id: []const u8, ticket_id: []const u8, run_id: []const u8, output: []const u8) !void {
    var buf: [problems.max_per_run][]const u8 = undefined;
    const found = problems.parse(output, &buf);
    if (found.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    store.syncClock();
    const new = try a.alloc(problems.Problem, found.len);
    for (found, new) |text, *p| {
        try store.ledger.appendEvent("agent.problem", run_id, project_id, ticket_id, text);
        p.* = .{ .key = try problems.keyAlloc(a, project_id, text), .project_id = project_id, .ticket_id = ticket_id, .text = text, .at = store.ledger.clock_unix };
    }
    const Merger = struct {
        a: Allocator,
        new: []const problems.Problem,
        now: i64,
        pub fn merge(self: @This(), stored: ?[]const u8) ![]const u8 {
            const kept = try parseKept(self.a, stored);
            return std.json.Stringify.valueAlloc(self.a, try problems.merge(self.a, kept, self.new, self.now), .{});
        }
    };
    try store.state.update(store.gpa, kv_key, Merger{ .a = a, .new = new, .now = store.ledger.clock_unix });
}

/// The kept reports, allocated in `arena`.
pub fn load(store: *store_mod.Store, arena: Allocator) ![]const problems.Problem {
    return parseKept(arena, try store.state.getAlloc(arena, kv_key));
}

fn parseKept(arena: Allocator, stored: ?[]const u8) ![]const problems.Problem {
    const json = stored orelse return &.{};
    return std.json.parseFromSliceLeaky([]const problems.Problem, arena, json, .{ .ignore_unknown_fields = true }) catch &.{};
}

test "an agent's problem lines land in the ledger and the kept list" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-agent-problems";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var store = try store_mod.Store.init(gpa, io, dir);
    defer store.deinit();
    try record(&store, "P", "P-T1", "implement-P-T1-1", "done\nKOBO_PROBLEM: CODEX_API_KEY is rejected\n");
    try record(&store, "P", "P-T1", "review-P-T1-2", "no problems here\n");
    try record(&store, "P", "P-T1", "review-P-T1-3", "KOBO_PROBLEM: tests need docker\n");
    try record(&store, "P", "P-T2", "implement-P-T2-4", "KOBO_PROBLEM: CODEX_API_KEY is rejected\n");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const kept = try load(&store, arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), kept.len);
    try std.testing.expectEqualStrings("tests need docker", kept[0].text);
    try std.testing.expectEqualStrings("problem:P:CODEX_API_KEY is rejected", kept[1].key);
    try std.testing.expectEqualStrings("P-T2", kept[1].ticket_id);
}
