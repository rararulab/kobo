//! `POST /api/v1/agents/credentials` (write-only: set or clear one key of a profile's secret) and
//! `POST /api/v1/agents/enabled`, and `POST /api/v1/agents/login` (sign in with a subscription). Bodies never echo a value back; errors carry only a name.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const k8s_sandbox = @import("../../engine/sandbox/k8s.zig");
const agent_credentials_io = @import("../../runtime/agent/credentials_io.zig");
const agent_login_io = @import("../../runtime/agent/login_io.zig");
const store_mod = @import("../../runtime/store.zig");

pub const Response = struct { status: http.Status, body: []u8 };

/// `{profile_id, key, value}` sets the key; `{profile_id, key, action: "clear"}` removes it.
pub fn credentials(s: *store_mod.Store, gpa: Allocator, body: []const u8) !Response {
    var kubectl: agent_credentials_io.Kubectl = .{ .io = s.io };
    return credentialsWith(s, gpa, body, kubectl.executor());
}

pub fn credentialsWith(s: *store_mod.Store, gpa: Allocator, body: []const u8, exec: agent_credentials_io.Executor) !Response {
    var parsed = std.json.parseFromSlice(agent_credentials_io.Request, gpa, body, .{ .ignore_unknown_fields = true }) catch
        return errorResponse(gpa, .bad_request, "InvalidRequest");
    defer parsed.deinit();
    const req = parsed.value;
    var name_buf: [k8s_sandbox.max_secret_name_len]u8 = undefined;
    const name = agent_credentials_io.apply(s, exec, &name_buf, req) catch |err| return switch (err) {
        error.UnknownProfile => errorResponse(gpa, .not_found, @errorName(err)),
        error.NotInCluster => errorResponse(gpa, .service_unavailable, @errorName(err)),
        error.Forbidden => errorResponse(gpa, .forbidden, @errorName(err)),
        error.KubectlFailed => errorResponse(gpa, .bad_gateway, @errorName(err)),
        error.UnknownKey, error.EmptyValue, error.ValueTooLong, error.InvalidValue, error.UnsafeProfileId => errorResponse(gpa, .bad_request, @errorName(err)),
        else => |e| e,
    };
    const out = try std.json.Stringify.valueAlloc(gpa, .{ .ok = true, .action = req.action, .profile_id = req.profile_id, .key = req.key, .secret = name }, .{});
    return .{ .status = .ok, .body = out };
}

/// `{profile_id, action: start|status|submit|cancel, code}`; the console polls `status`.
pub fn login(s: *store_mod.Store, gpa: Allocator, body: []const u8) !Response {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const req = std.json.parseFromSliceLeaky(agent_login_io.Request, arena.allocator(), body, .{ .ignore_unknown_fields = true }) catch
        return errorResponse(gpa, .bad_request, "InvalidRequest");
    const status = agent_login_io.handle(s, arena.allocator(), req) catch |err| return switch (err) {
        error.UnknownProfile, error.NoLogin => errorResponse(gpa, .not_found, @errorName(err)),
        error.NotInCluster => errorResponse(gpa, .service_unavailable, @errorName(err)),
        error.LoginMissing => errorResponse(gpa, .bad_gateway, @errorName(err)),
        error.LoginUnsupported, error.UnsafeProfileId, error.EmptyValue, error.ValueTooLong, error.InvalidValue => errorResponse(gpa, .bad_request, @errorName(err)),
        else => |e| e,
    };
    return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(gpa, status, .{}) };
}

/// `{profile_id, enabled}`.
pub fn enabled(s: *store_mod.Store, gpa: Allocator, body: []const u8) !Response {
    const Req = struct { profile_id: []const u8, enabled: bool, actor: []const u8 = "console" };
    var parsed = std.json.parseFromSlice(Req, gpa, body, .{ .ignore_unknown_fields = true }) catch
        return errorResponse(gpa, .bad_request, "InvalidRequest");
    defer parsed.deinit();
    const r = parsed.value;
    agent_credentials_io.setEnabled(s, r.profile_id, r.enabled, r.actor) catch |err| return switch (err) {
        error.UnknownProfile => errorResponse(gpa, .not_found, @errorName(err)),
        else => |e| e,
    };
    const out = try std.json.Stringify.valueAlloc(gpa, .{ .ok = true, .profile_id = r.profile_id, .enabled = r.enabled }, .{});
    return .{ .status = .ok, .body = out };
}

