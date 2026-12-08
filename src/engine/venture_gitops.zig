const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const templates = @import("templates.zig");

/// A venture's deploy directory in rararulab/kobo-gitops (`clusters/local-rara/apps/<name>/`),
/// reconciled by Flux. Two namespaces from one image:
///   `<name>-paper` follows every release tag (Flux image automation, no human in the loop);
///   `<name>-live`  is pinned and starts at 0 replicas: going live is a human-approved edit.
/// Secrets are never generated: `<name>-env` (e.g. exchange keys) and `ghcr` are created by a
/// human in each namespace. Sans-I/O: returns files, `runtime/venture_io.zig` writes them.
pub const dir_prefix = "clusters/local-rara/apps/";

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 40 or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

pub fn generate(gpa: Allocator, name: []const u8) !std.ArrayList(templates.GeneratedFile) {
    limits.assert(validName(name));
    var files: std.ArrayList(templates.GeneratedFile) = .empty;
    errdefer {
        for (files.items) |f| {
            gpa.free(f.rel_path);
            gpa.free(f.content);
        }
        files.deinit(gpa);
    }
    try add(gpa, &files, name, "kustomization.yaml", kustomization, "", "", "");
    try add(gpa, &files, name, "image.yaml", image_yaml, "", "", "");
    try add(gpa, &files, name, "paper.yaml", env_yaml, "paper", "1", " # {\"$imagepolicy\": \"flux-system:NAME\"}");
    try add(gpa, &files, name, "live.yaml", env_yaml, "live", "0", " # pinned: promoted by hand");
    return files;
}

/// Fills NAME, ENV, REPLICAS and MARKER (MARKER first: it contains NAME).
fn add(gpa: Allocator, files: *std.ArrayList(templates.GeneratedFile), name: []const u8, comptime file: []const u8, tmpl: []const u8, env: []const u8, replicas: []const u8, marker: []const u8) !void {
    var text = try gpa.dupe(u8, tmpl);
    defer gpa.free(text);
    for ([_][2][]const u8{ .{ "MARKER", marker }, .{ "NAME", name }, .{ "ENV", env }, .{ "REPLICAS", replicas } }) |kv| {
        const next = try std.mem.replaceOwned(u8, gpa, text, kv[0], kv[1]);
        gpa.free(text);
        text = next;
    }
    const rel = try std.fmt.allocPrint(gpa, dir_prefix ++ "{s}/" ++ file, .{name});
    defer gpa.free(rel);
    try templates.addRaw(gpa, files, rel, text);
}

const kustomization =
    \\apiVersion: kustomize.config.k8s.io/v1beta1
    \\kind: Kustomization
    \\resources: [image.yaml, paper.yaml, live.yaml]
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
    \\  secretRef: { name: ghcr }
    \\---
    \\apiVersion: image.toolkit.fluxcd.io/v1
    \\kind: ImagePolicy
    \\metadata: { name: NAME, namespace: flux-system }
    \\spec:
    \\  imageRepositoryRef: { name: NAME }
    \\  policy: { semver: { range: ">=0.1.0" } }
    \\
;

const env_yaml =
    \\# NAME, ENV environment. Secrets NAME-env and ghcr in this namespace are created by hand.
    \\apiVersion: v1
    \\kind: Namespace
    \\metadata:
    \\  name: NAME-ENV
    \\  annotations: { kustomize.toolkit.fluxcd.io/prune: disabled }
    \\---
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
    var files = try generate(gpa, "trader");
    defer {
        for (files.items) |f| {
            gpa.free(f.rel_path);
            gpa.free(f.content);
        }
        files.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 4), files.items.len);
    try std.testing.expectEqualStrings("clusters/local-rara/apps/trader/paper.yaml", files.items[2].rel_path);
    const paper = files.items[2].content;
    const live = files.items[3].content;
    try std.testing.expect(std.mem.indexOf(u8, paper, "name: trader-paper") != null);
    try std.testing.expect(std.mem.indexOf(u8, paper, "trader:0.1.0 # {\"$imagepolicy\": \"flux-system:trader\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "$imagepolicy") == null);
    try std.testing.expect(std.mem.indexOf(u8, live, "replicas: 0") != null);
    try std.testing.expect(!validName("Bad_Name") and validName("trader-2"));
}
