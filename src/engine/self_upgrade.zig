const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");

/// 100% Sans-I/O A/B Dual-Slot Binary Canary Self-Upgrade State Machine.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO `std.process`, ZERO file paths.
/// Concrete binary build/copy/canary execution lives in `src/runtime/driver.zig`.
pub const max_consecutive_failures: u32 = 2;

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
    restart_fail,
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
    prior_consecutive_failures: u32 = 0,
    frozen: bool = false,
    upgrades_succeeded: u32 = 0,
    upgrades_rolled_back: u32 = 0,

    pub fn fromState(st: UpgradeState) SelfUpgradeMachine {
        return .{
            .consecutive_failures = st.consecutive_failures,
            .frozen = st.frozen,
            .upgrades_succeeded = st.upgrades_succeeded,
            .upgrades_rolled_back = st.upgrades_rolled_back,
        };
    }

    pub fn toState(self: SelfUpgradeMachine, last_good_sha: []const u8, last_attempt_sha: []const u8) UpgradeState {
        return .{
            .consecutive_failures = self.consecutive_failures,
            .frozen = self.frozen,
            .upgrades_succeeded = self.upgrades_succeeded,
            .upgrades_rolled_back = self.upgrades_rolled_back,
            .last_good_sha = last_good_sha,
            .last_attempt_sha = last_attempt_sha,
        };
    }

    pub fn step(self: *SelfUpgradeMachine, ev: UpgradeEvent) UpgradeEffect {
        switch (ev) {
            .unfreeze => {
                self.frozen = false;
                self.consecutive_failures = 0;
                self.prior_consecutive_failures = 0;
                self.phase = .idle;
                limits.assert(!self.frozen and self.consecutive_failures == 0);
                return .none;
            },
            .begin => {
                if (self.frozen) {
                    self.phase = .frozen;
                    return .emit_freeze_alert;
                }
                self.phase = .building;
                return .run_build;
            },
            .build_ok => {
                limits.assert(self.phase == .building);
                self.phase = .canary_testing;
                return .run_canary;
            },
            .build_fail => {
                limits.assert(self.phase == .building);
                return self.onFailure();
            },
            .canary_ok => {
                limits.assert(self.phase == .canary_testing and !self.frozen);
                self.prior_consecutive_failures = self.consecutive_failures;
                self.consecutive_failures = 0;
                self.upgrades_succeeded += 1;
                self.phase = .promoted;
                return .promote_atomic;
            },
            .canary_fail => {
                limits.assert(self.phase == .canary_testing);
                return self.onFailure();
            },
            .restart_fail => {
                limits.assert(self.phase == .promoted);
                limits.assert(self.upgrades_succeeded > 0);
                self.upgrades_succeeded -= 1;
                self.consecutive_failures = self.prior_consecutive_failures;
                return self.onFailure();
            },
        }
    }

    fn onFailure(self: *SelfUpgradeMachine) UpgradeEffect {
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

/// Magpie Fail-Closed lesson: corrupt JSON state freezes self-evolution rather than allowing blind edits.
pub fn parseStateFailClosed(arena_alloc: Allocator, raw: []const u8) UpgradeState {
    if (raw.len == 0) return .{};
    const parsed = std.json.parseFromSliceLeaky(UpgradeState, arena_alloc, raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return .{ .frozen = true, .consecutive_failures = max_consecutive_failures };
    return parsed;
}

pub fn serializeStateJsonAlloc(gpa: Allocator, st: UpgradeState) ![]u8 {
    return std.json.Stringify.valueAlloc(gpa, st, .{ .whitespace = .indent_2 });
}

pub fn renderLaunchdPlist(
    gpa: Allocator,
    kobo_bin_abs: []const u8,
    repo_abs: []const u8,
    state_dir_abs: []const u8,
    home_dir: []const u8,
    interval_secs: u32,
) ![]u8 {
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
        \\    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:{s}/.local/bin:{s}/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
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
    , .{ repo_abs, home, home, home, repo_abs, state_dir_abs, kobo_bin_abs, interval_secs, state_dir_abs, state_dir_abs });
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
}

test "Sans-I/O SelfUpgradeMachine restart_fail reverts promotion and counts toward freeze" {
    var m: SelfUpgradeMachine = .{};
    try std.testing.expectEqual(UpgradeEffect.run_build, m.step(.begin));
    try std.testing.expectEqual(UpgradeEffect.run_canary, m.step(.build_ok));
    try std.testing.expectEqual(UpgradeEffect.promote_atomic, m.step(.canary_ok));
    try std.testing.expectEqual(@as(u32, 1), m.upgrades_succeeded);

    try std.testing.expectEqual(UpgradeEffect.discard_candidate, m.step(.restart_fail));
    try std.testing.expectEqual(@as(u32, 0), m.upgrades_succeeded);
    try std.testing.expectEqual(@as(u32, 1), m.upgrades_rolled_back);
    try std.testing.expectEqual(@as(u32, 1), m.consecutive_failures);
    try std.testing.expect(!m.frozen);

    try std.testing.expectEqual(UpgradeEffect.run_build, m.step(.begin));
    try std.testing.expectEqual(UpgradeEffect.run_canary, m.step(.build_ok));
    try std.testing.expectEqual(UpgradeEffect.promote_atomic, m.step(.canary_ok));
    try std.testing.expectEqual(UpgradeEffect.emit_freeze_alert, m.step(.restart_fail));
    try std.testing.expectEqual(@as(u32, 0), m.upgrades_succeeded);
    try std.testing.expectEqual(@as(u32, 2), m.upgrades_rolled_back);
    try std.testing.expect(m.frozen);
}
