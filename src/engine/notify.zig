const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const ledger_mod = @import("../core/ledger.zig");
const ci_outage = @import("ci_outage.zig");

/// 100% Sans-I/O founder notification policy. Each cycle the coordinator lists the conditions that
/// deserve the founder's attention, each under a dedupe key: a pending human gate, all agents
/// unavailable, a red main CI, GitHub Actions not starting jobs, a failed ticket, a ticket stuck in one stage for 6h. A key is
/// announced once, when it first appears, and forgotten when its condition clears, so a later
/// recurrence is announced again. The sent keys persist in the state DB (`runtime/notify_io.zig`),
/// so a restart does not re-send. Delivery (webhook / Telegram) lives in the runtime.
pub const console_base = "https://kobo.crownni.com/";
pub const stuck_after_s: i64 = 6 * 3600;
/// Failures older than this are history, not news (and keep the sent set small).
pub const failed_window_s: i64 = 7 * 24 * 3600;
pub const max_notices_per_cycle: u32 = 10;
pub const max_keys: u32 = 4096;

pub const Kind = enum { gate_opened, agents_down, ci_red, ci_outage, ticket_failed, ticket_stuck };

/// When a non-terminal ticket was first seen in its current stage.
pub const Mark = struct { ticket_id: []const u8, stage: model.Stage, since: i64 };

/// Persisted between cycles. A missing state (first run) is a silent baseline: whatever is already
/// true is recorded as sent, so turning notifications on does not replay the backlog.
pub const State = struct {
    version: u32 = 1,
    sent: []const []const u8 = &.{},
    marks: []const Mark = &.{},
};

pub const Facts = struct {
    now: i64,
    /// Every implement agent is out of quota/auth (`Gateway.unavailableSummaryAlloc`).
    agents_down: bool = false,
    /// Projects whose main CI was read this cycle, and the red ones among them. A project that was
    /// not read keeps its previous CI state, so a flaky `gh` call does not re-announce a red CI.
    ci_checked: []const []const u8 = &.{},
    ci_red: []const []const u8 = &.{},
};

pub const Notice = struct { key: []const u8, kind: Kind, title: []const u8, text: []const u8 };

pub const Plan = struct {
    notices: []const Notice,
    /// Keys still active and already sent: persisted whatever happens to `notices`.
    keep: []const []const u8,
    marks: []const Mark,
};

const Candidate = struct { key: []const u8, kind: Kind, ticket: ?*const model.Ticket = null, gate: ?*const model.HumanGate = null, project_id: []const u8 = "" };

/// Decides this cycle's notices. Everything is allocated in `arena`.
pub fn plan(arena: Allocator, l: *const ledger_mod.Ledger, prev: ?State, facts: Facts) !Plan {
    const old = prev orelse State{};
    var sent: std.StringHashMapUnmanaged(void) = .empty;
    for (old.sent) |k| try sent.put(arena, k, {});
    var cands: std.ArrayList(Candidate) = .empty;
    const marks = try collect(arena, l, old, facts, &cands);

    var notices: std.ArrayList(Notice) = .empty;
    var keep: std.ArrayList([]const u8) = .empty;
    for (cands.items) |c| {
        if (sent.contains(c.key) or prev == null) {
            try keep.append(arena, c.key);
        } else if (notices.items.len < max_notices_per_cycle) {
            try notices.append(arena, try render(arena, c));
        } // else: over this cycle's cap; still unsent, so it goes out next cycle.
    }
    limits.assert(notices.items.len <= max_notices_per_cycle);
    limits.assert(keep.items.len + notices.items.len <= cands.items.len);
    return .{ .notices = notices.items, .keep = keep.items, .marks = marks };
}

/// The state to persist: kept keys plus the notices actually delivered.
pub fn commit(arena: Allocator, p: Plan, delivered: []const bool) !State {
    limits.assert(delivered.len == p.notices.len);
    var sent: std.ArrayList([]const u8) = .empty;
    try sent.appendSlice(arena, p.keep);
    for (p.notices, delivered) |n, ok| if (ok) try sent.append(arena, n.key);
    // Bounded by construction (gates + projects + recent failures + live tickets); trim defensively.
    const out = sent.items[sent.items.len -| max_keys..];
    return .{ .sent = out, .marks = p.marks };
}

