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
    /// Volume subPath mounted as the agent's $HOME (CLI logins, caches).
    home_sub_path: []const u8 = "agent-home",
    home: []const u8 = "/home/kobo",
    argv: []const []const u8,
    env: []const EnvVar = &.{},
    cpu: []const u8 = "2",
    memory: []const u8 = "4Gi",
    deadline_s: u32 = 3600,
};

pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// DNS-1123 pod name: "sbx-<ticket>-<hash of run id and nonce>", at most 63 chars. The caller's
/// random `nonce` keeps a retried run id from colliding with a pod that is still terminating.
pub fn podName(buf: *[63]u8, ticket_id: []const u8, run_id: []const u8, nonce: u64) []const u8 {
    const prefix = "sbx-";
    @memcpy(buf[0..prefix.len], prefix);
    var n: usize = prefix.len;
    for (ticket_id) |ch| {
        if (n >= 40) break;
        buf[n] = if (std.ascii.isAlphanumeric(ch)) std.ascii.toLower(ch) else '-';
        n += 1;
    }
    const hex = std.fmt.bufPrint(buf[n..], "-{x:0>8}", .{@as(u32, @truncate(std.hash.Wyhash.hash(nonce, run_id)))}) catch unreachable;
    n += hex.len;
    limits.assert(n <= 63);
    return buf[0..n];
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
