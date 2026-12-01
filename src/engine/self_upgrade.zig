const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");

/// 100% Sans-I/O A/B Dual-Slot Binary Canary Self-Upgrade State Machine.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO `std.process`, ZERO file paths.
/// Concrete binary build/copy/canary execution lives in `src/runtime/self_upgrade_io.zig`.
pub const max_consecutive_failures: u32 = 2;
pub const already_verified_note = "Already running verified HEAD; skipped self-upgrade";
pub const unknown_head_sha = "0000000000000000000000000000000000000000";

pub const UpgradePhase = enum {
    idle,
    building,
    canary_testing,
    promoted,
    rolled_back,
    frozen,
};

pub const UpgradeEvent = enum {
    begin,
    build_ok,
    build_fail,
    canary_ok,
    canary_fail,
    unfreeze,
};

pub const UpgradeEffect = enum {
    none,
    run_build,
    run_canary,
    promote_atomic,
    discard_candidate,
    emit_freeze_alert,
};

pub const UpgradeState = struct {
    consecutive_failures: u32 = 0,
    frozen: bool = false,
    upgrades_succeeded: u32 = 0,
    upgrades_rolled_back: u32 = 0,
    last_good_sha: []const u8 = "",
    last_attempt_sha: []const u8 = "",
};

pub const SelfUpgradeMachine = struct {
    phase: UpgradePhase = .idle,
    consecutive_failures: u32 = 0,
    frozen: bool = false,
    upgrades_succeeded: u32 = 0,
    upgrades_rolled_back: u32 = 0,

    pub fn fromState(st: UpgradeState) SelfUpgradeMachine {
        const is_frozen = st.frozen or st.consecutive_failures >= max_consecutive_failures;
        return .{
            .phase = if (is_frozen) .frozen else .idle,
            .consecutive_failures = st.consecutive_failures,
            .frozen = is_frozen,
            .upgrades_succeeded = st.upgrades_succeeded,
            .upgrades_rolled_back = st.upgrades_rolled_back,
        };
    }

    pub fn toState(self: SelfUpgradeMachine, last_good_sha: []const u8, last_attempt_sha: []const u8) UpgradeState {
        return .{
            .consecutive_failures = self.consecutive_failures,
            .frozen = self.frozen or self.consecutive_failures >= max_consecutive_failures,
            .upgrades_succeeded = self.upgrades_succeeded,
            .upgrades_rolled_back = self.upgrades_rolled_back,
            .last_good_sha = normalizeCandidateSha(last_good_sha),
            .last_attempt_sha = normalizeCandidateSha(last_attempt_sha),
        };
    }

    pub fn step(self: *SelfUpgradeMachine, ev: UpgradeEvent) UpgradeEffect {
        switch (ev) {
            .unfreeze => {
                self.frozen = false;
                self.consecutive_failures = 0;
                self.phase = .idle;
                limits.assert(!self.frozen);
                limits.assert(self.consecutive_failures == 0);
                limits.assert(self.phase == .idle);
                return .none;
            },
            .begin => {
                if (self.frozen or self.consecutive_failures >= max_consecutive_failures) {
                    self.frozen = true;
                    self.phase = .frozen;
                    return .emit_freeze_alert;
                }
                limits.assert(self.phase == .idle or self.phase == .promoted or self.phase == .rolled_back);
                self.phase = .building;
                return .run_build;
            },
            .build_ok => {
                limits.assert(self.phase == .building);
                limits.assert(!self.frozen);
                limits.assert(self.consecutive_failures < max_consecutive_failures);
                self.phase = .canary_testing;
                return .run_canary;
            },
            .build_fail => {
                limits.assert(self.phase == .building);
                return self.onFailure();
            },
            .canary_ok => {
                limits.assert(self.phase == .canary_testing);
                limits.assert(!self.frozen);
                limits.assert(self.consecutive_failures < max_consecutive_failures);
                self.consecutive_failures = 0;
                self.upgrades_succeeded += 1;
                self.phase = .promoted;
                return .promote_atomic;
            },
            .canary_fail => {
                limits.assert(self.phase == .canary_testing);
                return self.onFailure();
            },
        }
    }

    fn onFailure(self: *SelfUpgradeMachine) UpgradeEffect {
        limits.assert(!self.frozen);
        limits.assert(self.consecutive_failures < max_consecutive_failures);
        self.consecutive_failures += 1;
        self.upgrades_rolled_back += 1;
        if (self.consecutive_failures >= max_consecutive_failures) {
            self.frozen = true;
            self.phase = .frozen;
            limits.assert(self.frozen);
            return .emit_freeze_alert;
        }
        self.phase = .rolled_back;
        return .discard_candidate;
    }
};

