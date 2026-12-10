const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");

/// Pure rendering of the per-run Kubernetes sandbox: one short-lived pod per agent/verify run,
/// attached with `kubectl run --rm -i` so stdout and the exit code come back like a local process.
/// The pod sees only its ticket's workspace (a subPath of the shared volume, mounted at the same
/// absolute path so paths in argv stay valid) and the agent home. No service-account token, no
/// Kobo secrets, non-root, all capabilities dropped, RuntimeDefault seccomp, small CPU/memory
/// requests under larger limits, and an optional RuntimeClass (gVisor/Kata where the node has one).
pub const PodSpec = struct {
    name: []const u8,
    namespace: []const u8,
    image: []const u8,
    /// Only for its image pull secret: the token is not mounted.
    service_account: []const u8 = "kobo",
    runtime_class: []const u8 = "",
    pvc: []const u8,
    /// Where the volume is mounted in the worker (e.g. "/work").
    pvc_root: []const u8,
    /// Absolute path of the ticket workspace in the worker; must be under `pvc_root`.
    workspace: []const u8,
    /// Volume subPath mounted as the agent's $HOME (CLI logins, caches): `profileHomeSubPath` for
    /// an agent whose own home exists, else the shared one.
    home_sub_path: []const u8 = shared_home_sub_path,
    home: []const u8 = "/home/kobo",
    argv: []const []const u8,
    env: []const EnvVar = &.{},
    /// The agent profile whose credential secrets the pod gets as optional `envFrom`: the shared
    /// `kobo-agent-env`, then `profileSecretName` (later wins on a duplicate key; `env` wins over
    /// both). "" for verify/holdout pods: they get no agent credentials.
    secret_profile: []const u8 = "",
    /// Interactive terminal (`kobo agent login`); sandbox runs only attach stdin/stdout.
    tty: bool = false,
    cpu: []const u8 = "2",
    memory: []const u8 = "4Gi",
    deadline_s: u32 = 3600,
    /// The lease owner (`<host>:<nonce>`, `runtime/pool/leases.zig`) of the worker running this pod,
    /// written to `lease_owner_annotation`; "" for runs outside a ticket lease (intake planning).
    lease_owner: []const u8 = "",
};

pub const lease_owner_annotation = std.meta.fieldNames(Annotations)[0];

pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// The home every sandbox pod mounted before per-profile homes: all agent logins together.
pub const shared_home_sub_path = "agent-home";
const profile_homes_dir = "agent-homes";
const max_profile_id_len = 64;
pub const max_home_sub_path_len = profile_homes_dir.len + 1 + max_profile_id_len;

/// "agent-homes/<profile id>": one agent's own home. A sibling of the shared home, not inside
/// it, so a pod mounting the shared home does not see the per-profile logins. Null for an empty
/// or path-unsafe id (the caller falls back to the shared home).
pub fn profileHomeSubPath(buf: *[max_home_sub_path_len]u8, profile_id: []const u8) ?[]const u8 {
    if (profile_id.len == 0 or profile_id.len > max_profile_id_len or profile_id[0] == '.') return null;
    for (profile_id) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return null;
    }
    const out = std.fmt.bufPrint(buf, profile_homes_dir ++ "/{s}", .{profile_id}) catch unreachable;
    limits.assert(out.len <= max_home_sub_path_len);
    return out;
}

/// Secret every agent pod gets as optional `envFrom` (keys shared by all agent profiles).
pub const shared_secret_name = "kobo-agent-env";
const profile_secret_prefix = "kobo-agent-";
pub const max_secret_name_len = profile_secret_prefix.len + max_profile_id_len;

