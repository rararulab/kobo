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

pub const SelfUpgradeMode = enum { status, run, unfreeze };

pub const SelfUpgradeArgs = struct {
    mode: SelfUpgradeMode = .status,
    canary_cmd: []const u8 = "./holdout/verify.sh",
    api_daemon: lifecycle.ApiDaemonConfig = .{},
};

const SelfUpgradeFlag = enum {
    run,
    unfreeze,
    no_api_restart,
    api_service,
    healthz_url,
    canary_cmd,
};

const self_upgrade_flag_map = std.StaticStringMap(SelfUpgradeFlag).initComptime(.{
    .{ "--run", .run },
    .{ "--unfreeze", .unfreeze },
    .{ "--no-api-restart", .no_api_restart },
    .{ "--api-service", .api_service },
    .{ "--healthz-url", .healthz_url },
    .{ "--canary-cmd", .canary_cmd },
});

fn nextValidatedValue(
    items: []const []const u8,
    idx: *usize,
    comptime validFn: fn ([]const u8) bool,
) error{InvalidFlagValue}![]const u8 {
    if (idx.* + 1 >= items.len) return error.InvalidFlagValue;
    const val = ArgView.cleanValue(items[idx.* + 1]) orelse return error.InvalidFlagValue;
    if (!validFn(val)) return error.InvalidFlagValue;
    idx.* += 1;
    return val;
}

fn envValidatedValueStrict(
    env: ?*const std.process.Environ.Map,
    env_key: []const u8,
    comptime validFn: fn ([]const u8) bool,
) error{InvalidFlagValue}!?[]const u8 {
    const map = env orelse return null;
    const raw = map.get(env_key) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed[0] == '-' or !validFn(trimmed)) return error.InvalidFlagValue;
    return trimmed;
}

fn resolveApiDaemonConfig(
    enabled: bool,
    cli_service: ?[]const u8,
    cli_healthz: ?[]const u8,
    env: ?*const std.process.Environ.Map,
) error{InvalidFlagValue}!lifecycle.ApiDaemonConfig {
    var api_daemon: lifecycle.ApiDaemonConfig = .{ .enabled = enabled };
    if (cli_service) |svc| {
        api_daemon.service_label = svc;
    } else {
        if (enabled) {
            if (try envValidatedValueStrict(env, "KOBO_API_SERVICE", lifecycle.isValidServiceLabel)) |svc| {
                api_daemon.service_label = svc;
            }
        }
    }
    if (cli_healthz) |url| {
        api_daemon.healthz_url = url;
    } else {
        if (enabled) {
            if (try envValidatedValueStrict(env, "KOBO_API_HEALTHZ_URL", lifecycle.isValidHealthzUrl)) |url| {
                api_daemon.healthz_url = url;
            }
        }
    }
    return api_daemon;
}

/// Strictly parses `kobo self-upgrade` arguments token-by-token, failing closed on unknown
/// flags, missing/invalid values, conflicting `--run`/`--unfreeze`, or run-only options
/// passed without `--run`.
pub fn parseSelfUpgradeArgs(
    argv: ArgView,
    env: ?*const std.process.Environ.Map,
) error{InvalidFlagValue}!SelfUpgradeArgs {
    var has_run = false;
    var has_unfreeze = false;
    var has_run_opts = false;
    var no_api_restart = false;
    var cli_service: ?[]const u8 = null;
    var cli_healthz: ?[]const u8 = null;
    var canary_cmd: []const u8 = "./holdout/verify.sh";

    var i: usize = 0;
    while (i < argv.items.len) : (i += 1) {
        const flag = self_upgrade_flag_map.get(argv.items[i]) orelse return error.InvalidFlagValue;
        switch (flag) {
            .run => has_run = true,
            .unfreeze => has_unfreeze = true,
            .no_api_restart => {
                no_api_restart = true;
                has_run_opts = true;
            },
            .api_service => {
                cli_service = try nextValidatedValue(argv.items, &i, lifecycle.isValidServiceLabel);
                has_run_opts = true;
            },
            .healthz_url => {
                cli_healthz = try nextValidatedValue(argv.items, &i, lifecycle.isValidHealthzUrl);
                has_run_opts = true;
            },
            .canary_cmd => {
                canary_cmd = try nextValidatedValue(argv.items, &i, isNonEmpty);
                has_run_opts = true;
            },
        }
    }

    if (has_run and has_unfreeze) return error.InvalidFlagValue;
    if (!has_run and has_run_opts) return error.InvalidFlagValue;
    if (has_unfreeze) return .{ .mode = .unfreeze };
    if (!has_run) return .{ .mode = .status };

    return .{
        .mode = .run,
        .canary_cmd = canary_cmd,
        .api_daemon = try resolveApiDaemonConfig(!no_api_restart, cli_service, cli_healthz, env),
    };
}

