const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const k8s_sandbox = @import("../../engine/sandbox/k8s.zig");
const store_mod = @import("../store.zig");

/// Best-effort cleanup of sandbox pods (`engine/sandbox/k8s.zig`) whose ticket no longer holds a live
/// lease: their worker died mid-run and the attached `kubectl run --rm` never removed them.
/// Returns the number of pods deleted; kubectl failures delete nothing.
pub fn deleteOrphanPods(store: *store_mod.Store, namespace: []const u8) !u32 {
    limits.assert(namespace.len > 0);
    const gpa = store.gpa;
    // Pods first, leases second: a pod's lease is taken before the pod starts, so every pod
    // listed here that still has a worker has a lease the query below sees.
    const pods = runCapture(gpa, store.io, &.{ "kubectl", "get", "pods", "-n", namespace, "-l", "app.kubernetes.io/component=sandbox", "-o", "jsonpath={.items[*].metadata.name}" }) orelse return 0;
    defer gpa.free(pods);
    const leases_json = try store.leasesActiveJsonAlloc(gpa);
    defer gpa.free(leases_json);
    const Lease = struct { ticket_id: []const u8 };
    const leased = try std.json.parseFromSlice([]const Lease, gpa, leases_json, .{ .ignore_unknown_fields = true });
    defer leased.deinit();
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(gpa);
    for (leased.value) |l| try ids.append(gpa, l.ticket_id);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "kubectl", "delete", "pod", "-n", namespace, "--ignore-not-found", "--wait=false" });
    const fixed = argv.items.len;
    var names = std.mem.tokenizeScalar(u8, std.mem.trim(u8, pods, " \r\n\t"), ' ');
    for (0..limits.max_tickets) |_| {
        const name = names.next() orelse break;
        if (k8s_sandbox.isOrphanPod(name, ids.items)) try argv.append(gpa, name);
    }
    const n: u32 = @intCast(argv.items.len - fixed);
    if (n == 0) return 0;
    const out = runCapture(gpa, store.io, argv.items) orelse return 0;
    gpa.free(out);
    return n;
}

fn runCapture(gpa: Allocator, io: Io, argv: []const []const u8) ?[]u8 {
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch return null;
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        gpa.free(res.stdout);
        return null;
    }
    return res.stdout;
}
