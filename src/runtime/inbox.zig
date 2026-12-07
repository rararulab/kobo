const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const feedback = @import("../engine/feedback.zig");
const store_mod = @import("store.zig");
const driver = @import("driver.zig");

/// Platform command inbox. `kobo serve` never writes the ledger: each mutating request becomes one
/// file `<state_dir>/inbox/<nanos>-<op>.json` (tmp + rename, so a reader never sees half a file).
/// The loop drains it at the start of each cycle in its own process, so a long cycle can no longer
/// overwrite a ticket or approval that arrived mid-run.
pub const CreateTicketReq = struct {
    project_id: []const u8,
    title: []const u8,
    brief: []const u8 = "",
    kind: []const u8 = "feature",
    priority: u8 = 2,
    budget_cents: ?u64 = null,
    blocked_by: []const []const u8 = &.{},
};
pub const IntakeReq = struct { project_id: []const u8, requirement: []const u8 };
pub const ResolveGateReq = struct { gate_id: []const u8, approve: bool, note: []const u8 = "Resolved via platform", extra_budget_cents: u64 = 0 };
pub const CommentReq = struct { ticket_id: []const u8, body: []const u8, actor: []const u8 = "platform" };

pub const Op = enum { create_ticket, intake, resolve_gate, comment };

pub const DrainSummary = struct { applied: u32 = 0, failed: u32 = 0, deferred: u32 = 0 };

const max_inbox_scan: usize = 256;

/// Rejects malformed bodies up front so the caller gets a 400 instead of a silent drop later.
pub fn validate(gpa: Allocator, op: Op, body: []const u8) bool {
    return switch (op) {
        .create_ticket => parses(CreateTicketReq, gpa, body, struct {
            fn ok(v: CreateTicketReq) bool {
                return v.title.len > 0 and v.blocked_by.len <= limits.max_ticket_deps;
            }
        }.ok),
        .intake => parses(IntakeReq, gpa, body, struct {
            fn ok(v: IntakeReq) bool {
                return v.requirement.len > 0;
            }
        }.ok),
        .resolve_gate => parses(ResolveGateReq, gpa, body, struct {
            fn ok(v: ResolveGateReq) bool {
                return v.gate_id.len > 0;
            }
        }.ok),
        .comment => parses(CommentReq, gpa, body, struct {
            fn ok(v: CommentReq) bool {
                return v.ticket_id.len > 0 and std.mem.trim(u8, v.body, " \t\r\n").len > 0;
            }
        }.ok),
    };
}

fn parses(comptime T: type, gpa: Allocator, body: []const u8, comptime ok: fn (T) bool) bool {
    var p = std.json.parseFromSlice(T, gpa, body, .{ .ignore_unknown_fields = true }) catch return false;
    defer p.deinit();
    return ok(p.value);
}

pub fn enqueue(gpa: Allocator, io: Io, state_dir: []const u8, op: Op, body: []const u8) ![]u8 {
    limits.assert(body.len > 0);
    const dir = try std.fmt.allocPrint(gpa, "{s}/inbox", .{state_dir});
    defer gpa.free(dir);
    try Io.Dir.cwd().createDirPath(io, dir);
    const nanos: u96 = @intCast(Io.Clock.now(.real, io).nanoseconds);
    const name = try std.fmt.allocPrint(gpa, "{d:0>24}-{s}.json", .{ nanos, @tagName(op) });
    errdefer gpa.free(name);
    const tmp = try std.fmt.allocPrint(gpa, "{s}/.tmp-{s}", .{ dir, name });
    defer gpa.free(tmp);
    const final = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
    defer gpa.free(final);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = body });
    try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), final, io);
    return name;
}

/// Applies queued commands oldest first. An intake that finds no available agent stays queued for
/// the next cycle; any other failure is recorded as an `inbox.failed` event and the file removed.
pub fn drain(store: *store_mod.Store) !DrainSummary {
    const gpa = store.gpa;
    const io = store.io;
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/inbox", .{store.state_dir});
    defer gpa.free(dir_path);
    var names = try listQueued(gpa, io, dir_path);
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }

    var sum: DrainSummary = .{};
    for (names.items) |name| {
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_path, name });
        defer gpa.free(path);
        const body = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024)) catch continue;
        defer gpa.free(body);
        const op = opFromName(name) orelse {
            sum.failed += 1;
            Io.Dir.cwd().deleteFile(io, path) catch {};
            continue;
        };
        applyOne(store, op, body) catch |err| {
            if (err == error.AllAgentsUnavailable or err == error.NoEnabledProfiles) {
                sum.deferred += 1;
                continue;
            }
            sum.failed += 1;
            try store.ledger.appendEvent("inbox.failed", "platform", "", name, @errorName(err));
            try store.save();
            Io.Dir.cwd().deleteFile(io, path) catch {};
            continue;
        };
        sum.applied += 1;
        try store.save();
        Io.Dir.cwd().deleteFile(io, path) catch {};
    }
    limits.assert(sum.applied + sum.failed + sum.deferred <= names.items.len);
    return sum;
}

