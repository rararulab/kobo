const std = @import("std");
const Io = std.Io;
const daemon_io = @import("daemon_io.zig");
const limits = @import("../core/limits.zig");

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

    pub fn init(
        self: *MockHealthServer,
        io: Io,
        status: std.http.Status,
        body: []const u8,
    ) !void {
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
        const resp_status: std.http.Status = if (seen < self.fail_first_n)
            .service_unavailable
        else
            self.status;
        req.respond(self.body, .{
            .status = resp_status,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        }) catch {};
    }
}

test "daemon_io formats launchd target and validates HTTP 200 status codes" {
    var buf: [128]u8 = undefined;
    const target = try daemon_io.formatLaunchdTarget(&buf, "501", daemon_io.default_api_service_label);
    try std.testing.expectEqualStrings("gui/501/com.rararulab.kobo-api", target);

    try std.testing.expect(daemon_io.isAsciiDigits("501"));
    try std.testing.expect(!daemon_io.isAsciiDigits(""));
    try std.testing.expect(!daemon_io.isAsciiDigits("501a"));

    try std.testing.expect(daemon_io.isValidServiceLabel("com.rararulab.kobo-api"));
    try std.testing.expect(daemon_io.isValidServiceLabel("com.example.kobo_api_2"));
    try std.testing.expect(!daemon_io.isValidServiceLabel(""));
    try std.testing.expect(!daemon_io.isValidServiceLabel("-flag"));
    try std.testing.expect(!daemon_io.isValidServiceLabel("com.example/evil"));
    try std.testing.expect(!daemon_io.isValidServiceLabel("com.example api"));
    try std.testing.expect(!daemon_io.isValidServiceLabel("com.example.\xc3\xa9"));
    const overlong_label = "a" ** (daemon_io.max_service_label_len + 1);
    try std.testing.expect(!daemon_io.isValidServiceLabel(overlong_label));

    const good_urls = [_][]const u8{
        "http://127.0.0.1:8787/healthz",
        "https://kobo.crownni.com/healthz",
        "http://[::1]:8787/healthz",
        "http://[::1]:8787/healthz?x=[1]",
        "http://[::ffff:127.0.0.1]:8787/healthz",
    };
    for (good_urls) |u| try std.testing.expect(daemon_io.isValidHealthzUrl(u));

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
    for (bad_urls) |u| try std.testing.expect(!daemon_io.isValidHealthzUrl(u));
    try std.testing.expect(!daemon_io.probeHealthzOnce(
        std.testing.allocator,
        std.testing.io,
        "file:///etc/passwd",
    ));

    try std.testing.expectEqual(
        daemon_io.LaunchdPrintClass.installed,
        daemon_io.classifyLaunchctlPrint(0, ""),
    );
    try std.testing.expectEqual(
        daemon_io.LaunchdPrintClass.not_installed,
        daemon_io.classifyLaunchctlPrint(113, "Could not find service"),
    );
    try std.testing.expectEqual(
        daemon_io.LaunchdPrintClass.not_installed,
        daemon_io.classifyLaunchctlPrint(112, "Could not find domain"),
    );
    try std.testing.expectEqual(
        daemon_io.LaunchdPrintClass.not_installed,
        daemon_io.classifyLaunchctlPrint(3, "Could not find service \"x\""),
    );
    try std.testing.expectEqual(
        daemon_io.LaunchdPrintClass.probe_failed,
        daemon_io.classifyLaunchctlPrint(1, "Permission denied"),
    );
    try std.testing.expectEqual(
        daemon_io.LaunchdPrintClass.probe_failed,
        daemon_io.classifyLaunchctlPrint(126, ""),
    );

    try std.testing.expect(daemon_io.isHttp200Code("200"));
    try std.testing.expect(daemon_io.isHttp200Code(" 200\n"));
    try std.testing.expect(!daemon_io.isHttp200Code("503"));
    try std.testing.expect(!daemon_io.isHttp200Code("000"));

    try std.testing.expect(
        std.mem.indexOf(u8, daemon_io.formatPromoteNote(.restarted_healthy), "healthz 200") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, daemon_io.formatPromoteNote(.not_installed), "promoted") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, daemon_io.formatRollbackNote(.healthcheck_failed, true, true), "restarted") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, daemon_io.formatRollbackNote(.healthcheck_failed, true, false), "manual daemon check") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, daemon_io.formatRollbackNote(.healthcheck_failed, false, false), "failed to roll back") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, daemon_io.formatRollbackNote(.restart_failed, false, false), "failed to roll back") != null,
    );
}

