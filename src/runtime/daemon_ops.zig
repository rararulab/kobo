const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");

/// Imperative I/O shell for macOS launchd API daemon restart and HTTP /healthz verification.
pub const default_api_service_label: []const u8 = "com.rararulab.kobo-api";
pub const default_api_healthz_url: []const u8 = "http://127.0.0.1:8787/healthz";

pub const ApiDaemonConfig = struct {
    enabled: bool = true,
    service_label: []const u8 = default_api_service_label,
    healthz_url: []const u8 = default_api_healthz_url,
    healthz_timeout_secs: u32 = limits.default_healthz_timeout_secs,
    healthz_poll_ms: u32 = limits.default_healthz_poll_ms,
    /// Optional shell overrides for deterministic testing (bypass macOS launchctl / curl).
    check_installed_cmd: ?[]const u8 = null,
    restart_cmd: ?[]const u8 = null,
    healthz_probe_cmd: ?[]const u8 = null,
};

pub const RestartResult = enum {
    skipped,
    healthy,
    restart_failed,
    healthz_failed,
};

pub fn isValidServiceLabel(label: []const u8) bool {
    if (label.len == 0) return false;
    for (label) |ch| {
        if (ch == '/' or !std.ascii.isPrint(ch) or std.ascii.isWhitespace(ch)) return false;
    }
    return true;
}

pub fn isValidUid(uid: []const u8) bool {
    if (uid.len == 0) return false;
    for (uid) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

pub fn isValidHttpUrl(url: []const u8) bool {
    const rest = stripHttpScheme(url) orelse return false;
    if (rest.len == 0) return false;
    for (url) |ch| {
        if (!std.ascii.isPrint(ch) or std.ascii.isWhitespace(ch)) return false;
    }
    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    return isValidHttpAuthority(rest[0..auth_end]);
}

fn isValidHttpAuthority(auth: []const u8) bool {
    if (auth.len == 0) return false;
    if (std.mem.indexOfScalar(u8, auth, '@') != null) return false;
    if (auth[0] == '[') {
        const close_idx = std.mem.indexOfScalar(u8, auth, ']') orelse return false;
        if (!isValidIpv6Literal(auth[1..close_idx])) return false;
        const suffix = auth[close_idx + 1 ..];
        if (suffix.len == 0) return true;
        return suffix[0] == ':' and isValidPort(suffix[1..]);
    }
    const host = if (std.mem.indexOfScalar(u8, auth, ':')) |colon_idx| blk: {
        if (!isValidPort(auth[colon_idx + 1 ..])) return false;
        break :blk auth[0..colon_idx];
    } else auth;
    return isValidHostName(host);
}

fn isValidIpv6Literal(inner: []const u8) bool {
    // Reject lengths above the 45-byte RFC 4291 maximum before parsing.
    if (inner.len < 2 or inner.len > 45) return false;
    if (std.mem.indexOf(u8, inner, ":::") != null) return false;

    if (std.mem.indexOf(u8, inner, "::")) |idx| {
        const left = inner[0..idx];
        const right = inner[idx + 2 ..];
        if (std.mem.indexOf(u8, right, "::") != null) return false;
        const left_groups = countIpv6Groups(left, false) orelse return false;
        const right_groups = countIpv6Groups(right, true) orelse return false;
        return left_groups + right_groups <= 7;
    }
    const total = countIpv6Groups(inner, true) orelse return false;
    return total == 8;
}

fn countIpv6Groups(part: []const u8, allow_ipv4_tail: bool) ?u8 {
    if (part.len == 0) return 0;
    if (part[0] == ':' or part[part.len - 1] == ':') return null;

    var groups: u8 = 0;
    var iter = std.mem.splitScalar(u8, part, ':');
    while (iter.next()) |seg| {
        if (seg.len == 0) return null;
        if (std.mem.indexOfScalar(u8, seg, '.') != null) {
            if (!allow_ipv4_tail or iter.peek() != null) return null;
            _ = Io.net.Ip4Address.parse(seg, 0) catch return null;
            groups += 2;
        } else {
            if (seg.len > 4) return null;
            for (seg) |ch| {
                if (!std.ascii.isHex(ch)) return null;
            }
            groups += 1;
        }
        if (groups > 8) return null;
    }
    return groups;
}

fn isValidHostName(raw_host: []const u8) bool {
    if (raw_host.len == 0 or raw_host.len > 253) return false;
    const has_trailing_dot = raw_host.len > 1 and raw_host[raw_host.len - 1] == '.';
    const host = if (has_trailing_dot) raw_host[0 .. raw_host.len - 1] else raw_host;

    var last_label: []const u8 = "";
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (!std.ascii.isAlphanumeric(label[0])) return false;
        if (!std.ascii.isAlphanumeric(label[label.len - 1])) return false;
        for (label) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
        }
        last_label = label;
    }
    if (isAllDigits(last_label)) {
        if (has_trailing_dot) return false;
        _ = Io.net.Ip4Address.parse(host, 0) catch return false;
    }
    return true;
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn isValidPort(port: []const u8) bool {
    if (port.len == 0 or port.len > 5 or port[0] == '0') return false;
    if (!isAllDigits(port)) return false;
    const parsed = std.fmt.parseInt(u16, port, 10) catch return false;
    return parsed > 0;
}

