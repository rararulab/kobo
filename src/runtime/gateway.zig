const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const runner = @import("runner.zig");
const RunLog = @import("store/run_log.zig").RunLog;
const agent_health = @import("../engine/agent/health.zig");
const sandbox_mod = @import("sandbox.zig");
const agent_cli = @import("agent/cli.zig");
const agent_usage = @import("../engine/agent/usage.zig");
const cost = @import("../engine/billing/cost.zig");
const state_db = @import("store/state_db.zig");
const gateway_health = @import("gateway/health.zig");

/// Unified Multi-Agent Gateway:
/// Comptime AgentAdapter table decouples CLI protocol differences from routing/failover logic.
/// Profiles and groups persist as the `gateway` key of the state db, agent health one row per
/// profile (`gateway/health.zig`); every attempt appends a row to its `usage` table.
pub const AgentKind = agent_cli.AgentKind;
pub const ApprovalMode = agent_cli.ApprovalMode;
pub const AgentProfile = agent_cli.AgentProfile;

pub const RoutingStrategy = enum {
    failover,
    round_robin,
};

pub const RoutingGroup = struct {
    name: []const u8,
    strategy: RoutingStrategy = .failover,
    cursor: u32 = 0,
    members: []const []const u8,
};

pub const GatewaySnapshot = struct {
    version: u32 = 1,
    profiles: []const AgentProfile = &.{},
    groups: []const RoutingGroup = &.{},
};

pub const UsageRecord = struct {
    timestamp: i64,
    run_id: []const u8,
    group: []const u8,
    profile_id: []const u8,
    agent_kind: []const u8,
    model: []const u8,
    attempt: u32,
    exit_code: u8,
    passed: bool,
    rate_limited: bool,
    duration_ms: i64,
    /// "run:<run_id>": the attempt's row in the `runs` table.
    run_ref: []const u8,
    /// Billed cost of this attempt, or its duration estimate when `estimated`.
    cost_cents: u64 = 0,
    estimated: bool = false,
    /// The project charged for this attempt ("" for ad-hoc dispatches).
    project_id: []const u8 = "",
};

pub const DispatchResult = struct {
    group: []const u8,
    selected_profile_id: []const u8,
    attempts: u32,
    failovers: u32,
    outcome: runner.RunOutcome,

    pub fn deinit(self: *DispatchResult, gpa: Allocator) void {
        self.outcome.deinit(gpa);
    }
};

