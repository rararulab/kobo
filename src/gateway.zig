const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const runner = @import("runner.zig");

/// Unified Multi-Agent Gateway (inspired by yetone/magpie):
/// - Sits ABOVE heterogeneous coding agents (Gemini CLI, Codex CLI, Claude Code, Goose, Shell).
/// - Optionally bridges BELOW to yetone/magpie's local/remote LLM proxy (`magpie_endpoint`, e.g. http://127.0.0.1:3425/v1)
///   for pooled subscriptions, cross-provider translation, and secret masking.
/// - Implements Role Routing Groups (`implement`, `review`, `research`, `sre`) with automatic
///   quota/429/error failover, per-profile cooldown tracking, and structured `gateway.usage.jsonl`.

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
    /// Optional explicit binary path (e.g. "/Users/ryan/.local/bin/agy"). Empty = auto-resolve.
    bin: []const u8 = "",
    model: []const u8 = "",
    approval_mode: ApprovalMode = .default,
    /// Optional time limit for headless print mode (used by agy --print-timeout, e.g. "5m").
    print_timeout: []const u8 = "5m",
    /// Optional yetone/magpie gateway endpoint (e.g., "http://127.0.0.1:3425/v1") injected into child env.
    magpie_endpoint: []const u8 = "",
    /// Optional shell command template when kind == .shell.
    shell_cmd: []const u8 = "",
    cooldown_secs: i64 = 120,
    cooldown_until: i64 = 0,
    enabled: bool = true,
};

