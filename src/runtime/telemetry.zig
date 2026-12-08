const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const store_mod = @import("store.zig");
const leases = @import("leases.zig");
const platform_ops = @import("platform_ops.zig");
const gateway_mod = @import("gateway.zig");
const lifecycle = @import("lifecycle.zig");
const run_log = @import("run_log.zig");

/// Imperative Telemetry Snapshot & Push Exporter (`kobo telemetry snapshot|push`, `GET /api/v1/telemetry`).
/// Aggregates ledger, gateway, self-upgrade canary, recent events/usage JSONL, and runs from the
/// `runs` table (`run_log.zig`) for local `kobo serve` UI and Cloudflare Workers KV.
/// `runs`, `receipts` and `active_runs` keep the shape the web console reads.
pub const RunRecord = struct {
    run_id: []const u8,
    command: []const u8,
    exit_code: i64,
    duration_ms: i64,
    stdout: []const u8,
    stderr: []const u8,
    file_name: []const u8,
    size_bytes: u64,
};

pub const ReceiptSummary = struct {
    name: []const u8,
    size_bytes: u64,
    tail: []const u8,
};

pub const ActiveRunRecord = struct {
    run_id: []const u8,
    command: []const u8,
    started_at: i64,
    elapsed_ms: i64,
    stdout_tail: []const u8,
    stderr_tail: []const u8,
};

pub fn buildTelemetryJsonAlloc(store: *store_mod.Store, node_name: []const u8) ![]u8 {
    const gpa = store.gpa;
    store.syncClock();

    const ledger_json = try store.ledger.serializeTelemetryJsonAlloc(gpa, 20);
    defer gpa.free(ledger_json);

    var gw = try gateway_mod.Gateway.init(gpa, store.io, store.state_dir);
    defer gw.deinit();
    const gw_json = try gw.serializeJsonAlloc(gpa);
    defer gpa.free(gw_json);

    var up = try lifecycle.loadUpgradeState(gpa, store.io, store.state_dir);
    defer up.deinit();
    const up_json = try self_upgrade.serializeStateJsonAlloc(gpa, up.state);
    defer gpa.free(up_json);

    const events_arr = try store.recentEventsJsonArrayAlloc(gpa, 80);
    defer gpa.free(events_arr);
    const usage_arr = try readJsonlTailArrayAlloc(gpa, store.io, store.state_dir, "gateway.usage.jsonl", 50);
    defer gpa.free(usage_arr);

    const runs = try runsJsonAlloc(store.runs, gpa, store.ledger.clock_unix);
    defer runs.deinit(gpa);

    const leases_json = try leases.activeJsonAlloc(store, gpa);
    defer gpa.free(leases_json);
    const intake_json = try platform_ops.recentIntakeJobsJsonAlloc(store, gpa);
    defer gpa.free(intake_json);

    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\n  \"node\": ");
    try std.json.Stringify.value(.{
        .name = if (node_name.len > 0) node_name else "local",
        .state_dir = store.state_dir,
        .timestamp = store.ledger.clock_unix,
    }, .{}, w);
    try w.print(
        ",\n  \"ledger\": {s},\n  \"gateway\": {s},\n  \"self_upgrade\": {s},\n  \"events\": {s},\n  \"usage\": {s},\n  \"active_runs\": {s},\n  \"runs\": {s},\n  \"receipts\": {s},\n  \"leases\": {s},\n  \"intake_jobs\": {s}\n}}\n",
        .{ ledger_json, gw_json, up_json, events_arr, usage_arr, runs.active, runs.finished, runs.receipts, leases_json, intake_json },
    );
    return out.toOwnedSlice();
}

const RunsJson = struct {
    active: []u8,
    finished: []u8,
    receipts: []u8,

    fn deinit(self: RunsJson, gpa: Allocator) void {
        gpa.free(self.active);
        gpa.free(self.finished);
        gpa.free(self.receipts);
    }
};

