//! Write-only agent credentials from the console (`POST /api/v1/agents/credentials`): the API
//! pod sets or clears one key in a profile's `kobo-agent-<id>` secret with kubectl (its
//! ServiceAccount may create and patch those secrets, never read them), then records the key name
//! in kv so status can count it. The value goes to kubectl on stdin only: it is never logged,
//! returned, stored in the database or put in an event. Pure parts: `engine/agent/credentials.zig`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const agent_connect = @import("../../engine/agent/connect.zig");
const agent_credentials = @import("../../engine/agent/credentials.zig");
const k8s_sandbox = @import("../../engine/sandbox/k8s.zig");
const agent_connect_io = @import("connect_io.zig");
const gateway_mod = @import("../gateway.zig");
const gateway_health = @import("../gateway/health.zig");
const store_mod = @import("../store.zig");

pub const Outcome = agent_credentials.Outcome;

/// Runs one kubectl command with `stdin` as its input. Injected so tests never reach a cluster.
pub const Executor = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, argv: []const []const u8, stdin: []const u8) Outcome,

    pub fn run(self: Executor, argv: []const []const u8, stdin: []const u8) Outcome {
        limits.assert(argv.len > 0 and stdin.len > 0);
        return self.runFn(self.ctx, argv, stdin);
    }
};

/// The real executor: kubectl on the pod's in-cluster ServiceAccount config.
pub const Kubectl = struct {
    io: Io,

    pub fn executor(self: *Kubectl) Executor {
        return .{ .ctx = self, .runFn = run };
    }

    fn run(ctx: *anyopaque, argv: []const []const u8, stdin: []const u8) Outcome {
        const self: *Kubectl = @ptrCast(@alignCast(ctx));
        var child = std.process.spawn(self.io, .{ .argv = argv, .stdin = .pipe, .stdout = .ignore, .stderr = .pipe }) catch return .failed;
        defer child.kill(self.io);
        child.stdin.?.writeStreamingAll(self.io, stdin) catch return .failed;
        child.stdin.?.close(self.io);
        child.stdin = null;
        // Keep the head of stderr for `classify`; drain the rest so kubectl never blocks on it.
        var head: [4096]u8 = undefined;
        var n: usize = 0;
        var read_buf: [1024]u8 = undefined;
        var r = child.stderr.?.readerStreaming(self.io, &read_buf);
        for (0..1024) |_| {
            var chunk: [1024]u8 = undefined;
            const got = r.interface.readSliceShort(&chunk) catch break;
            if (got == 0) break;
            const take = @min(got, head.len - n);
            @memcpy(head[n..][0..take], chunk[0..take]);
            n += take;
        }
        const term = child.wait(self.io) catch return .failed;
        const ok = switch (term) {
            .exited => |c| c == 0,
            else => false,
        };
        return agent_credentials.classify(ok, head[0..n]);
    }
};

/// Sets (`value` non-null) or clears one key with one server-side apply under the key's own
/// field manager (`agent_credentials.applyArgv`); a set creates the secret when it is missing.
pub fn writeSecret(gpa: Allocator, exec: Executor, namespace: []const u8, name: []const u8, key: []const u8, value: ?[]const u8) !Outcome {
    var manager_buf: [agent_credentials.max_field_manager_len]u8 = undefined;
    const argv = agent_credentials.applyArgv(&manager_buf, namespace, key);
    const doc = try agent_credentials.applyJsonAlloc(gpa, name, namespace, key, value);
    defer {
        std.crypto.secureZero(u8, doc);
        gpa.free(doc);
    }
    return exec.run(&argv, doc);
}

pub const Action = enum { set, clear };

pub const Request = struct {
    profile_id: []const u8,
    key: []const u8,
    value: []const u8 = "",
    action: Action = .set,
    /// The signed-in user (the console's Worker sets it); recorded on the event.
    actor: []const u8 = "console",
};

pub const Error = error{ NotInCluster, UnknownProfile, UnsafeProfileId, Forbidden, KubectlFailed } || agent_credentials.ValidationError;

/// Validates, writes the secret through `exec`, records the key name, refreshes the saved status,
/// and on a set clears the profile's cooldown so its next run tries the new key. Returns the
/// secret's name (borrowed from `name_buf`).
pub fn apply(store: *store_mod.Store, exec: Executor, name_buf: *[k8s_sandbox.max_secret_name_len]u8, req: Request) ![]const u8 {
    const gpa = store.gpa;
    var gw = try gateway_mod.Gateway.init(gpa, store.io, store.state_dir, &store.state);
    defer gw.deinit();
    const prof = gw.findProfile(req.profile_id) orelse return error.UnknownProfile;
    const kind = std.meta.stringToEnum(agent_connect.Kind, @tagName(prof.kind)).?;
    switch (req.action) {
        .set => try agent_credentials.validate(kind, req.key, req.value),
        .clear => if (!agent_credentials.allowedKey(kind, req.key)) return error.UnknownKey,
    }
    const namespace = store.state.agent_secrets_namespace orelse return error.NotInCluster;
    const name = k8s_sandbox.profileSecretName(name_buf, prof.id) orelse return error.UnsafeProfileId;
    const outcome = try writeSecret(gpa, exec, namespace, name, req.key, if (req.action == .set) req.value else null);
    switch (outcome) {
        .ok => {},
        .forbidden => return error.Forbidden,
        .failed => return error.KubectlFailed,
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const now = gw.nowUnix();
    const rec = try agent_credentials.recordWith(a, try agent_connect_io.loadRecord(a, &store.state, prof.id), req.key, req.action == .set, now);
    try store.state.put(try agent_connect_io.recordKeyAlloc(a, prof.id), try std.json.Stringify.valueAlloc(a, rec, .{}));
    try agent_connect_io.applyRecord(gpa, &store.state, prof.id, rec, null);
    if (req.action == .set) try clearHealth(store, a, &gw, prof);

    store.syncClock();
    const actor = actorName(req.actor);
    const kind_name = if (req.action == .set) "agent.credential_set" else "agent.credential_cleared";
    try store.ledger.appendEvent(kind_name, actor, "", prof.id, req.key);
    try store.save();
    return name;
}

/// New credentials: the profile's next run tries them now instead of after its cooldown.
pub fn clearHealth(store: *store_mod.Store, arena: Allocator, gw: *gateway_mod.Gateway, prof: *gateway_mod.AgentProfile) !void {
    prof.cooldown_until = 0;
    prof.unavailable_reason = "";
    prof.unavailable_strikes = 0;
    try gateway_health.persist(store.gpa, arena, &store.state, prof, true, gw.nowUnix());
}

pub fn actorName(actor: []const u8) []const u8 {
    return if (actor.len > 0 and actor.len <= 64) actor else "console";
}

/// `POST /api/v1/agents/enabled`: turns a profile on or off for routing.
pub fn setEnabled(store: *store_mod.Store, profile_id: []const u8, enabled: bool, actor: []const u8) !void {
    const gpa = store.gpa;
    var gw = try gateway_mod.Gateway.init(gpa, store.io, store.state_dir, &store.state);
    defer gw.deinit();
    const prof = gw.findProfile(profile_id) orelse return error.UnknownProfile;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try gateway_health.putEnabled(arena.allocator(), &store.state, prof.id, enabled);
    prof.enabled = enabled;
    try gw.save();
    store.syncClock();
    const who = actorName(actor);
    try store.ledger.appendEvent(if (enabled) "agent.enabled" else "agent.disabled", who, "", prof.id, "");
    try store.save();
}
