const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");

/// Imperative I/O Shell for macOS launchd API daemon lifecycle during self-upgrade.
/// Detects whether `com.rararulab.kobo-api` is installed, restarts it via
/// `launchctl kickstart -k gui/<uid>/com.rararulab.kobo-api`, and verifies `/healthz`.
pub const default_api_service_label: []const u8 = "com.rararulab.kobo-api";
pub const default_api_healthz_url: []const u8 = "http://127.0.0.1:8787/healthz";
pub const default_healthz_timeout_ms: u32 = 10_000;
pub const default_healthz_poll_interval_ms: u32 = 250;
pub const max_service_label_len: usize = 128;
pub const max_healthz_url_len: usize = 2048;
const launchd_target_buf_len: usize = 256;

comptime {
    if (default_healthz_poll_interval_ms == 0) {
        @compileError("default_healthz_poll_interval_ms must be positive");
    }
    if (default_healthz_timeout_ms / default_healthz_poll_interval_ms >= limits.max_healthz_poll_attempts) {
        @compileError("max_healthz_poll_attempts too small for default 10s healthcheck window");
    }
    if (max_service_label_len + 32 > launchd_target_buf_len) {
        @compileError("launchd_target_buf_len too small for max_service_label_len");
    }
}

pub const RestartStatus = enum {
    not_installed,
    restarted_healthy,
    restart_failed,
    healthcheck_failed,
};

pub const ApiDaemonConfig = struct {
    enabled: bool = true,
    service_label: []const u8 = default_api_service_label,
    healthz_url: []const u8 = default_api_healthz_url,
    healthz_timeout_ms: u32 = default_healthz_timeout_ms,
    poll_interval_ms: u32 = default_healthz_poll_interval_ms,
    restart_cmd_override: ?[]const u8 = null,
};

pub fn formatLaunchdTarget(buf: []u8, uid: []const u8, label: []const u8) ![]const u8 {
    limits.assert(uid.len > 0);
    limits.assert(isAsciiDigits(uid));
    limits.assert(isValidServiceLabel(label));
    return std.fmt.bufPrint(buf, "gui/{s}/{s}", .{ uid, label });
}

pub fn formatPromoteNote(status: RestartStatus) []const u8 {
    limits.assert(status == .not_installed or status == .restarted_healthy);
    return if (status == .restarted_healthy)
        "Canary passed; promoted kobo.live and restarted com.rararulab.kobo-api (healthz 200)"
    else
        "Canary passed; atomically promoted kobo.next -> kobo.live";
}

pub fn formatRollbackNote(status: RestartStatus, restored: bool, restarted: bool) []const u8 {
    limits.assert(status == .restart_failed or status == .healthcheck_failed);
    if (status == .restart_failed) {
        if (!restored) {
            return "API daemon restart failed; failed to roll back kobo.live (manual intervention required)";
        }
        return if (restarted)
            "API daemon restart failed; rolled back kobo.live and restarted com.rararulab.kobo-api"
        else
            "API daemon restart failed; rolled back kobo.live (manual daemon check advised)";
    }
    if (!restored) {
        return "API daemon /healthz failed within 10s; failed to roll back kobo.live (manual intervention required)";
    }
    return if (restarted)
        "API daemon /healthz failed within 10s; rolled back kobo.live and restarted com.rararulab.kobo-api"
    else
        "API daemon /healthz failed within 10s; rolled back kobo.live (manual daemon check advised)";
}

pub fn isHttp200Code(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.mem.eql(u8, trimmed, "200");
}

