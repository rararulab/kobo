const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const agent_connect = @import("../../engine/agent/connect.zig");
const agent_credentials = @import("../../engine/agent/credentials.zig");
const k8s_sandbox = @import("../../engine/sandbox/k8s.zig");
const sandbox_mod = @import("../sandbox.zig");
const agent_cli = @import("cli.zig");
const gateway_mod = @import("../gateway.zig");
const state_db = @import("../store/state_db.zig");

/// Per-profile connection status on k8s (`engine/agent/connect.zig`): CLI in the image, a
/// credential secret, a login on the profile's home. `kobo agent status --save` (the coordinator,
/// once a cycle) stores it as kv `agent_connect`; telemetry serves the stored copy so the
/// console's polling never shells out to kubectl.
pub const kv_key = "agent_connect";

comptime {
    for (@typeInfo(agent_cli.AgentKind).@"enum".fields, @typeInfo(agent_connect.Kind).@"enum".fields) |a, b| {
        if (!std.mem.eql(u8, a.name, b.name)) @compileError("agent_connect.Kind must mirror agent_cli.AgentKind");
    }
}

pub const ProfileReport = struct {
    id: []const u8,
    kind: []const u8,
    bin: []const u8,
    binary: bool,
    secret_name: []const u8,
    secret: agent_connect.SecretState,
    /// Volume subPath the profile's pods mount as $HOME.
    home: []const u8,
    /// Null when the kind's login file is unknown or the volume is not mounted here.
    home_login: ?bool,
    credentials: agent_connect.Credentials,
    state: agent_connect.State,
    unavailable_reason: []const u8,
    cooldown_until: i64,
    /// Key names the API wrote to the secret (`POST /api/v1/agents/credentials`) and when.
    set_keys: []const []const u8 = &.{},
    set_at: i64 = 0,
};

pub const Report = struct {
    checked_at: i64,
    in_cluster: bool,
    shared_secret: []const u8 = k8s_sandbox.shared_secret_name,
    profiles: []const ProfileReport,
};

const SecretProbe = struct { readable: bool, keys: ?[]const u8 };

/// Probes every profile. Strings live in `arena`.
pub fn collect(arena: Allocator, io: Io, env: ?*const std.process.Environ.Map, gw: *gateway_mod.Gateway) !Report {
    const policy = (sandbox_mod.SandboxPolicy{ .backend = .k8s }).withK8sEnv(env);
    const in_cluster = envGet(env, "KUBERNETES_SERVICE_HOST") != null;
    const shared = probeSecret(arena, io, in_cluster, policy.k8s_namespace, k8s_sandbox.shared_secret_name);
    const out = try arena.alloc(ProfileReport, gw.profiles.items.len);
    for (gw.profiles.items, out) |*prof, *r| {
        const kind = std.meta.stringToEnum(agent_connect.Kind, @tagName(prof.kind)).?;
        const bin = if (prof.bin.len > 0) prof.bin else agent_cli.adapterFor(prof.kind).default_bin;
        var name_buf: [k8s_sandbox.max_secret_name_len]u8 = undefined;
        const secret_name = try arena.dupe(u8, k8s_sandbox.profileSecretName(&name_buf, prof.id) orelse "");
        const own = if (secret_name.len > 0) probeSecret(arena, io, in_cluster, policy.k8s_namespace, secret_name) else SecretProbe{ .readable = true, .keys = null };
        var home_buf: [k8s_sandbox.max_home_sub_path_len]u8 = undefined;
        var p = policy;
        p.agent_profile = prof.id;
        const home = try arena.dupe(u8, sandbox_mod.agentHomeSubPath(io, &home_buf, p));
        const home_login = if (in_cluster) homeHasLogin(io, policy.k8s_pvc_root, home, kind, prof.account_dir) else null;
        const rec = try loadRecord(arena, gw.state, prof.id);
        const secret = agent_connect.withRecorded(kind, agent_connect.secretState(kind, own.readable, own.keys), rec.keys);
        const binary = binaryPresent(io, env, bin);
        const v = agent_connect.verdict(kind, binary, secret, agent_connect.secretState(kind, shared.readable, shared.keys), home_login);
        r.* = .{
            .id = prof.id,
            .kind = @tagName(prof.kind),
            .bin = bin,
            .binary = binary,
            .secret_name = secret_name,
            .secret = secret,
            .home = home,
            .home_login = home_login,
            .credentials = v.credentials,
            .state = v.state,
            .unavailable_reason = prof.unavailable_reason,
            .cooldown_until = prof.cooldown_until,
            .set_keys = rec.keys,
            .set_at = rec.updated_at,
        };
    }
    return .{ .checked_at = gw.nowUnix(), .in_cluster = in_cluster, .profiles = out };
}