pub const Gateway = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    state_dir: []const u8,
    state: *state_db.StateDb,
    profiles: std.ArrayList(AgentProfile) = .empty,
    groups: std.ArrayList(RoutingGroup) = .empty,
    /// Recorded on usage rows so spend can be totalled per project.
    project_id: []const u8 = "",

    pub fn init(gpa: Allocator, io: Io, state_dir: []const u8, state: *state_db.StateDb) !Gateway {
        var self: Gateway = .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .state_dir = try gpa.dupe(u8, state_dir),
            .state = state,
        };
        errdefer self.deinit();

        try Io.Dir.cwd().createDirPath(io, state_dir);
        if (!try self.loadIfExists()) {
            try self.seedDefaults();
            try self.save();
        }
        return self;
    }

    pub fn deinit(self: *Gateway) void {
        self.profiles.deinit(self.gpa);
        self.groups.deinit(self.gpa);
        self.arena.deinit();
        self.gpa.free(self.state_dir);
    }

    pub fn nowUnix(self: *const Gateway) i64 {
        return @intCast(@divTrunc(Io.Timestamp.now(self.io, .real).nanoseconds, std.time.ns_per_s));
    }

    pub fn seedDefaults(self: *Gateway) !void {
        const a = self.arena.allocator();
        self.profiles.clearRetainingCapacity();
        try self.profiles.appendSlice(self.gpa, &.{
            .{ .id = try a.dupe(u8, "agy-impl"), .kind = .agy, .approval_mode = .yolo, .print_timeout = try a.dupe(u8, "10m") },
            .{ .id = try a.dupe(u8, "agy-plan"), .kind = .agy, .approval_mode = .plan, .print_timeout = try a.dupe(u8, "5m") },
            .{ .id = try a.dupe(u8, "gemini-impl"), .kind = .gemini, .approval_mode = .yolo },
            .{ .id = try a.dupe(u8, "gemini-plan"), .kind = .gemini, .approval_mode = .plan },
            .{ .id = try a.dupe(u8, "codex-impl"), .kind = .codex, .approval_mode = .yolo },
            .{ .id = try a.dupe(u8, "claude-impl"), .kind = .claude, .approval_mode = .yolo },
        });

        self.groups.clearRetainingCapacity();
        try self.addGroup("implement", &.{ "agy-impl", "gemini-impl", "codex-impl", "claude-impl" });
        try self.addGroup("review", &.{ "agy-plan", "gemini-plan", "codex-impl", "claude-impl" });
        try self.addGroup("research", &.{ "agy-plan", "gemini-plan", "codex-impl" });
        try self.addGroup("sre", &.{ "agy-impl", "gemini-impl", "codex-impl" });
    }

    pub fn addGroup(self: *Gateway, name: []const u8, raw_members: []const []const u8) !void {
        const a = self.arena.allocator();
        var members = try a.alloc([]const u8, raw_members.len);
        for (raw_members, 0..) |m, idx| members[idx] = try a.dupe(u8, m);
        try self.groups.append(self.gpa, .{ .name = try a.dupe(u8, name), .strategy = .failover, .members = members });
    }

    pub fn loadIfExists(self: *Gateway) !bool {
        const raw = try self.state.getAlloc(self.gpa, state_key) orelse return false;
        defer self.gpa.free(raw);
        const snap = try std.json.parseFromSliceLeaky(GatewaySnapshot, self.arena.allocator(), raw, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
        self.profiles.clearRetainingCapacity();
        try self.profiles.appendSlice(self.gpa, snap.profiles);
        try gateway_health.overlay(self.gpa, self.arena.allocator(), self.state, self.profiles.items);
        try gateway_health.overlayEnabled(self.gpa, self.arena.allocator(), self.state, self.profiles.items);
        self.groups.clearRetainingCapacity();
        try self.groups.appendSlice(self.gpa, snap.groups);
        return true;
    }

    pub fn snapshot(self: *const Gateway) GatewaySnapshot {
        return .{ .version = 1, .profiles = self.profiles.items, .groups = self.groups.items };
    }

    pub fn save(self: *const Gateway) !void {
        const json = try std.json.Stringify.valueAlloc(self.gpa, self.snapshot(), .{});
        defer self.gpa.free(json);
        try self.state.put(state_key, json);
    }

    pub fn serializeJsonAlloc(self: *const Gateway, gpa: Allocator) ![]u8 {
        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try std.json.Stringify.value(self.snapshot(), .{ .whitespace = .indent_2 }, &out.writer);
        return out.toOwnedSlice();
    }

    pub fn findProfile(self: *Gateway, id: []const u8) ?*AgentProfile {
        for (self.profiles.items) |*p| if (std.mem.eql(u8, p.id, id)) return p;
        return null;
    }

    pub fn findGroup(self: *Gateway, name: []const u8) ?*RoutingGroup {
        for (self.groups.items) |*g| if (std.mem.eql(u8, g.name, name)) return g;
        return null;
    }

    pub fn dispatch(self: *Gateway, log: *RunLog, group_name: []const u8, cwd: []const u8, prompt: []const u8, base_run_id: []const u8) !DispatchResult {
        return self.dispatchWithSandbox(log, group_name, cwd, prompt, base_run_id, null, .{ .backend = .none });
    }

    pub fn dispatchWithSandbox(
        self: *Gateway,
        log: *RunLog,
        group_name: []const u8,
        cwd: []const u8,
        prompt: []const u8,
        base_run_id: []const u8,
        sb_handle: ?*const sandbox_mod.SandboxHandle,
        sb_policy: sandbox_mod.SandboxPolicy,
    ) !DispatchResult {
        const grp = self.findGroup(group_name) orelse return error.GroupNotFound;
        if (grp.members.len == 0) return error.EmptyRoutingGroup;
        limits.assert(grp.members.len <= limits.max_routing_members);

        var order = try self.collectCandidates(grp);
        defer order.deinit(self.gpa);
        if (order.items.len == 0) return self.emptyCandidatesError(grp);

        var attempts: u32 = 0;
        var unavailable_failures: u32 = 0;
        var last_outcome: ?runner.RunOutcome = null;
        var last_profile_id: []const u8 = order.items[0];
        // Failed attempts are billed too: the step's cost is the sum over its failovers.
        var spent: u64 = 0;

        for (order.items) |pid| {
            const prof = self.findProfile(pid) orelse continue;
            // A sibling on the same account may have just hit quota/auth in this dispatch.
            if (prof.unavailable_reason.len > 0 and prof.cooldown_until > self.nowUnix()) continue;
            attempts += 1;
            last_profile_id = prof.id;

            const run_id = try std.fmt.allocPrint(self.gpa, "{s}-try{d}-{s}", .{ base_run_id, attempts, prof.id });
            defer self.gpa.free(run_id);

            const resume_session = try agent_cli.sessionToResume(self.gpa, self.io, sb_handle, grp.name, prof);
            var outcome = try self.invokeProfile(log, prof, resume_session, cwd, prompt, run_id, sb_handle, sb_policy);
            const charge = cost.charge(outcome.cost_cents, outcome.duration_ms, cost.agentRate(@tagName(prof.kind), prof.cents_per_minute));
            try self.recordUsage(grp.name, prof, run_id, attempts, outcome, charge);
            spent += charge.cents;
            outcome.cost_cents = spent;

            if (outcome.passed) {
                try agent_cli.markSession(self.gpa, self.io, sb_handle, grp.name, prof, outcome.session);
                if (last_outcome) |*prev| prev.deinit(self.gpa);
                prof.cooldown_until = 0;
                prof.unavailable_reason = "";
                prof.unavailable_strikes = 0;
                try gateway_health.persist(self.gpa, self.arena.allocator(), self.state, prof, true, self.nowUnix());
                try self.save();
                return .{ .group = grp.name, .selected_profile_id = prof.id, .attempts = attempts, .failovers = attempts - 1, .outcome = outcome };
            }

            const unavailable = try self.recordFailure(prof, outcome);
            if (unavailable) unavailable_failures += 1;
            if (!unavailable) try agent_cli.markSession(self.gpa, self.io, sb_handle, grp.name, prof, outcome.session);
            if (last_outcome) |*prev| prev.deinit(self.gpa);
            last_outcome = outcome;
        }

        try self.save();
        if (unavailable_failures == attempts) {
            // Every agent is unusable: not the ticket's fault, so don't advance/charge it.
            if (last_outcome) |*prev| prev.deinit(self.gpa);
            return error.AllAgentsUnavailable;
        }
        return .{
            .group = grp.name,
            .selected_profile_id = last_profile_id,
            .attempts = attempts,
            .failovers = if (attempts > 0) attempts - 1 else 0,
            .outcome = last_outcome.?,
        };
    }

    fn recordUsage(self: *const Gateway, group: []const u8, prof: *const AgentProfile, run_id: []const u8, attempt: u32, outcome: runner.RunOutcome, charge: cost.Charge) !void {
        try self.appendUsage(.{
            .timestamp = self.nowUnix(),
            .run_id = run_id,
            .group = group,
            .profile_id = prof.id,
            .agent_kind = @tagName(prof.kind),
            .model = prof.model,
            .attempt = attempt,
            .exit_code = outcome.exit_code,
            .passed = outcome.passed,
            .rate_limited = containsAny(outcome.stdout, outcome.stderr, &rate_limit_markers),
            .duration_ms = outcome.duration_ms,
            .run_ref = outcome.run_ref,
            .cost_cents = charge.cents,
            .estimated = charge.estimated,
            .project_id = self.project_id,
        });
    }

    fn emptyCandidatesError(self: *Gateway, grp: *const RoutingGroup) error{ AllAgentsUnavailable, NoEnabledProfiles } {
        for (grp.members) |pid| if (self.findProfile(pid)) |prof| if (prof.enabled) return error.AllAgentsUnavailable;
        return error.NoEnabledProfiles;
    }

    /// Places a cooldown; returns true when the agent itself (not the task) is unusable.
    fn recordFailure(self: *Gateway, prof: *AgentProfile, outcome: runner.RunOutcome) !bool {
        const health = agent_health.classifyFailure(outcome.exit_code, outcome.stdout, outcome.stderr);
        const now = self.nowUnix();
        if (health.kind == .task) {
            prof.cooldown_until = now + prof.cooldown_secs;
            try gateway_health.persist(self.gpa, self.arena.allocator(), self.state, prof, false, now);
            return false;
        }
        const reason = try std.fmt.allocPrint(self.arena.allocator(), "{s}: {s}", .{ @tagName(health.kind), health.evidence });
        const strikes = @min(prof.unavailable_strikes, 1000) + 1;
        const cooldown = agent_health.cooldownFor(health, strikes);
        // Quota/auth/missing belong to the account+binary, so every profile on it cools down together.
        for (self.profiles.items) |*sib| {
            if (sib.kind != prof.kind or !std.mem.eql(u8, sib.account_dir, prof.account_dir) or !std.mem.eql(u8, sib.bin, prof.bin)) continue;
            sib.cooldown_until = now + cooldown;
            sib.unavailable_reason = reason;
            sib.unavailable_strikes = strikes;
            try gateway_health.persist(self.gpa, self.arena.allocator(), self.state, sib, false, now);
        }
        return true;
    }

    /// Unusable agents in a group with their reasons; empty means at least one agent can run.
    pub fn unavailableSummaryAlloc(self: *Gateway, gpa: Allocator, group_name: []const u8) ![]u8 {
        const grp = self.findGroup(group_name) orelse return error.GroupNotFound;
        var order = try self.collectCandidates(grp);
        defer order.deinit(self.gpa);
        if (order.items.len > 0) return gpa.dupe(u8, "");
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        const now = self.nowUnix();
        for (grp.members) |pid| {
            const prof = self.findProfile(pid) orelse continue;
            if (!prof.enabled) continue;
            try out.writer.print("\n    - {s}: {s} (retry in {d}m)", .{ prof.id, prof.unavailable_reason, @divTrunc(prof.cooldown_until - now + 59, 60) });
        }
        return out.toOwnedSlice();
    }

    /// True when at least one enabled member of `group_name` is not in a quota/auth cooldown,
    /// i.e. a dispatch could reach a real agent. Unknown groups count as unavailable.
    pub fn groupAvailable(self: *Gateway, group_name: []const u8) bool {
        const grp = self.findGroup(group_name) orelse return false;
        const now = self.nowUnix();
        for (grp.members) |pid| if (self.findProfile(pid)) |prof| {
            const unusable = prof.cooldown_until > now and prof.unavailable_reason.len > 0;
            if (prof.enabled and !unusable) return true;
        };
        return false;
    }

    fn collectCandidates(self: *Gateway, grp: *RoutingGroup) !std.ArrayList([]const u8) {
        const now = self.nowUnix();
        var order: std.ArrayList([]const u8) = .empty;
        errdefer order.deinit(self.gpa);

        const len_u32: u32 = @intCast(grp.members.len);
        const start_idx: usize = if (grp.strategy == .round_robin) @intCast(grp.cursor % len_u32) else 0;
        if (grp.strategy == .round_robin) grp.cursor = (grp.cursor + 1) % len_u32;

        // Pass 1: healthy profiles; Pass 2: cooled-down fallback profiles.
        inline for (.{ true, false }) |want_healthy| {
            for (0..grp.members.len) |offset| {
                const pid = grp.members[(start_idx + offset) % grp.members.len];
                if (self.findProfile(pid)) |prof| {
                    const is_healthy = prof.cooldown_until <= now;
                    const is_unusable = !is_healthy and prof.unavailable_reason.len > 0;
                    if (prof.enabled and !is_unusable and is_healthy == want_healthy) try order.append(self.gpa, pid);
                }
            }
        }
        return order;
    }

    fn resolveBinaryAlloc(self: *const Gateway, prof: *const AgentProfile, default_name: []const u8) ![]u8 {
        if (prof.bin.len > 0) return self.gpa.dupe(u8, prof.bin);
        return self.gpa.dupe(u8, default_name);
    }

    fn invokeProfile(
        self: *const Gateway,
        log: *RunLog,
        prof: *const AgentProfile,
        resume_session: agent_cli.Resume,
        cwd: []const u8,
        prompt: []const u8,
        run_id: []const u8,
        sb_handle: ?*const sandbox_mod.SandboxHandle,
        sb_policy: sandbox_mod.SandboxPolicy,
    ) !runner.RunOutcome {
        const adapter = agent_cli.adapterFor(prof.kind);
        const bin = try self.resolveBinaryAlloc(prof, adapter.default_bin);
        defer self.gpa.free(bin);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        // A shell profile runs the prompt as a script: nothing may be added to it.
        const full_prompt = if (prof.kind == .shell) try self.gpa.dupe(u8, prompt) else try std.fmt.allocPrint(self.gpa, "{s}\n\nThis run is stopped after {d} minutes; plan to finish and check your work within that.", .{ prompt, agent_cli.timeLimitMinutes(prof) });
        defer self.gpa.free(full_prompt);
        try adapter.appendArgsFn(self.gpa, &argv, prof, bin, full_prompt);
        switch (resume_session) {
            .fresh => {},
            .latest => try argv.insertSlice(self.gpa, 1, adapter.resume_flags),
            .id => |*id| try argv.insertSlice(self.gpa, 1, &.{ "--resume", id }),
        }

        const env_buf = [_]runner.EnvKV{.{ .key = adapter.account_env_key, .value = prof.account_dir }};
        const envs: []const runner.EnvKV = if (prof.account_dir.len > 0 and adapter.account_env_key.len > 0) &env_buf else &.{};

        var prof_policy = sb_policy;
        prof_policy.agent_profile = prof.id;
        var outcome = if (sb_handle) |h|
            try sandbox_mod.execInSandbox(self.gpa, self.io, h, prof_policy, argv.items, log, run_id, prompt, envs)
        else
            try runner.runArgv(self.gpa, self.io, argv.items, cwd, log, run_id, prompt, envs);
        if (resume_session == .id and !outcome.passed and std.mem.indexOf(u8, outcome.stderr, "No conversation found") != null) {
            // The session file is gone (a new agent home): start over instead of failing the ticket.
            outcome.deinit(self.gpa);
            return self.invokeProfile(log, prof, .fresh, cwd, prompt, run_id, sb_handle, sb_policy);
        }
        if (adapter.cost_envelope) try unwrapCostEnvelope(self.gpa, &outcome);
        return outcome;
    }

    fn appendUsage(self: *const Gateway, rec: UsageRecord) !void {
        try appendUsageRecord(self.gpa, self.state, rec);
    }
};

