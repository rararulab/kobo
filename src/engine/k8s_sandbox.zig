const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");

/// Pure rendering of the per-run Kubernetes sandbox: one short-lived pod per agent/verify run,
/// attached with `kubectl run --rm -i` so stdout and the exit code come back like a local process.
/// The pod sees only its ticket's workspace (a subPath of the shared volume, mounted at the same
/// absolute path so paths in argv stay valid) and the agent home. No service-account token, no
/// Kobo secrets, non-root, all capabilities dropped, RuntimeDefault seccomp, CPU/memory limits,
/// and an optional RuntimeClass (gVisor/Kata where the node has one).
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
    cpu: []const u8 = "2",
    memory: []const u8 = "4Gi",
    deadline_s: u32 = 3600,
};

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

/// A sandbox pod is orphaned when no ticket with a live lease could have started it: its worker
/// died mid-run (a rollout, a crash) and `kubectl run --rm` never cleaned it up. A pod's lease is
/// taken before the pod starts, so list pods first, then read leases.
pub fn isOrphanPod(pod_name: []const u8, leased_ticket_ids: []const []const u8) bool {
    if (!std.mem.startsWith(u8, pod_name, "sbx-")) return false;
    const hash_len = "-01234567".len;
    var buf: [63]u8 = undefined;
    for (leased_ticket_ids) |tid| {
        const n = ticketPrefix(&buf, tid);
        if (pod_name.len == n + hash_len and std.mem.startsWith(u8, pod_name, buf[0..n]) and pod_name[n] == '-') return false;
    }
    return true;
}

test "a sandbox pod is orphaned only when no leased ticket owns it" {
    var buf: [63]u8 = undefined;
    const t1 = podName(&buf, "META-T1", "impl-META-T1-3", 1);
    try std.testing.expect(!isOrphanPod(t1, &.{ "META-T12", "META-T1" }));
    try std.testing.expect(isOrphanPod(t1, &.{"META-T12"})); // a longer id never claims a shorter one
    try std.testing.expect(isOrphanPod(t1, &.{}));
    var buf2: [63]u8 = undefined;
    const t12 = podName(&buf2, "META-T12", "verify-META-T12-4", 2);
    try std.testing.expect(isOrphanPod(t12, &.{"META-T1"}));
    try std.testing.expect(!isOrphanPod("kobo-worker-0", &.{})); // not a sandbox pod
}

/// `kubectl run` argv; `overrides` from `overridesJsonAlloc`. Caller frees the slice only.
pub fn kubectlArgvAlloc(gpa: Allocator, spec: PodSpec, overrides: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ "kubectl", "run", spec.name, "-n", spec.namespace, "--rm", "-i", "--quiet", "--restart=Never", "--pod-running-timeout=5m" });
    try out.appendSlice(gpa, &.{ "--image", spec.image, "--overrides", overrides });
    return out.toOwnedSlice(gpa);
}

/// The pod spec as `kubectl run --overrides` JSON (strategic merge onto kubectl's own).
pub fn overridesJsonAlloc(gpa: Allocator, spec: PodSpec) ![]u8 {
    limits.assert(spec.argv.len > 0);
    const sub = workspaceSubPath(spec.pvc_root, spec.workspace) orelse return error.WorkspaceOutsideVolume;
    const doc = .{
        .apiVersion = "v1",
        .metadata = .{ .labels = .{ .@"app.kubernetes.io/part-of" = "kobo", .@"app.kubernetes.io/component" = "sandbox" } },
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
                .env = spec.env,
                .securityContext = .{ .allowPrivilegeEscalation = false, .capabilities = .{ .drop = .{"ALL"} } },
                .resources = .{ .limits = .{ .cpu = spec.cpu, .memory = spec.memory } },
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