pub const RoutingGroup = struct {
    name: []const u8,
    strategy: RoutingStrategy = .failover,
    cursor: usize = 0,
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
    all_auth_or_billing_failed: bool = false,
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
        const loaded = try self.loadIfExists();
        if (!loaded) {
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
        const ts = Io.Timestamp.now(self.io, .real);
        return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
    }

    fn configPath(self: *const Gateway) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/gateway.json", .{self.state_dir});
    }

    fn usagePath(self: *const Gateway) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/gateway.usage.jsonl", .{self.state_dir});
    }

    /// Seeds sensible AGY-first multi-agent routing groups with Gemini/Codex/Claude automatic failover.
    pub fn seedDefaults(self: *Gateway) !void {
        const a = self.arena.allocator();

        self.profiles.clearRetainingCapacity();
        try self.profiles.appendSlice(self.gpa, &.{
            .{
                .id = try a.dupe(u8, "agy-impl"),
                .kind = .agy,
                .model = try a.dupe(u8, ""),
                .approval_mode = .yolo,
                .print_timeout = try a.dupe(u8, "10m"),
                .cooldown_secs = 120,
            },
            .{
                .id = try a.dupe(u8, "agy-plan"),
                .kind = .agy,
                .model = try a.dupe(u8, ""),
                .approval_mode = .plan,
                .print_timeout = try a.dupe(u8, "5m"),
                .cooldown_secs = 120,
            },
            .{
                .id = try a.dupe(u8, "gemini-impl"),
                .kind = .gemini,
                .model = try a.dupe(u8, ""),
                .approval_mode = .yolo,
                .cooldown_secs = 120,
            },
            .{
                .id = try a.dupe(u8, "gemini-plan"),
                .kind = .gemini,
                .model = try a.dupe(u8, ""),
                .approval_mode = .plan,
                .cooldown_secs = 120,
            },
            .{
                .id = try a.dupe(u8, "codex-impl"),
                .kind = .codex,
                .model = try a.dupe(u8, ""),
                .approval_mode = .yolo,
                .cooldown_secs = 120,
            },
            .{
                .id = try a.dupe(u8, "claude-impl"),
                .kind = .claude,
                .model = try a.dupe(u8, ""),
                .approval_mode = .yolo,
                .cooldown_secs = 120,
            },
        });

        self.groups.clearRetainingCapacity();
        const impl_members = try a.dupe([]const u8, &.{
            try a.dupe(u8, "agy-impl"),
            try a.dupe(u8, "gemini-impl"),
            try a.dupe(u8, "codex-impl"),
            try a.dupe(u8, "claude-impl"),
        });
        const review_members = try a.dupe([]const u8, &.{
            try a.dupe(u8, "agy-plan"),
            try a.dupe(u8, "gemini-plan"),
            try a.dupe(u8, "codex-impl"),
            try a.dupe(u8, "claude-impl"),
        });
        const research_members = try a.dupe([]const u8, &.{
            try a.dupe(u8, "agy-plan"),
            try a.dupe(u8, "gemini-plan"),
            try a.dupe(u8, "codex-impl"),
        });
        const sre_members = try a.dupe([]const u8, &.{
            try a.dupe(u8, "agy-impl"),
            try a.dupe(u8, "gemini-impl"),
            try a.dupe(u8, "codex-impl"),
        });

        try self.groups.appendSlice(self.gpa, &.{
            .{ .name = try a.dupe(u8, "implement"), .strategy = .failover, .members = impl_members },
            .{ .name = try a.dupe(u8, "review"), .strategy = .failover, .members = review_members },
            .{ .name = try a.dupe(u8, "research"), .strategy = .failover, .members = research_members },
            .{ .name = try a.dupe(u8, "sre"), .strategy = .failover, .members = sre_members },
        });
    }

    pub fn loadIfExists(self: *Gateway) !bool {
        const path = try self.configPath();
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

        const snap = try std.json.parseFromSliceLeaky(
            GatewaySnapshot,
            self.arena.allocator(),
            buf[0..n],
            .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
        );

        self.default_magpie_endpoint = snap.default_magpie_endpoint;
        self.profiles.clearRetainingCapacity();
        try self.profiles.appendSlice(self.gpa, snap.profiles);
        self.groups.clearRetainingCapacity();
        try self.groups.appendSlice(self.gpa, snap.groups);
        return true;
    }

    pub fn snapshot(self: *const Gateway) GatewaySnapshot {
        return .{
            .version = 1,
            .default_magpie_endpoint = self.default_magpie_endpoint,
            .profiles = self.profiles.items,
            .groups = self.groups.items,
        };
    }

    pub fn save(self: *const Gateway) !void {
        const path = try self.configPath();
        defer self.gpa.free(path);

        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try std.json.Stringify.value(self.snapshot(), .{ .whitespace = .indent_2 }, &out.writer);
        try out.writer.writeByte('\n');

        var atomic = try Io.Dir.cwd().createFileAtomic(self.io, path, .{
            .make_path = true,
            .replace = true,
        });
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
        for (self.profiles.items) |*p| {
            if (std.mem.eql(u8, p.id, id)) return p;
        }
        return null;
    }

    pub fn findGroup(self: *Gateway, name: []const u8) ?*RoutingGroup {
        for (self.groups.items) |*g| {
            if (std.mem.eql(u8, g.name, name)) return g;
        }
        return null;
    }

    /// Dispatches a prompt through a named RoutingGroup with Magpie-style transparent failover & cooldown.
    pub fn dispatch(
        self: *Gateway,
        group_name: []const u8,
        cwd: []const u8,
        prompt: []const u8,
        base_run_id: []const u8,
    ) !DispatchResult {
        const grp = self.findGroup(group_name) orelse return error.GroupNotFound;
        if (grp.members.len == 0) return error.EmptyRoutingGroup;

        const now = self.nowUnix();

        // Build ordered candidate list: healthy (non-cooled-down) members first, cooled-down last as fallback.
        var order: std.ArrayList([]const u8) = .empty;
        defer order.deinit(self.gpa);

        const start_idx: usize = if (grp.strategy == .round_robin) grp.cursor % grp.members.len else 0;
        if (grp.strategy == .round_robin) {
            grp.cursor = (grp.cursor + 1) % grp.members.len;
        }

        // First pass: enabled & not in cooldown
        for (0..grp.members.len) |offset| {
            const pid = grp.members[(start_idx + offset) % grp.members.len];
            if (self.findProfile(pid)) |prof| {
                if (prof.enabled and prof.cooldown_until <= now) {
                    try order.append(self.gpa, pid);
                }
            }
        }
        // Second pass: enabled but currently cooling down (only if all healthy exhausted)
        for (0..grp.members.len) |offset| {
            const pid = grp.members[(start_idx + offset) % grp.members.len];
            if (self.findProfile(pid)) |prof| {
                if (prof.enabled and prof.cooldown_until > now) {
                    try order.append(self.gpa, pid);
                }
            }
        }

        if (order.items.len == 0) return error.NoEnabledProfiles;

        var attempts: u32 = 0;
        var auth_billing_failures: u32 = 0;
        var last_outcome: ?runner.RunOutcome = null;
        var last_profile_id: []const u8 = order.items[0];

        for (order.items) |pid| {
            const prof = self.findProfile(pid) orelse continue;
            attempts += 1;
            last_profile_id = prof.id;

            const attempt_run_id = try std.fmt.allocPrint(self.gpa, "{s}-try{d}-{s}", .{ base_run_id, attempts, prof.id });
            defer self.gpa.free(attempt_run_id);

            const outcome = try self.invokeProfile(prof, cwd, prompt, attempt_run_id);
            const rate_limited = isRateLimitOrQuotaError(outcome.stdout, outcome.stderr);
            if (!outcome.passed and isAuthOrBillingError(outcome.stdout, outcome.stderr)) {
                auth_billing_failures += 1;
            }

            try self.appendUsage(.{
                .timestamp = self.nowUnix(),
                .run_id = attempt_run_id,
                .group = grp.name,
                .profile_id = prof.id,
                .agent_kind = @tagName(prof.kind),
                .model = prof.model,
                .attempt = attempts,
                .exit_code = outcome.exit_code,
                .passed = outcome.passed,
                .rate_limited = rate_limited,
                .duration_ms = outcome.duration_ms,
                .receipt_path = outcome.receipt_path,
            });

            if (outcome.passed) {
                if (last_outcome) |*prev| prev.deinit(self.gpa);
                prof.cooldown_until = 0;
                try self.save();
                return .{
                    .group = grp.name,
                    .selected_profile_id = prof.id,
                    .attempts = attempts,
                    .failovers = attempts - 1,
                    .all_auth_or_billing_failed = false,
                    .outcome = outcome,
                };
            }

            // Failed or rate-limited: put profile on cooldown so concurrent/next requests skip it.
            prof.cooldown_until = self.nowUnix() + prof.cooldown_secs;
            if (last_outcome) |*prev| prev.deinit(self.gpa);
            last_outcome = outcome;
        }

        try self.save();
        return .{
            .group = grp.name,
            .selected_profile_id = last_profile_id,
            .attempts = attempts,
            .failovers = if (attempts > 0) attempts - 1 else 0,
            .all_auth_or_billing_failed = attempts > 0 and auth_billing_failures == attempts,
            .outcome = last_outcome.?,
        };
    }

    fn resolveBinaryAlloc(self: *const Gateway, prof: *const AgentProfile, default_name: []const u8) ![]u8 {
        if (prof.bin.len > 0) return self.gpa.dupe(u8, prof.bin);

        // Check ~/.local/bin/<name> so daemons/cron without ~/.local/bin in PATH still find agy/claude/goose.
        if (std.c.getenv("HOME")) |home_ptr| {
            const home = std.mem.span(home_ptr);
            const candidate = try std.fmt.allocPrint(self.gpa, "{s}/.local/bin/{s}", .{ home, default_name });
            if (Io.Dir.cwd().access(self.io, candidate, .{})) |_| {
                return candidate;
            } else |_| {
                self.gpa.free(candidate);
            }
        }
        return self.gpa.dupe(u8, default_name);
    }

    fn invokeProfile(
        self: *const Gateway,
        prof: *const AgentProfile,
        cwd: []const u8,
        prompt: []const u8,
        run_id: []const u8,
    ) !runner.RunOutcome {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);

        var owned_bin: ?[]u8 = null;
        defer if (owned_bin) |b| self.gpa.free(b);

        switch (prof.kind) {
            .agy => {
                owned_bin = try self.resolveBinaryAlloc(prof, "agy");
                try argv.append(self.gpa, owned_bin.?);
                try argv.append(self.gpa, "-p");
                try argv.append(self.gpa, prompt);
                try argv.append(self.gpa, "--output-format");
                try argv.append(self.gpa, "text");
                if (prof.print_timeout.len > 0) {
                    try argv.append(self.gpa, "--print-timeout");
                    try argv.append(self.gpa, prof.print_timeout);
                }
                switch (prof.approval_mode) {
                    .plan => {
                        try argv.append(self.gpa, "--mode");
                        try argv.append(self.gpa, "plan");
                        try argv.append(self.gpa, "--dangerously-skip-permissions");
                    },
                    .yolo => {
                        try argv.append(self.gpa, "--mode");
                        try argv.append(self.gpa, "auto");
                        try argv.append(self.gpa, "--dangerously-skip-permissions");
                    },
                    .auto_edit, .default => {
                        try argv.append(self.gpa, "--mode");
                        try argv.append(self.gpa, "accept-edits");
                    },
                }
                if (prof.model.len > 0) {
                    try argv.append(self.gpa, "--model");
                    try argv.append(self.gpa, prof.model);
                }
            },
            .gemini => {
                owned_bin = try self.resolveBinaryAlloc(prof, "gemini");
                try argv.append(self.gpa, owned_bin.?);
                try argv.append(self.gpa, "--skip-trust");
                try argv.append(self.gpa, "-p");
                try argv.append(self.gpa, prompt);
                try argv.append(self.gpa, "--approval-mode");
                try argv.append(self.gpa, @tagName(prof.approval_mode));
                try argv.append(self.gpa, "-o");
                try argv.append(self.gpa, "text");
                if (prof.model.len > 0) {
                    try argv.append(self.gpa, "-m");
                    try argv.append(self.gpa, prof.model);
                }
            },
            .codex => {
                owned_bin = try self.resolveBinaryAlloc(prof, "codex");
                try argv.append(self.gpa, owned_bin.?);
                try argv.append(self.gpa, "exec");
                if (prof.model.len > 0) {
                    try argv.append(self.gpa, "-m");
                    try argv.append(self.gpa, prof.model);
                }
                try argv.append(self.gpa, prompt);
            },
            .claude => {
                owned_bin = try self.resolveBinaryAlloc(prof, "claude");
                try argv.append(self.gpa, owned_bin.?);
                try argv.append(self.gpa, "-p");
                try argv.append(self.gpa, prompt);
                if (prof.model.len > 0) {
                    try argv.append(self.gpa, "--model");
                    try argv.append(self.gpa, prof.model);
                }
            },
            .goose => {
                owned_bin = try self.resolveBinaryAlloc(prof, "goose");
                try argv.append(self.gpa, owned_bin.?);
                try argv.append(self.gpa, "run");
                try argv.append(self.gpa, "-t");
                try argv.append(self.gpa, prompt);
            },
            .shell => {
                const cmd = if (prof.shell_cmd.len > 0) prof.shell_cmd else prompt;
                try argv.append(self.gpa, "/bin/sh");
                try argv.append(self.gpa, "-c");
                try argv.append(self.gpa, cmd);
            },
        }

        // Optional yetone/magpie LLM gateway endpoint injection
        var envs: std.ArrayList(runner.EnvKV) = .empty;
        defer envs.deinit(self.gpa);

        const endpoint = if (prof.magpie_endpoint.len > 0) prof.magpie_endpoint else self.default_magpie_endpoint;
        if (endpoint.len > 0) {
            switch (prof.kind) {
                .agy => try envs.append(self.gpa, .{ .key = "MAGPIE_BASE_URL", .value = endpoint }),
                .codex => try envs.append(self.gpa, .{ .key = "OPENAI_BASE_URL", .value = endpoint }),
                .claude => try envs.append(self.gpa, .{ .key = "ANTHROPIC_BASE_URL", .value = endpoint }),
                .gemini => try envs.append(self.gpa, .{ .key = "GOOGLE_GEMINI_BASE_URL", .value = endpoint }),
                .goose => try envs.append(self.gpa, .{ .key = "OPENAI_BASE_URL", .value = endpoint }),
                .shell => try envs.append(self.gpa, .{ .key = "MAGPIE_BASE_URL", .value = endpoint }),
            }
        }

        return runner.runArgv(self.gpa, self.io, argv.items, cwd, self.state_dir, run_id, prompt, envs.items);
    }

    fn appendUsage(self: *const Gateway, rec: UsageRecord) !void {
        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try std.json.Stringify.value(rec, .{}, &out.writer);
        try out.writer.writeByte('\n');

        const path = try self.usagePath();
        defer self.gpa.free(path);

        var file = try Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false });
        defer file.close(self.io);
        const end = try file.length(self.io);
        try file.writePositionalAll(self.io, out.written(), end);
    }
};