/// Appends one usage row; shell steps (`step_cost.zig`) record theirs here too.
pub fn appendUsageRecord(gpa: Allocator, state: *state_db.StateDb, rec: UsageRecord) !void {
    const doc = try std.json.Stringify.valueAlloc(gpa, rec, .{});
    defer gpa.free(doc);
    try state.appendUsage(doc);
}

/// The state db key holding the `GatewaySnapshot` JSON.
const state_key = state_db.StateDb.gateway_key;

/// Replaces an envelope's stdout with its final text (what prompts/parsers expect) and records
/// the cost. The run log keeps the raw output.
fn unwrapCostEnvelope(gpa: Allocator, outcome: *runner.RunOutcome) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const r = agent_usage.parseClaudeJson(arena.allocator(), outcome.stdout) orelse return;
    const text = try gpa.dupe(u8, r.text);
    gpa.free(outcome.stdout);
    outcome.stdout = text;
    outcome.cost_cents = r.cost_cents;
    outcome.session = r.session;
}

const rate_limit_markers = [_][]const u8{ "429", "RESOURCE_EXHAUSTED", "rate limit", "Rate limit", "quota", "Quota", "Too Many Requests", "overloaded" };
const store_mod = @import("store.zig");

fn containsAny(stdout: []const u8, stderr: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        if (std.mem.indexOf(u8, stderr, n) != null or std.mem.indexOf(u8, stdout, n) != null) return true;
    }
    return false;
}

