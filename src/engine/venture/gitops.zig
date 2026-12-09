const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const templates = @import("templates.zig");

/// A venture deploys from two GitOps repos, reconciled by Flux. Two namespaces from one image:
///   `<name>-paper` follows every release tag (Flux image automation, no human in the loop);
///   `<name>-live`  is pinned and starts at 0 replicas: going live is a human-approved edit.
/// rararulab/kobo-gitops `clusters/<cluster>/apps/<name>/` holds the workloads (`generate`). Flux
/// applies it as `kobo-deployer`, which may change only namespaces bound to it, so the namespaces,
/// those RoleBindings, the image policy and the venture's own Flux Kustomization go in
/// rararulab/gitops `apps/<name>/` (`generateAccess`). Kobo's own sync (`clusters/<cluster>/`) never
/// lists ventures, so a venture whose namespaces are missing or whose manifests fail cannot stop
/// Kobo's own rollouts, and the two PRs may be merged in either order.
/// `<cluster>` is the node Kobo runs on (`KOBO_NODE_NAME`). Secrets are never generated:
/// `<name>-env` (e.g. exchange keys) and `ghcr` are created by a human in each namespace.
/// Sans-I/O: returns files, `runtime/venture_io.zig` writes them.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 40 or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

pub const Files = std.ArrayList(templates.GeneratedFile);

/// kobo-gitops: the paper and live Deployments in `clusters/<cluster>/apps/<name>/`.
pub fn generate(gpa: Allocator, cluster: []const u8, name: []const u8) !Files {
    limits.assert(validName(cluster) and validName(name));
    const dir = try std.fmt.allocPrint(gpa, "clusters/{s}/apps/{s}/", .{ cluster, name });
    defer gpa.free(dir);
    var files: Files = .empty;
    errdefer freeFiles(gpa, &files);
    try add(gpa, &files, dir, name, "kustomization.yaml", kustomization, "", "", "");
    try add(gpa, &files, dir, name, "paper.yaml", env_yaml, "paper", "1", " # {\"$imagepolicy\": \"flux-system:NAME\"}");
    try add(gpa, &files, dir, name, "live.yaml", env_yaml, "live", "0", " # pinned: promoted by hand");
    return files;
}

/// rararulab/gitops: the two namespaces, `kobo-deployer`'s admin RoleBinding in each, the image
/// policy the paper deployment follows, and the Flux Kustomization that applies `generate`'s
/// directory as `kobo-deployer`, in `apps/<name>/`.
pub fn generateAccess(gpa: Allocator, cluster: []const u8, name: []const u8) !Files {
    limits.assert(validName(cluster) and validName(name));
    const dir = try std.fmt.allocPrint(gpa, "apps/{s}/", .{name});
    defer gpa.free(dir);
    var files: Files = .empty;
    errdefer freeFiles(gpa, &files);
    try add(gpa, &files, dir, name, "kustomization.yaml", access_kustomization, "", "", "");
    try add(gpa, &files, dir, name, "image.yaml", image_yaml, "", "", "");
    try add(gpa, &files, dir, name, "paper.yaml", namespace_yaml, "paper", "", "");
    try add(gpa, &files, dir, name, "live.yaml", namespace_yaml, "live", "", "");
    try add(gpa, &files, dir, name, "sync.yaml", sync_yaml, "", "", cluster); // MARKER = cluster
    return files;
}

pub fn freeFiles(gpa: Allocator, files: *Files) void {
    for (files.items) |f| {
        gpa.free(f.rel_path);
        gpa.free(f.content);
    }
    files.deinit(gpa);
}

/// The app lists a new venture joins: path in its repo and the entry it adds.
pub const ListEntry = struct { path: []const u8, entry: []const u8 };
/// rararulab/gitops lists every app here.
pub const access_list = "apps/kustomization.yaml";
/// A list that does not exist yet starts as this.
pub const empty_list = "apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources:\n";

