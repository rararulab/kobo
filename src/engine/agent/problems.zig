//! 100% Sans-I/O: problems an agent reports about its task or environment while it runs unattended
//! (a missing file, a credential that does not work, a tool that fails without saying why). They
//! reach the founder as a notice (`engine/ops/notify.zig`) instead of hiding behind retries.
const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");

pub const marker = "KOBO_PROBLEM:";

/// Appended to every agent step's prompt.
pub const instruction = "\n\nIf something in your task or environment is broken or missing (a file, a credential that does not work, " ++
    "a tool that fails without saying why), report it on its own line as `" ++ marker ++ " <one line>`, above any required last line. " ++
    "Kobo records it and tells the founder. Carry on with the task if you can.";

pub const max_per_run = 3;
pub const max_text_bytes = 300;
/// Reports are kept until they are this old, at most `max_kept` of them: long enough to be sent.
pub const keep_s: i64 = 7 * 24 * 3600;
pub const max_kept = 20;

/// `key` names the problem, not the run: the same report from many runs is one notice.
pub const Problem = struct { key: []const u8, project_id: []const u8, ticket_id: []const u8, text: []const u8, at: i64 };

pub fn keyAlloc(arena: Allocator, project_id: []const u8, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "problem:{s}:{s}", .{ project_id, text });
}

/// The problem lines in `output`, first `max_per_run`, each clipped. Slices borrow `output`.
pub fn parse(output: []const u8, out: *[max_per_run][]const u8) []const []const u8 {
    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        if (n == max_per_run) break;
        const line = std.mem.trim(u8, raw, " \t\r*`");
        if (!std.mem.startsWith(u8, line, marker)) continue;
        const text = std.mem.trim(u8, line[marker.len..], " \t*`");
        if (text.len == 0) continue;
        out[n] = clip(text, max_text_bytes);
        n += 1;
    }
    limits.assert(n <= max_per_run);
    return out[0..n];
}

/// `kept` plus `new`, without reports older than `keep_s`, newest `max_kept` last. A report already
/// kept moves to the end with its newer ticket and time.
pub fn merge(arena: Allocator, kept: []const Problem, new: []const Problem, now: i64) ![]const Problem {
    var all: std.ArrayList(Problem) = .empty;
    for (kept) |p| if (now - p.at <= keep_s and !hasKey(new, p.key)) try all.append(arena, p);
    for (new, 0..) |p, i| if (!hasKey(new[i + 1 ..], p.key)) try all.append(arena, p);
    const out = all.items[all.items.len -| max_kept..];
    limits.assert(out.len <= max_kept);
    return out;
}

fn hasKey(list: []const Problem, key: []const u8) bool {
    for (list) |p| if (std.mem.eql(u8, p.key, key)) return true;
    return false;
}

/// At most `max` bytes, cut on a UTF-8 boundary.
fn clip(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

test "problem lines are found anywhere in the reply, bounded and clipped" {
    var buf: [max_per_run][]const u8 = undefined;
    const out = "working...\n**KOBO_PROBLEM: gh is not logged in**\nKOBO_PROBLEM:\nKOBO_VERDICT: APPROVE\n  `KOBO_PROBLEM: no docs/ dir`\n" ++
        "KOBO_PROBLEM: a\nKOBO_PROBLEM: b\nmentions KOBO_PROBLEM: inline\n";
    const found = parse(out, &buf);
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("gh is not logged in", found[0]);
    try std.testing.expectEqualStrings("no docs/ dir", found[1]);
    try std.testing.expectEqualStrings("a", found[2]);
    try std.testing.expectEqual(@as(usize, 0), parse("all fine\n", &buf).len);
    const long = "KOBO_PROBLEM: " ++ "坏" ** 200;
    try std.testing.expect(parse(long, &buf)[0].len <= max_text_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(parse(long, &buf)[0]));
}

test "merge drops old reports, folds repeats into one, and keeps the newest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const old: Problem = .{ .key = "old", .project_id = "P", .ticket_id = "P-T1", .text = "x", .at = 0 };
    const fresh: Problem = .{ .key = "fresh", .project_id = "P", .ticket_id = "P-T1", .text = "y", .at = keep_s };
    const again: Problem = .{ .key = "fresh", .project_id = "P", .ticket_id = "P-T2", .text = "y", .at = keep_s + 1 };
    const merged = try merge(arena.allocator(), &.{ old, fresh }, &.{ again, again }, keep_s + 1);
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqualStrings("P-T2", merged[0].ticket_id);
    var many: [max_kept + 5]Problem = undefined;
    for (&many, 0..) |*p, i| p.* = .{ .key = try std.fmt.allocPrint(arena.allocator(), "k{d}", .{i}), .project_id = "P", .ticket_id = "T", .text = "z", .at = 0 };
    try std.testing.expectEqual(@as(usize, max_kept), (try merge(arena.allocator(), &many, &.{}, 0)).len);
}