pub fn save(gpa: Allocator, state: *state_db.StateDb, report: Report) !void {
    const json = try std.json.Stringify.valueAlloc(gpa, report, .{});
    defer gpa.free(json);
    try state.put(kv_key, json);
}

/// The last saved report as JSON, or "null" before the first `kobo agent status --save`.
pub fn loadJsonAlloc(gpa: Allocator, state: *state_db.StateDb) ![]u8 {
    return try state.getAlloc(gpa, kv_key) orelse try gpa.dupe(u8, "null");
}

/// Enabled profiles per availability, from their recorded health and the last saved report.
pub fn countAvailability(gpa: Allocator, gw: *const gateway_mod.Gateway, now: i64) !std.EnumArray(agent_connect.Availability, u32) {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const raw = try loadJsonAlloc(arena.allocator(), gw.state);
    const report = try std.json.parseFromSliceLeaky(?Report, arena.allocator(), raw, .{ .ignore_unknown_fields = true });
    const saved: []const ProfileReport = if (report) |r| r.profiles else &.{};

    var counts: std.EnumArray(agent_connect.Availability, u32) = .initFill(0);
    for (gw.profiles.items) |*p| {
        if (!p.enabled) continue;
        const entry: ?agent_connect.Saved = for (saved) |s| {
            if (std.mem.eql(u8, s.id, p.id)) break .{ .binary = s.binary, .state = s.state, .has_set_keys = s.set_keys.len > 0 };
        } else null;
        const kind = std.meta.stringToEnum(agent_connect.Kind, @tagName(p.kind)).?;
        counts.getPtr(agent_connect.availability(kind, entry, .{
            .reason = p.unavailable_reason,
            .cli_reason = cliReason(gw.profiles.items, p),
            .cooling = p.cooldown_until > now,
        })).* += 1;
    }
    return counts;
}

/// The last recorded reason among enabled profiles running the same CLI as `prof`.
fn cliReason(profiles: []const agent_cli.AgentProfile, prof: *const agent_cli.AgentProfile) []const u8 {
    var reason: []const u8 = "";
    for (profiles) |p| {
        if (p.enabled and p.unavailable_reason.len > 0 and p.kind == prof.kind and std.mem.eql(u8, p.bin, prof.bin)) reason = p.unavailable_reason;
    }
    return reason;
}

/// kv `agent_credentials:<profile id>`: the key names the API wrote to the profile's secret
/// (`agent_credentials.Record`). Kobo may write those secrets but not read them, so status counts
/// a recorded key as present while the secret itself is unreadable.
pub const record_prefix = "agent_credentials:";

pub fn recordKeyAlloc(arena: Allocator, profile_id: []const u8) ![]const u8 {
    limits.assert(profile_id.len > 0);
    return std.fmt.allocPrint(arena, record_prefix ++ "{s}", .{profile_id});
}