/// Every active condition, oldest kind first. Returns the updated stage marks.
fn collect(arena: Allocator, l: *const ledger_mod.Ledger, old: State, facts: Facts, out: *std.ArrayList(Candidate)) ![]const Mark {
    for (l.gates.items) |*g| {
        if (g.status != .pending) continue;
        try out.append(arena, .{ .key = try key(arena, "gate:{s}", .{g.id}), .kind = .gate_opened, .gate = g, .ticket = l.findTicketConst(g.ticket_id) });
    }
    if (facts.agents_down) try out.append(arena, .{ .key = "agents_down", .kind = .agents_down });
    for (facts.ci_red) |pid| {
        limits.assert(contains(facts.ci_checked, pid));
        try out.append(arena, .{ .key = try key(arena, "ci_red:{s}", .{pid}), .kind = .ci_red, .project_id = pid });
    }
    for (old.sent) |k| {
        if (!std.mem.startsWith(u8, k, "ci_red:") or contains(facts.ci_checked, k["ci_red:".len..])) continue;
        try out.append(arena, .{ .key = k, .kind = .ci_red, .project_id = k["ci_red:".len..] });
    }

    // One notice however many repos are hit: they share one GitHub bill.
    for (l.incidents.items) |inc| {
        if (inc.status == .resolved or !std.mem.eql(u8, inc.fingerprint, ci_outage.fingerprint)) continue;
        try out.append(arena, .{ .key = "ci_outage", .kind = .ci_outage, .project_id = inc.project_id });
        break;
    }

    var prev_marks: std.StringHashMapUnmanaged(Mark) = .empty;
    for (old.marks) |m| try prev_marks.put(arena, m.ticket_id, m);
    var marks: std.ArrayList(Mark) = .empty;
    for (l.tickets.items) |*t| {
        if (t.stage == .failed and facts.now - t.updated_at <= failed_window_s) {
            try out.append(arena, .{ .key = try key(arena, "failed:{s}", .{t.id}), .kind = .ticket_failed, .ticket = t });
        }
        if (!t.stage.isRunnable() or t.stage == .queued) continue;
        const pm = prev_marks.get(t.id);
        // While no agent can work, or GitHub starts no jobs, nothing is "stuck": the clock restarts after.
        const since = if (pm != null and pm.?.stage == t.stage and !facts.agents_down and t.release_hold_until == 0) pm.?.since else facts.now;
        try marks.append(arena, .{ .ticket_id = t.id, .stage = t.stage, .since = since });
        if (facts.now - since < stuck_after_s) continue;
        try out.append(arena, .{ .key = try key(arena, "stuck:{s}:{s}", .{ t.id, @tagName(t.stage) }), .kind = .ticket_stuck, .ticket = t });
    }
    limits.assert(marks.items.len <= l.tickets.items.len);
    return marks.items;
}

const title_max = 80;
const detail_max = 240;

fn render(arena: Allocator, c: Candidate) !Notice {
    const tid = if (c.ticket) |t| t.id else "";
    const ttl = if (c.ticket) |t| clip(t.title, title_max) else "";
    const text = switch (c.kind) {
        .gate_opened => try key(arena, "需要你拍板：{s}「{s}」\n类别：{s}\n{s}\n{s}#/inbox", .{ c.gate.?.ticket_id, ttl, @tagName(c.gate.?.category), clip(c.gate.?.prompt, detail_max), console_base }),
        .agents_down => try key(arena, "所有 implement agent 都不可用（额度或登录问题），工单暂停推进。\n{s}#/inbox", .{console_base}),
        .ci_red => try key(arena, "{s} 的 main 分支 CI 变红了。\n{s}#/inbox", .{ c.project_id, console_base }),
        .ci_outage => try key(arena, "{s}（{s}）。\n处理好付款后，在 GitHub 上重跑失败的任务。恢复前不合并发布 PR，也不为它开工单。\n{s}#/ops", .{ ci_outage.headline, c.project_id, console_base }),
        .ticket_failed => try key(arena, "工单失败：{s}「{s}」\n{s}\n{s}#/issues/{s}", .{ tid, ttl, clip(c.ticket.?.last_error, detail_max), console_base, tid }),
        .ticket_stuck => try key(arena, "工单在 {s} 阶段卡住超过 6 小时：{s}「{s}」\n{s}#/issues/{s}", .{ @tagName(c.ticket.?.stage), tid, ttl, console_base, tid }),
    };
    return .{ .key = c.key, .kind = c.kind, .title = titles.get(c.kind), .text = text };
}