/// "kobo-agent-<id>": a profile's own optional credential secret. The id is lowercased and every
/// character other than [a-z0-9] becomes '-', with leading/trailing '-' dropped, so any profile id
/// gives a valid DNS-1123 name ("Claude_A" -> "kobo-agent-claude-a"). Null for an id with no
/// letter or digit, or longer than a profile home allows.
pub fn profileSecretName(buf: *[max_secret_name_len]u8, profile_id: []const u8) ?[]const u8 {
    if (profile_id.len > max_profile_id_len) return null;
    @memcpy(buf[0..profile_secret_prefix.len], profile_secret_prefix);
    const n = slugInto(buf[profile_secret_prefix.len..], profile_id);
    if (n == 0) return null;
    const out = buf[0 .. profile_secret_prefix.len + n];
    limits.assert(std.ascii.isAlphanumeric(out[out.len - 1]));
    return out;
}

/// DNS-1123 name of the interactive login pod for a profile: "kobo-login-<slug>", at most 63
/// chars. Not "sbx-", so sandbox pod GC never takes it for an orphaned run.
pub fn loginPodName(buf: *[63]u8, profile_id: []const u8) ?[]const u8 {
    const prefix = "kobo-login-";
    @memcpy(buf[0..prefix.len], prefix);
    const n = slugInto(buf[prefix.len..], profile_id);
    if (n == 0) return null;
    return buf[0 .. prefix.len + n];
}

/// Lowercase [a-z0-9-] slug of `id` into `out` (truncated to fit), no leading/trailing '-'.
fn slugInto(out: []u8, id: []const u8) usize {
    var n: usize = 0;
    for (id) |ch| {
        if (n == out.len) break;
        const c = if (std.ascii.isAlphanumeric(ch)) std.ascii.toLower(ch) else '-';
        if (c == '-' and n == 0) continue;
        out[n] = c;
        n += 1;
    }
    while (n > 0 and out[n - 1] == '-') n -= 1;
    return n;
}

/// DNS-1123 pod name: "sbx-<ticket>-<hash of run id and nonce>", at most 63 chars. The caller's
/// random `nonce` keeps a retried run id from colliding with a pod that is still terminating.
pub fn podName(buf: *[63]u8, ticket_id: []const u8, run_id: []const u8, nonce: u64) []const u8 {
    var n = ticketPrefix(buf, ticket_id);
    const hex = std.fmt.bufPrint(buf[n..], "-{x:0>8}", .{@as(u32, @truncate(std.hash.Wyhash.hash(nonce, run_id)))}) catch unreachable;
    n += hex.len;
    limits.assert(n <= 63);
    return buf[0..n];
}

/// Writes "sbx-<ticket slug>" (the part of `podName` before the hash); returns its length.
fn ticketPrefix(buf: *[63]u8, ticket_id: []const u8) usize {
    const prefix = "sbx-";
    @memcpy(buf[0..prefix.len], prefix);
    var n: usize = prefix.len;
    for (ticket_id) |ch| {
        if (n >= 40) break;
        buf[n] = if (std.ascii.isAlphanumeric(ch)) std.ascii.toLower(ch) else '-';
        n += 1;
    }
    return n;
}

/// kubectl's message when `--pod-running-timeout` passed before the pod ran (it stayed Pending:
/// no node had room, or its image would not pull).
pub fn podNeverStarted(kubectl_stderr: []const u8) bool {
    return std.mem.indexOf(u8, kubectl_stderr, "timed out waiting for the condition") != null;
}

test "a pod kubectl gave up on is told apart from a failed run" {
    try std.testing.expect(podNeverStarted("error: timed out waiting for the condition\n"));
    try std.testing.expect(!podNeverStarted("tests failed: 3\n"));
}

/// A sandbox pod is orphaned when the worker process that started it no longer holds any lease:
/// it died mid-run (a rollout, a crash, a container restart) and `kubectl run --rm` never cleaned
/// up. A restarted worker gets a new owner id, so its old pods are orphans even while the same
/// ticket is leased again. Pods with no owner (intake planning) are left to their deadline. List
/// pods first, then read leases: a lease is taken before its pod starts.
pub fn isOrphanPod(pod_owner: []const u8, live_owners: []const []const u8) bool {
    if (pod_owner.len == 0) return false;
    for (live_owners) |o| if (std.mem.eql(u8, o, pod_owner)) return false;
    return true;
}