pub const LoopSelfUpgradeArgs = struct {
    enabled: bool = false,
    api_daemon: lifecycle.ApiDaemonConfig = .{},
};

const LoopApiToken = enum {
    self_upgrade,
    no_api_restart,
    api_service,
    healthz_url,
    other_bool_flag,
    other_value_flag,
};

const loop_api_token_map = std.StaticStringMap(LoopApiToken).initComptime(.{
    .{ "--self-upgrade", .self_upgrade },
    .{ "--no-api-restart", .no_api_restart },
    .{ "--api-service", .api_service },
    .{ "--healthz-url", .healthz_url },
    .{ "--once", .other_bool_flag },
    .{ "--ci-sync", .other_bool_flag },
    .{ "--issue-sync", .other_bool_flag },
    .{ "--audit", .other_bool_flag },
    .{ "--propose", .other_bool_flag },
    .{ "--worktree", .other_bool_flag },
    .{ "--project", .other_value_flag },
    .{ "--max-cycles", .other_value_flag },
    .{ "--max-steps", .other_value_flag },
    .{ "--concurrency", .other_value_flag },
    .{ "--sandbox", .other_value_flag },
    .{ "--ssh-host", .other_value_flag },
    .{ "--ssh-dir", .other_value_flag },
    .{ "--impl-cmd", .other_value_flag },
    .{ "--verify-cmd", .other_value_flag },
    .{ "--review-cmd", .other_value_flag },
    .{ "--holdout-cmd", .other_value_flag },
    .{ "--research-cmd", .other_value_flag },
    .{ "--release-cmd", .other_value_flag },
    .{ "--repo", .other_value_flag },
    .{ "--label", .other_value_flag },
});

/// Strictly parses `kobo loop` self-upgrade and API daemon flags token-by-token, skipping payload
/// values of known loop value flags and failing closed on unknown, dangling, malformed, or
/// orphaned API options.
pub fn parseLoopSelfUpgradeArgs(
    argv: ArgView,
    env: ?*const std.process.Environ.Map,
) error{InvalidFlagValue}!LoopSelfUpgradeArgs {
    var has_self_upgrade = false;
    var has_api_opts = false;
    var no_api_restart = false;
    var cli_service: ?[]const u8 = null;
    var cli_healthz: ?[]const u8 = null;

    var i: usize = 0;
    while (i < argv.items.len) : (i += 1) {
        const tok = loop_api_token_map.get(argv.items[i]) orelse return error.InvalidFlagValue;
        switch (tok) {
            .self_upgrade => has_self_upgrade = true,
            .no_api_restart => {
                no_api_restart = true;
                has_api_opts = true;
            },
            .api_service => {
                cli_service = try nextValidatedValue(argv.items, &i, lifecycle.isValidServiceLabel);
                has_api_opts = true;
            },
            .healthz_url => {
                cli_healthz = try nextValidatedValue(argv.items, &i, lifecycle.isValidHealthzUrl);
                has_api_opts = true;
            },
            .other_bool_flag => {},
            .other_value_flag => {
                if (i + 1 >= argv.items.len) return error.InvalidFlagValue;
                i += 1;
            },
        }
    }

    if (!has_self_upgrade and has_api_opts) return error.InvalidFlagValue;
    if (!has_self_upgrade) return .{ .enabled = false };

    return .{
        .enabled = true,
        .api_daemon = try resolveApiDaemonConfig(!no_api_restart, cli_service, cli_healthz, env),
    };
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
}