pub fn isRateLimitOrQuotaError(stdout: []const u8, stderr: []const u8) bool {
    const needles = [_][]const u8{
        "429",
        "RESOURCE_EXHAUSTED",
        "rate limit",
        "Rate limit",
        "quota",
        "Quota",
        "Too Many Requests",
        "overloaded",
    };
    for (needles) |n| {
        if (std.mem.indexOf(u8, stderr, n) != null or std.mem.indexOf(u8, stdout, n) != null) {
            return true;
        }
    }
    return false;
}

pub fn isAuthOrBillingError(stdout: []const u8, stderr: []const u8) bool {
    const needles = [_][]const u8{
        "Please set an Auth method",
        "GEMINI_API_KEY",
        "payment is past due",
        "billing",
        "Unauthorized",
        "authentication",
        "API key",
    };
    for (needles) |n| {
        if (std.mem.indexOf(u8, stderr, n) != null or std.mem.indexOf(u8, stdout, n) != null) {
            return true;
        }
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
        .{
            .id = try a.dupe(u8, "primary-429"),
            .kind = .shell,
            .shell_cmd = try a.dupe(u8, "echo 'HTTP 429 RESOURCE_EXHAUSTED' >&2; exit 1"),
            .cooldown_secs = 300,
        },
        .{
            .id = try a.dupe(u8, "backup-ok"),
            .kind = .shell,
            .shell_cmd = try a.dupe(u8, "echo 'backup-agent-succeeded'"),
            .cooldown_secs = 300,
        },
    });
    const members = try a.dupe([]const u8, &.{
        try a.dupe(u8, "primary-429"),
        try a.dupe(u8, "backup-ok"),
    });
    gw.groups.clearRetainingCapacity();
    try gw.groups.append(gpa, .{
        .name = try a.dupe(u8, "implement"),
        .strategy = .failover,
        .members = members,
    });
    try gw.save();

    // First call: tries primary-429 (fails with 429, sets cooldown), fails over transparently to backup-ok!
    var res1 = try gw.dispatch("implement", ".", "fix bug", "gw-test-1");
    defer res1.deinit(gpa);
    try std.testing.expect(res1.outcome.passed);
    try std.testing.expectEqualStrings("backup-ok", res1.selected_profile_id);
    try std.testing.expectEqual(@as(u32, 2), res1.attempts);
    try std.testing.expectEqual(@as(u32, 1), res1.failovers);
    try std.testing.expect(gw.findProfile("primary-429").?.cooldown_until > 0);

    // Second call: primary-429 is on cooldown, so backup-ok is picked IMMEDIATELY on attempt #1!
    var res2 = try gw.dispatch("implement", ".", "fix bug 2", "gw-test-2");
    defer res2.deinit(gpa);
    try std.testing.expect(res2.outcome.passed);
    try std.testing.expectEqualStrings("backup-ok", res2.selected_profile_id);
    try std.testing.expectEqual(@as(u32, 1), res2.attempts);
    try std.testing.expectEqual(@as(u32, 0), res2.failovers);
}