test "daemon_io restartAndVerify detects healthy 200, unhealthy 503, and restart errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ok_srv: MockHealthServer = undefined;
    try ok_srv.init(io, .ok, "{\"status\":\"ok\"}");
    defer ok_srv.stop(io);

    const ok_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{ok_srv.port});
    defer gpa.free(ok_url);

    const ok_status = daemon_io.restartAndVerify(gpa, io, .{
        .enabled = true,
        .healthz_url = ok_url,
        .healthz_timeout_ms = 5_000,
        .poll_interval_ms = 50,
        .restart_cmd_override = "true",
    });
    try std.testing.expectEqual(daemon_io.RestartStatus.restarted_healthy, ok_status);

    var bad_srv: MockHealthServer = undefined;
    try bad_srv.init(io, .service_unavailable, "{\"status\":\"unhealthy\"}");
    defer bad_srv.stop(io);

    const bad_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/healthz", .{bad_srv.port});
    defer gpa.free(bad_url);

    const bad_status = daemon_io.restartAndVerify(gpa, io, .{
        .enabled = true,
        .healthz_url = bad_url,
        .healthz_timeout_ms = 150,
        .poll_interval_ms = 30,
        .restart_cmd_override = "true",
    });
    try std.testing.expectEqual(daemon_io.RestartStatus.healthcheck_failed, bad_status);

    const fail_cmd = daemon_io.restartAndVerify(gpa, io, .{
        .enabled = true,
        .healthz_url = ok_url,
        .healthz_timeout_ms = 150,
        .poll_interval_ms = 30,
        .restart_cmd_override = "false",
    });
    try std.testing.expectEqual(daemon_io.RestartStatus.restart_failed, fail_cmd);

    try std.testing.expectEqual(
        daemon_io.RestartStatus.not_installed,
        daemon_io.restartAndVerify(gpa, io, .{ .enabled = false }),
    );

    // Delayed startup: 2 transient 503 responses followed by HTTP 200 must succeed via polling.
    var warmup_srv: MockHealthServer = undefined;
    try warmup_srv.initWithWarmup(io, .ok, "{\"status\":\"ok\"}", 2);
    defer warmup_srv.stop(io);

    const warmup_url = try std.fmt.allocPrint(
        gpa,
        "http://127.0.0.1:{d}/healthz",
        .{warmup_srv.port},
    );
    defer gpa.free(warmup_url);

    const warmup_status = daemon_io.restartAndVerify(gpa, io, .{
        .enabled = true,
        .healthz_url = warmup_url,
        .healthz_timeout_ms = 5_000,
        .poll_interval_ms = 25,
        .restart_cmd_override = "true",
    });
    try std.testing.expectEqual(daemon_io.RestartStatus.restarted_healthy, warmup_status);
    try std.testing.expect(warmup_srv.requests_seen.load(.acquire) >= 3);
}

test "daemon_io fails closed on invalid service label or healthz URL before restarting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(daemon_io.RestartStatus.restart_failed, daemon_io.restartAndVerify(
        gpa,
        io,
        .{
            .enabled = true,
            .service_label = "com.evil/api",
            .healthz_timeout_ms = 100,
            .poll_interval_ms = 25,
        },
    ));

    const marker = ".factory/test-daemon-io-no-restart-marker";
    Io.Dir.cwd().deleteFile(io, marker) catch {};
    defer Io.Dir.cwd().deleteFile(io, marker) catch {};

    const bad_url_cfg: daemon_io.ApiDaemonConfig = .{
        .enabled = true,
        .healthz_url = "file:///etc/passwd",
        .healthz_timeout_ms = 100,
        .poll_interval_ms = 25,
        .restart_cmd_override = "touch " ++ marker,
    };
    try std.testing.expectEqual(
        daemon_io.RestartStatus.healthcheck_failed,
        daemon_io.restartAndVerify(gpa, io, bad_url_cfg),
    );
    try std.testing.expect(!daemon_io.restartBestEffort(gpa, io, bad_url_cfg));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, marker, .{}));

    const bad_url_uninstalled: daemon_io.ApiDaemonConfig = .{
        .enabled = true,
        .service_label = "com.rararulab.kobo-nonexistent-test",
        .healthz_url = "file:///etc/passwd",
        .healthz_timeout_ms = 100,
        .poll_interval_ms = 25,
    };
    try std.testing.expectEqual(
        daemon_io.RestartStatus.healthcheck_failed,
        daemon_io.restartAndVerify(gpa, io, bad_url_uninstalled),
    );
    try std.testing.expectEqual(
        daemon_io.RestartStatus.restart_failed,
        daemon_io.restartAndVerify(gpa, io, .{ .enabled = true, .restart_cmd_override = "" }),
    );
    try std.testing.expectEqual(
        daemon_io.RestartStatus.restart_failed,
        daemon_io.restartAndVerify(gpa, io, .{ .enabled = true, .restart_cmd_override = "  \t " }),
    );
}
