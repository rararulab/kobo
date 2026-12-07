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

/// Imperative Telemetry Snapshot & Push Exporter (`kobo telemetry snapshot|push`, `GET /api/v1/telemetry`).
/// Aggregates ledger, gateway, self-upgrade canary, recent events/usage JSONL, structured runs,
/// and backward-compatible execution receipts for local `kobo serve` UI and Cloudflare Workers KV.
pub const ReceiptSummary = struct {
    name: []u8,
    size_bytes: u64,
    tail: []u8,

    pub fn deinit(self: *ReceiptSummary, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.tail);
    }
};

pub const RunRecord = struct {
    run_id: []u8,
    command: []u8,
    exit_code: u8,
    duration_ms: i64,
    stdout: []u8,
    stderr: []u8,
    file_name: []u8,
    size_bytes: u64,

    pub fn deinit(self: *RunRecord, gpa: Allocator) void {
        gpa.free(self.run_id);
        gpa.free(self.command);
        gpa.free(self.stdout);
        gpa.free(self.stderr);
        gpa.free(self.file_name);
    }
};

const RunCollection = struct {
    runs: std.ArrayList(RunRecord) = .empty,
    receipts: std.ArrayList(ReceiptSummary) = .empty,

    fn deinit(self: *RunCollection, gpa: Allocator) void {
        for (self.runs.items) |*r| r.deinit(gpa);
        self.runs.deinit(gpa);
        for (self.receipts.items) |*r| r.deinit(gpa);
        self.receipts.deinit(gpa);
    }
};

const RunFileEntry = struct {
    name: []u8,
    size_bytes: u64,
    mtime_ns: i96,
};

pub const ActiveRunRecord = struct {
    run_id: []u8,
    command: []u8,
    started_at: i64,
    elapsed_ms: i64,
    stdout_tail: []u8,
    stderr_tail: []u8,

    pub fn deinit(self: *ActiveRunRecord, gpa: Allocator) void {
        gpa.free(self.run_id);
        gpa.free(self.command);
        gpa.free(self.stdout_tail);
        gpa.free(self.stderr_tail);
    }
};

const RawActiveJson = struct {
    run_id: ?[]const u8 = null,
    command: ?[]const u8 = null,
    started_at: ?i64 = null,
    stdout_tail: ?[]const u8 = null,
    stderr_tail: ?[]const u8 = null,
};

const RawReceiptJson = struct {
    run_id: ?[]const u8 = null,
    command: ?[]const u8 = null,
    exit_code: ?i64 = null,
    duration_ms: ?i64 = null,
    stdout: ?[]const u8 = null,
    stderr: ?[]const u8 = null,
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

    var collected = try collectRunsAndReceipts(gpa, store.io, store.state_dir, limits.max_telemetry_runs);
    defer collected.deinit(gpa);
    const runs_json = try std.json.Stringify.valueAlloc(gpa, collected.runs.items, .{});
    defer gpa.free(runs_json);
    const receipts_json = try std.json.Stringify.valueAlloc(gpa, collected.receipts.items, .{});
    defer gpa.free(receipts_json);

    var active = try collectActiveRuns(gpa, store.io, store.state_dir, store.ledger.clock_unix);
    defer {
        for (active.items) |*a| a.deinit(gpa);
        active.deinit(gpa);
    }
    const active_json = try std.json.Stringify.valueAlloc(gpa, active.items, .{});
    defer gpa.free(active_json);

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
        .{ ledger_json, gw_json, up_json, events_arr, usage_arr, active_json, runs_json, receipts_json, leases_json, intake_json },
    );
    return out.toOwnedSlice();
}

fn collectActiveRuns(gpa: Allocator, io: Io, state_dir: []const u8, now_unix: i64) !std.ArrayList(ActiveRunRecord) {
    var out: std.ArrayList(ActiveRunRecord) = .empty;
    errdefer {
        for (out.items) |*a| a.deinit(gpa);
        out.deinit(gpa);
    }
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/runs/active", .{state_dir});
    defer gpa.free(dir_path);

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return out;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        if (out.items.len >= 16) break;
        const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_path, entry.name });
        defer gpa.free(full);
        const raw = readFileTailAlloc(gpa, io, full, 32 * 1024) catch continue;
        defer gpa.free(raw);
        var parsed = std.json.parseFromSlice(RawActiveJson, gpa, raw, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        const started = parsed.value.started_at orelse now_unix;
        // Skip orphaned files older than 2 hours from hard crashes.
        if (now_unix > started and (now_unix - started) > 7200) continue;
        const elapsed: i64 = if (now_unix >= started) (now_unix - started) * 1000 else 0;
        try out.append(gpa, .{
            .run_id = try gpa.dupe(u8, parsed.value.run_id orelse entry.name),
            .command = try gpa.dupe(u8, parsed.value.command orelse ""),
            .started_at = started,
            .elapsed_ms = elapsed,
            .stdout_tail = try gpa.dupe(u8, parsed.value.stdout_tail orelse ""),
            .stderr_tail = try gpa.dupe(u8, parsed.value.stderr_tail orelse ""),
        });
    }
    return out;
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

