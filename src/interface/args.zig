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

    /// Trims ASCII whitespace and rejects empty or flag-like (`-*`) values.
    pub fn cleanValue(raw: ?[]const u8) ?[]const u8 {
        const val = raw orelse return null;
        const trimmed = std.mem.trim(u8, val, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] == '-') return null;
        return trimmed;
    }

    /// Resolves a CLI flag value with fallback to an environment variable,
    /// trimming ASCII whitespace and rejecting empty or flag-like (`-*`) values.
    pub fn flagOrEnv(
        self: ArgView,
        flag: []const u8,
        env: ?*const std.process.Environ.Map,
        env_key: []const u8,
    ) ?[]const u8 {
        if (cleanValue(self.str(flag))) |val| return val;
        const map = env orelse return null;
        return cleanValue(map.get(env_key));
    }

    /// Resolves a CLI flag value with fallback to an environment variable,
    /// enforcing `validFn` on both sources.
    pub fn flagOrEnvValidated(
        self: ArgView,
        flag: []const u8,
        env: ?*const std.process.Environ.Map,
        env_key: []const u8,
        comptime validFn: fn ([]const u8) bool,
    ) ?[]const u8 {
        if (cleanValue(self.str(flag))) |val| {
            if (validFn(val)) return val;
        }
        const map = env orelse return null;
        if (cleanValue(map.get(env_key))) |val| {
            if (validFn(val)) return val;
        }
        return null;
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
    try std.testing.expect(ArgView.cleanValue("-k") == null);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TEST_SVC", "  env-svc ");
    try env.put("TEST_BAD", "--unfreeze");
    const fallback = ArgView.init(&.{ "--svc", "--other" });
    try std.testing.expectEqualStrings("env-svc", fallback.flagOrEnv("--svc", &env, "TEST_SVC").?);
    try std.testing.expect(fallback.flagOrEnv("--svc", &env, "TEST_BAD") == null);
    try std.testing.expectEqualStrings("cli-svc", ArgView.init(&.{ "--svc", " cli-svc " }).flagOrEnv("--svc", &env, "TEST_SVC").?);
    const noSlash = struct {
        fn ok(v: []const u8) bool {
            return std.mem.indexOfScalar(u8, v, '/') == null;
        }
    }.ok;
    try std.testing.expectEqualStrings("env-svc", ArgView.init(&.{ "--svc", "bad/svc" }).flagOrEnvValidated("--svc", &env, "TEST_SVC", noSlash).?);
}