/// The profile's record, empty when none was written. Strings live in `arena`.
pub fn loadRecord(arena: Allocator, state: *state_db.StateDb, profile_id: []const u8) !agent_credentials.Record {
    const raw = try state.getAlloc(arena, try recordKeyAlloc(arena, profile_id)) orelse return .{};
    return std.json.parseFromSliceLeaky(agent_credentials.Record, arena, raw, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

/// Applies a just-written record to the saved report, so the console shows it now rather than
/// after the coordinator's next `--save`. The secret counts as present when a recorded key is one
/// the kind reads, else unknown; the shared secret as unknown (neither is readable here). A
/// missing report stays missing. `login_home`: the volume subPath of a home that just got a login.
pub fn applyRecord(gpa: Allocator, state: *state_db.StateDb, profile_id: []const u8, rec: agent_credentials.Record, login_home: ?[]const u8) !void {
    const Merger = struct {
        arena: Allocator,
        id: []const u8,
        rec: agent_credentials.Record,
        login_home: ?[]const u8,

        pub fn merge(self: *@This(), stored: ?[]const u8) ![]const u8 {
            const raw = stored orelse return "null";
            const old = try std.json.parseFromSliceLeaky(?Report, self.arena, raw, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) orelse return "null";
            const profiles = try self.arena.dupe(ProfileReport, old.profiles);
            for (profiles) |*p| {
                if (!std.mem.eql(u8, p.id, self.id)) continue;
                const kind = std.meta.stringToEnum(agent_connect.Kind, p.kind) orelse continue;
                if (self.login_home) |home| {
                    p.home = home;
                    p.home_login = true;
                }
                p.secret = agent_connect.withRecorded(kind, .unknown, self.rec.keys);
                const v = agent_connect.verdict(kind, p.binary, p.secret, .unknown, p.home_login);
                p.credentials = v.credentials;
                p.state = v.state;
                p.set_keys = self.rec.keys;
                p.set_at = self.rec.updated_at;
            }
            var next = old;
            next.profiles = profiles;
            return std.json.Stringify.valueAlloc(self.arena, next, .{});
        }
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var m: Merger = .{ .arena = arena.allocator(), .id = profile_id, .rec = rec, .login_home = login_home };
    try state.update(gpa, kv_key, &m);
}

fn envGet(env: ?*const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const m = env orelse return null;
    return m.get(key);
}

/// The secret's data keys (names only; values never leave kubectl's template). Unreadable outside
/// a cluster, or when the ServiceAccount may not `get` it.
fn probeSecret(arena: Allocator, io: Io, in_cluster: bool, namespace: []const u8, name: []const u8) SecretProbe {
    limits.assert(name.len > 0);
    if (!in_cluster) return .{ .readable = false, .keys = null };
    const res = std.process.run(arena, io, .{
        .argv = &.{ "kubectl", "get", "secret", name, "-n", namespace, "--ignore-not-found", "-o", "go-template={{range $k, $v := .data}}{{$k}} {{end}}" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return .{ .readable = false, .keys = null };
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return .{ .readable = false, .keys = null };
    const keys = std.mem.trim(u8, res.stdout, " \r\n\t");
    return .{ .readable = true, .keys = if (keys.len > 0) keys else null };
}

fn homeHasLogin(io: Io, pvc_root: []const u8, home_sub: []const u8, kind: agent_connect.Kind, account_dir: []const u8) ?bool {
    var rel_buf: [agent_connect.max_login_rel_len]u8 = undefined;
    const rel = agent_connect.loginFileRel(&rel_buf, kind, account_dir, "/home/kobo") orelse return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}", .{ std.mem.trimEnd(u8, pvc_root, "/"), home_sub, rel }) catch return null;
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// `bin` as a path, or found on PATH (this container runs the same image as the sandbox pods).
fn binaryPresent(io: Io, env: ?*const std.process.Environ.Map, bin: []const u8) bool {
    if (std.mem.indexOfScalar(u8, bin, '/') != null) {
        Io.Dir.cwd().access(io, bin, .{}) catch return false;
        return true;
    }
    var dirs = std.mem.tokenizeScalar(u8, envGet(env, "PATH") orelse "/usr/local/bin:/usr/bin:/bin", ':');
    for (0..64) |_| {
        const dir = dirs.next() orelse return false;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, bin }) catch continue;
        Io.Dir.cwd().access(io, path, .{}) catch continue;
        return true;
    }
    return false;
}

pub const LoginError = error{ UnknownProfile, UnsafeProfileId, MissingSandboxImage };

/// `kobo agent login <id>`, run in a worker (it mounts the volume and may create pods): creates
/// `agent-homes/<id>`, then attaches an interactive pod on the sandbox image with that dir as
/// $HOME (and the profile's account env), where the founder runs the CLI's own login. Later
/// sandbox pods of the profile mount the same dir (`sandbox.agentHomeSubPath`). Returns the
/// pod's exit code.
pub fn login(gpa: Allocator, io: Io, env: ?*const std.process.Environ.Map, gw: *gateway_mod.Gateway, profile_id: []const u8, out: *Io.Writer) !u8 {
    const prof = gw.findProfile(profile_id) orelse return error.UnknownProfile;
    const policy = (sandbox_mod.SandboxPolicy{ .backend = .k8s }).withK8sEnv(env);
    var image_buf: [256]u8 = undefined;
    const image = if (policy.k8s_image.len > 0) policy.k8s_image else if (envGet(env, "KOBO_IMAGE_SHA")) |sha|
        std.fmt.bufPrint(&image_buf, "ghcr.io/rararulab/kobo:{s}", .{sha}) catch return error.MissingSandboxImage
    else
        return error.MissingSandboxImage;
    var home_buf: [k8s_sandbox.max_home_sub_path_len]u8 = undefined;
    const sub = k8s_sandbox.profileHomeSubPath(&home_buf, prof.id) orelse return error.UnsafeProfileId;
    var name_buf: [63]u8 = undefined;
    const pod_name = k8s_sandbox.loginPodName(&name_buf, prof.id) orelse return error.UnsafeProfileId;
    const home_dir = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ std.mem.trimEnd(u8, policy.k8s_pvc_root, "/"), sub });
    defer gpa.free(home_dir);
    try Io.Dir.cwd().createDirPath(io, home_dir);

    const adapter = agent_cli.adapterFor(prof.kind);
    const with_account = prof.account_dir.len > 0 and adapter.account_env_key.len > 0;
    const env_all = [_]k8s_sandbox.EnvVar{ .{ .name = "NO_BROWSER", .value = "true" }, .{ .name = adapter.account_env_key, .value = prof.account_dir } };
    const spec: k8s_sandbox.PodSpec = .{
        .name = pod_name,
        .namespace = policy.k8s_namespace,
        .image = image,
        .pvc = policy.k8s_pvc,
        .pvc_root = policy.k8s_pvc_root,
        // The home is also the working dir: the pod sees nothing else of the volume.
        .workspace = home_dir,
        .home_sub_path = sub,
        .argv = &.{"bash"},
        .env = if (with_account) &env_all else env_all[0..1],
        .tty = true,
    };
    const overrides = try k8s_sandbox.overridesJsonAlloc(gpa, spec);
    defer gpa.free(overrides);
    const argv = try k8s_sandbox.kubectlArgvAlloc(gpa, spec, overrides);
    defer gpa.free(argv);

    try out.print("Profile {s} ({s}): home {s} -> /home/kobo in pod {s}.\n", .{ prof.id, @tagName(prof.kind), home_dir, pod_name });
    if (with_account) try out.print("{s}={s} is set, as in the profile's runs.\n", .{ adapter.account_env_key, prof.account_dir });
    try out.print("In the pod: {s}\nThen `exit`. The login stays on the volume; the next run of {s} uses it.\nCheck: kobo agent status\n\n", .{ agent_connect.loginHint(std.meta.stringToEnum(agent_connect.Kind, @tagName(prof.kind)).?), prof.id });
    try out.flush();
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .inherit, .stdout = .inherit, .stderr = .inherit });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |c| c,
        else => 1,
    };
}

test "agent connect report: binary on PATH, nothing probed outside a cluster" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/nonexistent:/bin");
    try std.testing.expect(binaryPresent(io, &env, "sh"));
    try std.testing.expect(!binaryPresent(io, &env, "kobo-no-such-agent"));
    try std.testing.expect(binaryPresent(io, &env, "/bin/sh"));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const p = probeSecret(arena.allocator(), io, false, "kobo", "kobo-agent-env");
    try std.testing.expect(!p.readable);
}