fn errorResponse(gpa: Allocator, status: http.Status, name: []const u8) !Response {
    return .{ .status = status, .body = try std.json.Stringify.valueAlloc(gpa, .{ .@"error" = name }, .{}) };
}

/// Records every kubectl call; `script` gives the outcomes in order (then `.ok`).
const FakeKubectl = struct {
    script: []const agent_credentials_io.Outcome = &.{},
    calls: u32 = 0,
    argv_has_value: bool = false,
    stdin_has_value: bool = false,
    verbs: [4][]const u8 = .{ "", "", "", "" },
    const value = "sk-ant-oat01-TESTVALUE";

    fn executor(self: *FakeKubectl) agent_credentials_io.Executor {
        return .{ .ctx = self, .runFn = run };
    }

    fn run(ctx: *anyopaque, argv: []const []const u8, stdin: []const u8) agent_credentials_io.Outcome {
        const self: *FakeKubectl = @ptrCast(@alignCast(ctx));
        for (argv) |a| {
            if (std.mem.indexOf(u8, a, value) != null) self.argv_has_value = true;
        }
        var b64: [std.base64.standard.Encoder.calcSize(value.len)]u8 = undefined;
        if (std.mem.indexOf(u8, stdin, std.base64.standard.Encoder.encode(&b64, value)) != null) self.stdin_has_value = true;
        if (self.calls < self.verbs.len) self.verbs[self.calls] = argv[1];
        defer self.calls += 1;
        return if (self.calls < self.script.len) self.script[self.calls] else .ok;
    }
};

fn testStore(gpa: Allocator, io: Io, dir: []const u8) !store_mod.Store {
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    s.state.agent_secrets_namespace = "kobo";
    return s;
}

test "agent credentials API: set creates the secret, records only the key name, clears cooldown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-http-agent-creds";
    var s = try testStore(gpa, io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer s.deinit();
    try s.state.put("gateway_health:claude-impl", "{\"cooldown_until\":9999999999,\"unavailable_reason\":\"auth: expired\",\"unavailable_strikes\":2}");
    try s.state.put("agent_connect", "{\"checked_at\":1,\"in_cluster\":true,\"shared_secret\":\"kobo-agent-env\",\"profiles\":[{\"id\":\"claude-impl\",\"kind\":\"claude\",\"bin\":\"claude\",\"binary\":true,\"secret_name\":\"kobo-agent-claude-impl\",\"secret\":\"unknown\",\"home\":\"agent-home\",\"home_login\":false,\"credentials\":\"unknown\",\"state\":\"unknown\",\"unavailable_reason\":\"\",\"cooldown_until\":0}]}");

    var fake: FakeKubectl = .{};
    const r = try credentialsWith(&s, gpa, "{\"profile_id\":\"claude-impl\",\"key\":\"CLAUDE_CODE_OAUTH_TOKEN\",\"value\":\"" ++ FakeKubectl.value ++ "\"}", fake.executor());
    defer gpa.free(r.body);
    try std.testing.expectEqual(http.Status.ok, r.status);
    try std.testing.expectEqual(@as(u32, 1), fake.calls);
    try std.testing.expectEqualStrings("apply", fake.verbs[0]);
    try std.testing.expect(fake.stdin_has_value and !fake.argv_has_value);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "TESTVALUE") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "kobo-agent-claude-impl") != null);

    const connect = (try s.state.getAlloc(gpa, "agent_connect")).?;
    defer gpa.free(connect);
    try std.testing.expect(std.mem.indexOf(u8, connect, "\"state\":\"connected\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, connect, "\"set_keys\":[\"CLAUDE_CODE_OAUTH_TOKEN\"]") != null);
    const health = (try s.state.getAlloc(gpa, "gateway_health:claude-impl")).?;
    defer gpa.free(health);
    try std.testing.expect(std.mem.indexOf(u8, health, "\"cooldown_until\":0") != null);
    const events = try s.recentEventsJsonlAlloc(gpa, 10);
    defer gpa.free(events);
    try std.testing.expect(std.mem.indexOf(u8, events, "agent.credential_set") != null);
    try std.testing.expect(std.mem.indexOf(u8, events, "TESTVALUE") == null);

    const c = try credentialsWith(&s, gpa, "{\"profile_id\":\"claude-impl\",\"key\":\"CLAUDE_CODE_OAUTH_TOKEN\",\"action\":\"clear\"}", fake.executor());
    defer gpa.free(c.body);
    try std.testing.expectEqual(http.Status.ok, c.status);
    const rec = (try s.state.getAlloc(gpa, "agent_credentials:claude-impl")).?;
    defer gpa.free(rec);
    try std.testing.expect(std.mem.indexOf(u8, rec, "\"keys\":[]") != null);
}