/// `list` with `  - <entry>` appended to its `resources:` block, or null when it is listed already.
pub fn addResource(gpa: Allocator, list: []const u8, entry: []const u8) !?[]u8 {
    limits.assert(entry.len > 0);
    const header = "resources:\n";
    const at = std.mem.indexOf(u8, list, header) orelse return error.NoResourcesList;
    var end = at + header.len;
    var n: u32 = 0;
    while (std.mem.startsWith(u8, list[end..], "  - ")) : (n += 1) {
        limits.assert(n < 4096); // an app list, not a dump
        const eol = std.mem.indexOfScalarPos(u8, list, end, '\n') orelse list.len;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, list[end + 4 .. eol], " "), entry)) return null;
        end = @min(eol + 1, list.len);
    }
    const sep: []const u8 = if (end > 0 and list[end - 1] != '\n') "\n" else "";
    return try std.mem.concat(gpa, u8, &.{ list[0..end], sep, "  - ", entry, "\n", list[end..] });
}

/// Fills NAME, ENV, REPLICAS and MARKER (MARKER first: it contains NAME).
fn add(gpa: Allocator, files: *Files, dir: []const u8, name: []const u8, comptime file: []const u8, tmpl: []const u8, env: []const u8, replicas: []const u8, marker: []const u8) !void {
    var text = try gpa.dupe(u8, tmpl);
    defer gpa.free(text);
    for ([_][2][]const u8{ .{ "MARKER", marker }, .{ "NAME", name }, .{ "ENV", env }, .{ "REPLICAS", replicas } }) |kv| {
        const next = try std.mem.replaceOwned(u8, gpa, text, kv[0], kv[1]);
        gpa.free(text);
        text = next;
    }
    const rel = try std.mem.concat(gpa, u8, &.{ dir, file });
    defer gpa.free(rel);
    try templates.addRaw(gpa, files, rel, text);
}

pub fn livePath(gpa: Allocator, cluster: []const u8, name: []const u8) ![]u8 {
    limits.assert(validName(cluster) and validName(name));
    return std.fmt.allocPrint(gpa, "clusters/{s}/apps/{s}/live.yaml", .{ cluster, name });
}

/// The live manifest after a human-approved promotion: image pinned to `version` (a release tag,
/// `v` dropped like the image tags release.yml pushes) and one replica. Every other line is kept.
pub fn pinLive(gpa: Allocator, live: []const u8, name: []const u8, version: []const u8) ![]u8 {
    limits.assert(validName(name) and version.len > 0);
    const tag = if (version[0] == 'v') version[1..] else version;
    const image_key = try std.fmt.allocPrint(gpa, "image: ghcr.io/rararulab/{s}:", .{name});
    defer gpa.free(image_key);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var scaled = false;
    var pinned = false;
    var it = std.mem.splitScalar(u8, live, '\n');
    var n: u32 = 0;
    while (it.next()) |line| : (n += 1) {
        if (n >= 4096) return error.ManifestTooLong; // a deploy manifest, not a dump
        if (n > 0) try out.append(gpa, '\n');
        const body = std.mem.trimStart(u8, line, " ");
        const indent = line[0 .. line.len - body.len];
        if (!scaled and std.mem.startsWith(u8, body, "replicas: ")) {
            try out.print(gpa, "{s}replicas: 1", .{indent});
            scaled = true;
            continue;
        }
        if (!pinned and std.mem.startsWith(u8, body, image_key)) {
            try out.print(gpa, "{s}{s}{s} # pinned: promoted by hand", .{ indent, image_key, tag });
            pinned = true;
            continue;
        }
        try out.appendSlice(gpa, line);
    }
    if (!scaled or !pinned) return error.LiveManifestUnrecognized;
    return out.toOwnedSlice(gpa);
}

const kustomization =
    \\apiVersion: kustomize.config.k8s.io/v1beta1
    \\kind: Kustomization
    \\resources: [paper.yaml, live.yaml]
    \\
;

const access_kustomization =
    \\# Kobo venture NAME: its workloads are in rararulab/kobo-gitops, applied as kobo-deployer.
    \\apiVersion: kustomize.config.k8s.io/v1beta1
    \\kind: Kustomization
    \\resources: [image.yaml, paper.yaml, live.yaml, sync.yaml]
    \\