test "gateway failover skips rate-limited primary, places cooldown, and succeeds on backup" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-gateway";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    var gw = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw.deinit();

    const a = gw.arena.allocator();
    gw.profiles.clearRetainingCapacity();
    try gw.profiles.appendSlice(gpa, &.{
        // A rate limit cools down the whole account, so the backup is on another one.
        .{ .id = try a.dupe(u8, "primary-429"), .kind = .shell, .account_dir = try a.dupe(u8, "/acct-a"), .shell_cmd = try a.dupe(u8, "echo 'HTTP 429 RESOURCE_EXHAUSTED' >&2; exit 1"), .cooldown_secs = 300 },
        .{ .id = try a.dupe(u8, "backup-ok"), .kind = .shell, .account_dir = try a.dupe(u8, "/acct-b"), .shell_cmd = try a.dupe(u8, "echo 'backup-agent-succeeded'"), .cooldown_secs = 300 },
    });
    gw.groups.clearRetainingCapacity();
    try gw.addGroup("implement", &.{ "primary-429", "backup-ok" });
    try gw.save();

    var res1 = try gw.dispatch(store.runs, "implement", ".", "fix bug", "gw-test-1");
    defer res1.deinit(gpa);
    try std.testing.expect(res1.outcome.passed);
    try std.testing.expectEqualStrings("backup-ok", res1.selected_profile_id);
    try std.testing.expectEqual(@as(u32, 1), res1.failovers);
    try std.testing.expect(std.mem.startsWith(u8, gw.findProfile("primary-429").?.unavailable_reason, "quota: "));

    var res2 = try gw.dispatch(store.runs, "implement", ".", "fix bug 2", "gw-test-2");
    defer res2.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), res2.failovers);
    // No CLI-reported cost: every attempt row carries a duration estimate, flagged as such.
    const tail = try store.state.usageTailJsonAlloc(gpa, 10);
    defer gpa.free(tail);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, tail, "\"estimated\":true"));
}