test "agent credentials API: bad input, RBAC and no cluster map to plain errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-http-agent-creds-err";
    var s = try testStore(gpa, io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer s.deinit();
    const cases = [_]struct { body: []const u8, status: http.Status, err: []const u8 }{
        .{ .body = "{\"profile_id\":\"codex-impl\",\"key\":\"OPENAI_API_KEY\",\"value\":\"sk-x\"}", .status = .bad_request, .err = "UnknownKey" },
        .{ .body = "{\"profile_id\":\"codex-impl\",\"key\":\"CODEX_API_KEY\",\"value\":\"sk-x\\n\"}", .status = .bad_request, .err = "InvalidValue" },
        .{ .body = "{\"profile_id\":\"codex-impl\",\"key\":\"CODEX_API_KEY\"}", .status = .bad_request, .err = "EmptyValue" },
        .{ .body = "{\"profile_id\":\"nope\",\"key\":\"CODEX_API_KEY\",\"value\":\"sk-x\"}", .status = .not_found, .err = "UnknownProfile" },
        .{ .body = "not json", .status = .bad_request, .err = "InvalidRequest" },
        .{ .body = "{\"profile_id\":\"codex-impl\",\"key\":\"CODEX_API_KEY\",\"value\":\"sk-x\"}", .status = .forbidden, .err = "Forbidden" },
    };
    for (cases) |cs| {
        var fake: FakeKubectl = .{ .script = &.{.forbidden} };
        const r = try credentialsWith(&s, gpa, cs.body, fake.executor());
        defer gpa.free(r.body);
        try std.testing.expectEqual(cs.status, r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.body, cs.err) != null);
    }
    s.state.agent_secrets_namespace = null;
    var fake: FakeKubectl = .{};
    const r = try credentialsWith(&s, gpa, "{\"profile_id\":\"codex-impl\",\"key\":\"CODEX_API_KEY\",\"value\":\"sk-x\"}", fake.executor());
    defer gpa.free(r.body);
    try std.testing.expectEqual(http.Status.service_unavailable, r.status);
    try std.testing.expectEqual(@as(u32, 0), fake.calls);
}

test "agents API: a disabled profile stays disabled across a worker's snapshot save" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-http-agent-enabled";
    var s = try testStore(gpa, io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer s.deinit();
    var stale = try @import("../../runtime/gateway.zig").Gateway.init(gpa, io, dir, &s.state);
    defer stale.deinit();
    const r = try enabled(&s, gpa, "{\"profile_id\":\"gemini-impl\",\"enabled\":false}");
    defer gpa.free(r.body);
    try std.testing.expectEqual(http.Status.ok, r.status);
    try stale.save(); // a worker that loaded the gateway earlier saves its whole snapshot
    var gw = try @import("../../runtime/gateway.zig").Gateway.init(gpa, io, dir, &s.state);
    defer gw.deinit();
    try std.testing.expect(!gw.findProfile("gemini-impl").?.enabled);
}