pub fn isAsciiDigits(raw: []const u8) bool {
    if (raw.len == 0) return false;
    for (raw) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

pub fn isValidServiceLabel(label: []const u8) bool {
    if (label.len == 0 or label.len > max_service_label_len or label[0] == '-') return false;
    for (label) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '.' or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

fn isValidPort(port: []const u8) bool {
    if (port.len == 0 or port.len > 5 or port[0] == '0') return false;
    if (!isAsciiDigits(port)) return false;
    const num = std.fmt.parseInt(u32, port, 10) catch return false;
    return num >= 1 and num <= 65535;
}

fn isValidHost(host: []const u8) bool {
    if (host.len == 0) return false;
    const h0 = host[0];
    const valid_start = (h0 >= 'a' and h0 <= 'z') or
        (h0 >= 'A' and h0 <= 'Z') or
        (h0 >= '0' and h0 <= '9');
    if (!valid_start) return false;
    for (host) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '.' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

fn isValidIpv6Literal(ipv6: []const u8) bool {
    if (ipv6.len == 0) return false;
    var has_colon = false;
    for (ipv6) |ch| {
        if (ch == ':') has_colon = true;
        const ok = (ch >= '0' and ch <= '9') or
            (ch >= 'a' and ch <= 'f') or
            (ch >= 'A' and ch <= 'F') or
            ch == ':' or ch == '.';
        if (!ok) return false;
    }
    return has_colon;
}

pub fn isValidHealthzUrl(url: []const u8) bool {
    if (url.len > max_healthz_url_len) return false;
    for (url) |ch| {
        if (ch <= ' ' or ch >= 0x7f) return false;
    }
    const rest = if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else
        return false;
    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..auth_end];
    if (authority.len == 0) return false;

    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return false;
        if (!isValidIpv6Literal(authority[1..close])) return false;
        const after = authority[close + 1 ..];
        if (after.len == 0) return true;
        return after[0] == ':' and isValidPort(after[1..]);
    }
    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        return isValidHost(authority[0..colon]) and isValidPort(authority[colon + 1 ..]);
    }
    return isValidHost(authority);
}

pub fn validateConfig(cfg: ApiDaemonConfig) ?RestartStatus {
    if (!cfg.enabled) return null;
    if (cfg.restart_cmd_override) |cmd| {
        if (std.mem.trim(u8, cmd, " \t\r\n").len == 0) return .restart_failed;
    } else {
        if (!isValidServiceLabel(cfg.service_label)) return .restart_failed;
    }
    if (!isValidHealthzUrl(cfg.healthz_url)) return .healthcheck_failed;
    if (cfg.poll_interval_ms == 0) return .healthcheck_failed;
    return null;
}

pub fn restartAndVerify(gpa: Allocator, io: Io, cfg: ApiDaemonConfig) RestartStatus {
    if (!cfg.enabled) return .not_installed;
    if (validateConfig(cfg)) |bad_status| return bad_status;
    limits.assert(cfg.healthz_url.len > 0);
    limits.assert(cfg.poll_interval_ms > 0);

    if (cfg.restart_cmd_override) |cmd| {
        if (!runShellCmd(gpa, io, cmd)) return .restart_failed;
        if (waitForHealthz(gpa, io, cfg.healthz_url, cfg.healthz_timeout_ms, cfg.poll_interval_ms)) {
            return .restarted_healthy;
        }
        return .healthcheck_failed;
    }

    if (builtin.os.tag != .macos) return .not_installed;
    var target_buf: [launchd_target_buf_len]u8 = undefined;
    const target = switch (probeLaunchdTarget(gpa, io, cfg.service_label, &target_buf)) {
        .installed => |t| t,
        .not_installed => return .not_installed,
        .probe_failed => return .restart_failed,
    };
    if (!kickstartLaunchdTarget(gpa, io, target)) return .restart_failed;
    if (waitForHealthz(gpa, io, cfg.healthz_url, cfg.healthz_timeout_ms, cfg.poll_interval_ms)) {
        return .restarted_healthy;
    }
    return .healthcheck_failed;
}