fn listQueued(gpa: Allocator, io: Io, dir_path: []const u8) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return names;
    defer dir.close(io);
    var it = dir.iterate();
    for (0..max_inbox_scan) |_| {
        const entry = (try it.next(io)) orelse break;
        if (entry.kind != .file or std.mem.startsWith(u8, entry.name, ".")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return names;
}

fn opFromName(name: []const u8) ?Op {
    const dash = std.mem.indexOfScalar(u8, name, '-') orelse return null;
    if (!std.mem.endsWith(u8, name, ".json")) return null;
    return std.meta.stringToEnum(Op, name[dash + 1 .. name.len - ".json".len]);
}

fn applyOne(store: *store_mod.Store, op: Op, body: []const u8) !void {
    const gpa = store.gpa;
    store.syncClock();
    switch (op) {
        .create_ticket => {
            var p = try std.json.parseFromSlice(CreateTicketReq, gpa, body, .{ .ignore_unknown_fields = true });
            defer p.deinit();
            const v = p.value;
            const t = try store.ledger.createTicket(v.project_id, v.title, if (v.brief.len > 0) v.brief else v.title, model.ticketKindFromString(v.kind) orelse .feature, @min(@as(u8, 3), v.priority), v.budget_cents);
            if (v.blocked_by.len > 0) try store.ledger.setBlockedBy(t.id, v.blocked_by);
        },
        .intake => {
            var p = try std.json.parseFromSlice(IntakeReq, gpa, body, .{ .ignore_unknown_fields = true });
            defer p.deinit();
            var res = try driver.intakeRequirement(store, p.value.project_id, p.value.requirement, null);
            res.deinit(gpa);
        },
        .resolve_gate => {
            var p = try std.json.parseFromSlice(ResolveGateReq, gpa, body, .{ .ignore_unknown_fields = true });
            defer p.deinit();
            _ = try store.ledger.resolveHumanGate(p.value.gate_id, p.value.approve, p.value.note, p.value.extra_budget_cents);
        },
        .comment => {
            var p = try std.json.parseFromSlice(CommentReq, gpa, body, .{ .ignore_unknown_fields = true });
            defer p.deinit();
            try feedback.applyPlatformComment(&store.ledger, p.value.ticket_id, p.value.actor, p.value.body);
        },
    }
}

test "inbox queues platform commands and the loop applies them in order" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-inbox";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    try store.save();

    try std.testing.expect(!validate(gpa, .create_ticket, "{\"project_id\":\"P\",\"title\":\"\"}"));
    try std.testing.expect(!validate(gpa, .comment, "not json"));
    const bodies = [_]struct { Op, []const u8 }{
        .{ .create_ticket, "{\"project_id\":\"P\",\"title\":\"Schema\"}" },
        .{ .create_ticket, "{\"project_id\":\"P\",\"title\":\"API\",\"blocked_by\":[\"P-T1\"]}" },
        .{ .comment, "{\"ticket_id\":\"P-T2\",\"body\":\"Use v2 routes\",\"actor\":\"boss\"}" },
        .{ .create_ticket, "{\"project_id\":\"NOPE\",\"title\":\"Lost\"}" },
    };
    for (bodies) |b| {
        try std.testing.expect(validate(gpa, b[0], b[1]));
        gpa.free(try enqueue(gpa, io, tmp_dir, b[0], b[1]));
    }

    const sum = try drain(&store);
    try std.testing.expectEqual(@as(u32, 3), sum.applied);
    try std.testing.expectEqual(@as(u32, 1), sum.failed);
    const api = store.ledger.findTicket("P-T2").?;
    try std.testing.expectEqualStrings("P-T1", api.blocked_by[0]);
    try std.testing.expectEqualStrings("- @boss: Use v2 routes", api.human_feedback);

    // Drained files are gone; a second drain is a no-op, and the result survived a save/reload.
    const again = try drain(&store);
    try std.testing.expectEqual(@as(u32, 0), again.applied + again.failed);
    var fresh = try store_mod.Store.init(gpa, io, tmp_dir);
    defer fresh.deinit();
    try fresh.reload();
    try std.testing.expect(fresh.ledger.findTicket("P-T2") != null);
}
