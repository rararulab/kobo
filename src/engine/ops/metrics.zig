//! `GET /metrics`: Prometheus text exposition (format 0.0.4) of the ledger plus the few numbers the
//! runtime gathers (agent availability, the last loop cycle, today's spend). 100% Sans-I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");
const Ledger = @import("../../core/ledger.zig").Ledger;
const agent_connect = @import("../agent/connect.zig");

pub const ProjectCents = struct { project_id: []const u8, cents: u64 };

pub const Inputs = struct {
    now: i64,
    /// Enabled agent profiles per state.
    agents: std.EnumArray(agent_connect.Availability, u32) = .initFill(0),
    /// When the last `kobo loop` cycle finished; 0 = never (rendered as +Inf seconds ago).
    last_loop_at: i64 = 0,
    /// Spend since UTC midnight per project, from the usage table.
    spend_today: []const ProjectCents = &.{},
};

const stages = std.enums.values(model.Stage);
const categories = std.enums.values(model.GateCategory);

pub fn renderAlloc(gpa: Allocator, l: *const Ledger, in: Inputs) ![]u8 {
    limits.assert(in.now > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try renderTotals(gpa, &out, l);
    try renderStages(gpa, &out, l, in.now);
    try renderGates(gpa, &out, l);

    try out.appendSlice(gpa, "# TYPE factory_agents gauge\n");
    for (std.enums.values(agent_connect.Availability)) |st| try out.print(gpa, "factory_agents{{state=\"{s}\"}} {d}\n", .{ @tagName(st), in.agents.get(st) });
    try out.appendSlice(gpa, "# TYPE factory_loop_last_cycle_age_seconds gauge\n");
    if (in.last_loop_at > 0) {
        try out.print(gpa, "factory_loop_last_cycle_age_seconds {d}\n", .{@max(in.now - in.last_loop_at, 0)});
    } else {
        try out.appendSlice(gpa, "factory_loop_last_cycle_age_seconds +Inf\n");
    }
    try out.appendSlice(gpa, "# TYPE factory_spend_today_cents gauge\n");
    for (l.projects.items) |p| try printProject(gpa, &out, p.id, centsFor(in.spend_today, p.id));
    // Spend charged to a project the ledger no longer (or never) had, ad-hoc dispatches included.
    for (in.spend_today) |e| if (l.findProjectConst(e.project_id) == null) try printProject(gpa, &out, e.project_id, e.cents);
    return out.toOwnedSlice(gpa);
}

fn renderTotals(gpa: Allocator, out: *std.ArrayList(u8), l: *const Ledger) !void {
    var open_incidents: u32 = 0;
    for (l.incidents.items) |inc| open_incidents += @intFromBool(inc.status != .resolved);
    var pending: u32 = 0;
    for (l.gates.items) |g| pending += @intFromBool(g.status == .pending);
    try out.print(gpa,
        \\# TYPE factory_projects_total gauge
        \\factory_projects_total {d}
        \\# TYPE factory_tickets_total gauge
        \\factory_tickets_total {d}
        \\# TYPE factory_gates_pending gauge
        \\factory_gates_pending {d}
        \\# TYPE factory_incidents_open gauge
        \\factory_incidents_open {d}
        \\# TYPE factory_releases_total counter
        \\factory_releases_total {d}
        \\# TYPE factory_research_total counter
        \\factory_research_total {d}
        \\
    , .{ l.projects.items.len, l.tickets.items.len, pending, open_incidents, l.releases.items.len, l.research.items.len });
}

/// Tickets per stage; per non-terminal stage the oldest ticket's age; tickets stuck past
/// `stuck_ticket_after_s` without an update.
fn renderStages(gpa: Allocator, out: *std.ArrayList(u8), l: *const Ledger, now: i64) !void {
    var count = [_]u32{0} ** stages.len;
    var oldest = [_]i64{0} ** stages.len;
    var stuck: u32 = 0;
    for (l.tickets.items) |t| {
        const i = @intFromEnum(t.stage);
        count[i] += 1;
        if (t.stage.isTerminal()) continue;
        if (t.created_at > 0) oldest[i] = @max(oldest[i], now - t.created_at);
        if (now - @max(t.updated_at, t.created_at) > limits.stuck_ticket_after_s) stuck += 1;
    }
    try out.appendSlice(gpa, "# TYPE factory_tickets gauge\n");
    for (stages, count) |s, n| try out.print(gpa, "factory_tickets{{stage=\"{s}\"}} {d}\n", .{ @tagName(s), n });
    try out.appendSlice(gpa, "# TYPE factory_ticket_oldest_age_seconds gauge\n");
    for (stages, oldest) |s, age| {
        if (!s.isTerminal()) try out.print(gpa, "factory_ticket_oldest_age_seconds{{stage=\"{s}\"}} {d}\n", .{ @tagName(s), @max(age, 0) });
    }
    try out.print(gpa, "# TYPE factory_tickets_stuck gauge\nfactory_tickets_stuck {d}\n", .{stuck});
}

fn renderGates(gpa: Allocator, out: *std.ArrayList(u8), l: *const Ledger) !void {
    var pending = [_]u32{0} ** categories.len;
    for (l.gates.items) |g| pending[@intFromEnum(g.category)] += @intFromBool(g.status == .pending);
    try out.appendSlice(gpa, "# TYPE factory_gates_pending_by_category gauge\n");
    for (categories, pending) |c, n| try out.print(gpa, "factory_gates_pending_by_category{{category=\"{s}\"}} {d}\n", .{ @tagName(c), n });
}

fn centsFor(rows: []const ProjectCents, project_id: []const u8) u64 {
    for (rows) |e| if (std.mem.eql(u8, e.project_id, project_id)) return e.cents;
    return 0;
}

/// Usage rows without a project: `kobo gateway dispatch` by hand, and rows written before usage
/// recorded the project. Their spend is real. The parentheses keep it apart from project ids.
const unattributed = "(unattributed)";

fn printProject(gpa: Allocator, out: *std.ArrayList(u8), project_id: []const u8, cents: u64) !void {
    try out.appendSlice(gpa, "factory_spend_today_cents{project=\"");
    // Label values escape backslash, quote and newline.
    for (if (project_id.len > 0) project_id else unattributed) |c| switch (c) {
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '"' => try out.appendSlice(gpa, "\\\""),
        '\n' => try out.appendSlice(gpa, "\\n"),
        else => try out.append(gpa, c),
    };
    try out.print(gpa, "\"}} {d}\n", .{cents});
}

test "metrics render stages, ages, stuck tickets, gates, agents, loop age and spend" {
    const gpa = std.testing.allocator;
    var l = Ledger.init(gpa);
    defer l.deinit();
    const t0: i64 = 1_800_000_000;
    l.setClock(t0);
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    _ = try l.registerProject(.{ .id = "Q", .name = "Q", .repo_path = "." });
    _ = try l.createTicket("P", "old", "b", .feature, 1, null);
    l.setClock(t0 + 3600);
    _ = try l.createTicket("P", "new", "b", .feature, 1, null);
    _ = try l.createTicket("P", "done", "b", .feature, 1, null);
    l.findTicket("P-T2").?.stage = .implementing;
    l.findTicket("P-T2").?.updated_at = t0 + 7 * 3600;
    l.findTicket("P-T3").?.stage = .live;

    const body = try renderAlloc(gpa, &l, .{
        .now = t0 + 7 * 3600,
        .agents = .init(.{ .available = 3, .cooling = 1, .not_connected = 2 }),
        .last_loop_at = t0 + 7 * 3600 - 42,
        .spend_today = &.{ .{ .project_id = "P", .cents = 120 }, .{ .project_id = "gone\"x", .cents = 5 }, .{ .project_id = "", .cents = 9 } },
    });
    defer gpa.free(body);
    const want = [_][]const u8{
        "factory_projects_total 2\n",
        "factory_tickets{stage=\"queued\"} 1\n",
        "factory_tickets{stage=\"implementing\"} 1\n",
        "factory_tickets{stage=\"live\"} 1\n",
        "factory_tickets{stage=\"failed\"} 0\n",
        "factory_ticket_oldest_age_seconds{stage=\"queued\"} 25200\n",
        "factory_ticket_oldest_age_seconds{stage=\"implementing\"} 21600\n",
        "factory_ticket_oldest_age_seconds{stage=\"reviewing\"} 0\n",
        "factory_tickets_stuck 1\n", // the queued one: untouched for 7h; `fresh` was just updated
        "factory_gates_pending_by_category{category=\"billing_budget\"} 0\n",
        "factory_agents{state=\"available\"} 3\n",
        "factory_agents{state=\"cooling\"} 1\n",
        "factory_agents{state=\"not_connected\"} 2\n",
        "factory_loop_last_cycle_age_seconds 42\n",
        "factory_spend_today_cents{project=\"P\"} 120\n",
        "factory_spend_today_cents{project=\"Q\"} 0\n",
        "factory_spend_today_cents{project=\"gone\\\"x\"} 5\n",
        "factory_spend_today_cents{project=\"(unattributed)\"} 9\n",
    };
    for (want) |w| {
        if (std.mem.indexOf(u8, body, w) == null) {
            std.debug.print("missing {s} in:\n{s}\n", .{ w, body });
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, body, "oldest_age_seconds{stage=\"live\"}") == null);

    const never = try renderAlloc(gpa, &l, .{ .now = t0 });
    defer gpa.free(never);
    try std.testing.expect(std.mem.indexOf(u8, never, "factory_loop_last_cycle_age_seconds +Inf\n") != null);
}