/// Best-effort restart used immediately after rolling back `kobo.live` to `kobo.prev`.
pub fn restartBestEffort(gpa: Allocator, io: Io, cfg: ApiDaemonConfig) bool {
    if (!cfg.enabled) return false;
    if (validateConfig(cfg) != null) return false;
    if (cfg.restart_cmd_override) |cmd| return runShellCmd(gpa, io, cmd);
    if (builtin.os.tag != .macos) return false;

    var target_buf: [launchd_target_buf_len]u8 = undefined;
    const target = switch (probeLaunchdTarget(gpa, io, cfg.service_label, &target_buf)) {
        .installed => |t| t,
        .not_installed, .probe_failed => return false,
    };
    return kickstartLaunchdTarget(gpa, io, target);
}

pub fn waitForHealthz(
    gpa: Allocator,
    io: Io,
    url: []const u8,
    timeout_ms: u32,
    poll_interval_ms: u32,
) bool {
    limits.assert(url.len > 0);
    limits.assert(poll_interval_ms > 0);
    if (!isValidHealthzUrl(url)) return false;

    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + @as(i96, timeout_ms) * std.time.ns_per_ms;

    for (0..limits.max_healthz_poll_attempts) |_| {
        if (probeHealthzOnce(gpa, io, url)) return true;
        const now_ns = Io.Timestamp.now(io, .awake).nanoseconds;
        if (now_ns >= deadline_ns) break;
        const rem_ms = @divTrunc(deadline_ns - now_ns, std.time.ns_per_ms);
        const sleep_ms: i64 = @max(
            @as(i64, 1),
            @min(@as(i64, poll_interval_ms), @as(i64, @intCast(rem_ms))),
        );
        Io.sleep(io, .fromMilliseconds(sleep_ms), .awake) catch return false;
    }
    return false;
}

fn probeHealthzOnce(gpa: Allocator, io: Io, url: []const u8) bool {
    if (!isValidHealthzUrl(url)) return false;
    const res = std.process.run(gpa, io, .{
        .argv = &.{
            "curl",
            "-g",
            "-sS",
            "-o",
            "/dev/null",
            "-w",
            "%{http_code}",
            "--proto",
            "=http,https",
            "--noproxy",
            "*",
            "--connect-timeout",
            "1",
            "--max-time",
            "2",
            "--",
            url,
        },
        .stdout_limit = .limited(limits.max_subprocess_output_bytes),
        .stderr_limit = .limited(limits.max_subprocess_output_bytes),
    }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    return ok and isHttp200Code(res.stdout);
}

pub const LaunchdPrintClass = enum {
    installed,
    not_installed,
    probe_failed,
};

const LaunchdTargetProbe = union(enum) {
    installed: []const u8,
    not_installed,
    probe_failed,
};

/// Fail-closed classification of `launchctl print gui/<uid>/<label>` results.
/// Only explicit "service/domain not found" responses map to `.not_installed`;
/// all other non-zero errors fail closed as `.probe_failed`.
pub fn classifyLaunchctlPrint(exit_code: u8, stderr: []const u8) LaunchdPrintClass {
    if (exit_code == 0) return .installed;
    if (exit_code == 113 or exit_code == 112) return .not_installed;
    if (std.mem.indexOf(u8, stderr, "Could not find service") != null or
        std.mem.indexOf(u8, stderr, "Could not find domain") != null)
    {
        return .not_installed;
    }
    return .probe_failed;
}

fn probeLaunchdTarget(
    gpa: Allocator,
    io: Io,
    label: []const u8,
    buf: []u8,
) LaunchdTargetProbe {
    limits.assert(label.len > 0);
    if (!isValidServiceLabel(label)) return .probe_failed;
    const uid = resolveCurrentUid(gpa, io) orelse return .probe_failed;
    defer gpa.free(uid);
    const target = formatLaunchdTarget(buf, uid, label) catch return .probe_failed;
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "/bin/launchctl", "print", target },
        .stdout_limit = .limited(limits.max_subprocess_output_bytes),
        .stderr_limit = .limited(limits.max_subprocess_output_bytes),
    }) catch return .probe_failed;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const exit_code: u8 = switch (res.term) {
        .exited => |c| c,
        else => return .probe_failed,
    };
    return switch (classifyLaunchctlPrint(exit_code, res.stderr)) {
        .installed => .{ .installed = target },
        .not_installed => .not_installed,
        .probe_failed => .probe_failed,
    };
}