test "gateway reads claude's billed cost, sums it over failovers, and hands on the final text" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-gateway-cost";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, tmp_dir);
    // A fake `claude` that needs the time limit in its prompt: the first call fails, the second passes.
    const script = tmp_dir ++ "/fake_claude.sh";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script, .flags = .{ .permissions = .executable_file }, .data =
        \\#!/bin/sh
        \\case "$2" in *"stopped after 45 minutes"*) ;; *) exit 9 ;; esac
        \\if [ -f "$0.ran" ]; then echo '{"type":"result","result":"final text","total_cost_usd":0.25}'; exit 0; fi
        \\touch "$0.ran"; echo '{"type":"result","is_error":true,"result":"tests failed","total_cost_usd":0.101}'; exit 1
    });

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    var gw = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw.deinit();
    const a = gw.arena.allocator();
    gw.profiles.clearRetainingCapacity();
    try gw.profiles.appendSlice(gpa, &.{
        .{ .id = try a.dupe(u8, "claude-a"), .kind = .claude, .bin = try a.dupe(u8, script) },
        .{ .id = try a.dupe(u8, "claude-b"), .kind = .claude, .bin = try a.dupe(u8, script) },
    });
    gw.groups.clearRetainingCapacity();
    try gw.addGroup("implement", &.{ "claude-a", "claude-b" });

    var res = try gw.dispatch(store.runs, "implement", ".", "fix it", "gw-cost-1");
    defer res.deinit(gpa);
    try std.testing.expect(res.outcome.passed);
    try std.testing.expectEqualStrings("final text", res.outcome.stdout);
    try std.testing.expectEqual(@as(?u64, 11 + 25), res.outcome.cost_cents);
}

