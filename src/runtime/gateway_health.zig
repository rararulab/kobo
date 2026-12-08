const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const agent_health = @import("../engine/agent_health.zig");
const AgentProfile = @import("agent_cli.zig").AgentProfile;
const state_db = @import("state_db.zig");

/// Agent health (cooldown, unavailable reason, strikes) persisted one kv row per profile.
/// Every pool worker dispatches through its own `Gateway` and saves the whole `gateway` snapshot,
/// so health kept only there was last-writer-wins: one worker's short cooldown overwrote another
/// worker's long quota cooldown. A row is written by a read-merge-write in a write transaction
/// (`agent_health.mergeHealth`), and on load it overrides the snapshot's copy; a profile with no
/// row yet (an old snapshot) keeps the snapshot's.
const key_prefix = "gateway_health:";

fn keyAlloc(arena: Allocator, profile_id: []const u8) ![]const u8 {
    limits.assert(profile_id.len > 0);
    return std.fmt.allocPrint(arena, key_prefix ++ "{s}", .{profile_id});
}

fn healthOf(prof: *const AgentProfile) agent_health.Health {
    return .{ .cooldown_until = prof.cooldown_until, .unavailable_reason = prof.unavailable_reason, .unavailable_strikes = prof.unavailable_strikes };
}

fn apply(prof: *AgentProfile, h: agent_health.Health) void {
    prof.cooldown_until = h.cooldown_until;
    prof.unavailable_reason = h.unavailable_reason;
    prof.unavailable_strikes = h.unavailable_strikes;
}

fn parse(arena: Allocator, json: []const u8) !agent_health.Health {
    return std.json.parseFromSliceLeaky(agent_health.Health, arena, json, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

/// Overrides each profile's health with its stored row, when it has one. Strings live in `arena`.
pub fn overlay(gpa: Allocator, arena: Allocator, state: *state_db.StateDb, profiles: []AgentProfile) !void {
    for (profiles) |*prof| {
        const raw = try state.getAlloc(gpa, try keyAlloc(arena, prof.id)) orelse continue;
        defer gpa.free(raw);
        apply(prof, try parse(arena, raw));
    }
}

/// Stores `prof`'s health merged with the stored row and leaves `prof` at the merged value.
/// `cleared`: a success just reset it.
pub fn persist(gpa: Allocator, arena: Allocator, state: *state_db.StateDb, prof: *AgentProfile, cleared: bool, now: i64) !void {
    const Merger = struct {
        arena: Allocator,
        mine: agent_health.Health,
        cleared: bool,
        now: i64,
        merged: agent_health.Health = .{},

        pub fn merge(self: *@This(), stored_json: ?[]const u8) ![]const u8 {
            const stored: agent_health.Health = if (stored_json) |j| try parse(self.arena, j) else .{};
            self.merged = agent_health.mergeHealth(stored, self.mine, self.cleared, self.now);
            return std.json.Stringify.valueAlloc(self.arena, self.merged, .{});
        }
    };
    var m: Merger = .{ .arena = arena, .mine = healthOf(prof), .cleared = cleared, .now = now };
    try state.update(gpa, try keyAlloc(arena, prof.id), &m);
    apply(prof, m.merged);
}