/// `active_runs`, `runs` and `receipts` as JSON arrays, newest first.
fn runsJsonAlloc(log: *run_log.RunLog, gpa: Allocator, now_unix: i64) !RunsJson {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const max_out = limits.max_telemetry_run_output_bytes;

    const live = try log.active(arena, now_unix, limits.max_telemetry_active_runs);
    const active = try arena.alloc(ActiveRunRecord, live.len);
    for (live, active) |r, *a| a.* = .{
        .run_id = r.run_id,
        .command = r.command,
        .started_at = r.started_at,
        .elapsed_ms = @max(now_unix - r.started_at, 0) * 1000,
        .stdout_tail = r.stdout,
        .stderr_tail = r.stderr,
    };

    const done = try log.recentFinished(arena, limits.max_telemetry_runs);
    const finished = try arena.alloc(RunRecord, done.len);
    const receipts = try arena.alloc(ReceiptSummary, done.len);
    for (done, finished, receipts) |r, *f, *rc| {
        const size: u64 = r.stdout.len + r.stderr.len;
        f.* = .{
            .run_id = r.run_id,
            .command = r.command,
            .exit_code = r.exit_code,
            .duration_ms = r.duration_ms,
            .stdout = run_log.utf8Tail(r.stdout, max_out),
            .stderr = run_log.utf8Tail(r.stderr, max_out),
            .file_name = r.run_id,
            .size_bytes = size,
        };
        rc.* = .{ .name = r.run_id, .size_bytes = size, .tail = run_log.utf8Tail(if (r.stdout.len > 0) r.stdout else r.stderr, 2048) };
    }

    const active_json = try std.json.Stringify.valueAlloc(gpa, active, .{});
    errdefer gpa.free(active_json);
    const finished_json = try std.json.Stringify.valueAlloc(gpa, finished, .{});
    errdefer gpa.free(finished_json);
    return .{ .active = active_json, .finished = finished_json, .receipts = try std.json.Stringify.valueAlloc(gpa, receipts, .{}) };
}

pub fn pushTelemetry(store: *store_mod.Store, endpoint_base: []const u8, bearer_token: ?[]const u8, node_name: []const u8) !bool {
    const gpa = store.gpa;
    const payload = try buildTelemetryJsonAlloc(store, node_name);
    defer gpa.free(payload);

    try Io.Dir.cwd().createDirPath(store.io, store.state_dir);
    const tmp_path = try std.fmt.allocPrint(gpa, "{s}/telemetry.latest.json", .{store.state_dir});
    defer gpa.free(tmp_path);
    try Io.Dir.cwd().writeFile(store.io, .{ .sub_path = tmp_path, .data = payload });

    const trimmed = std.mem.trimEnd(u8, endpoint_base, "/");
    const url = try std.fmt.allocPrint(gpa, "{s}/api/v1/ingest", .{trimmed});
    defer gpa.free(url);
    const data_arg = try std.fmt.allocPrint(gpa, "@{s}", .{tmp_path});
    defer gpa.free(data_arg);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    // ponytail: payload was ~600KB (17s uplink) until history was trimmed to 20 records; page runs/receipts next if it grows.
    try argv.appendSlice(gpa, &.{ "curl", "-sf", "--max-time", "60", "-X", "POST", "-H", "Content-Type: application/json" });
    var auth_hdr: ?[]u8 = null;
    defer if (auth_hdr) |h| gpa.free(h);
    if (bearer_token) |tok| {
        if (tok.len > 0) {
            auth_hdr = try std.fmt.allocPrint(gpa, "Authorization: Bearer {s}", .{tok});
            try argv.appendSlice(gpa, &.{ "-H", auth_hdr.? });
        }
    }
    try argv.appendSlice(gpa, &.{ "--data-binary", data_arg, url });

    const res = std.process.run(gpa, store.io, .{ .argv = argv.items }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

fn readJsonlTailArrayAlloc(gpa: Allocator, io: Io, state_dir: []const u8, filename: []const u8, max_lines: usize) ![]u8 {
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ state_dir, filename });
    defer gpa.free(path);
    const raw = readFileTailAlloc(gpa, io, path, 256 * 1024) catch return gpa.dupe(u8, "[]");
    defer gpa.free(raw);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \r\t");
        if (t.len >= 2 and t[0] == '{' and t[t.len - 1] == '}') {
            try lines.append(gpa, t);
        }
    }
    const start = if (lines.items.len > max_lines) lines.items.len - max_lines else 0;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '[');
    for (lines.items[start..], 0..) |item, idx| {
        if (idx > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, item);
    }
    try out.append(gpa, ']');
    return out.toOwnedSlice(gpa);
}