test "a sandbox pod is orphaned only when its owner holds no lease" {
    try std.testing.expect(!isOrphanPod("worker-a:01", &.{ "worker-b:02", "worker-a:01" }));
    try std.testing.expect(isOrphanPod("worker-a:01", &.{"worker-a:02"})); // same host, restarted process
    try std.testing.expect(isOrphanPod("worker-a:01", &.{}));
    try std.testing.expect(!isOrphanPod("", &.{})); // no owner: not a ticket run
}

/// `kubectl run` argv; `overrides` from `overridesJsonAlloc`. Caller frees the slice only.
pub fn kubectlArgvAlloc(gpa: Allocator, spec: PodSpec, overrides: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ "kubectl", "run", spec.name, "-n", spec.namespace, "--rm", if (spec.tty) "-it" else "-i", "--quiet", "--restart=Never", "--pod-running-timeout=5m" });
    try out.appendSlice(gpa, &.{ "--image", spec.image, "--overrides", overrides });
    return out.toOwnedSlice(gpa);
}

const request_cpu = "250m";
const request_memory = "512Mi";

/// The pod spec as `kubectl run --overrides` JSON (strategic merge onto kubectl's own).
pub fn overridesJsonAlloc(gpa: Allocator, spec: PodSpec) ![]u8 {
    limits.assert(spec.argv.len > 0);
    const sub = workspaceSubPath(spec.pvc_root, spec.workspace) orelse return error.WorkspaceOutsideVolume;
    var secret_buf: [max_secret_name_len]u8 = undefined;
    const profile_secret = profileSecretName(&secret_buf, spec.secret_profile);
    const env_from = [_]EnvFrom{ .{ .secretRef = .{ .name = shared_secret_name } }, .{ .secretRef = .{ .name = profile_secret orelse "" } } };
    // A profile id with no letter or digit still gets the shared secret.
    const n_env_from: usize = if (spec.secret_profile.len == 0) 0 else if (profile_secret == null) 1 else 2;
    const doc = .{
        .apiVersion = "v1",
        .metadata = .{
            .labels = .{ .@"app.kubernetes.io/part-of" = "kobo", .@"app.kubernetes.io/component" = "sandbox" },
            .annotations = if (spec.lease_owner.len > 0) Annotations{ .@"kobo/lease-owner" = spec.lease_owner } else null,
        },
        .spec = .{
            .serviceAccountName = spec.service_account,
            .automountServiceAccountToken = false,
            .enableServiceLinks = false,
            .activeDeadlineSeconds = spec.deadline_s,
            .runtimeClassName = if (spec.runtime_class.len > 0) spec.runtime_class else null,
            .securityContext = .{ .runAsNonRoot = true, .runAsUser = 10001, .runAsGroup = 10001, .fsGroup = 10001, .seccompProfile = .{ .type = "RuntimeDefault" } },
            .containers = .{.{
                .name = spec.name,
                .image = spec.image,
                .command = spec.argv,
                .workingDir = spec.workspace,
                .stdin = true,
                .stdinOnce = true,
                .tty = spec.tty,
                .env = spec.env,
                .envFrom = if (n_env_from > 0) env_from[0..n_env_from] else null,
                .securityContext = .{ .allowPrivilegeEscalation = false, .capabilities = .{ .drop = .{"ALL"} } },
                // Requests are what the scheduler reserves; with limits alone it reserves the limits,
                // and a small node keeps the pod Pending ("Insufficient cpu").
                .resources = .{ .requests = .{ .cpu = request_cpu, .memory = request_memory }, .limits = .{ .cpu = spec.cpu, .memory = spec.memory } },
                .volumeMounts = .{
                    .{ .name = "work", .mountPath = spec.workspace, .subPath = sub },
                    .{ .name = "work", .mountPath = spec.home, .subPath = spec.home_sub_path },
                },
            }},
            .volumes = .{.{ .name = "work", .persistentVolumeClaim = .{ .claimName = spec.pvc } }},
        },
    };
    return std.json.Stringify.valueAlloc(gpa, doc, .{ .emit_null_optional_fields = false });
}

const Annotations = struct { @"kobo/lease-owner": []const u8 };