test "gateway refuses to dispatch while every agent is unavailable and reports why" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-gateway-unavailable";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    var gw = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw.deinit();
    const a = gw.arena.allocator();
    gw.profiles.clearRetainingCapacity();
    try gw.profiles.appendSlice(gpa, &.{
        .{ .id = try a.dupe(u8, "quota"), .kind = .shell, .shell_cmd = try a.dupe(u8, "echo 'Individual quota reached. Resets in 2h' >&2; exit 3") },
        .{ .id = try a.dupe(u8, "auth"), .kind = .shell, .shell_cmd = try a.dupe(u8, "echo 'API Error: 401 authentication_error' ; exit 1") },
    });
    gw.groups.clearRetainingCapacity();
    try gw.addGroup("implement", &.{ "quota", "auth" });

    const none = try gw.unavailableSummaryAlloc(gpa, "implement");
    defer gpa.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    try std.testing.expectError(error.AllAgentsUnavailable, gw.dispatch(store.runs, "implement", ".", "fix", "gw-unavail-1"));
    try std.testing.expectError(error.AllAgentsUnavailable, gw.dispatch(store.runs, "implement", ".", "fix", "gw-unavail-2"));

    const why = try gw.unavailableSummaryAlloc(gpa, "implement");
    defer gpa.free(why);
    try std.testing.expect(std.mem.indexOf(u8, why, "quota: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, why, "auth: ") != null);
}

test "gateway shares quota/auth health across profiles on the same account" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-gateway-accounts";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    var gw = try Gateway.init(gpa, io, tmp_dir, &store.state);
    defer gw.deinit();
    const a = gw.arena.allocator();
    const quota_cmd = try a.dupe(u8, "echo 'Individual quota reached. Resets in 2h' >&2; exit 3");
    gw.profiles.clearRetainingCapacity();
    try gw.profiles.appendSlice(gpa, &.{
        .{ .id = try a.dupe(u8, "acct1-impl"), .kind = .shell, .account_dir = try a.dupe(u8, "/acct1"), .shell_cmd = quota_cmd },
        .{ .id = try a.dupe(u8, "acct1-plan"), .kind = .shell, .account_dir = try a.dupe(u8, "/acct1"), .shell_cmd = quota_cmd },
        .{ .id = try a.dupe(u8, "acct2-impl"), .kind = .shell, .account_dir = try a.dupe(u8, "/acct2"), .shell_cmd = try a.dupe(u8, "echo done") },
    });
    gw.groups.clearRetainingCapacity();
    try gw.addGroup("implement", &.{ "acct1-impl", "acct1-plan", "acct2-impl" });

    var res = try gw.dispatch(store.runs, "implement", ".", "fix", "gw-acct-1");
    defer res.deinit(gpa);
    // acct1-plan is skipped (its account already hit quota), so the pool fails over straight to acct2.
    try std.testing.expectEqualStrings("acct2-impl", res.selected_profile_id);
    try std.testing.expectEqual(@as(u32, 2), res.attempts);
    try std.testing.expect(gw.findProfile("acct1-plan").?.unavailable_reason.len > 0);
}
