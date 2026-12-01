const std = @import("std");
const lifecycle = @import("../runtime/lifecycle.zig");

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

    /// Strictly validates every explicit occurrence of `flag` (failing closed on missing,
    /// empty, flag-like, or invalid values). Returns the last valid value, or `null` if absent.
    pub fn flagStrict(
        self: ArgView,
        flag: []const u8,
        comptime validFn: fn ([]const u8) bool,
    ) error{InvalidFlagValue}!?[]const u8 {
        var resolved: ?[]const u8 = null;
        var i: usize = 0;
        while (i < self.items.len) : (i += 1) {
            if (!std.mem.eql(u8, self.items[i], flag)) continue;
            if (i + 1 >= self.items.len) return error.InvalidFlagValue;
            const val = cleanValue(self.items[i + 1]) orelse return error.InvalidFlagValue;
            if (!validFn(val)) return error.InvalidFlagValue;
            resolved = val;
            i += 1;
        }
        return resolved;
    }

    /// Resolves a CLI flag strictly (failing closed if explicitly passed with an invalid value),
    /// otherwise falls back to a validated environment variable.
    pub fn flagOrEnvStrict(
        self: ArgView,
        flag: []const u8,
        env: ?*const std.process.Environ.Map,
        env_key: []const u8,
        comptime validFn: fn ([]const u8) bool,
    ) error{InvalidFlagValue}!?[]const u8 {
        if (try self.flagStrict(flag, validFn)) |val| return val;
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

pub fn isNonEmpty(val: []const u8) bool {
    return val.len > 0;
}

/// Parses `--no-api-restart`, `--api-service`, and `--healthz-url` with fail-closed CLI validation
/// and sanitized environment-variable fallback (`KOBO_API_SERVICE`, `KOBO_API_HEALTHZ_URL`).
pub fn parseApiDaemonConfig(
    argv: ArgView,
    env: ?*const std.process.Environ.Map,
) error{InvalidFlagValue}!lifecycle.ApiDaemonConfig {
    var api_daemon: lifecycle.ApiDaemonConfig = .{ .enabled = !argv.has("--no-api-restart") };
    if (try argv.flagOrEnvStrict("--api-service", env, "KOBO_API_SERVICE", lifecycle.isValidServiceLabel)) |svc| {
        api_daemon.service_label = svc;
    }
    if (try argv.flagOrEnvStrict("--healthz-url", env, "KOBO_API_HEALTHZ_URL", lifecycle.isValidHealthzUrl)) |url| {
        api_daemon.healthz_url = url;
    }
    return api_daemon;
}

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
    const noSlash = struct {
        fn ok(v: []const u8) bool {
            return std.mem.indexOfScalar(u8, v, '/') == null;
        }
    }.ok;
    const absent = ArgView.init(&.{"--other"});
    try std.testing.expectEqualStrings("env-svc", (try absent.flagOrEnvStrict("--svc", &env, "TEST_SVC", noSlash)).?);
    try std.testing.expect((try absent.flagOrEnvStrict("--svc", &env, "TEST_BAD", noSlash)) == null);
    try std.testing.expectEqualStrings("cli-svc", (try ArgView.init(&.{ "--svc", " cli-svc " }).flagOrEnvStrict("--svc", &env, "TEST_SVC", noSlash)).?);
    try std.testing.expectEqualStrings("second-svc", (try ArgView.init(&.{ "--svc", "first-svc", "--svc", "second-svc" }).flagOrEnvStrict("--svc", &env, "TEST_SVC", noSlash)).?);
    try std.testing.expectError(error.InvalidFlagValue, ArgView.init(&.{ "--svc", "first-svc", "--svc", "bad/svc" }).flagOrEnvStrict("--svc", &env, "TEST_SVC", noSlash));
    try std.testing.expectError(error.InvalidFlagValue, ArgView.init(&.{ "--svc", "first-svc", "--svc" }).flagOrEnvStrict("--svc", &env, "TEST_SVC", noSlash));
    try std.testing.expectError(error.InvalidFlagValue, ArgView.init(&.{ "--svc", "--other" }).flagOrEnvStrict("--svc", &env, "TEST_SVC", noSlash));
    try std.testing.expectError(error.InvalidFlagValue, ArgView.init(&.{"--svc"}).flagOrEnvStrict("--svc", &env, "TEST_SVC", noSlash));
    try std.testing.expectError(error.InvalidFlagValue, ArgView.init(&.{ "--svc", "bad/svc" }).flagOrEnvStrict("--svc", &env, "TEST_SVC", noSlash));
}

test "parseApiDaemonConfig resolves CLI flags, env fallback, and fails closed on invalid CLI args" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KOBO_API_SERVICE", "com.example.env-api");
    try env.put("KOBO_API_HEALTHZ_URL", "http://127.0.0.1:9999/healthz");

    const from_env = try parseApiDaemonConfig(ArgView.init(&.{"--no-api-restart"}), &env);
    try std.testing.expect(!from_env.enabled);
    try std.testing.expectEqualStrings("com.example.env-api", from_env.service_label);
    try std.testing.expectEqualStrings("http://127.0.0.1:9999/healthz", from_env.healthz_url);

    const from_cli = try parseApiDaemonConfig(
        ArgView.init(&.{ "--api-service", "com.example.cli-api", "--healthz-url", "http://127.0.0.1:8888/healthz" }),
        &env,
    );
    try std.testing.expect(from_cli.enabled);
    try std.testing.expectEqualStrings("com.example.cli-api", from_cli.service_label);
    try std.testing.expectEqualStrings("http://127.0.0.1:8888/healthz", from_cli.healthz_url);

    try std.testing.expectError(error.InvalidFlagValue, parseApiDaemonConfig(ArgView.init(&.{ "--api-service", "bad/label" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseApiDaemonConfig(ArgView.init(&.{ "--api-service", "--no-api-restart" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseApiDaemonConfig(ArgView.init(&.{ "--healthz-url", "file:///etc/passwd" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseApiDaemonConfig(ArgView.init(&.{ "--healthz-url", "http://:8787/healthz" }), &env));
}