fn stripHttpScheme(url: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, url, "http://")) return url["http://".len..];
    if (std.mem.startsWith(u8, url, "https://")) return url["https://".len..];
    return null;
}

pub fn restartAndVerify(gpa: Allocator, io: Io, cfg: ApiDaemonConfig) !RestartResult {
    limits.assert(isValidServiceLabel(cfg.service_label));
    limits.assert(isValidHttpUrl(cfg.healthz_url));
    limits.assert(cfg.healthz_timeout_secs > 0);
    limits.assert(cfg.healthz_timeout_secs <= limits.max_healthz_timeout_secs);
    limits.assert(cfg.healthz_poll_ms > 0);

    if (!cfg.enabled) return .skipped;
    if (!(try isInstalled(gpa, io, cfg))) return .skipped;
    if (!(try kickstart(gpa, io, cfg))) return .restart_failed;
    if (waitForHealthz(gpa, io, cfg)) return .healthy;
    return .healthz_failed;
}

pub fn kickstartOnly(gpa: Allocator, io: Io, cfg: ApiDaemonConfig) !bool {
    limits.assert(isValidServiceLabel(cfg.service_label));
    if (!cfg.enabled) return false;
    if (!(try isInstalled(gpa, io, cfg))) return false;
    return kickstart(gpa, io, cfg);
}

pub fn formatLaunchdTargetAlloc(
    gpa: Allocator,
    uid: []const u8,
    service_label: []const u8,
) ![]u8 {
    limits.assert(isValidUid(uid));
    limits.assert(isValidServiceLabel(service_label));
    return std.fmt.allocPrint(gpa, "gui/{s}/{s}", .{ uid, service_label });
}

/// macOS `launchctl print` exit codes when the service or user GUI domain is absent.
const launchctl_missing_domain_exit: u8 = 112;
const launchctl_missing_service_exit: u8 = 113;

pub fn classifyLaunchctlPrintExit(exit_code: u8) !bool {
    return switch (exit_code) {
        0 => true,
        launchctl_missing_domain_exit, launchctl_missing_service_exit => false,
        else => error.LaunchctlInspectFailed,
    };
}

fn isInstalled(gpa: Allocator, io: Io, cfg: ApiDaemonConfig) !bool {
    if (cfg.check_installed_cmd) |cmd| {
        return (try runCommandExitCode(io, &.{ "/bin/sh", "-c", cmd })) == 0;
    }
    if (builtin.os.tag != .macos) return false;
    const uid = currentUidAlloc(gpa, io) orelse return error.UidLookupFailed;
    defer gpa.free(uid);
    const target = try formatLaunchdTargetAlloc(gpa, uid, cfg.service_label);
    defer gpa.free(target);
    const code = try runCommandExitCode(io, &.{ "/bin/launchctl", "print", target });
    return classifyLaunchctlPrintExit(code);
}

fn kickstart(gpa: Allocator, io: Io, cfg: ApiDaemonConfig) !bool {
    if (cfg.restart_cmd) |cmd| {
        return runCommandOk(io, &.{ "/bin/sh", "-c", cmd });
    }
    if (builtin.os.tag != .macos) return false;
    const uid = currentUidAlloc(gpa, io) orelse return false;
    defer gpa.free(uid);
    const target = try formatLaunchdTargetAlloc(gpa, uid, cfg.service_label);
    defer gpa.free(target);
    return runCommandOk(io, &.{ "/bin/launchctl", "kickstart", "-k", target });
}

