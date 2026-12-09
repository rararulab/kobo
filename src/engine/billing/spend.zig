//! `GET /api/v1/spend`: usage rows folded into per-day x per-project and per-profile totals,
//! with the share of the spend that is a duration estimate rather than a billed cost.

const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const budget = @import("budget.zig");

pub const default_days: u32 = 14;
pub const max_days: u32 = 90;
/// Distinct (day, project) and profile entries one report may hold.
const max_entries: u32 = max_days * limits.max_projects;

/// `days=N` from a query string; default 14, clamped to 1..90.
pub fn parseDays(query: []const u8) u32 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (!std.mem.startsWith(u8, kv, "days=")) continue;
        const n = std.fmt.parseInt(u32, kv["days=".len..], 10) catch return default_days;
        return std.math.clamp(n, 1, max_days);
    }
    return default_days;
}

const Row = struct {
    timestamp: i64 = 0,
    project_id: []const u8 = "",
    profile_id: []const u8 = "",
    agent_kind: []const u8 = "",
    cost_cents: u64 = 0,
    estimated: bool = false,
};

const DayProject = struct { day: i64, project_id: []const u8, cents: u64 = 0, estimated_cents: u64 = 0 };
const ProfileTotal = struct { profile_id: []const u8, agent_kind: []const u8, cents: u64 = 0, estimated_cents: u64 = 0, attempts: u64 = 0 };

pub const Spend = struct {
    arena: std.heap.ArenaAllocator,
    days: u32,
    /// First second of the window: midnight UTC, `days - 1` days before today.
    since: i64,
    total_cents: u64 = 0,
    estimated_cents: u64 = 0,
    by_day: std.ArrayList(DayProject) = .empty,
    by_profile: std.ArrayList(ProfileTotal) = .empty,

    pub fn init(gpa: Allocator, now: i64, days: u32) Spend {
        limits.assert(days >= 1 and days <= max_days);
        const first_day = budget.utcDay(now) - @as(i64, days - 1);
        return .{ .arena = .init(gpa), .days = days, .since = first_day * std.time.s_per_day };
    }

    pub fn deinit(self: *Spend) void {
        self.arena.deinit();
    }

    /// Folds in one usage doc. Rows arrive newest first, so false (stop) on the first row older
    /// than the window. Unparseable rows are skipped.
    pub fn add(self: *Spend, doc: []const u8) !bool {
        var scratch: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
        defer scratch.deinit();
        const row = std.json.parseFromSliceLeaky(Row, scratch.allocator(), doc, .{ .ignore_unknown_fields = true }) catch return true;
        if (row.timestamp < self.since) return false;
        const est: u64 = if (row.estimated) row.cost_cents else 0;
        self.total_cents += row.cost_cents;
        self.estimated_cents += est;
        limits.assert(self.estimated_cents <= self.total_cents);

        const dp = try self.dayEntry(budget.utcDay(row.timestamp), row.project_id);
        dp.cents += row.cost_cents;
        dp.estimated_cents += est;
        const pt = try self.profileEntry(row.profile_id, row.agent_kind);
        pt.cents += row.cost_cents;
        pt.estimated_cents += est;
        pt.attempts += 1;
        return true;
    }

    fn dayEntry(self: *Spend, day: i64, project_id: []const u8) !*DayProject {
        for (self.by_day.items) |*e| if (e.day == day and std.mem.eql(u8, e.project_id, project_id)) return e;
        limits.assert(self.by_day.items.len < max_entries);
        const a = self.arena.allocator();
        try self.by_day.append(a, .{ .day = day, .project_id = try a.dupe(u8, project_id) });
        return &self.by_day.items[self.by_day.items.len - 1];
    }

    fn profileEntry(self: *Spend, profile_id: []const u8, agent_kind: []const u8) !*ProfileTotal {
        for (self.by_profile.items) |*e| if (std.mem.eql(u8, e.profile_id, profile_id)) return e;
        limits.assert(self.by_profile.items.len < max_entries);
        const a = self.arena.allocator();
        try self.by_profile.append(a, .{ .profile_id = try a.dupe(u8, profile_id), .agent_kind = try a.dupe(u8, agent_kind) });
        return &self.by_profile.items[self.by_profile.items.len - 1];
    }

    pub fn toJsonAlloc(self: *Spend, gpa: Allocator) ![]u8 {
        const a = self.arena.allocator();
        const DayOut = struct { day: []const u8, project_id: []const u8, cents: u64, estimated_cents: u64 };
        const days_out = try a.alloc(DayOut, self.by_day.items.len);
        std.mem.sort(DayProject, self.by_day.items, {}, dayLessThan);
        for (self.by_day.items, days_out) |e, *o| o.* = .{ .day = try isoDate(a, e.day), .project_id = e.project_id, .cents = e.cents, .estimated_cents = e.estimated_cents };
        std.mem.sort(ProfileTotal, self.by_profile.items, {}, profileMoreCost);
        const share: f64 = if (self.total_cents == 0) 0 else @as(f64, @floatFromInt(self.estimated_cents)) / @as(f64, @floatFromInt(self.total_cents));
        return std.json.Stringify.valueAlloc(gpa, .{
            .days = self.days,
            .since = self.since,
            .total_cents = self.total_cents,
            .estimated_cents = self.estimated_cents,
            .estimated_share = share,
            .by_day = days_out,
            .by_profile = self.by_profile.items,
        }, .{});
    }
};