fn collectRunsAndReceipts(gpa: Allocator, io: Io, state_dir: []const u8, max_count: u32) !RunCollection {
    limits.assert(max_count > 0);
    limits.assert(max_count <= limits.max_telemetry_run_scan);

    var out: RunCollection = .{};
    errdefer out.deinit(gpa);

    const dir_path = try std.fmt.allocPrint(gpa, "{s}/runs", .{state_dir});
    defer gpa.free(dir_path);

    var entries = try scanRunFiles(gpa, io, dir_path);
    defer {
        for (entries.items) |e| gpa.free(e.name);
        entries.deinit(gpa);
    }

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{}) catch return out;
    defer dir.close(io);

    const count = @min(entries.items.len, @as(usize, @intCast(max_count)));
    for (entries.items[0..count]) |entry| {
        try appendRunAndReceipt(gpa, io, dir, entry, &out);
    }
    return out;
}

fn appendRunAndReceipt(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    entry: RunFileEntry,
    out: *RunCollection,
) !void {
    var file = dir.openFile(io, entry.name, .{}) catch return;
    defer file.close(io);

    const max_read: usize = if (entry.size_bytes <= limits.max_telemetry_run_file_bytes)
        limits.max_telemetry_run_file_bytes
    else
        limits.max_telemetry_run_output_bytes;
    const raw = readOpenedFileTailAlloc(gpa, io, file, entry.size_bytes, max_read) catch
        try gpa.dupe(u8, "");
    defer gpa.free(raw);

    {
        var run = try parseRunRecord(gpa, entry.name, entry.size_bytes, raw);
        errdefer run.deinit(gpa);
        try out.runs.append(gpa, run);
    }
    {
        const tail = try gpa.dupe(u8, utf8TailSlice(raw, 2048));
        errdefer gpa.free(tail);
        const rec_name = try gpa.dupe(u8, entry.name);
        errdefer gpa.free(rec_name);
        try out.receipts.append(gpa, .{
            .name = rec_name,
            .size_bytes = entry.size_bytes,
            .tail = tail,
        });
    }
}

fn scanRunFiles(gpa: Allocator, io: Io, dir_path: []const u8) !std.ArrayList(RunFileEntry) {
    var entries: std.ArrayList(RunFileEntry) = .empty;
    errdefer {
        for (entries.items) |e| gpa.free(e.name);
        entries.deinit(gpa);
    }

    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return entries;
    defer dir.close(io);

    var it = dir.iterate();
    for (0..limits.max_telemetry_run_scan) |_| {
        const entry = (try it.next(io)) orelse break;
        if (entry.kind != .file) continue;
        var file = dir.openFile(io, entry.name, .{}) catch continue;
        defer file.close(io);
        const stat = file.stat(io) catch continue;
        const owned_name = try gpa.dupe(u8, entry.name);
        errdefer gpa.free(owned_name);
        try entries.append(gpa, .{
            .name = owned_name,
            .size_bytes = stat.size,
            .mtime_ns = stat.mtime.nanoseconds,
        });
    }

    std.mem.sort(RunFileEntry, entries.items, {}, runFileNewerFirst);
    return entries;
}

fn runFileNewerFirst(_: void, a: RunFileEntry, b: RunFileEntry) bool {
    if (a.mtime_ns != b.mtime_ns) return a.mtime_ns > b.mtime_ns;
    return std.mem.order(u8, a.name, b.name) == .gt;
}

fn parseRunRecord(gpa: Allocator, file_name: []const u8, size_bytes: u64, raw: []const u8) !RunRecord {
    limits.assert(file_name.len > 0);
    const fallback_id = stripJsonExtension(file_name);
    const parsed = std.json.parseFromSlice(RawReceiptJson, gpa, raw, .{
        .ignore_unknown_fields = true,
    }) catch {
        return buildRunRecord(gpa, fallback_id, "", 0, 0, raw, "", file_name, size_bytes);
    };
    defer parsed.deinit();

    const v = parsed.value;
    const has_schema = v.run_id != null or v.command != null or v.exit_code != null or
        v.duration_ms != null or v.stdout != null or v.stderr != null;
    if (!has_schema) {
        return buildRunRecord(gpa, fallback_id, "", 0, 0, raw, "", file_name, size_bytes);
    }

    return buildRunRecord(
        gpa,
        v.run_id orelse fallback_id,
        v.command orelse "",
        clampExitCode(v.exit_code orelse 0),
        v.duration_ms orelse 0,
        v.stdout orelse "",
        v.stderr orelse "",
        file_name,
        size_bytes,
    );
}