test "parseLoopSelfUpgradeArgs skips other flag payloads, resolves env fallback, and fails closed" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KOBO_API_SERVICE", "com.example.env-api");
    try env.put("KOBO_API_HEALTHZ_URL", "http://127.0.0.1:9999/healthz");

    const disabled = try parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--ci-sync", "--issue-sync", "--audit", "--propose", "--worktree", "--project", "--self-upgrade" }), &env);
    try std.testing.expect(!disabled.enabled);

    const from_env = try parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--self-upgrade" }), &env);
    try std.testing.expect(from_env.enabled);
    try std.testing.expect(from_env.api_daemon.enabled);
    try std.testing.expectEqualStrings("com.example.env-api", from_env.api_daemon.service_label);
    try std.testing.expectEqualStrings("http://127.0.0.1:9999/healthz", from_env.api_daemon.healthz_url);

    const no_restart = try parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--self-upgrade", "--no-api-restart" }), &env);
    try std.testing.expect(no_restart.enabled);
    try std.testing.expect(!no_restart.api_daemon.enabled);

    // Payload values of unrelated loop value flags must never toggle or break API daemon parsing.
    const skip_payloads = try parseLoopSelfUpgradeArgs(
        ArgView.init(&.{ "--once", "--self-upgrade", "--impl-cmd", "--no-api-restart", "--verify-cmd", "--api-service" }),
        &env,
    );
    try std.testing.expect(skip_payloads.enabled);
    try std.testing.expect(skip_payloads.api_daemon.enabled);
    try std.testing.expectEqualStrings("com.example.env-api", skip_payloads.api_daemon.service_label);

    const from_cli = try parseLoopSelfUpgradeArgs(
        ArgView.init(&.{ "--self-upgrade", "--api-service", "com.example.cli-api", "--healthz-url", "http://127.0.0.1:8888/healthz" }),
        &env,
    );
    try std.testing.expect(from_cli.enabled);
    try std.testing.expect(from_cli.api_daemon.enabled);
    try std.testing.expectEqualStrings("com.example.cli-api", from_cli.api_daemon.service_label);
    try std.testing.expectEqualStrings("http://127.0.0.1:8888/healthz", from_cli.api_daemon.healthz_url);

    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--no-api-restart" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--api-service", "bad/label" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--api-service", "--self-upgrade" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--self-upgrade", "--api-service", "bad/label" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--self-upgrade", "--api-service", "--no-api-restart" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--self-upgrade", "--healthz-url", "file:///etc/passwd" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--self-upgrade", "--healthz-url", "http://:8787/healthz" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--self-upgrade", "--no-api-restar" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--self-upgrade", "--api-servce", "com.example.api" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--project" }), &env));
}