/// Optional: a pod starts (without those keys) when the secret does not exist. Referencing a
/// secret by name needs no RBAC on the pod creator's side; the kubelet reads it.
const EnvFrom = struct { secretRef: struct { name: []const u8, optional: bool = true } };

/// "/work/repo/.factory/sandboxes/T1/workspace" under "/work" -> "repo/.factory/sandboxes/T1/workspace".
fn workspaceSubPath(root: []const u8, path: []const u8) ?[]const u8 {
    const r = std.mem.trimEnd(u8, root, "/");
    if (!std.mem.startsWith(u8, path, r) or path.len <= r.len + 1 or path[r.len] != '/') return null;
    const sub = path[r.len + 1 ..];
    if (std.mem.indexOf(u8, sub, "..") != null) return null;
    return sub;
}

test "sandbox pod: only the ticket workspace and agent home, hardened, exit code via attach" {
    const gpa = std.testing.allocator;
    var buf: [63]u8 = undefined;
    const name = podName(&buf, "META-T12", "impl-META-T12-3", 7);
    var buf2: [63]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, name, podName(&buf2, "META-T12", "impl-META-T12-3", 8)));
    try std.testing.expect(std.mem.startsWith(u8, name, "sbx-meta-t12-") and name.len == "sbx-meta-t12-".len + 8);

    const spec: PodSpec = .{
        .name = name,
        .namespace = "kobo",
        .image = "ghcr.io/rararulab/kobo:abc",
        .pvc = "kobo-work",
        .pvc_root = "/work/",
        .workspace = "/work/repo/.factory/sandboxes/META-T12/workspace",
        .argv = &.{ "claude", "-p", "say \"hi\"" },
        .env = &.{.{ .name = "CLAUDE_CONFIG_DIR", .value = "/home/kobo/.claude-a" }},
    };
    const j = try overridesJsonAlloc(gpa, spec);
    defer gpa.free(j);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, j, .{});
    defer parsed.deinit();
    const ps = parsed.value.object.get("spec").?.object;
    try std.testing.expectEqual(false, ps.get("automountServiceAccountToken").?.bool);
    try std.testing.expect(ps.get("runtimeClassName") == null);
    const c = ps.get("containers").?.array.items[0].object;
    try std.testing.expectEqualStrings("say \"hi\"", c.get("command").?.array.items[2].string);
    const res = c.get("resources").?.object;
    try std.testing.expectEqualStrings("250m", res.get("requests").?.object.get("cpu").?.string);
    try std.testing.expectEqualStrings("512Mi", res.get("requests").?.object.get("memory").?.string);
    try std.testing.expectEqualStrings("2", res.get("limits").?.object.get("cpu").?.string);
    try std.testing.expectEqualStrings("4Gi", res.get("limits").?.object.get("memory").?.string);
    const m = c.get("volumeMounts").?.array.items[0].object;
    try std.testing.expectEqualStrings("repo/.factory/sandboxes/META-T12/workspace", m.get("subPath").?.string);

    const argv = try kubectlArgvAlloc(gpa, spec, j);
    defer gpa.free(argv);
    try std.testing.expectEqualStrings("--rm", argv[5]);

    try std.testing.expectError(error.WorkspaceOutsideVolume, overridesJsonAlloc(gpa, .{ .name = name, .namespace = "kobo", .image = "i", .pvc = "p", .pvc_root = "/work", .workspace = "/etc/passwd", .argv = &.{"true"} }));
    try std.testing.expect(workspaceSubPath("/work", "/work/../etc") == null);
    try std.testing.expect(workspaceSubPath("/work", "/workspace/x") == null);
}