fn kickstartLaunchdTarget(gpa: Allocator, io: Io, target: []const u8) bool {
    limits.assert(target.len > 0);
    return runArgvOk(gpa, io, &.{ "/bin/launchctl", "kickstart", "-k", target });
}

fn resolveCurrentUid(gpa: Allocator, io: Io) ?[]u8 {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/id", "-u" },
        .stdout_limit = .limited(limits.max_subprocess_output_bytes),
        .stderr_limit = .limited(limits.max_subprocess_output_bytes),
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (!isAsciiDigits(trimmed)) return null;
    return gpa.dupe(u8, trimmed) catch null;
}

fn runShellCmd(gpa: Allocator, io: Io, cmd: []const u8) bool {
    limits.assert(cmd.len > 0);
    return runArgvOk(gpa, io, &.{ "/bin/sh", "-c", cmd });
}

fn runArgvOk(gpa: Allocator, io: Io, argv: []const []const u8) bool {
    limits.assert(argv.len > 0);
    const res = std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(limits.max_subprocess_output_bytes),
        .stderr_limit = .limited(limits.max_subprocess_output_bytes),
    }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

/// Test helper: serves repeated HTTP responses on an ephemeral localhost port until stopped.
/// Uses an atomic stop flag plus a loopback wakeup connection so `stop()` never deadlocks.
pub const MockHealthServer = struct {
    server: Io.net.Server,
    thread: std.Thread,
    port: u16,
    stop_flag: std.atomic.Value(bool),
    status: std.http.Status,
    body: []const u8,
    fail_first_n: u32,
    requests_seen: std.atomic.Value(u32),

    pub fn init(self: *MockHealthServer, io: Io, status: std.http.Status, body: []const u8) !void {
        try self.initWithWarmup(io, status, body, 0);
    }

    pub fn initWithWarmup(
        self: *MockHealthServer,
        io: Io,
        status: std.http.Status,
        body: []const u8,
        fail_first_n: u32,
    ) !void {
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);
        self.* = .{
            .server = server,
            .thread = undefined,
            .port = server.socket.address.getPort(),
            .stop_flag = .init(false),
            .status = status,
            .body = body,
            .fail_first_n = fail_first_n,
            .requests_seen = .init(0),
        };
        self.thread = try std.Thread.spawn(.{}, serveMockLoop, .{ self, io });
    }

    pub fn stop(self: *MockHealthServer, io: Io) void {
        self.stop_flag.store(true, .release);
        if (Io.net.IpAddress.parse("127.0.0.1", self.port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |wake| {
                wake.close(io);
            } else |_| {}
        } else |_| {}
        self.thread.join();
        self.server.deinit(io);
    }
};

fn serveMockLoop(self: *MockHealthServer, io: Io) void {
    for (0..limits.max_healthz_poll_attempts) |_| {
        if (self.stop_flag.load(.acquire)) break;
        const stream = self.server.accept(io) catch break;
        defer stream.close(io);
        if (self.stop_flag.load(.acquire)) break;
        var in_buf: [2048]u8 = undefined;
        var out_buf: [2048]u8 = undefined;
        var reader = stream.reader(io, &in_buf);
        var writer = stream.writer(io, &out_buf);
        var srv = std.http.Server.init(&reader.interface, &writer.interface);
        var req = srv.receiveHead() catch continue;
        const seen = self.requests_seen.fetchAdd(1, .acq_rel);
        const resp_status: std.http.Status = if (seen < self.fail_first_n) .service_unavailable else self.status;
        req.respond(self.body, .{
            .status = resp_status,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        }) catch {};
    }
}