fn waitForHealthz(gpa: Allocator, io: Io, cfg: ApiDaemonConfig) bool {
    limits.assert(cfg.healthz_timeout_secs > 0);
    limits.assert(cfg.healthz_timeout_secs <= limits.max_healthz_timeout_secs);
    limits.assert(cfg.healthz_poll_ms > 0);

    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const budget_ns: i96 = @as(i96, cfg.healthz_timeout_secs) * std.time.ns_per_s;
    const poll_ns: i96 = @as(i96, cfg.healthz_poll_ms) * std.time.ns_per_ms;

    for (0..limits.max_healthz_probes) |_| {
        if (probeHealthzOnce(gpa, io, cfg)) return true;

        const elapsed_ns = Io.Timestamp.now(io, .awake).nanoseconds - start_ns;
        if (elapsed_ns >= budget_ns) return false;

        const clamped_elapsed = @max(elapsed_ns, 0);
        const sleep_ns = @min(budget_ns - clamped_elapsed, poll_ns);
        if (sleep_ns > 0) {
            Io.sleep(io, Io.Duration.fromNanoseconds(sleep_ns), .awake) catch return false;
        }
    }
    return false;
}

fn probeHealthzOnce(gpa: Allocator, io: Io, cfg: ApiDaemonConfig) bool {
    limits.assert(isValidHttpUrl(cfg.healthz_url));
    if (cfg.healthz_probe_cmd) |cmd| {
        return runCommandOk(io, &.{ "/bin/sh", "-c", cmd });
    }
    const res = std.process.run(gpa, io, .{
        .argv = &.{
            "curl",
            "-s",
            "-g",
            "--noproxy",
            "*",
            "-o",
            "/dev/null",
            "-w",
            "%{http_code}",
            "--connect-timeout",
            "1",
            "--max-time",
            "2",
            "--",
            cfg.healthz_url,
        },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(4096),
    }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return false;
    return isHttpStatus200(res.stdout);
}

pub fn isHttpStatus200(raw: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, raw, " \r\n\t"), "200");
}

fn currentUidAlloc(gpa: Allocator, io: Io) ?[]u8 {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/id", "-u" },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(1024),
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return null;

    const trimmed = std.mem.trim(u8, res.stdout, " \r\n\t");
    if (!isValidUid(trimmed)) return null;
    return gpa.dupe(u8, trimmed) catch null;
}

fn runCommandExitCode(io: Io, argv: []const []const u8) !u8 {
    limits.assert(argv.len > 0);
    // Ignore stdio so verbose commands like `launchctl print` never fail on
    // output buffer limits or allocate unneeded memory.
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code,
        else => error.CommandTerminatedAbnormally,
    };
}

fn runCommandOk(io: Io, argv: []const []const u8) bool {
    const code = runCommandExitCode(io, argv) catch return false;
    return code == 0;
}

test "formatLaunchdTargetAlloc builds macOS gui domain target" {
    const gpa = std.testing.allocator;
    const target = try formatLaunchdTargetAlloc(gpa, "501", default_api_service_label);
    defer gpa.free(target);
    try std.testing.expectEqualStrings("gui/501/com.rararulab.kobo-api", target);

    try std.testing.expect(isValidServiceLabel(default_api_service_label));
    const bad_labels = [_][]const u8{
        "", "bad/label", "bad label", "bad\tlabel", "bad\x00label", "bad\x7flabel", "bad\x80label",
    };
    for (bad_labels) |lbl| try std.testing.expect(!isValidServiceLabel(lbl));

    try std.testing.expect(isValidUid("501"));
    for ([_][]const u8{ "", "501a", "501/evil" }) |uid| try std.testing.expect(!isValidUid(uid));

    try std.testing.expect(isHttpStatus200("200"));
    try std.testing.expect(isHttpStatus200(" 200\r\n"));
    for ([_][]const u8{ "503", "000", "" }) |st| try std.testing.expect(!isHttpStatus200(st));

    try std.testing.expect(try classifyLaunchctlPrintExit(0));
    try std.testing.expect(!(try classifyLaunchctlPrintExit(112)));
    try std.testing.expect(!(try classifyLaunchctlPrintExit(113)));
    try std.testing.expectError(error.LaunchctlInspectFailed, classifyLaunchctlPrintExit(1));
    try std.testing.expectError(error.LaunchctlInspectFailed, classifyLaunchctlPrintExit(64));
}

