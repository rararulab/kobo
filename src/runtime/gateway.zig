const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const runner = @import("runner.zig");
const agent_health = @import("../engine/agent_health.zig");
const sandbox_mod = @import("sandbox.zig");

/// Unified Multi-Agent Gateway (inspired by yetone/magpie):
/// Comptime AgentAdapter table decouples CLI protocol differences from routing/failover logic.
pub const AgentKind = enum {
    agy,
    gemini,
    codex,
    claude,
    goose,
    shell,
};

pub const ApprovalMode = enum {
    default,
    plan,
    auto_edit,
    yolo,
};

pub const RoutingStrategy = enum {
    failover,
    round_robin,
};

pub const AgentProfile = struct {
    id: []const u8,
    kind: AgentKind,
    bin: []const u8 = "",
    model: []const u8 = "",
    approval_mode: ApprovalMode = .default,
    print_timeout: []const u8 = "5m",
    magpie_endpoint: []const u8 = "",
    /// Account pool: the agent's config dir (absolute, under ~/.kobo/accounts/ so the sandbox can write
    /// refreshed tokens). Injected as the adapter's account_env_key; "" uses the CLI's default login.
    /// Profiles sharing (kind, account_dir) share quota/auth health.
    account_dir: []const u8 = "",
    shell_cmd: []const u8 = "",
    cooldown_secs: i64 = 120,
    cooldown_until: i64 = 0,
    /// Non-empty while the agent itself is unusable (quota/auth/missing binary); skipped until cooldown_until.
    unavailable_reason: []const u8 = "",
    enabled: bool = true,
};

pub const RoutingGroup = struct {
    name: []const u8,
    strategy: RoutingStrategy = .failover,
    cursor: u32 = 0,
    members: []const []const u8,
};

pub const GatewaySnapshot = struct {
    version: u32 = 1,
    default_magpie_endpoint: []const u8 = "",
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
    receipt_path: []const u8,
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

/// Declarative per-CLI adapter contract (replaces inline switch monoliths).
const AgentAdapter = struct {
    default_bin: []const u8,
    magpie_env_key: []const u8,
    account_env_key: []const u8 = "",
    appendArgsFn: *const fn (gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void,
};

fn adapterFor(kind: AgentKind) AgentAdapter {
    return switch (kind) {
        .agy => .{ .default_bin = "agy", .magpie_env_key = "MAGPIE_BASE_URL", .appendArgsFn = appendAgyArgs },
        .gemini => .{ .default_bin = "gemini", .magpie_env_key = "GOOGLE_GEMINI_BASE_URL", .appendArgsFn = appendGeminiArgs },
        .codex => .{ .default_bin = "codex", .magpie_env_key = "OPENAI_BASE_URL", .account_env_key = "CODEX_HOME", .appendArgsFn = appendCodexArgs },
        .claude => .{ .default_bin = "claude", .magpie_env_key = "ANTHROPIC_BASE_URL", .account_env_key = "CLAUDE_CONFIG_DIR", .appendArgsFn = appendClaudeArgs },
        .goose => .{ .default_bin = "goose", .magpie_env_key = "OPENAI_BASE_URL", .appendArgsFn = appendGooseArgs },
        .shell => .{ .default_bin = "/bin/sh", .magpie_env_key = "MAGPIE_BASE_URL", .appendArgsFn = appendShellArgs },
    };
}

fn appendAgyArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "-p", prompt, "--output-format", "text" });
    if (prof.print_timeout.len > 0) try argv.appendSlice(gpa, &.{ "--print-timeout", prof.print_timeout });
    switch (prof.approval_mode) {
        .plan => try argv.appendSlice(gpa, &.{ "--mode", "plan", "--dangerously-skip-permissions" }),
        .yolo => try argv.appendSlice(gpa, &.{ "--mode", "auto", "--dangerously-skip-permissions" }),
        .auto_edit, .default => try argv.appendSlice(gpa, &.{ "--mode", "accept-edits" }),
    }
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "--model", prof.model });
}

fn appendGeminiArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "--skip-trust", "-p", prompt, "--approval-mode", @tagName(prof.approval_mode), "-o", "text" });
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "-m", prof.model });
}

fn appendCodexArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "exec" });
    if (prof.approval_mode == .yolo or prof.approval_mode == .auto_edit) try argv.append(gpa, "--full-auto");
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "-m", prof.model });
    try argv.append(gpa, prompt);
}

fn appendClaudeArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "-p", prompt });
    if (prof.model.len > 0) try argv.appendSlice(gpa, &.{ "--model", prof.model });
}

fn appendGooseArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), _: *const AgentProfile, bin: []const u8, prompt: []const u8) Allocator.Error!void {
    try argv.appendSlice(gpa, &.{ bin, "run", "-t", prompt });
}