/// ASCII titles: they travel in an HTTP header (ntfy `Title`).
const titles = std.EnumArray(Kind, []const u8).init(.{
    .gate_opened = "Kobo: decision needed",
    .agents_down = "Kobo: agents down",
    .ci_red = "Kobo: main CI red",
    .ci_outage = "Kobo: GitHub Actions down",
    .ticket_failed = "Kobo: ticket failed",
    .ticket_stuck = "Kobo: ticket stuck",
});

/// Telegram Bot API `sendMessage` body.
pub fn telegramJsonAlloc(gpa: Allocator, chat_id: []const u8, n: Notice) ![]u8 {
    limits.assert(chat_id.len > 0);
    const text = try std.fmt.allocPrint(gpa, "{s}\n{s}", .{ n.title, n.text });
    defer gpa.free(text);
    return std.json.Stringify.valueAlloc(gpa, .{ .chat_id = chat_id, .text = text, .disable_web_page_preview = true }, .{});
}

fn key(arena: Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(arena, fmt, args);
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// At most `max` bytes, cut on a UTF-8 boundary (Chinese titles are 3 bytes a character).
fn clip(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    limits.assert(end <= max);
    return s[0..end];
}

/// One cycle as the runtime runs it, with every notice delivered unless `fail_all`.
fn cycle(arena: Allocator, l: *const ledger_mod.Ledger, prev: ?State, facts: Facts, fail_all: bool) !struct { notices: []const Notice, next: State } {
    const p = try plan(arena, l, prev, facts);
    const delivered = try arena.alloc(bool, p.notices.len);
    @memset(delivered, !fail_all);
    return .{ .notices = p.notices, .next = try commit(arena, p, delivered) };
}

test "notify: first run is a silent baseline, then each gate is announced once" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l = ledger_mod.Ledger.init(std.testing.allocator);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    _ = try l.createTicket("P", "Old", "b", .feature, 2, null);
    _ = try l.openHumanGate("P", "P-T1", .billing_budget, "over budget");

    const c0 = try cycle(a, &l, null, .{ .now = 100 }, false);
    try std.testing.expectEqual(@as(usize, 0), c0.notices.len);
    try std.testing.expectEqualStrings("gate:GATE-1", c0.next.sent[0]);

    _ = try l.createTicket("P", "支付接口", "b", .feature, 2, null);
    _ = try l.openHumanGate("P", "P-T2", .destructive_op, "drop table?");
    const c1 = try cycle(a, &l, c0.next, .{ .now = 200 }, false);
    try std.testing.expectEqual(@as(usize, 1), c1.notices.len);
    try std.testing.expectEqual(Kind.gate_opened, c1.notices[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, c1.notices[0].text, "P-T2「支付接口」") != null);
    try std.testing.expect(std.mem.endsWith(u8, c1.notices[0].text, "https://kobo.crownni.com/#/inbox"));
    const c2 = try cycle(a, &l, c1.next, .{ .now = 300 }, false);
    try std.testing.expectEqual(@as(usize, 0), c2.notices.len);

    // A resolved gate's key is forgotten: the sent set stays as small as what is still open.
    _ = try l.resolveHumanGate("GATE-1", true, "ok", 0);
    const c3 = try cycle(a, &l, c2.next, .{ .now = 400 }, false);
    try std.testing.expectEqual(@as(usize, 1), c3.next.sent.len);
}

test "notify: agents-down and CI-red fire on the transition only; an undelivered notice retries" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l = ledger_mod.Ledger.init(std.testing.allocator);
    defer l.deinit();
    const base = try cycle(a, &l, null, .{ .now = 0 }, false);

    const down_failed = try cycle(a, &l, base.next, .{ .now = 1, .agents_down = true }, true);
    try std.testing.expectEqual(@as(usize, 1), down_failed.notices.len);
    const down = try cycle(a, &l, down_failed.next, .{ .now = 2, .agents_down = true }, false);
    try std.testing.expectEqual(Kind.agents_down, down.notices[0].kind);
    const still = try cycle(a, &l, down.next, .{ .now = 3, .agents_down = true }, false);
    try std.testing.expectEqual(@as(usize, 0), still.notices.len);
    const up = try cycle(a, &l, still.next, .{ .now = 4 }, false);
    const again = try cycle(a, &l, up.next, .{ .now = 5, .agents_down = true }, false);
    try std.testing.expectEqual(@as(usize, 1), again.notices.len);

    const checked: []const []const u8 = &.{ "META", "SHOP" };
    const red = try cycle(a, &l, base.next, .{ .now = 1, .ci_checked = checked, .ci_red = &.{"SHOP"} }, false);
    try std.testing.expectEqualStrings("ci_red:SHOP", red.notices[0].key);
    try std.testing.expect(std.mem.startsWith(u8, red.notices[0].text, "SHOP 的 main 分支 CI 变红了"));
    // SHOP's `gh` failed this cycle: unknown is not green, so no re-announcement later.
    const unknown = try cycle(a, &l, red.next, .{ .now = 2, .ci_checked = &.{"META"} }, false);
    const red_again = try cycle(a, &l, unknown.next, .{ .now = 3, .ci_checked = checked, .ci_red = &.{"SHOP"} }, false);
    try std.testing.expectEqual(@as(usize, 0), red_again.notices.len);
    const green = try cycle(a, &l, red_again.next, .{ .now = 4, .ci_checked = checked }, false);
    try std.testing.expectEqual(@as(usize, 0), green.next.sent.len);
}