test "daemon_io formats launchd target and validates HTTP 200 status codes" {
    var buf: [128]u8 = undefined;
    const target = try formatLaunchdTarget(&buf, "501", default_api_service_label);
    try std.testing.expectEqualStrings("gui/501/com.rararulab.kobo-api", target);

    try std.testing.expect(isAsciiDigits("501"));
    try std.testing.expect(!isAsciiDigits(""));
    try std.testing.expect(!isAsciiDigits("501a"));

    try std.testing.expect(isValidServiceLabel("com.rararulab.kobo-api"));
    try std.testing.expect(isValidServiceLabel("com.example.kobo_api_2"));
    try std.testing.expect(!isValidServiceLabel(""));
    try std.testing.expect(!isValidServiceLabel("-flag"));
    try std.testing.expect(!isValidServiceLabel("com.example/evil"));
    try std.testing.expect(!isValidServiceLabel("com.example api"));
    try std.testing.expect(!isValidServiceLabel("com.example.\xc3\xa9"));
    const overlong_label = "a" ** (max_service_label_len + 1);
    try std.testing.expect(!isValidServiceLabel(overlong_label));

    const good_urls = [_][]const u8{
        "http://127.0.0.1:8787/healthz",
        "https://kobo.crownni.com/healthz",
        "http://[::1]:8787/healthz",
        "http://[::1]:8787/healthz?x=[1]",
        "http://[::ffff:127.0.0.1]:8787/healthz",
    };
    for (good_urls) |u| try std.testing.expect(isValidHealthzUrl(u));

    const bad_urls = [_][]const u8{
        "file:///etc/passwd",
        "http://",
        "http:///healthz",
        "http://:8787/healthz",
        "http://?foo",
        "http://[/healthz",
        "http://[]/healthz",
        "http://[::1/healthz]",
        "http://[not-ipv6]/healthz",
        "http://[1234]/healthz",
        "http://[::1]garbage/healthz",
        "http://[::1]:/healthz",
        "http://[::1]:abc/healthz",
        "http://[::1]:0/healthz",
        "http://[::1]:65536/healthz",
        "http://127.0.0.1:abc/healthz",
        "http://127.0.0.1:99999/healthz",
        "http://user@127.0.0.1/healthz",
        "http://127.0.0.1:8787/healthz extra",
        "http://127.0.0.1:8787/\x80",
    };
    for (bad_urls) |u| try std.testing.expect(!isValidHealthzUrl(u));
    try std.testing.expect(!probeHealthzOnce(std.testing.allocator, std.testing.io, "file:///etc/passwd"));

    try std.testing.expectEqual(LaunchdPrintClass.installed, classifyLaunchctlPrint(0, ""));
    try std.testing.expectEqual(LaunchdPrintClass.not_installed, classifyLaunchctlPrint(113, "Could not find service"));
    try std.testing.expectEqual(LaunchdPrintClass.not_installed, classifyLaunchctlPrint(112, "Could not find domain"));
    try std.testing.expectEqual(LaunchdPrintClass.not_installed, classifyLaunchctlPrint(3, "Could not find service \"x\""));
    try std.testing.expectEqual(LaunchdPrintClass.probe_failed, classifyLaunchctlPrint(1, "Permission denied"));
    try std.testing.expectEqual(LaunchdPrintClass.probe_failed, classifyLaunchctlPrint(126, ""));

    try std.testing.expect(isHttp200Code("200"));
    try std.testing.expect(isHttp200Code(" 200\n"));
    try std.testing.expect(!isHttp200Code("503"));
    try std.testing.expect(!isHttp200Code("000"));

    try std.testing.expect(std.mem.indexOf(u8, formatPromoteNote(.restarted_healthy), "healthz 200") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatPromoteNote(.not_installed), "promoted") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatRollbackNote(.healthcheck_failed, true, true), "restarted") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatRollbackNote(.healthcheck_failed, true, false), "manual daemon check") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatRollbackNote(.healthcheck_failed, false, false), "failed to roll back") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatRollbackNote(.restart_failed, false, false), "failed to roll back") != null);
}

