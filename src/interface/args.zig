const std = @import("std");

/// Zero-allocation declarative CLI argument reader.
/// Replaces sprawling `while (j < args.len) { if ... else if ... }` flag ladders.
pub const ArgView = struct {
    items: []const []const u8,

    pub fn init(items: []const []const u8) ArgView {
        return .{ .items = items };
    }

    pub fn has(self: ArgView, flag: []const u8) bool {
        for (self.items) |arg| {
            if (std.mem.eql(u8, arg, flag)) return true;
        }
        return false;
    }

    pub fn str(self: ArgView, flag: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i + 1 < self.items.len) : (i += 1) {
            if (std.mem.eql(u8, self.items[i], flag)) return self.items[i + 1];
        }
        return null;
    }

    pub fn strOr(self: ArgView, flag: []const u8, default: []const u8) []const u8 {
        return self.str(flag) orelse default;
    }

    /// Trims ASCII whitespace and rejects empty or flag-like (`--*`) values.
    pub fn cleanValue(raw: ?[]const u8) ?[]const u8 {
        const val = raw orelse return null;
        const trimmed = std.mem.trim(u8, val, " \t\r\n");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "--")) return null;
        return trimmed;
    }

    pub fn int(self: ArgView, comptime T: type, flag: []const u8) ?T {
        const raw = self.str(flag) orelse return null;
        return std.fmt.parseInt(T, raw, 10) catch null;
    }

    pub fn intOr(self: ArgView, comptime T: type, flag: []const u8, default: T) T {
        return self.int(T, flag) orelse default;
    }

    /// Returns the n-th positional argument (skipping `--flag` and `--flag <val>` pairs).
    pub fn positional(self: ArgView, target_index: usize, value_flags: []const []const u8) ?[]const u8 {
        var count: usize = 0;
        var i: usize = 0;
        while (i < self.items.len) : (i += 1) {
            const arg = self.items[i];
            if (std.mem.startsWith(u8, arg, "--")) {
                if (isValueFlag(arg, value_flags)) i += 1;
                continue;
            }
            if (count == target_index) return arg;
            count += 1;
        }
        return null;
    }
};

fn isValueFlag(arg: []const u8, value_flags: []const []const u8) bool {
    for (value_flags) |vf| {
        if (std.mem.eql(u8, arg, vf)) return true;
    }
    return false;
}

test "ArgView extracts flags and positionals cleanly" {
    const argv = [_][]const u8{ "META-T1", "--port", "8787", "--run", "--host", "127.0.0.1" };
    const view = ArgView.init(&argv);
    try std.testing.expect(view.has("--run"));
    try std.testing.expect(!view.has("--worktree"));
    try std.testing.expectEqual(@as(u16, 8787), view.intOr(u16, "--port", 80));
    try std.testing.expectEqualStrings("127.0.0.1", view.strOr("--host", "0.0.0.0"));
    try std.testing.expectEqualStrings("META-T1", view.positional(0, &.{ "--port", "--host" }).?);
    try std.testing.expectEqualStrings("svc", ArgView.cleanValue("  svc \n").?);
    try std.testing.expect(ArgView.cleanValue(null) == null);
    try std.testing.expect(ArgView.cleanValue("   \t ") == null);
    try std.testing.expect(ArgView.cleanValue("--no-api-restart") == null);
}
