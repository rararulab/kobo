//! Cutting text to a byte budget without splitting a character. Text that is no longer valid
//! UTF-8 is written by `std.json.Stringify` as an array of numbers, not a string.
const std = @import("std");
const limits = @import("limits.zig");

fn isContinuation(byte: u8) bool {
    return (byte & 0b1100_0000) == 0b1000_0000;
}

/// The longest start of `s` within `max` bytes that ends between characters.
pub fn head(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and isContinuation(s[end])) end -= 1;
    limits.assert(end <= max);
    return s[0..end];
}

/// The longest end of `s` within `max` bytes that starts on a character.
pub fn tail(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var start = s.len - max;
    while (start < s.len and isContinuation(s[start])) start += 1;
    limits.assert(s.len - start <= max);
    return s[start..];
}

test "cuts land between characters" {
    try std.testing.expectEqualStrings("支", head("支付", 4));
    try std.testing.expectEqualStrings("付", tail("支付", 4));
    try std.testing.expectEqualStrings("ab", head("ab", 4));
    try std.testing.expectEqualStrings("", head("支", 2));
    try std.testing.expect(std.unicode.utf8ValidateSlice(tail("x" ++ "中" ** 1200, 3000)));
}