test "notify: a GitHub Actions outage in several repos is one notice, sent again only after it clears" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l = ledger_mod.Ledger.init(std.testing.allocator);
    defer l.deinit();
    const base = try cycle(a, &l, null, .{ .now = 0 }, false);
    try ci_outage.open(&l, "META", "u");
    try ci_outage.open(&l, "SHOP", "u");
    const down = try cycle(a, &l, base.next, .{ .now = 1 }, false);
    try std.testing.expectEqual(@as(usize, 1), down.notices.len);
    try std.testing.expect(std.mem.startsWith(u8, down.notices[0].text, "GitHub Actions 没有启动"));
    try ci_outage.clear(&l, "META");
    const still = try cycle(a, &l, down.next, .{ .now = 2 }, false);
    try std.testing.expectEqual(@as(usize, 0), still.notices.len);
    try ci_outage.clear(&l, "SHOP");
    const up = try cycle(a, &l, still.next, .{ .now = 3 }, false);
    try ci_outage.open(&l, "META", "u");
    try std.testing.expectEqual(@as(usize, 1), (try cycle(a, &l, up.next, .{ .now = 4 }, false)).notices.len);
}

test "notify: failed tickets and tickets stuck 6h in one stage, with the agents-down clock pause" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l = ledger_mod.Ledger.init(std.testing.allocator);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    const t = try l.createTicket("P", "Ship it", "b", .feature, 2, null);
    t.stage = .implementing;
    const h: i64 = 3600;
    const c0 = try cycle(a, &l, null, .{ .now = 0 }, false);
    const c1 = try cycle(a, &l, c0.next, .{ .now = 5 * h }, false);
    try std.testing.expectEqual(@as(usize, 0), c1.notices.len);
    // Agents went down at 5h: the stuck clock restarts, nothing fires at 7h.
    const c2 = try cycle(a, &l, c1.next, .{ .now = 6 * h, .agents_down = true }, false);
    const c3 = try cycle(a, &l, c2.next, .{ .now = 7 * h }, false);
    try std.testing.expectEqual(@as(usize, 0), c3.notices.len);
    const c4 = try cycle(a, &l, c3.next, .{ .now = 12 * h }, false);
    try std.testing.expectEqual(@as(usize, 1), c4.notices.len);
    try std.testing.expectEqualStrings("stuck:P-T1:implementing", c4.notices[0].key);
    try std.testing.expect(std.mem.endsWith(u8, c4.notices[0].text, "#/issues/P-T1"));
    const c5 = try cycle(a, &l, c4.next, .{ .now = 13 * h }, false);
    try std.testing.expectEqual(@as(usize, 0), c5.notices.len);

    t.stage = .failed;
    t.last_error = "verify failed 3x";
    t.updated_at = 13 * h;
    const c6 = try cycle(a, &l, c5.next, .{ .now = 14 * h }, false);
    try std.testing.expectEqual(Kind.ticket_failed, c6.notices[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, c6.notices[0].text, "verify failed 3x") != null);
    try std.testing.expectEqual(@as(usize, 0), c6.next.marks.len);
}

test "notify: telegram body and UTF-8-safe clipping" {
    const gpa = std.testing.allocator;
    const body = try telegramJsonAlloc(gpa, "42", .{ .key = "agents_down", .kind = .agents_down, .title = "T", .text = "全部\"不可用\"" });
    defer gpa.free(body);
    try std.testing.expectEqualStrings("{\"chat_id\":\"42\",\"text\":\"T\\n全部\\\"不可用\\\"\",\"disable_web_page_preview\":true}", body);
    try std.testing.expectEqualStrings("支", clip("支付", 4));
    try std.testing.expectEqualStrings("ab", clip("ab", 4));
}
