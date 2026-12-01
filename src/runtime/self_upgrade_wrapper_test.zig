const std = @import("std");
const Io = std.Io;

test "tools/self_upgrade.sh fails closed on invalid env vars and arguments" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-self-upgrade-wrapper";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, base);

    const stub_path = base ++ "/stub_kobo.sh";
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = stub_path,
        .data = "#!/bin/sh\nprintf 'Self-upgrade: promoted=true args=%s\\n' \"$*\"\n",
    });
    const chmod_res = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/chmod", "--", "+x", stub_path } });
    defer gpa.free(chmod_res.stdout);
    defer gpa.free(chmod_res.stderr);
    try std.testing.expect(switch (chmod_res.term) {
        .exited => |c| c == 0,
        else => false,
    });

    // Whitespace-only env values use defaults cleanly.
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", "/usr/bin:/bin");
    try env_map.put("KOBO_BIN", stub_path);
    try env_map.put("KOBO_API_SERVICE", "  \t ");
    try env_map.put("KOBO_API_HEALTHZ_URL", "");

    const env_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base },
        .environ_map = &env_map,
    });
    defer gpa.free(env_res.stdout);
    defer gpa.free(env_res.stderr);
    try std.testing.expectEqual(@as(u8, 0), switch (env_res.term) {
        .exited => |c| c,
        else => 255,
    });
    try std.testing.expect(std.mem.indexOf(u8, env_res.stdout, "--api-service com.rararulab.kobo-api") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_res.stdout, "--healthz-url http://127.0.0.1:8787/healthz") != null);

    // Flag-like and malformed env values must fail closed (exit 2) rather than injecting flags or silently targeting defaults.
    var bad_env = std.process.Environ.Map.init(gpa);
    defer bad_env.deinit();
    try bad_env.put("PATH", "/usr/bin:/bin");
    try bad_env.put("KOBO_BIN", stub_path);
    try bad_env.put("KOBO_API_SERVICE", "--no-api-restart");
    try bad_env.put("KOBO_API_HEALTHZ_URL", "--unfreeze");

    const bad_env_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base },
        .environ_map = &bad_env,
    });
    defer gpa.free(bad_env_res.stdout);
    defer gpa.free(bad_env_res.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (bad_env_res.term) {
        .exited => |c| c,
        else => 255,
    });
    try std.testing.expectEqual(@as(usize, 0), bad_env_res.stdout.len);

    // Explicit --no-api-restart bypasses unused malformed env vars.
    const no_restart_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base, "--no-api-restart" },
        .environ_map = &bad_env,
    });
    defer gpa.free(no_restart_res.stdout);
    defer gpa.free(no_restart_res.stderr);
    try std.testing.expectEqual(@as(u8, 0), switch (no_restart_res.term) {
        .exited => |c| c,
        else => 255,
    });
    try std.testing.expect(std.mem.indexOf(u8, no_restart_res.stdout, "--no-api-restart") != null);

    // Unknown arguments and missing option values must exit with status 2.
    const bad_opt = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "-no-api-restart" },
        .environ_map = &env_map,
    });
    defer gpa.free(bad_opt.stdout);
    defer gpa.free(bad_opt.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (bad_opt.term) {
        .exited => |c| c,
        else => 255,
    });

    const missing_val = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--api-service", "--no-api-restart" },
        .environ_map = &env_map,
    });
    defer gpa.free(missing_val.stdout);
    defer gpa.free(missing_val.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (missing_val.term) {
        .exited => |c| c,
        else => 255,
    });

    const bad_svc = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--api-service", "com.evil/api" },
        .environ_map = &env_map,
    });
    defer gpa.free(bad_svc.stdout);
    defer gpa.free(bad_svc.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (bad_svc.term) {
        .exited => |c| c,
        else => 255,
    });

    // Non-ASCII and raw non-UTF-8 bytes in env or CLI must fail closed without silent truncation under UTF-8 locales.
    var utf8_env = std.process.Environ.Map.init(gpa);
    defer utf8_env.deinit();
    try utf8_env.put("PATH", "/usr/bin:/bin");
    try utf8_env.put("LC_ALL", "en_US.UTF-8");
    try utf8_env.put("KOBO_BIN", stub_path);
    try utf8_env.put("KOBO_API_SERVICE", "com.example.\xc3\xa9");
    try utf8_env.put("KOBO_API_HEALTHZ_URL", "http://127.0.0.1:8787/\x80");
    const non_ascii_env_res = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base },
        .environ_map = &utf8_env,
    });
    defer gpa.free(non_ascii_env_res.stdout);
    defer gpa.free(non_ascii_env_res.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (non_ascii_env_res.term) {
        .exited => |c| c,
        else => 255,
    });

    const utf8_reject_cases = [_][2][]const u8{
        .{ "--api-service", "com.example.\xc3\xa9" },
        .{ "--api-service", "\x0bcom.example.api" },
        .{ "--healthz-url", "http://127.0.0.1:8787/\x80" },
    };
    for (utf8_reject_cases) |case_pair| {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", case_pair[0], case_pair[1] },
            .environ_map = &utf8_env,
        });
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        try std.testing.expectEqual(@as(u8, 2), switch (res.term) {
            .exited => |c| c,
            else => 255,
        });
    }

    const bad_urls = [_][]const u8{
        "file:///etc/passwd",
        "http://:8787/healthz",
        "http://[]/healthz",
        "http://[::1]garbage/healthz",
        "http://127.0.0.1:abc/healthz",
        "http://127.0.0.1:65536/healthz",
        "http://[::1]:0/healthz",
        "http://[1234]/healthz",
        "http://user@127.0.0.1/healthz",
    };
    for (bad_urls) |bad_u| {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--healthz-url", bad_u },
            .environ_map = &env_map,
        });
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        try std.testing.expectEqual(@as(u8, 2), switch (res.term) {
            .exited => |c| c,
            else => 255,
        });
    }

    const valid_ipv6_bracket_query = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", base, "--healthz-url", "http://[::1]:8787/healthz?x=[1]" },
        .environ_map = &env_map,
    });
    defer gpa.free(valid_ipv6_bracket_query.stdout);
    defer gpa.free(valid_ipv6_bracket_query.stderr);
    try std.testing.expectEqual(@as(u8, 0), switch (valid_ipv6_bracket_query.term) {
        .exited => |c| c,
        else => 255,
    });
    try std.testing.expect(std.mem.indexOf(u8, valid_ipv6_bracket_query.stdout, "--healthz-url http://[::1]:8787/healthz?x=[1]") != null);

    const bad_state_dir = try std.process.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "tools/self_upgrade.sh", "--state-dir", "-bad" },
        .environ_map = &env_map,
    });
    defer gpa.free(bad_state_dir.stdout);
    defer gpa.free(bad_state_dir.stderr);
    try std.testing.expectEqual(@as(u8, 2), switch (bad_state_dir.term) {
        .exited => |c| c,
        else => 255,
    });
}