fn appendShellArgs(gpa: Allocator, argv: *std.ArrayList([]const u8), prof: *const AgentProfile, _: []const u8, prompt: []const u8) Allocator.Error!void {
    const cmd = if (prof.shell_cmd.len > 0) prof.shell_cmd else prompt;
    try argv.appendSlice(gpa, &.{ "/bin/sh", "-c", cmd });
}

pub const Gateway = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    state_dir: []const u8,
    default_magpie_endpoint: []const u8 = "",
    profiles: std.ArrayList(AgentProfile) = .empty,
    groups: std.ArrayList(RoutingGroup) = .empty,

    pub fn init(gpa: Allocator, io: Io, state_dir: []const u8) !Gateway {
        var self: Gateway = .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .state_dir = try gpa.dupe(u8, state_dir),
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

    fn nowUnix(self: *const Gateway) i64 {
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

    fn addGroup(self: *Gateway, name: []const u8, raw_members: []const []const u8) !void {
        const a = self.arena.allocator();
        var members = try a.alloc([]const u8, raw_members.len);
        for (raw_members, 0..) |m, idx| members[idx] = try a.dupe(u8, m);
        try self.groups.append(self.gpa, .{ .name = try a.dupe(u8, name), .strategy = .failover, .members = members });
    }

    pub fn loadIfExists(self: *Gateway) !bool {
        const path = try std.fmt.allocPrint(self.gpa, "{s}/gateway.json", .{self.state_dir});
        defer self.gpa.free(path);

        var file = Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer file.close(self.io);

        const stat = try file.stat(self.io);
        if (stat.size == 0) return false;
        const buf = try self.gpa.alloc(u8, @intCast(stat.size));
        defer self.gpa.free(buf);
        const n = try file.readPositionalAll(self.io, buf, 0);

        const snap = try std.json.parseFromSliceLeaky(GatewaySnapshot, self.arena.allocator(), buf[0..n], .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
        self.default_magpie_endpoint = snap.default_magpie_endpoint;
        self.profiles.clearRetainingCapacity();
        try self.profiles.appendSlice(self.gpa, snap.profiles);
        self.groups.clearRetainingCapacity();
        try self.groups.appendSlice(self.gpa, snap.groups);
        return true;
    }

    pub fn snapshot(self: *const Gateway) GatewaySnapshot {
        return .{ .version = 1, .default_magpie_endpoint = self.default_magpie_endpoint, .profiles = self.profiles.items, .groups = self.groups.items };
    }

    pub fn save(self: *const Gateway) !void {
        const path = try std.fmt.allocPrint(self.gpa, "{s}/gateway.json", .{self.state_dir});
        defer self.gpa.free(path);
        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try std.json.Stringify.value(self.snapshot(), .{ .whitespace = .indent_2 }, &out.writer);
        try out.writer.writeByte('\n');

        var atomic = try Io.Dir.cwd().createFileAtomic(self.io, path, .{ .make_path = true, .replace = true });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, out.written());
        try atomic.replace(self.io);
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

    pub fn dispatch(self: *Gateway, group_name: []const u8, cwd: []const u8, prompt: []const u8, base_run_id: []const u8) !DispatchResult {
        return self.dispatchWithSandbox(group_name, cwd, prompt, base_run_id, null, .{ .backend = .none });
    }

    pub fn dispatchWithSandbox(
        self: *Gateway,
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

        for (order.items) |pid| {
            const prof = self.findProfile(pid) orelse continue;
            // A sibling on the same account may have just hit quota/auth in this dispatch.
            if (prof.unavailable_reason.len > 0 and prof.cooldown_until > self.nowUnix()) continue;
            attempts += 1;
            last_profile_id = prof.id;

            const run_id = try std.fmt.allocPrint(self.gpa, "{s}-try{d}-{s}", .{ base_run_id, attempts, prof.id });
            defer self.gpa.free(run_id);

            const outcome = try self.invokeProfile(prof, cwd, prompt, run_id, sb_handle, sb_policy);
            try self.recordUsage(grp.name, prof, run_id, attempts, outcome);

            if (outcome.passed) {
                if (last_outcome) |*prev| prev.deinit(self.gpa);
                prof.cooldown_until = 0;
                prof.unavailable_reason = "";
                try self.save();
                return .{ .group = grp.name, .selected_profile_id = prof.id, .attempts = attempts, .failovers = attempts - 1, .outcome = outcome };
            }

            if (try self.recordFailure(prof, outcome)) unavailable_failures += 1;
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

    fn recordUsage(self: *const Gateway, group: []const u8, prof: *const AgentProfile, run_id: []const u8, attempt: u32, outcome: runner.RunOutcome) !void {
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
            .receipt_path = outcome.receipt_path,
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
            return false;
        }
        const reason = try std.fmt.allocPrint(self.arena.allocator(), "{s}: {s}", .{ @tagName(health.kind), health.evidence });
        // Quota/auth/missing belong to the account+binary, so every profile on it cools down together.
        for (self.profiles.items) |*sib| {
            if (sib.kind != prof.kind or !std.mem.eql(u8, sib.account_dir, prof.account_dir) or !std.mem.eql(u8, sib.bin, prof.bin)) continue;
            sib.cooldown_until = now + health.cooldown_secs;
            sib.unavailable_reason = reason;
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
        prof: *const AgentProfile,
        cwd: []const u8,
        prompt: []const u8,
        run_id: []const u8,
        sb_handle: ?*const sandbox_mod.SandboxHandle,
        sb_policy: sandbox_mod.SandboxPolicy,
    ) !runner.RunOutcome {
        const adapter = adapterFor(prof.kind);
        const bin = try self.resolveBinaryAlloc(prof, adapter.default_bin);
        defer self.gpa.free(bin);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try adapter.appendArgsFn(self.gpa, &argv, prof, bin, prompt);

        const endpoint = if (prof.magpie_endpoint.len > 0) prof.magpie_endpoint else self.default_magpie_endpoint;
        var env_buf: [2]runner.EnvKV = undefined;
        var env_len: usize = 0;
        if (endpoint.len > 0) {
            env_buf[env_len] = .{ .key = adapter.magpie_env_key, .value = endpoint };
            env_len += 1;
        }
        if (prof.account_dir.len > 0 and adapter.account_env_key.len > 0) {
            env_buf[env_len] = .{ .key = adapter.account_env_key, .value = prof.account_dir };
            env_len += 1;
        }
        const envs = env_buf[0..env_len];

        if (sb_handle) |h| {
            return sandbox_mod.execInSandbox(self.gpa, self.io, h, sb_policy, argv.items, self.state_dir, run_id, prompt, envs);
        }
        return runner.runArgv(self.gpa, self.io, argv.items, cwd, self.state_dir, run_id, prompt, envs);
    }

    fn appendUsage(self: *const Gateway, rec: UsageRecord) !void {
        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try std.json.Stringify.value(rec, .{}, &out.writer);
        try out.writer.writeByte('\n');

        const path = try std.fmt.allocPrint(self.gpa, "{s}/gateway.usage.jsonl", .{self.state_dir});
        defer self.gpa.free(path);
        var file = try Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false });
        defer file.close(self.io);
        const end = try file.length(self.io);
        try file.writePositionalAll(self.io, out.written(), end);
    }
};

const rate_limit_markers = [_][]const u8{ "429", "RESOURCE_EXHAUSTED", "rate limit", "Rate limit", "quota", "Quota", "Too Many Requests", "overloaded" };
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

    var gw = try Gateway.init(gpa, io, tmp_dir);
    defer gw.deinit();

    const a = gw.arena.allocator();
    gw.profiles.clearRetainingCapacity();
    try gw.profiles.appendSlice(gpa, &.{
        .{ .id = try a.dupe(u8, "primary-429"), .kind = .shell, .shell_cmd = try a.dupe(u8, "echo 'HTTP 429 RESOURCE_EXHAUSTED' >&2; exit 1"), .cooldown_secs = 300 },
        .{ .id = try a.dupe(u8, "backup-ok"), .kind = .shell, .shell_cmd = try a.dupe(u8, "echo 'backup-agent-succeeded'"), .cooldown_secs = 300 },
    });
    gw.groups.clearRetainingCapacity();
    try gw.addGroup("implement", &.{ "primary-429", "backup-ok" });
    try gw.save();

    var res1 = try gw.dispatch("implement", ".", "fix bug", "gw-test-1");
    defer res1.deinit(gpa);
    try std.testing.expect(res1.outcome.passed);
    try std.testing.expectEqualStrings("backup-ok", res1.selected_profile_id);
    try std.testing.expectEqual(@as(u32, 1), res1.failovers);

    var res2 = try gw.dispatch("implement", ".", "fix bug 2", "gw-test-2");
    defer res2.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), res2.failovers);
}

test "gateway refuses to dispatch while every agent is unavailable and reports why" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-gateway-unavailable";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var gw = try Gateway.init(gpa, io, tmp_dir);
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

    try std.testing.expectError(error.AllAgentsUnavailable, gw.dispatch("implement", ".", "fix", "gw-unavail-1"));
    try std.testing.expectError(error.AllAgentsUnavailable, gw.dispatch("implement", ".", "fix", "gw-unavail-2"));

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

    var gw = try Gateway.init(gpa, io, tmp_dir);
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

    var res = try gw.dispatch("implement", ".", "fix", "gw-acct-1");
    defer res.deinit(gpa);
    // acct1-plan is skipped (its account already hit quota), so the pool fails over straight to acct2.
    try std.testing.expectEqualStrings("acct2-impl", res.selected_profile_id);
    try std.testing.expectEqual(@as(u32, 2), res.attempts);
    try std.testing.expect(gw.findProfile("acct1-plan").?.unavailable_reason.len > 0);
}
