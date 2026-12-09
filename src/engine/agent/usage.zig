const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");

/// Billed cost from agent CLI output, so budgets track real spend instead of a flat per-step guess.
/// `claude -p --output-format json` prints one envelope: `{"result": "<final text>",
/// "total_cost_usd": 0.42, ...}`. Anything else (older CLI, crash before JSON) returns null and
/// the caller keeps the raw output and its estimate.
pub const Result = struct { text: []const u8, cost_cents: u64 };

const Envelope = struct { result: []const u8 = "", total_cost_usd: f64 = -1 };

/// `arena` owns `text`.
pub fn parseClaudeJson(arena: Allocator, stdout: []const u8) ?Result {
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return null;
    const env = std.json.parseFromSliceLeaky(Envelope, arena, trimmed, .{ .ignore_unknown_fields = true }) catch return null;
    if (env.total_cost_usd < 0) return null;
    const cents: u64 = @intFromFloat(@ceil(env.total_cost_usd * 100.0));
    limits.assert(cents <= 1_000_000); // $10k for one agent call means a parse bug, not a bill.
    return .{ .text = env.result, .cost_cents = cents };
}

test "claude JSON envelope yields the final text and its cost rounded up to a cent" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = parseClaudeJson(a, "{\"type\":\"result\",\"is_error\":false,\"result\":\"done\\n{\\\"x\\\":1}\",\"total_cost_usd\":0.4213}\n").?;
    try std.testing.expectEqualStrings("done\n{\"x\":1}", r.text);
    try std.testing.expectEqual(@as(u64, 43), r.cost_cents);
    try std.testing.expect(parseClaudeJson(a, "plain text output") == null);
    try std.testing.expect(parseClaudeJson(a, "{\"result\":\"no cost field\"}") == null);
    try std.testing.expect(parseClaudeJson(a, "{broken") == null);
}
