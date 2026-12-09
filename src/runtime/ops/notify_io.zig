const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const notify = @import("../../engine/ops/notify.zig");
const store_mod = @import("../store.zig");
const gateway_mod = @import("../gateway.zig");

/// Imperative shell for founder notifications (policy in `engine/ops/notify.zig`). The coordinator
/// calls `run` once per cycle. Delivery is best-effort: a failed POST is retried next cycle and
/// never fails the loop. Sent keys live in the state DB kv under `kv_key`.
pub const kv_key = "notify";

pub const Kind = enum { ntfy, telegram };
const kinds = std.StaticStringMap(Kind).initComptime(.{ .{ "ntfy", .ntfy }, .{ "telegram", .telegram } });

/// `KOBO_NOTIFY_URL` (ntfy topic URL or any webhook taking a plain-text POST; for Telegram the
/// Bot API `https://api.telegram.org/bot<token>/sendMessage`), `KOBO_NOTIFY_KIND` (`ntfy`
/// default, or `telegram`), `KOBO_TELEGRAM_CHAT_ID`.
pub const Config = struct { url: []const u8, kind: Kind = .ntfy, chat_id: []const u8 = "" };

/// Null (notifications off) without a URL, or for Telegram without a chat id.
pub fn configFrom(url: ?[]const u8, kind: ?[]const u8, chat_id: ?[]const u8) ?Config {
    const u = url orelse return null;
    if (u.len == 0) return null;
    const k = kinds.get(kind orelse "ntfy") orelse return null;
    const chat = chat_id orelse "";
    if (k == .telegram and chat.len == 0) return null;
    return .{ .url = u, .kind = k, .chat_id = chat };
}

pub const Summary = struct { sent: u32 = 0, failed: u32 = 0 };

pub const CiFacts = struct { checked: []const []const u8 = &.{}, red: []const []const u8 = &.{} };

/// Never fails: notification trouble is logged and the cycle goes on.
pub fn run(store: *store_mod.Store, cfg: Config, ci: CiFacts) Summary {
    return runInner(store, cfg, ci) catch |err| {
        std.debug.print("notify: skipped this cycle: {s}\n", .{@errorName(err)});
        return .{};
    };
}

fn runInner(store: *store_mod.Store, cfg: Config, ci: CiFacts) !Summary {
    var arena_state: std.heap.ArenaAllocator = .init(store.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    store.syncClock();

    const prev_json = try store.state.getAlloc(a, kv_key);
    const prev: ?notify.State = if (prev_json) |j|
        try std.json.parseFromSliceLeaky(notify.State, a, j, .{ .ignore_unknown_fields = true })
    else
        null;
    const facts: notify.Facts = .{ .now = store.ledger.clock_unix, .agents_down = agentsDown(store), .ci_checked = ci.checked, .ci_red = ci.red };
    const p = try notify.plan(a, &store.ledger, prev, facts);

    var sum: Summary = .{};
    const delivered = try a.alloc(bool, p.notices.len);
    for (p.notices, delivered) |n, *ok| {
        ok.* = post(store.gpa, store.io, cfg, n);
        if (ok.*) sum.sent += 1 else sum.failed += 1;
    }
    const next = try notify.commit(a, p, delivered);
    try store.state.put(kv_key, try std.json.Stringify.valueAlloc(a, next, .{}));
    limits.assert(sum.sent + sum.failed == p.notices.len);
    return sum;
}

/// Same test as the loop's agent report: the implement group exists and none of it is usable.
fn agentsDown(store: *store_mod.Store) bool {
    var gw = gateway_mod.Gateway.init(store.gpa, store.io, store.state_dir, &store.state) catch return false;
    defer gw.deinit();
    const why = gw.unavailableSummaryAlloc(store.gpa, "implement") catch return false;
    defer store.gpa.free(why);
    return why.len > 0;
}

/// POSTs one notice with curl, like the telemetry push: the body goes on stdin.
fn post(gpa: Allocator, io: Io, cfg: Config, n: notify.Notice) bool {
    const body = switch (cfg.kind) {
        .ntfy => gpa.dupe(u8, n.text),
        .telegram => notify.telegramJsonAlloc(gpa, cfg.chat_id, n),
    } catch return false;
    defer gpa.free(body);
    var hdr_buf: [128]u8 = undefined;
    const header = switch (cfg.kind) {
        .ntfy => std.fmt.bufPrint(&hdr_buf, "Title: {s}", .{n.title}) catch return false,
        .telegram => "Content-Type: application/json",
    };
    const argv = [_][]const u8{ "curl", "-sf", "--max-time", "15", "-X", "POST", "-H", header, "--data-binary", "@-", cfg.url };
    var child = std.process.spawn(io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch return false;
    defer child.kill(io);
    child.stdin.?.writeStreamingAll(io, body) catch return false;
    child.stdin.?.close(io);
    child.stdin = null;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
}

test "notify config: off without a URL, telegram needs a chat id" {
    try std.testing.expect(configFrom(null, null, null) == null);
    try std.testing.expect(configFrom("", null, null) == null);
    try std.testing.expectEqual(Kind.ntfy, configFrom("https://ntfy.sh/kobo", null, null).?.kind);
    try std.testing.expect(configFrom("https://api.telegram.org/botX/sendMessage", "telegram", null) == null);
    try std.testing.expectEqualStrings("7", configFrom("u", "telegram", "7").?.chat_id);
    try std.testing.expect(configFrom("u", "slack", null) == null);
}

test "notify state survives a restart: sent keys are read back from the state db" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-notify-io";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    // Port 9 (discard) refuses: every POST fails, so nothing is marked sent except the baseline.
    const cfg: Config = .{ .url = "http://127.0.0.1:9/" };
    {
        var s = try store_mod.Store.init(gpa, io, dir);
        defer s.deinit();
        _ = try s.ledger.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
        _ = try s.ledger.createTicket("P", "T", "b", .feature, 2, null);
        _ = try s.ledger.openHumanGate("P", "P-T1", .billing_budget, "over");
        try s.save();
        try std.testing.expectEqual(@as(u32, 0), run(&s, cfg, .{}).sent); // baseline: silent
    }
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    try std.testing.expectEqual(Summary{}, run(&s, cfg, .{})); // restarted: GATE-1 already sent
    _ = try s.ledger.openHumanGate("P", "P-T1", .strategic_decision, "again");
    try std.testing.expectEqual(@as(u32, 1), run(&s, cfg, .{}).failed);
    const stored = (try s.state.getAlloc(gpa, kv_key)).?;
    defer gpa.free(stored);
    try std.testing.expect(std.mem.indexOf(u8, stored, "\"gate:GATE-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, stored, "GATE-2") == null); // undelivered: retried
}
