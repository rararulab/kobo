const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");

/// Billed cost from agent CLI output, so budgets track real spend instead of a flat per-step guess.
/// `claude -p --output-format json` prints one envelope: `{"result": "<final text>",
/// "total_cost_usd": 0.42, ...}`. Anything else (older CLI, crash before JSON) returns null and
/// the caller keeps the raw output and its estimate.
pub const Result = struct { text: []const u8, cost_cents: u64, session: ?SessionId };

/// A UUID: names the conversation, so a later run can continue exactly that one.
pub const SessionId = [36]u8;

pub fn parseSessionId(text: []const u8) ?SessionId {
    if (text.len != 36) return null;
    for (text) |ch| if (!std.ascii.isHex(ch) and ch != '-') return null;
    return if (text[0] == '-') null else text[0..36].*;
}

const Envelope = struct { result: []const u8 = "", total_cost_usd: f64 = -1, session_id: []const u8 = "" };

/// `arena` owns `text`.
pub fn parseClaudeJson(arena: Allocator, stdout: []const u8) ?Result {
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return null;
    const env = std.json.parseFromSliceLeaky(Envelope, arena, trimmed, .{ .ignore_unknown_fields = true }) catch return null;
    // The CLI's own output: a cost past $10k (or `1e400`) is not a bill, so no usage is read.
    if (!(env.total_cost_usd >= 0 and env.total_cost_usd <= 10_000)) return null;
    const cents: u64 = @intFromFloat(@ceil(env.total_cost_usd * 100.0));
    return .{ .text = env.result, .cost_cents = cents, .session = parseSessionId(env.session_id) };
}

test "claude JSON envelope yields the final text and its cost rounded up to a cent" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = parseClaudeJson(a, "{\"type\":\"result\",\"is_error\":false,\"result\":\"done\\n{\\\"x\\\":1}\",\"total_cost_usd\":0.4213}\n").?;
    try std.testing.expectEqualStrings("done\n{\"x\":1}", r.text);
    try std.testing.expectEqual(@as(u64, 43), r.cost_cents);
    try std.testing.expect(r.session == null);
    const id = "7d943f4f-3ff2-4a0b-b675-845be8568ff1";
    try std.testing.expectEqualStrings(id, &parseClaudeJson(a, "{\"session_id\":\"" ++ id ++ "\",\"total_cost_usd\":0}").?.session.?);
    for ([_][]const u8{ "", "../../etc/passwd", "--dangerously-skip-permissions-please", "-" ** 36 }) |bad| try std.testing.expect(parseSessionId(bad) == null);
    try std.testing.expect(parseClaudeJson(a, "plain text output") == null);
    try std.testing.expect(parseClaudeJson(a, "{\"result\":\"no cost field\"}") == null);
    try std.testing.expect(parseClaudeJson(a, "{broken") == null);
    try std.testing.expect(parseClaudeJson(a, "{\"total_cost_usd\":1e400}") == null);
}
