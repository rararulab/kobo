const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");

/// Three-way merge of one ledger row's JSON object, used when a save finds the row was changed by
/// another process since we loaded it. Per top-level field: only-mine -> mine, only-theirs ->
/// theirs, both to different values -> theirs (the database already holds it; in practice that is
/// a human action from the API, which must win over a stale worker copy).
pub const Merged = struct {
    doc: []u8,
    /// Fields both sides changed to different values (kept theirs).
    conflicts: u32,
};

pub fn merge3(gpa: Allocator, base: []const u8, mine: []const u8, theirs: []const u8) !Merged {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try std.json.parseFromSliceLeaky(std.json.Value, a, base, .{});
    const m = try std.json.parseFromSliceLeaky(std.json.Value, a, mine, .{});
    var t = try std.json.parseFromSliceLeaky(std.json.Value, a, theirs, .{});
    if (b != .object or m != .object or t != .object) return error.RowNotAnObject;

    var conflicts: u32 = 0;
    var it = m.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const mv = kv.value_ptr.*;
        const bv = b.object.get(key);
        if (bv != null and try sameValue(a, mv, bv.?)) continue; // I did not change it
        const tv = t.object.get(key);
        const they_changed = if (tv) |x| (bv == null or !try sameValue(a, x, bv.?)) else bv != null;
        if (!they_changed) {
            try t.object.put(a, key, mv);
        } else if (tv == null or !try sameValue(a, mv, tv.?)) {
            conflicts += 1;
        }
    }
    limits.assert(conflicts <= m.object.count());
    return .{ .doc = try std.json.Stringify.valueAlloc(gpa, t, .{}), .conflicts = conflicts };
}

fn sameValue(a: Allocator, x: std.json.Value, y: std.json.Value) !bool {
    const xs = try std.json.Stringify.valueAlloc(a, x, .{});
    const ys = try std.json.Stringify.valueAlloc(a, y, .{});
    return std.mem.eql(u8, xs, ys);
}

test "row merge keeps both sides' disjoint edits and lets theirs win a true conflict" {
    const gpa = std.testing.allocator;
    const base =
        \\{"id":"T1","stage":"implementing","spent_cents":10,"human_feedback":""}
    ;
    // Worker finished a step: stage + spend. Human commented meanwhile: feedback.
    const mine =
        \\{"id":"T1","stage":"verifying","spent_cents":20,"human_feedback":""}
    ;
    const theirs =
        \\{"id":"T1","stage":"implementing","spent_cents":10,"human_feedback":"- @boss: use v2"}
    ;
    const ok = try merge3(gpa, base, mine, theirs);
    defer gpa.free(ok.doc);
    try std.testing.expectEqual(@as(u32, 0), ok.conflicts);
    try std.testing.expectEqualStrings(
        \\{"id":"T1","stage":"verifying","spent_cents":20,"human_feedback":"- @boss: use v2"}
    , ok.doc);

    // Human put it on hold while the worker advanced it: the hold wins.
    const held =
        \\{"id":"T1","stage":"waiting_human","spent_cents":10,"human_feedback":""}
    ;
    const c = try merge3(gpa, base, mine, held);
    defer gpa.free(c.doc);
    try std.testing.expectEqual(@as(u32, 1), c.conflicts);
    try std.testing.expectEqualStrings(
        \\{"id":"T1","stage":"waiting_human","spent_cents":20,"human_feedback":""}
    , c.doc);
}