test "isValidHttpUrl and tools/restart_kobo_api.sh enforce strict URL parity" {
    const io = std.testing.io;
    const valid_urls = [_][]const u8{
        default_api_healthz_url,
        "https://kobo.crownni.com/healthz",
        "http://[::]/healthz",
        "http://[::1]:8787/healthz",
        "http://[::1]/healthz",
        "http://[1:2:3:4:5:6:7:8]/healthz",
        "http://[1:2:3:4:5:6:7::]/healthz",
        "http://[::ffff:127.0.0.1]:8787/healthz",
        "http://[::ffff:0:1]/healthz",
        "http://localhost/healthz",
        "http://localhost./healthz",
        "http://123.example.com/healthz",
    };
    const invalid_urls = [_][]const u8{
        "",                                     "http://",
        "http:///healthz",                      "http://:8787/healthz",
        "http://?evil",                         "http://#evil",
        "http://@127.0.0.1/healthz",            "http://user@127.0.0.1/healthz",
        "http://[",                             "http://[]",
        "http://[::1",                          "http://[[::1]/healthz",
        "http://[localhost]/healthz",           "http://[::1::2]/healthz",
        "http://[12345::1]/healthz",            "http://[1:2]/healthz",
        "http://[1:2:3:4:5:6:7::8]/healthz",    "http://[1:2:3:4:5:6:7:8:9]/healthz",
        "http://[::999.0.0.1]/healthz",         "http://[::ffff:01.0.0.1]/healthz",
        "http://[::ffff:127.0.0.1:80]/healthz", "http://[fe80::1%en0]/healthz",
        "http://[::1]:80]:80/healthz",          "http://[::1]extra/healthz",
        "http://127.0.0.1:/healthz",            "http://127.0.0.1:0/healthz",
        "http://127.0.0.1:080/healthz",         "http://127.0.0.1:70000/healthz",
        "http://127.0.0.1:+8787/healthz",       "http://127.0.0.1:8_787/healthz",
        "http://[::1]:+8787/healthz",           "http://127.0.0.1:abc/healthz",
        "http://999.999.999.999:8787/healthz",  "http://127.0.0.01:8787/healthz",
        "http://127.0.1:8787/healthz",          "http://127.0.0.1./healthz",
        "http://127.0.0.1!evil:8787/healthz",   "http://a;evil/healthz",
        "http://a..b/healthz",                  "http://a-/healthz",
        "http://./healthz",                     "http://../healthz",
        "file:///etc/passwd",                   "http://127.0.0.1:8787/healthz bad",
        "http://127.0.0.1:8787/\x7f",           "http://[::1%" ++ ("a" ** 260) ++ "]/h",
    };

    for (valid_urls) |url| {
        try std.testing.expect(isValidHttpUrl(url));
    }
    for (invalid_urls) |url| {
        try std.testing.expect(!isValidHttpUrl(url));
    }

    const script_valid = [_][]const u8{
        default_api_healthz_url,
        "http://[::1]:8787/healthz",
        "http://[::ffff:127.0.0.1]:8787/healthz",
        "http://localhost./healthz",
    };
    for (script_valid) |url| {
        const rc = try runCommandExitCode(io, &.{
            "/bin/sh",
            "tools/restart_kobo_api.sh",
            "--service",
            "com.rararulab.kobo-nonexistent-test",
            "--healthz-url",
            url,
        });
        try std.testing.expectEqual(@as(u8, 0), rc);
    }

    const script_invalid = [_][]const u8{
        "http://[12345::1]/healthz",
        "http://[1:2]/healthz",
        "http://[1:2:3:4:5:6:7::8]/healthz",
        "http://[::999.0.0.1]/healthz",
        "http://[::ffff:127.0.0.1:80]/healthz",
        "http://999.999.999.999:8787/healthz",
        "http://127.0.0.1:+8787/healthz",
        "http://127.0.0.1:8_787/healthz",
        "http://127.0.0.01:8787/healthz",
        "http://127.0.0.1./healthz",
        "http://[::1%" ++ ("a" ** 260) ++ "]/h",
    };
    for (script_invalid) |url| {
        const rc = try runCommandExitCode(io, &.{
            "/bin/sh",
            "tools/restart_kobo_api.sh",
            "--service",
            "com.rararulab.kobo-nonexistent-test",
            "--healthz-url",
            url,
        });
        try std.testing.expectEqual(@as(u8, 2), rc);
    }
}