;

const namespace_yaml =
    \\# NAME, ENV environment. Secrets NAME-env and ghcr in this namespace are created by hand.
    \\apiVersion: v1
    \\kind: Namespace
    \\metadata:
    \\  name: NAME-ENV
    \\  annotations: { kustomize.toolkit.fluxcd.io/prune: disabled }
    \\  labels: { pod-security.kubernetes.io/enforce: baseline } # kobo-gitops is written by agents
    \\---
    \\apiVersion: rbac.authorization.k8s.io/v1
    \\kind: RoleBinding
    \\metadata: { name: kobo-deployer-admin, namespace: NAME-ENV }
    \\subjects: [{ kind: ServiceAccount, name: kobo-deployer, namespace: flux-system }]
    \\roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: admin }
    \\
;

const image_yaml =
    \\# Release tags of ghcr.io/rararulab/NAME; the paper deployment follows the newest one.
    \\apiVersion: image.toolkit.fluxcd.io/v1
    \\kind: ImageRepository
    \\metadata: { name: NAME, namespace: flux-system }
    \\spec:
    \\  image: ghcr.io/rararulab/NAME
    \\  interval: 5m
    \\  secretRef: { name: kobo-ghcr } # Kobo's own registry credential (apps/kobo)
    \\---
    \\apiVersion: image.toolkit.fluxcd.io/v1
    \\kind: ImagePolicy
    \\metadata: { name: NAME, namespace: flux-system }
    \\spec:
    \\  imageRepositoryRef: { name: NAME }
    \\  policy: { semver: { range: ">=0.1.0" } }
    \\
;

const sync_yaml =
    \\# Applies kobo-gitops clusters/MARKER/apps/NAME with only what kobo-deployer may change.
    \\apiVersion: kustomize.toolkit.fluxcd.io/v1
    \\kind: Kustomization
    \\metadata: { name: NAME, namespace: flux-system }
    \\spec:
    \\  interval: 10m
    \\  path: ./clusters/MARKER/apps/NAME
    \\  prune: true
    \\  serviceAccountName: kobo-deployer # admin in NAME-paper and NAME-live only (paper.yaml, live.yaml)
    \\  sourceRef: { kind: GitRepository, name: kobo-gitops } # apps/kobo
    \\
;

const env_yaml =
    \\# NAME, ENV environment. Its namespace is in rararulab/gitops apps/NAME.
    \\apiVersion: apps/v1
    \\kind: Deployment
    \\metadata: { name: NAME, namespace: NAME-ENV }
    \\spec:
    \\  replicas: REPLICAS
    \\  strategy: { type: Recreate } # never two instances acting at once
    \\  selector: { matchLabels: { app: NAME } }
    \\  template:
    \\    metadata: { labels: { app: NAME } }
    \\    spec:
    \\      imagePullSecrets: [{ name: ghcr }]
    \\      securityContext: { runAsNonRoot: true, runAsUser: 65534 }
    \\      containers:
    \\        - name: NAME
    \\          image: ghcr.io/rararulab/NAME:0.1.0MARKER
    \\          env: [{ name: APP_MODE, value: ENV }]
    \\          envFrom: [{ secretRef: { name: NAME-env, optional: true } }]
    \\          ports: [{ name: http, containerPort: 8080 }]
    \\          readinessProbe: { httpGet: { path: /healthz, port: 8080 } }
    \\          livenessProbe: { httpGet: { path: /healthz, port: 8080 }, initialDelaySeconds: 30 }
    \\          resources: { requests: { cpu: 50m, memory: 64Mi }, limits: { memory: 512Mi } }
    \\
;