test "parseSelfUpgradeArgs enforces strict token-by-token validation and rejects malformed flags" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KOBO_API_SERVICE", "com.example.env-api");
    try env.put("KOBO_API_HEALTHZ_URL", "http://127.0.0.1:9999/healthz");

    const status = try parseSelfUpgradeArgs(ArgView.init(&.{}), &env);
    try std.testing.expectEqual(SelfUpgradeMode.status, status.mode);

    const unfreeze = try parseSelfUpgradeArgs(ArgView.init(&.{"--unfreeze"}), &env);
    try std.testing.expectEqual(SelfUpgradeMode.unfreeze, unfreeze.mode);

    const run_env = try parseSelfUpgradeArgs(ArgView.init(&.{"--run"}), &env);
    try std.testing.expectEqual(SelfUpgradeMode.run, run_env.mode);
    try std.testing.expect(run_env.api_daemon.enabled);
    try std.testing.expectEqualStrings("com.example.env-api", run_env.api_daemon.service_label);
    try std.testing.expectEqualStrings("http://127.0.0.1:9999/healthz", run_env.api_daemon.healthz_url);

    const run_cli = try parseSelfUpgradeArgs(
        ArgView.init(&.{ "--run", "--no-api-restart", "--api-service", "com.example.cli", "--healthz-url", "http://127.0.0.1:8787/healthz", "--canary-cmd", "true" }),
        &env,
    );
    try std.testing.expectEqual(SelfUpgradeMode.run, run_cli.mode);
    try std.testing.expect(!run_cli.api_daemon.enabled);
    try std.testing.expectEqualStrings("com.example.cli", run_cli.api_daemon.service_label);
    try std.testing.expectEqualStrings("true", run_cli.canary_cmd);

    // Malformed flag combinations must fail closed instead of triggering --unfreeze or silent fallback.
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{ "--run", "--unfreeze" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{ "--api-service", "--unfreeze" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{ "--healthz-url", "--unfreeze" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{ "--canary-cmd", "--unfreeze" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{ "--unfreeze", "--no-api-restart" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{ "--api-service", "com.example.cli" }), &env));
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{ "--run", "--unknown-flag" }), &env));

    // Empty/whitespace-only environment variables use safe defaults; malformed non-empty values fail closed.
    var blank_env = std.process.Environ.Map.init(std.testing.allocator);
    defer blank_env.deinit();
    try blank_env.put("KOBO_API_SERVICE", "  \t ");
    try blank_env.put("KOBO_API_HEALTHZ_URL", "");

    const run_default = try parseSelfUpgradeArgs(ArgView.init(&.{"--run"}), &blank_env);
    try std.testing.expectEqualStrings("com.rararulab.kobo-api", run_default.api_daemon.service_label);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787/healthz", run_default.api_daemon.healthz_url);

    const loop_default = try parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--self-upgrade" }), &blank_env);
    try std.testing.expectEqualStrings("com.rararulab.kobo-api", loop_default.api_daemon.service_label);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787/healthz", loop_default.api_daemon.healthz_url);

    var bad_svc_env = std.process.Environ.Map.init(std.testing.allocator);
    defer bad_svc_env.deinit();
    try bad_svc_env.put("KOBO_API_SERVICE", "com.evil/api");
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{"--run"}), &bad_svc_env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--self-upgrade" }), &bad_svc_env));
    // Explicit CLI override or --no-api-restart bypasses unused malformed env vars.
    const cli_override = try parseSelfUpgradeArgs(ArgView.init(&.{ "--run", "--api-service", "com.example.cli" }), &bad_svc_env);
    try std.testing.expectEqualStrings("com.example.cli", cli_override.api_daemon.service_label);
    const disabled_bad_env = try parseSelfUpgradeArgs(ArgView.init(&.{ "--run", "--no-api-restart" }), &bad_svc_env);
    try std.testing.expect(!disabled_bad_env.api_daemon.enabled);

    var bad_url_env = std.process.Environ.Map.init(std.testing.allocator);
    defer bad_url_env.deinit();
    try bad_url_env.put("KOBO_API_HEALTHZ_URL", "file:///etc/passwd");
    try std.testing.expectError(error.InvalidFlagValue, parseSelfUpgradeArgs(ArgView.init(&.{"--run"}), &bad_url_env));
    try std.testing.expectError(error.InvalidFlagValue, parseLoopSelfUpgradeArgs(ArgView.init(&.{ "--once", "--self-upgrade" }), &bad_url_env));
}