test "sandbox pod: per-profile home is a safe sibling of the shared one" {
    const gpa = std.testing.allocator;
    var buf: [max_home_sub_path_len]u8 = undefined;
    try std.testing.expectEqualStrings("agent-homes/claude-a", profileHomeSubPath(&buf, "claude-a").?);
    try std.testing.expect(profileHomeSubPath(&buf, "") == null);
    try std.testing.expect(profileHomeSubPath(&buf, "..") == null);
    try std.testing.expect(profileHomeSubPath(&buf, "a/../../x") == null);
    try std.testing.expect(profileHomeSubPath(&buf, "x" ** (max_profile_id_len + 1)) == null);

    const base: PodSpec = .{ .name = "sbx-t", .namespace = "kobo", .image = "i", .pvc = "p", .pvc_root = "/work", .workspace = "/work/repo/ws", .argv = &.{"true"} };
    var spec = base;
    spec.home_sub_path = profileHomeSubPath(&buf, "codex-b").?;
    const j = try overridesJsonAlloc(gpa, spec);
    defer gpa.free(j);
    try std.testing.expect(std.mem.indexOf(u8, j, "\"subPath\":\"agent-homes/codex-b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, j, "\"subPath\":\"agent-home\"") == null);
    const shared = try overridesJsonAlloc(gpa, base);
    defer gpa.free(shared);
    try std.testing.expect(std.mem.indexOf(u8, shared, "\"subPath\":\"agent-home\"") != null);
}

test "sandbox pod: only agent pods get the optional credential secrets as envFrom" {
    const gpa = std.testing.allocator;
    var buf: [max_secret_name_len]u8 = undefined;
    try std.testing.expectEqualStrings("kobo-agent-claude-impl", profileSecretName(&buf, "claude-impl").?);
    try std.testing.expectEqualStrings("kobo-agent-claude-a-b", profileSecretName(&buf, "_Claude_A.b-").?);
    try std.testing.expect(profileSecretName(&buf, "") == null);
    try std.testing.expect(profileSecretName(&buf, "__") == null);
    try std.testing.expect(profileSecretName(&buf, "x" ** (max_profile_id_len + 1)) == null);
    var pod_buf: [63]u8 = undefined;
    const login = loginPodName(&pod_buf, "x" ** max_profile_id_len).?;
    try std.testing.expect(login.len <= 63 and std.mem.startsWith(u8, login, "kobo-login-"));

    const base: PodSpec = .{ .name = "sbx-t", .namespace = "kobo", .image = "i", .pvc = "p", .pvc_root = "/work", .workspace = "/work/repo/ws", .argv = &.{"true"} };
    const verify = try overridesJsonAlloc(gpa, base);
    defer gpa.free(verify);
    try std.testing.expect(std.mem.indexOf(u8, verify, "envFrom") == null);
    try std.testing.expect(std.mem.indexOf(u8, verify, "annotations") == null);
    var owned = base;
    owned.lease_owner = "kobo-worker-0:ab12";
    const owned_json = try overridesJsonAlloc(gpa, owned);
    defer gpa.free(owned_json);
    try std.testing.expect(std.mem.indexOf(u8, owned_json, "\"annotations\":{\"kobo/lease-owner\":\"kobo-worker-0:ab12\"}") != null);

    var spec = base;
    spec.secret_profile = "Codex_B";
    const j = try overridesJsonAlloc(gpa, spec);
    defer gpa.free(j);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, j, .{});
    defer parsed.deinit();
    const c = parsed.value.object.get("spec").?.object.get("containers").?.array.items[0].object;
    const from = c.get("envFrom").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), from.len);
    try std.testing.expectEqualStrings(shared_secret_name, from[0].object.get("secretRef").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("kobo-agent-codex-b", from[1].object.get("secretRef").?.object.get("name").?.string);
    try std.testing.expectEqual(true, from[1].object.get("secretRef").?.object.get("optional").?.bool);
    try std.testing.expectEqual(false, c.get("tty").?.bool);

    spec.secret_profile = "--";
    const shared_only = try overridesJsonAlloc(gpa, spec);
    defer gpa.free(shared_only);
    try std.testing.expect(std.mem.indexOf(u8, shared_only, "\"kobo-agent-env\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, shared_only, "\"name\":\"\"") == null);

    spec.tty = true;
    const argv = try kubectlArgvAlloc(gpa, spec, "{}");
    defer gpa.free(argv);
    try std.testing.expectEqualStrings("-it", argv[6]);
}
