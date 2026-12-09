//! Per-project requirement (planner request) counts for the telemetry snapshot: every
//! `intake_jobs` row folded into three numbers, so the snapshot need not carry the jobs.
//! 100% Sans-I/O. Same rules as `projectRequirements` in `web/apps/console/src/lib/overview.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const Ledger = @import("../../core/ledger.zig").Ledger;

pub const Counts = struct {
    project_id: []const u8,
    total: u32 = 0,
    /// Planned, and every ticket that was not cancelled is live.
    done: u32 = 0,
    /// Waiting for the planner, or being planned.
    planning: u32 = 0,
};

pub const Tally = struct {
    /// One entry per ledger project, in ledger order.
    counts: []Counts,
    stages: std.StringHashMapUnmanaged(model.Stage) = .empty,

    /// `arena` owns everything but the ids, which `l` owns.
    pub fn init(arena: Allocator, l: *const Ledger) !Tally {
        var self: Tally = .{ .counts = try arena.alloc(Counts, l.projects.items.len) };
        for (l.projects.items, self.counts) |p, *c| c.* = .{ .project_id = p.id };
        for (l.tickets.items) |t| try self.stages.put(arena, t.id, t.stage);
        return self;
    }

    /// `result` is the job's comma-separated ticket ids once `status` is "done".
    pub fn add(self: *Tally, project_id: []const u8, status: []const u8, result: []const u8) void {
        const c = for (self.counts) |*c| {
            if (std.mem.eql(u8, c.project_id, project_id)) break c;
        } else return;
        c.total += 1;
        if (std.mem.eql(u8, status, "pending") or std.mem.eql(u8, status, "running")) c.planning += 1;
        if (std.mem.eql(u8, status, "done") and self.allLive(result)) c.done += 1;
        limits.assert(c.done + c.planning <= c.total);
    }

    fn allLive(self: *const Tally, ticket_ids: []const u8) bool {
        var live: u32 = 0;
        var it = std.mem.tokenizeAny(u8, ticket_ids, ", ");
        while (it.next()) |id| {
            const stage = self.stages.get(id) orelse continue;
            if (stage == .cancelled) continue;
            if (stage != .live) return false;
            live += 1;
        }
        return live > 0;
    }
};

test "requirement counts: done needs a live ticket and nothing open; cancelled tickets do not count" {
    const gpa = std.testing.allocator;
    var l = Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    _ = try l.registerProject(.{ .id = "Q", .name = "Q", .repo_path = "." });
    for ([_]model.Stage{ .live, .cancelled, .implementing }) |stage| {
        const id = (try l.createTicket("P", "t", "b", .feature, 1, null)).id;
        l.findTicket(id).?.stage = stage;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tally = try Tally.init(arena.allocator(), &l);
    tally.add("P", "done", "P-T1,P-T2"); // done
    tally.add("P", "done", "P-T1,P-T3"); // one still open
    tally.add("P", "done", "P-T2"); // all cancelled
    tally.add("P", "failed", "PlannerAgentFailed");
    tally.add("P", "running", "");
    tally.add("P", "pending", "");
    tally.add("GONE", "pending", "");
    const p = tally.counts[0];
    try std.testing.expectEqual([3]u32{ 6, 1, 2 }, [3]u32{ p.total, p.done, p.planning });
    try std.testing.expectEqual(@as(u32, 0), tally.counts[1].total);
}