test "daemon_io restartAndVerify detects healthy 200, unhealthy 503, and restart errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ok_srv: MockHealthServer = undefined;
    try ok_srv.init(io, .ok, "{\"status\":\"ok\"}");
    defer ok_srv.stop(io);

    const ok_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{ok_srv.port});
    defer gpa.free(ok_url);

    const ok_status = restartAndVerify(gpa, io, .{ .enabled = true, .healthz_url = ok_url, .healthz_timeout_ms = 5_000, .poll_interval_ms = 50, .restart_cmd_override = "true" });
    try std.testing.expectEqual(RestartStatus.restarted_healthy, ok_status);

    var bad_srv: MockHealthServer = undefined;
    try bad_srv.init(io, .service_unavailable, "{\"status\":\"unhealthy\"}");
    defer bad_srv.stop(io);

    const bad_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{bad_srv.port});
    defer gpa.free(bad_url);

    const bad_status = restartAndVerify(gpa, io, .{ .enabled = true, .healthz_url = bad_url, .healthz_timeout_ms = 150, .poll_interval_ms = 30, .restart_cmd_override = "true" });
    try std.testing.expectEqual(RestartStatus.healthcheck_failed, bad_status);

    const fail_cmd = restartAndVerify(gpa, io, .{ .enabled = true, .healthz_url = ok_url, .healthz_timeout_ms = 150, .poll_interval_ms = 30, .restart_cmd_override = "false" });
    try std.testing.expectEqual(RestartStatus.restart_failed, fail_cmd);

    try std.testing.expectEqual(RestartStatus.not_installed, restartAndVerify(gpa, io, .{ .enabled = false }));

    // Delayed startup: 2 transient 503 responses followed by HTTP 200 must succeed via polling.
    var warmup_srv: MockHealthServer = undefined;
    try warmup_srv.initWithWarmup(io, .ok, "{\"status\":\"ok\"}", 2);
    defer warmup_srv.stop(io);

    const warmup_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{warmup_srv.port});
    defer gpa.free(warmup_url);

    const warmup_status = restartAndVerify(gpa, io, .{ .enabled = true, .healthz_url = warmup_url, .healthz_timeout_ms = 5_000, .poll_interval_ms = 25, .restart_cmd_override = "true" });
    try std.testing.expectEqual(RestartStatus.restarted_healthy, warmup_status);
    try std.testing.expect(warmup_srv.requests_seen.load(.acquire) >= 3);
}

test "daemon_io fails closed on invalid service label or healthz URL before restarting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(RestartStatus.restart_failed, restartAndVerify(gpa, io, .{ .enabled = true, .service_label = "com.evil/api", .healthz_timeout_ms = 100, .poll_interval_ms = 25 }));

    const marker = ".factory/test-daemon-io-no-restart-marker";
    Io.Dir.cwd().deleteFile(io, marker) catch {};
    defer Io.Dir.cwd().deleteFile(io, marker) catch {};

    const bad_url_cfg: ApiDaemonConfig = .{ .enabled = true, .healthz_url = "file:///etc/passwd", .healthz_timeout_ms = 100, .poll_interval_ms = 25, .restart_cmd_override = "touch " ++ marker };
    try std.testing.expectEqual(RestartStatus.healthcheck_failed, restartAndVerify(gpa, io, bad_url_cfg));
    try std.testing.expect(!restartBestEffort(gpa, io, bad_url_cfg));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, marker, .{}));

    const bad_url_uninstalled: ApiDaemonConfig = .{ .enabled = true, .service_label = "com.rararulab.kobo-nonexistent-test", .healthz_url = "file:///etc/passwd", .healthz_timeout_ms = 100, .poll_interval_ms = 25 };
    try std.testing.expectEqual(RestartStatus.healthcheck_failed, restartAndVerify(gpa, io, bad_url_uninstalled));
    try std.testing.expectEqual(RestartStatus.restart_failed, restartAndVerify(gpa, io, .{ .enabled = true, .restart_cmd_override = "" }));
    try std.testing.expectEqual(RestartStatus.restart_failed, restartAndVerify(gpa, io, .{ .enabled = true, .restart_cmd_override = "  \t " }));
}