test "a venture gets a paper deployment that follows releases and a pinned live one" {
    const gpa = std.testing.allocator;
    var files = try generate(gpa, "rara-linux", "trader");
    defer freeFiles(gpa, &files);
    try std.testing.expectEqual(@as(usize, 3), files.items.len);
    try std.testing.expectEqualStrings("clusters/rara-linux/apps/trader/paper.yaml", files.items[1].rel_path);
    const paper = files.items[1].content;
    const live = files.items[2].content;
    try std.testing.expect(std.mem.indexOf(u8, paper, "namespace: trader-paper") != null);
    try std.testing.expect(std.mem.indexOf(u8, paper, "kind: Namespace") == null); // kobo-deployer may not
    try std.testing.expect(std.mem.indexOf(u8, paper, "trader:0.1.0 # {\"$imagepolicy\": \"flux-system:trader\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "$imagepolicy") == null);
    try std.testing.expect(std.mem.indexOf(u8, live, "replicas: 0") != null);
    try std.testing.expect(!validName("Bad_Name") and validName("trader-2"));

    var access = try generateAccess(gpa, "rara-linux", "trader");
    defer freeFiles(gpa, &access);
    try std.testing.expectEqualStrings("apps/trader/live.yaml", access.items[3].rel_path);
    const ns = access.items[3].content;
    try std.testing.expect(std.mem.indexOf(u8, ns, "name: trader-live\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ns, "namespace: trader-live }") != null);
    try std.testing.expect(std.mem.indexOf(u8, ns, "name: kobo-deployer,") != null);
    try std.testing.expect(std.mem.indexOf(u8, access.items[1].content, "name: trader, namespace: flux-system") != null);
    try std.testing.expectEqualStrings("apps/trader/sync.yaml", access.items[4].rel_path);
    const sync = access.items[4].content;
    try std.testing.expect(std.mem.indexOf(u8, sync, "path: ./clusters/rara-linux/apps/trader\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, sync, "serviceAccountName: kobo-deployer") != null);
    try std.testing.expect(std.mem.indexOf(u8, access.items[0].content, "sync.yaml]") != null);
}

test "a venture joins an app list once, at the end of its resources" {
    const gpa = std.testing.allocator;
    const apps = "resources:\n  - rara\n  - kobo\npatches:\n  - patch: x\n";
    const with_trader = (try addResource(gpa, apps, "trader")).?;
    defer gpa.free(with_trader);
    try std.testing.expectEqualStrings("resources:\n  - rara\n  - kobo\n  - trader\npatches:\n  - patch: x\n", with_trader);
    try std.testing.expect(try addResource(gpa, with_trader, "trader") == null);
    const fresh = (try addResource(gpa, empty_list, "trader")).?;
    defer gpa.free(fresh);
    try std.testing.expect(std.mem.endsWith(u8, fresh, "resources:\n  - trader\n"));
    const no_newline = (try addResource(gpa, "resources:\n  - kobo", "trader")).?;
    defer gpa.free(no_newline);
    try std.testing.expectEqualStrings("resources:\n  - kobo\n  - trader\n", no_newline);
    try std.testing.expectError(error.NoResourcesList, addResource(gpa, "kind: Kustomization\n", "trader"));
}

test "promoting pins the live image to the release and scales it to one replica" {
    const gpa = std.testing.allocator;
    var files = try generate(gpa, "rara-linux", "trader");
    defer freeFiles(gpa, &files);
    const path = try livePath(gpa, "rara-linux", "trader");
    defer gpa.free(path);
    try std.testing.expectEqualStrings(files.items[2].rel_path, path);
    const live = try pinLive(gpa, files.items[2].content, "trader", "v0.3.0");
    defer gpa.free(live);
    try std.testing.expect(std.mem.indexOf(u8, live, "  replicas: 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "image: ghcr.io/rararulab/trader:0.3.0 # pinned: promoted by hand\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "0.1.0") == null);
    try std.testing.expect(std.mem.indexOf(u8, live, "namespace: trader-live") != null);
    try std.testing.expectEqual(files.items[2].content.len, live.len); // only the two values changed
    try std.testing.expectError(error.LiveManifestUnrecognized, pinLive(gpa, "kind: Namespace\n", "trader", "v0.3.0"));
}