/// Normalizes a candidate SHA by trimming whitespace and treating the zero sentinel as empty.
pub fn normalizeCandidateSha(candidate_sha: []const u8) []const u8 {
    const clean = std.mem.trim(u8, candidate_sha, " \t\r\n");
    if (clean.len == 0 or std.mem.eql(u8, clean, unknown_head_sha)) return "";
    return clean;
}

/// Pure SHA-dedup policy: skip redundant rebuild/canary when HEAD already matches last verified SHA.
/// Fail-closed: a frozen machine or empty/unknown HEAD SHA never skips.
pub fn shouldSkipUpgrade(st: UpgradeState, candidate_sha: []const u8) bool {
    if (st.frozen or st.consecutive_failures >= max_consecutive_failures) return false;
    const clean_candidate = normalizeCandidateSha(candidate_sha);
    const clean_good = normalizeCandidateSha(st.last_good_sha);
    if (clean_candidate.len == 0 or clean_good.len == 0) return false;
    return std.mem.eql(u8, clean_candidate, clean_good);
}

/// Magpie Fail-Closed lesson: empty or corrupt JSON state freezes self-evolution rather than
/// resetting counters. Missing state files are handled separately via `error.FileNotFound`.
pub fn parseStateFailClosed(arena_alloc: Allocator, raw: []const u8) UpgradeState {
    var parsed = std.json.parseFromSliceLeaky(UpgradeState, arena_alloc, raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return .{ .frozen = true, .consecutive_failures = max_consecutive_failures };
    if (parsed.consecutive_failures >= max_consecutive_failures) parsed.frozen = true;
    parsed.last_good_sha = normalizeCandidateSha(parsed.last_good_sha);
    parsed.last_attempt_sha = normalizeCandidateSha(parsed.last_attempt_sha);
    return parsed;
}

pub fn serializeStateJsonAlloc(gpa: Allocator, st: UpgradeState) ![]u8 {
    var normalized = st;
    if (normalized.consecutive_failures >= max_consecutive_failures) {
        normalized.frozen = true;
    }
    normalized.last_good_sha = normalizeCandidateSha(st.last_good_sha);
    normalized.last_attempt_sha = normalizeCandidateSha(st.last_attempt_sha);
    return std.json.Stringify.valueAlloc(gpa, normalized, .{ .whitespace = .indent_2 });
}

pub fn renderLaunchdPlist(
    gpa: Allocator,
    kobo_bin_abs: []const u8,
    repo_abs: []const u8,
    state_dir_abs: []const u8,
    home_dir: []const u8,
    interval_secs: u32,
) ![]u8 {
    limits.assert(kobo_bin_abs.len > 0);
    limits.assert(repo_abs.len > 0);
    limits.assert(state_dir_abs.len > 0);
    limits.assert(interval_secs >= 30);
    const home = if (home_dir.len > 0) home_dir else "/tmp";
    return std.fmt.allocPrint(gpa,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>Label</key><string>com.rararulab.kobo</string>
        \\  <key>WorkingDirectory</key><string>{s}</string>
        \\  <key>EnvironmentVariables</key>
        \\  <dict>
        \\    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:{s}/.local/bin:{s}/.cargo/bin:{s}/.bun/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        \\    <key>HOME</key><string>{s}</string>
        \\  </dict>
        \\  <key>ProgramArguments</key>
        \\  <array>
        \\    <string>/bin/sh</string>
        \\    <string>{s}/tools/kobo_loop_wrapper.sh</string>
        \\    <string>{s}</string>
        \\    <string>{s}</string>
        \\  </array>
        \\  <key>StartInterval</key><integer>{d}</integer>
        \\  <key>StandardOutPath</key><string>{s}/kobo-loop.out.log</string>
        \\  <key>StandardErrorPath</key><string>{s}/kobo-loop.err.log</string>
        \\</dict>
        \\</plist>
        \\
    , .{ repo_abs, home, home, home, home, repo_abs, state_dir_abs, kobo_bin_abs, interval_secs, state_dir_abs, state_dir_abs });
}

test "Sans-I/O SelfUpgradeMachine enforces freeze breaker and fail-closed state parsing" {
    const gpa = std.testing.allocator;
    var m: SelfUpgradeMachine = .{};
    try std.testing.expectEqual(UpgradeEffect.run_build, m.step(.begin));
    try std.testing.expectEqual(UpgradeEffect.run_canary, m.step(.build_ok));
    try std.testing.expectEqual(UpgradeEffect.promote_atomic, m.step(.canary_ok));

    try std.testing.expectEqual(UpgradeEffect.run_build, m.step(.begin));
    try std.testing.expectEqual(UpgradeEffect.discard_candidate, m.step(.build_fail));
    try std.testing.expect(!m.frozen);

    try std.testing.expectEqual(UpgradeEffect.run_build, m.step(.begin));
    try std.testing.expectEqual(UpgradeEffect.emit_freeze_alert, m.step(.build_fail));
    try std.testing.expect(m.frozen);
    try std.testing.expectEqual(UpgradeEffect.emit_freeze_alert, m.step(.begin));

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const corrupt = parseStateFailClosed(arena.allocator(), "{not-json");
    try std.testing.expect(corrupt.frozen);
    const truncated = parseStateFailClosed(arena.allocator(), "");
    try std.testing.expect(truncated.frozen);
}

test "Sans-I/O self_upgrade shouldSkipUpgrade deduplicates verified HEAD and stays fail-closed when frozen" {
    const verified: UpgradeState = .{ .last_good_sha = "5313ea7deadbeef" };
    try std.testing.expect(shouldSkipUpgrade(verified, "5313ea7deadbeef"));
    try std.testing.expect(!shouldSkipUpgrade(verified, "9f47192cafebabe"));
    try std.testing.expect(!shouldSkipUpgrade(verified, ""));

    const fresh: UpgradeState = .{};
    try std.testing.expect(!shouldSkipUpgrade(fresh, "5313ea7deadbeef"));
    try std.testing.expect(!shouldSkipUpgrade(fresh, ""));

    const frozen: UpgradeState = .{ .frozen = true, .consecutive_failures = 2, .last_good_sha = "5313ea7deadbeef" };
    try std.testing.expect(!shouldSkipUpgrade(frozen, "5313ea7deadbeef"));

    // Fail-closed: hitting max_consecutive_failures implies frozen even if flag was false.
    const tripped: UpgradeState = .{ .frozen = false, .consecutive_failures = max_consecutive_failures, .last_good_sha = "5313ea7deadbeef" };
    try std.testing.expect(!shouldSkipUpgrade(tripped, "5313ea7deadbeef"));
    const tripped_machine = SelfUpgradeMachine.fromState(tripped);
    try std.testing.expect(tripped_machine.frozen);
    try std.testing.expectEqual(UpgradePhase.frozen, tripped_machine.phase);
    const serialized_tripped = try serializeStateJsonAlloc(std.testing.allocator, tripped);
    defer std.testing.allocator.free(serialized_tripped);
    try std.testing.expect(std.mem.indexOf(u8, serialized_tripped, "\"frozen\": true") != null);
    var direct_tripped: SelfUpgradeMachine = .{ .consecutive_failures = max_consecutive_failures };
    try std.testing.expect(direct_tripped.toState("5313ea7deadbeef", "5313ea7deadbeef").frozen);
    try std.testing.expectEqual(UpgradeEffect.emit_freeze_alert, direct_tripped.step(.begin));
    try std.testing.expect(direct_tripped.frozen);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const inconsistent = parseStateFailClosed(arena.allocator(), "{\"frozen\":false,\"consecutive_failures\":2,\"last_good_sha\":\"5313ea7deadbeef\"}");
    try std.testing.expect(inconsistent.frozen);

    try std.testing.expect(shouldSkipUpgrade(verified, " 5313ea7deadbeef\n"));
    const zero_state: UpgradeState = .{ .last_good_sha = unknown_head_sha };
    try std.testing.expect(!shouldSkipUpgrade(zero_state, unknown_head_sha));
    try std.testing.expectEqualStrings("5313ea7", normalizeCandidateSha(" 5313ea7\n"));
    try std.testing.expectEqualStrings("", normalizeCandidateSha(unknown_head_sha));
    try std.testing.expectEqualStrings("", normalizeCandidateSha("  "));
    const norm_state = direct_tripped.toState(" 5313ea7\n", unknown_head_sha);
    try std.testing.expectEqualStrings("5313ea7", norm_state.last_good_sha);
    try std.testing.expectEqualStrings("", norm_state.last_attempt_sha);
    const parsed_norm = parseStateFailClosed(arena.allocator(), "{\"last_good_sha\":\" 5313ea7\\n\",\"last_attempt_sha\":\"0000000000000000000000000000000000000000\"}");
    try std.testing.expectEqualStrings("5313ea7", parsed_norm.last_good_sha);
    try std.testing.expectEqualStrings("", parsed_norm.last_attempt_sha);

    const gpa = std.testing.allocator;
    const plist = try renderLaunchdPlist(gpa, "/repo/zig-out/bin/kobo", "/repo", "/repo/.factory", "/Users/tester", 300);
    defer gpa.free(plist);
    try std.testing.expect(std.mem.indexOf(u8, plist, "/Users/tester/.bun/bin") != null);
}