fn readFileTailAlloc(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    return readOpenedFileTailAlloc(gpa, io, file, stat.size, max_bytes);
}

fn readOpenedFileTailAlloc(gpa: Allocator, io: Io, file: Io.File, file_size: u64, max_bytes: usize) ![]u8 {
    const clamped: usize = @intCast(@min(file_size, @as(u64, @intCast(max_bytes))));
    const offset: u64 = if (file_size > clamped) file_size - clamped else 0;
    const buf = try gpa.alloc(u8, clamped);
    errdefer gpa.free(buf);
    const n = try file.readPositionalAll(io, buf, offset);
    if (n == clamped) return buf;
    const shrunk = try gpa.dupe(u8, buf[0..n]);
    gpa.free(buf);
    return shrunk;
}

test "telemetry reads active and finished runs from the runs table, newest first, with bounded tails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const state_dir = ".factory/test-telemetry";
    Io.Dir.cwd().deleteTree(io, state_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, state_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, state_dir);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = "." });
    _ = try store.ledger.createTicket("META", "Obs test", "Verify snapshot", .feature, 1, 300);
    try store.save();
    store.syncClock();
    const now = store.ledger.clock_unix;

    const big_out = try gpa.alloc(u8, 6000);
    defer gpa.free(big_out);
    @memset(big_out, 'A');
    const log = store.runs;
    log.start("verify-META-T1-2", "zig build check", now - 60);
    try log.finish(.{ .run_id = "verify-META-T1-2", .finished_at = now - 58, .exit_code = 0, .duration_ms = 1450, .stdout = big_out, .stderr = "warn: minor" });
    log.start("impl-META-T1-3", "codex exec", now - 30);
    try log.finish(.{ .run_id = "impl-META-T1-3", .finished_at = now - 20, .exit_code = 1, .duration_ms = 9000, .stdout = "", .stderr = "boom" });
    log.start("review-META-T1-4", "claude -p", now - 5);
    log.progress("review-META-T1-4", "reading diff", "");

    const snap = try buildTelemetryJsonAlloc(&store, "local-rara");
    defer gpa.free(snap);
    limits.assert(snap.len > 64);

    const SnapCheck = struct {
        events: []const struct { message: []const u8 },
        active_runs: []const ActiveRunRecord,
        runs: []const RunRecord,
        receipts: []const ReceiptSummary,
    };
    const parsed = try std.json.parseFromSlice(SnapCheck, gpa, snap, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const v = parsed.value;

    try std.testing.expect(v.events.len >= 2);
    try std.testing.expectEqual(@as(usize, 1), v.active_runs.len);
    try std.testing.expectEqualStrings("review-META-T1-4", v.active_runs[0].run_id);
    try std.testing.expectEqualStrings("reading diff", v.active_runs[0].stdout_tail);
    try std.testing.expect(v.active_runs[0].elapsed_ms >= 5000);

    try std.testing.expectEqual(@as(usize, 2), v.runs.len);
    try std.testing.expectEqual(@as(usize, 2), v.receipts.len);
    try std.testing.expectEqualStrings("impl-META-T1-3", v.runs[0].run_id);
    try std.testing.expectEqual(@as(i64, 1), v.runs[0].exit_code);
    try std.testing.expectEqualStrings("boom", v.receipts[0].tail);

    const structured = v.runs[1];
    try std.testing.expectEqualStrings("verify-META-T1-2", structured.run_id);
    try std.testing.expectEqualStrings("verify-META-T1-2", structured.file_name);
    try std.testing.expectEqualStrings("zig build check", structured.command);
    try std.testing.expectEqual(@as(i64, 1450), structured.duration_ms);
    try std.testing.expectEqual(@as(usize, limits.max_telemetry_run_output_bytes), structured.stdout.len);
    try std.testing.expectEqualStrings("warn: minor", structured.stderr);
    try std.testing.expectEqual(@as(u64, 6000 + 11), structured.size_bytes);
}
