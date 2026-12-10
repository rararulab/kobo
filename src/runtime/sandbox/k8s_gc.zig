const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const k8s_sandbox = @import("../../engine/sandbox/k8s.zig");
const store_mod = @import("../store.zig");
const proc = @import("../proc.zig");

/// Best-effort cleanup of sandbox pods (`engine/sandbox/k8s.zig`) whose worker process holds no
/// lease any more: it died mid-run and the attached `kubectl run --rm` never removed them.
/// Returns the number of pods deleted; kubectl failures delete nothing.
pub fn deleteOrphanPods(store: *store_mod.Store, namespace: []const u8) !u32 {
    limits.assert(namespace.len > 0);
    const gpa = store.gpa;
    // Pods first, leases second: a pod's lease is taken before the pod starts, so every pod
    // listed here that still has a worker has a lease the query below sees.
    const pods = proc.capture(gpa, store.io, null, &.{ "kubectl", "get", "pods", "-n", namespace, "-l", "app.kubernetes.io/component=sandbox", "-o", "jsonpath={range .items[*]}{.metadata.name}{' '}{.metadata.annotations['" ++ k8s_sandbox.lease_owner_annotation ++ "']}{'\\n'}{end}" }) orelse return 0;
    defer gpa.free(pods);
    const leases_json = try store.leasesActiveJsonAlloc(gpa);
    defer gpa.free(leases_json);
    const Lease = struct { owner: []const u8 };
    const leased = try std.json.parseFromSlice([]const Lease, gpa, leases_json, .{ .ignore_unknown_fields = true });
    defer leased.deinit();
    var owners: std.ArrayList([]const u8) = .empty;
    defer owners.deinit(gpa);
    for (leased.value) |l| try owners.append(gpa, l.owner);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "kubectl", "delete", "pod", "-n", namespace, "--ignore-not-found", "--wait=false" });
    const fixed = argv.items.len;
    var lines = std.mem.tokenizeScalar(u8, pods, '\n');
    for (0..limits.max_tickets) |_| {
        const line = lines.next() orelse break;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const name = fields.next() orelse continue;
        if (k8s_sandbox.isOrphanPod(fields.next() orelse "", owners.items)) try argv.append(gpa, name);
    }
    const n: u32 = @intCast(argv.items.len - fixed);
    if (n == 0) return 0;
    const out = proc.capture(gpa, store.io, null, argv.items) orelse return 0;
    gpa.free(out);
    return n;
}