fn dayLessThan(_: void, x: DayProject, y: DayProject) bool {
    if (x.day != y.day) return x.day < y.day;
    return std.mem.lessThan(u8, x.project_id, y.project_id);
}

fn profileMoreCost(_: void, x: ProfileTotal, y: ProfileTotal) bool {
    return x.cents > y.cents;
}

fn isoDate(a: Allocator, day: i64) ![]u8 {
    limits.assert(day >= 0);
    const ed: std.time.epoch.EpochDay = .{ .day = @intCast(day) };
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 });
}

test "spend days come from the query, defaulting to 14 and clamped" {
    try std.testing.expectEqual(@as(u32, 14), parseDays(""));
    try std.testing.expectEqual(@as(u32, 7), parseDays("node=x&days=7"));
    try std.testing.expectEqual(@as(u32, 90), parseDays("days=1000"));
    try std.testing.expectEqual(@as(u32, 1), parseDays("days=0"));
    try std.testing.expectEqual(@as(u32, 14), parseDays("days=abc"));
}

test "spend folds usage rows per day x project and per profile, with the estimated share" {
    const gpa = std.testing.allocator;
    const day: i64 = 20_430; // 2025-12-08
    const now = day * std.time.s_per_day + 3600;
    var s = Spend.init(gpa, now, 2);
    defer s.deinit();
    const rows = [_][]const u8{
        "{\"timestamp\":" ++ std.fmt.comptimePrint("{d}", .{day * 86400 + 60}) ++ ",\"project_id\":\"V\",\"profile_id\":\"claude-impl\",\"agent_kind\":\"claude\",\"cost_cents\":30}",
        "{\"timestamp\":" ++ std.fmt.comptimePrint("{d}", .{day * 86400 + 30}) ++ ",\"project_id\":\"V\",\"profile_id\":\"shell\",\"agent_kind\":\"shell\",\"cost_cents\":2,\"estimated\":true}",
        "not json",
        "{\"timestamp\":" ++ std.fmt.comptimePrint("{d}", .{(day - 1) * 86400 + 5}) ++ ",\"project_id\":\"META\",\"profile_id\":\"codex-impl\",\"agent_kind\":\"codex\",\"cost_cents\":8,\"estimated\":true}",
    };
    for (rows) |r| try std.testing.expect(try s.add(r));
    // Older than the window: the scan stops.
    try std.testing.expect(!try s.add("{\"timestamp\":5,\"cost_cents\":999}"));

    const json = try s.toJsonAlloc(gpa);
    defer gpa.free(json);
    try std.testing.expectEqual(@as(u64, 40), s.total_cents);
    try std.testing.expectEqual(@as(u64, 10), s.estimated_cents);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"estimated_share\":0.25") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "{\"day\":\"2025-12-07\",\"project_id\":\"META\",\"cents\":8,\"estimated_cents\":8}") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "{\"day\":\"2025-12-08\",\"project_id\":\"V\",\"cents\":32,\"estimated_cents\":2}") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "{\"profile_id\":\"claude-impl\",\"agent_kind\":\"claude\",\"cents\":30,\"estimated_cents\":0,\"attempts\":1}") != null);
}