test "restartAndVerify handles skipped, healthy, restart_failed, and healthz_failed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const skipped = try restartAndVerify(gpa, io, .{
        .check_installed_cmd = "false",
        .restart_cmd = "true",
        .healthz_probe_cmd = "true",
    });
    try std.testing.expectEqual(RestartResult.skipped, skipped);

    const healthy = try restartAndVerify(gpa, io, .{
        .check_installed_cmd = "true",
        .restart_cmd = "true",
        .healthz_probe_cmd = "true",
        .healthz_timeout_secs = 1,
        .healthz_poll_ms = 20,
    });
    try std.testing.expectEqual(RestartResult.healthy, healthy);

    const restart_fail = try restartAndVerify(gpa, io, .{
        .check_installed_cmd = "true",
        .restart_cmd = "false",
        .healthz_probe_cmd = "true",
    });
    try std.testing.expectEqual(RestartResult.restart_failed, restart_fail);

    const health_fail = try restartAndVerify(gpa, io, .{
        .check_installed_cmd = "true",
        .restart_cmd = "true",
        .healthz_probe_cmd = "false",
        .healthz_timeout_secs = 1,
        .healthz_poll_ms = 50,
    });
    try std.testing.expectEqual(RestartResult.healthz_failed, health_fail);

    try std.testing.expect(!(try kickstartOnly(gpa, io, .{
        .check_installed_cmd = "false",
        .restart_cmd = "true",
    })));
    try std.testing.expect(try kickstartOnly(gpa, io, .{
        .check_installed_cmd = "true",
        .restart_cmd = "true",
    }));
}

test "waitForHealthz retries until probe succeeds within timeout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-daemon-ops";
    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};
    try Io.Dir.cwd().createDirPath(io, base);

    const probe_cmd =
        "f=.factory/test-daemon-ops/probe.count; " ++
        "n=$(cat \"$f\" 2>/dev/null || echo 0); n=$((n + 1)); " ++
        "echo \"$n\" > \"$f\"; test \"$n\" -ge 3";

    const res = try restartAndVerify(gpa, io, .{
        .check_installed_cmd = "true",
        .restart_cmd = "true",
        .healthz_probe_cmd = probe_cmd,
        .healthz_timeout_secs = 3,
        .healthz_poll_ms = 10,
    });
    try std.testing.expectEqual(RestartResult.healthy, res);
}

fn serveSingleHttpStatus(io: Io, server: *Io.net.Server, status: std.http.Status) void {
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var in_buf: [1024]u8 = undefined;
    var out_buf: [1024]u8 = undefined;
    var r = stream.reader(io, &in_buf);
    var w = stream.writer(io, &out_buf);
    var http_srv = std.http.Server.init(&r.interface, &w.interface);
    var req = http_srv.receiveHead() catch return;
    req.respond("{\"status\":\"ok\"}\n", .{ .status = status, .keep_alive = false }) catch {};
}

test "probeHealthzOnce verifies real HTTP 200 vs 503 on loopback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);

    var ok_srv = try addr.listen(io, .{ .reuse_address = true });
    defer ok_srv.deinit(io);
    const ok_port = ok_srv.socket.address.getPort();
    const ok_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{ok_port});
    defer gpa.free(ok_url);

    const ok_th = try std.Thread.spawn(.{}, serveSingleHttpStatus, .{ io, &ok_srv, .ok });
    const ok_res = probeHealthzOnce(gpa, io, .{ .healthz_url = ok_url });
    ok_th.join();
    try std.testing.expect(ok_res);

    var err_srv = try addr.listen(io, .{ .reuse_address = true });
    defer err_srv.deinit(io);
    const err_port = err_srv.socket.address.getPort();
    const err_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{err_port});
    defer gpa.free(err_url);

    const err_th = try std.Thread.spawn(.{}, serveSingleHttpStatus, .{
        io,
        &err_srv,
        .service_unavailable,
    });
    const err_res = probeHealthzOnce(gpa, io, .{ .healthz_url = err_url });
    err_th.join();
    try std.testing.expect(!err_res);
}

test "runCommandOk handles large stdout output without stream limit failures" {
    const io = std.testing.io;
    // Emit > 8 KiB on stdout (larger than typical 4 KiB capture buffers) to ensure
    // verbose `launchctl print` output never causes false negatives.
    const verbose_cmd =
        "i=0; while [ \"$i\" -lt 256 ]; do " ++
        "printf '0123456789abcdef0123456789abcdef\\n'; i=$((i + 1)); done";
    try std.testing.expect(runCommandOk(io, &.{ "/bin/sh", "-c", verbose_cmd }));
    try std.testing.expect(!runCommandOk(io, &.{ "/bin/sh", "-c", verbose_cmd ++ "; exit 1" }));
    try std.testing.expectEqual(
        @as(u8, 0),
        try runCommandExitCode(io, &.{ "/bin/sh", "-c", "exit 0" }),
    );
    try std.testing.expectEqual(
        @as(u8, 113),
        try runCommandExitCode(io, &.{ "/bin/sh", "-c", "exit 113" }),
    );
    try std.testing.expectError(
        error.FileNotFound,
        runCommandExitCode(io, &.{"/nonexistent-kobo-launchctl-binary"}),
    );
}