fn buildRunRecord(
    gpa: Allocator,
    run_id_src: []const u8,
    command_src: []const u8,
    exit_code: u8,
    duration_ms: i64,
    stdout_src: []const u8,
    stderr_src: []const u8,
    file_name_src: []const u8,
    size_bytes: u64,
) !RunRecord {
    limits.assert(file_name_src.len > 0);
    const max_tail: usize = limits.max_telemetry_run_output_bytes;
    const bounded_stdout = utf8TailSlice(stdout_src, max_tail);
    const bounded_stderr = utf8TailSlice(stderr_src, max_tail);
    limits.assert(bounded_stdout.len <= max_tail);
    limits.assert(bounded_stderr.len <= max_tail);

    const run_id = try gpa.dupe(u8, run_id_src);
    errdefer gpa.free(run_id);
    const command = try gpa.dupe(u8, command_src);
    errdefer gpa.free(command);
    const stdout = try gpa.dupe(u8, bounded_stdout);
    errdefer gpa.free(stdout);
    const stderr = try gpa.dupe(u8, bounded_stderr);
    errdefer gpa.free(stderr);
    const file_name = try gpa.dupe(u8, file_name_src);
    errdefer gpa.free(file_name);

    return .{
        .run_id = run_id,
        .command = command,
        .exit_code = exit_code,
        .duration_ms = duration_ms,
        .stdout = stdout,
        .stderr = stderr,
        .file_name = file_name,
        .size_bytes = size_bytes,
    };
}

fn utf8TailSlice(input: []const u8, max_bytes: usize) []const u8 {
    limits.assert(max_bytes > 0);
    if (input.len <= max_bytes) return input;
    var start = input.len - max_bytes;
    // Skip UTF-8 continuation bytes (10xxxxxx) so truncated tails remain valid UTF-8.
    for (0..3) |_| {
        if (start >= input.len) break;
        if ((input[start] & 0b1100_0000) != 0b1000_0000) break;
        start += 1;
    }
    const result = input[start..];
    limits.assert(result.len <= max_bytes);
    return result;
}

fn stripJsonExtension(file_name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, file_name, ".json") and file_name.len > 5) {
        return file_name[0 .. file_name.len - 5];
    }
    return file_name;
}

fn clampExitCode(code: i64) u8 {
    if (code < 0) return 1;
    if (code > 255) return 255;
    return @intCast(code);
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

fn writeFileWithMtime(io: Io, path: []const u8, data: []const u8, mtime_sec: i64) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    var file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const ts = Io.Timestamp.fromNanoseconds(@as(i96, mtime_sec) * std.time.ns_per_s);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = ts } });
}

test "runtime telemetry builds structured runs newest-first with fallback and bounded tails" {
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

    const rec_dir = ".factory/test-telemetry/runs";
    try Io.Dir.cwd().createDirPath(io, rec_dir);

    const big_out = try gpa.alloc(u8, 6000);
    defer gpa.free(big_out);
    @memset(big_out, 'A');
    const structured_older = try std.json.Stringify.valueAlloc(gpa, .{
        .run_id = "verify-META-T1-2",
        .command = "zig build check",
        .exit_code = @as(u8, 0),
        .duration_ms = @as(i64, 1450),
        .stdout = big_out,
        .stderr = "warn: minor",
    }, .{});
    defer gpa.free(structured_older);

    try writeFileWithMtime(io, ".factory/test-telemetry/runs/verify-META-T1-2.json", structured_older, 1_700_000_100);
    try writeFileWithMtime(io, ".factory/test-telemetry/runs/plain.log", "non-json fallback line\n", 1_700_000_200);
    try writeFileWithMtime(io, ".factory/test-telemetry/runs/sample.json", "{\"ok\":true}\n", 1_700_000_050);

    const snap = try buildTelemetryJsonAlloc(&store, "local-rara");
    defer gpa.free(snap);
    limits.assert(snap.len > 64);

    const SnapCheck = struct {
        events: []const struct { message: []const u8 },
        runs: []const struct {
            run_id: []const u8,
            command: []const u8,
            exit_code: u8,
            duration_ms: i64,
            stdout: []const u8,
            stderr: []const u8,
            file_name: []const u8,
            size_bytes: u64,
        },
        receipts: []const struct { name: []const u8, size_bytes: u64, tail: []const u8 },
    };
    const parsed = try std.json.parseFromSlice(SnapCheck, gpa, snap, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try std.testing.expect(parsed.value.events.len >= 2);
    try std.testing.expect(parsed.value.events[0].message.len > 0);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.runs.len);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.receipts.len);

    // Newest-first order: plain.log (200) -> verify-META-T1-2.json (100) -> sample.json (50).
    try std.testing.expectEqualStrings("plain.log", parsed.value.runs[0].file_name);
    try std.testing.expectEqualStrings("non-json fallback line\n", parsed.value.runs[0].stdout);

    const structured = parsed.value.runs[1];
    try std.testing.expectEqualStrings("verify-META-T1-2", structured.run_id);
    try std.testing.expectEqualStrings("zig build check", structured.command);
    try std.testing.expectEqual(@as(u8, 0), structured.exit_code);
    try std.testing.expectEqual(@as(i64, 1450), structured.duration_ms);
    try std.testing.expectEqual(@as(usize, limits.max_telemetry_run_output_bytes), structured.stdout.len);
    try std.testing.expectEqualStrings("warn: minor", structured.stderr);

    try std.testing.expectEqualStrings("sample.json", parsed.value.runs[2].file_name);
    try std.testing.expectEqualStrings("{\"ok\":true}\n", parsed.value.runs[2].stdout);
}
