const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const self_upgrade = @import("../engine/self_upgrade.zig");
const store_mod = @import("store.zig");
const gateway_mod = @import("gateway.zig");
const lifecycle = @import("lifecycle.zig");

/// Imperative Telemetry Snapshot & Push Exporter (`kobo telemetry snapshot|push`, `GET /api/v1/telemetry`).
/// Aggregates ledger, gateway, self-upgrade canary, recent events/usage JSONL, and execution receipts
/// for both local `kobo serve` UI and NAT-friendly Cloudflare Workers KV push ingestion.
pub const ReceiptSummary = struct {
    name: []u8,
    size_bytes: u64,
    tail: []u8,

    pub fn deinit(self: *ReceiptSummary, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.tail);
    }
};

pub fn buildTelemetryJsonAlloc(store: *store_mod.Store, node_name: []const u8) ![]u8 {
    const gpa = store.gpa;
    store.syncClock();

    const ledger_json = try store.ledger.serializeJsonAlloc(gpa);
    defer gpa.free(ledger_json);

    var gw = try gateway_mod.Gateway.init(gpa, store.io, store.state_dir);
    defer gw.deinit();
    const gw_json = try gw.serializeJsonAlloc(gpa);
    defer gpa.free(gw_json);

    var up = try lifecycle.loadUpgradeState(gpa, store.io, store.state_dir);
    defer up.deinit();
    const up_json = try self_upgrade.serializeStateJsonAlloc(gpa, up.state);
    defer gpa.free(up_json);

    const events_arr = try readJsonlTailArrayAlloc(gpa, store.io, store.state_dir, "ledger.events.jsonl", 80);
    defer gpa.free(events_arr);
    const usage_arr = try readJsonlTailArrayAlloc(gpa, store.io, store.state_dir, "gateway.usage.jsonl", 50);
    defer gpa.free(usage_arr);

    var receipts = try collectReceipts(gpa, store.io, store.state_dir, 25);
    defer {
        for (receipts.items) |*r| r.deinit(gpa);
        receipts.deinit(gpa);
    }
    const receipts_json = try std.json.Stringify.valueAlloc(gpa, receipts.items, .{});
    defer gpa.free(receipts_json);

    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\n  \"node\": ");
    try std.json.Stringify.value(.{
        .name = if (node_name.len > 0) node_name else "local",
        .state_dir = store.state_dir,
        .timestamp = store.ledger.clock_unix,
    }, .{}, w);
    try w.print(",\n  \"ledger\": {s},\n  \"gateway\": {s},\n  \"self_upgrade\": {s},\n  \"events\": {s},\n  \"usage\": {s},\n  \"receipts\": {s}\n}}\n", .{
        ledger_json, gw_json, up_json, events_arr, usage_arr, receipts_json,
    });
    return out.toOwnedSlice();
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
    try argv.appendSlice(gpa, &.{ "curl", "-sf", "--max-time", "10", "-X", "POST", "-H", "Content-Type: application/json" });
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

fn collectReceipts(gpa: Allocator, io: Io, state_dir: []const u8, max_count: usize) !std.ArrayList(ReceiptSummary) {
    var list: std.ArrayList(ReceiptSummary) = .empty;
    errdefer {
        for (list.items) |*r| r.deinit(gpa);
        list.deinit(gpa);
    }
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/receipts", .{state_dir});
    defer gpa.free(dir_path);

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return list;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (list.items.len >= max_count) break;
        if (entry.kind != .file) continue;
        const fpath = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_path, entry.name });
        defer gpa.free(fpath);
        var file = Io.Dir.cwd().openFile(io, fpath, .{}) catch continue;
        defer file.close(io);
        const stat = file.stat(io) catch continue;
        const tail = readOpenedFileTailAlloc(gpa, io, file, stat.size, 2048) catch try gpa.dupe(u8, "");
        try list.append(gpa, .{
            .name = try gpa.dupe(u8, entry.name),
            .size_bytes = stat.size,
            .tail = tail,
        });
    }
    return list;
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

test "runtime telemetry builds valid combined JSON snapshot including ledger, gateway, events, and receipts" {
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

    const rec_dir = ".factory/test-telemetry/receipts";
    try Io.Dir.cwd().createDirPath(io, rec_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ".factory/test-telemetry/receipts/sample.log", .data = "ok line\n" });

    const snap = try buildTelemetryJsonAlloc(&store, "local-rara");
    defer gpa.free(snap);
    limits.assert(snap.len > 64);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, snap, .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"local-rara\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"sample.log\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap, "\"META-T1\"") != null);
}
