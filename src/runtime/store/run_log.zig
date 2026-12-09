const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const db_mod = @import("db.zig");

/// The `runs` table: one row per subprocess run (`runner.zig`). A row is written when the run
/// starts (`finished_at = 0`), its output tails are refreshed while it streams, and `finish`
/// records the outcome. Runs execute on pool worker threads, so the log writes through the
/// store's side connection (`db.SideDb`, every statement under its mutex); the store's main
/// connection is never touched from a worker.
pub const RunLog = struct {
    gpa: Allocator,
    side: *db_mod.SideDb,
    /// This node's name, stored with each run (`KOBO_NODE_NAME`); set by the CLI.
    node: []const u8 = "local",

    /// The `runs` table itself comes from `store_schema.ensure`.
    pub fn init(gpa: Allocator, side: *db_mod.SideDb) !*RunLog {
        const self = try gpa.create(RunLog);
        self.* = .{ .gpa = gpa, .side = side };
        return self;
    }

    pub fn deinit(self: *RunLog) void {
        self.gpa.destroy(self);
    }

    /// Records a run as started. Best-effort: a run never fails because its log row did.
    /// A repeated id (`self-upgrade-build`, ...) replaces the previous run with that id.
    pub fn start(self: *RunLog, run_id: []const u8, command: []const u8, started_at: i64) void {
        limits.assert(run_id.len > 0);
        self.side.lock();
        defer self.side.unlock();
        _ = self.side.db.run(
            \\INSERT INTO runs(id, command, started_at, node) VALUES(?1, ?2, ?3, ?4)
            \\ON CONFLICT(id) DO UPDATE SET command = excluded.command, started_at = excluded.started_at,
            \\  finished_at = 0, exit_code = 0, duration_ms = 0, stdout = '', stderr = '', node = excluded.node
        , .{ run_id, command, started_at, self.node }) catch |err| {
            std.log.warn("run_log: start {s}: {s}", .{ run_id, @errorName(err) });
        };
        _ = self.side.db.run("DELETE FROM run_steps WHERE run_id = ?1", .{run_id}) catch |err| {
            std.log.warn("run_log: clear steps {s}: {s}", .{ run_id, @errorName(err) });
        };
    }

    /// Adds one readable step (a JSON `steps.Step`) to a run. Best-effort.
    pub fn addStep(self: *RunLog, run_id: []const u8, seq: u32, at: i64, doc: []const u8) void {
        limits.assert(seq >= 1 and seq <= limits.max_run_steps);
        self.side.lock();
        defer self.side.unlock();
        _ = self.side.db.run("INSERT INTO run_steps(run_id, seq, at, doc) VALUES(?1, ?2, ?3, ?4)", .{ run_id, seq, at, doc }) catch |err| {
            std.log.warn("run_log: step {s}#{d}: {s}", .{ run_id, seq, @errorName(err) });
        };
    }

    /// A run's steps after `after`, oldest first. Rows and strings live in `arena`.
    pub fn steps(self: *RunLog, arena: Allocator, run_id: []const u8, after: i64, limit: u32) ![]StepRow {
        limits.assert(limit > 0);
        self.side.lock();
        defer self.side.unlock();
        var q = try self.side.db.query(StepRow, "SELECT seq, at, doc FROM run_steps WHERE run_id = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3", .{ run_id, after, limit });
        defer q.deinit();
        return collect(StepRow, arena, &q, limit);
    }

    /// Refreshes a running run's output tails. Best-effort.
    pub fn progress(self: *RunLog, run_id: []const u8, stdout: []const u8, stderr: []const u8) void {
        self.side.lock();
        defer self.side.unlock();
        _ = self.side.db.run("UPDATE runs SET stdout = ?1, stderr = ?2 WHERE id = ?3 AND finished_at = 0", .{
            utf8Tail(stdout, limits.max_run_log_tail_bytes),
            utf8Tail(stderr, limits.max_run_log_tail_bytes),
            run_id,
        }) catch |err| {
            std.log.warn("run_log: progress {s}: {s}", .{ run_id, @errorName(err) });
        };
    }

    /// Records the outcome with a bounded, UTF-8-safe tail of each stream.
    pub fn finish(self: *RunLog, run: Finished) !void {
        limits.assert(run.run_id.len > 0 and run.finished_at > 0);
        self.side.lock();
        defer self.side.unlock();
        _ = try self.side.db.run(
            \\UPDATE runs SET finished_at = ?1, exit_code = ?2, duration_ms = ?3, stdout = ?4, stderr = ?5
            \\WHERE id = ?6
        , .{
            run.finished_at,
            run.exit_code,
            run.duration_ms,
            utf8Tail(run.stdout, limits.max_run_log_tail_bytes),
            utf8Tail(run.stderr, limits.max_run_log_tail_bytes),
            run.run_id,
        });
        if (prunesOnFinish(run.run_id)) {
            // Best-effort retention; `runs_by_started` keeps the scan cheap.
            _ = self.side.db.run("DELETE FROM runs WHERE started_at < ?1", .{run.finished_at - limits.run_log_retention_s}) catch |err| {
                std.log.warn("run_log: prune: {s}", .{@errorName(err)});
            };
            _ = self.side.db.run("DELETE FROM run_steps WHERE at < ?1", .{run.finished_at - limits.run_log_retention_s}) catch |err| {
                std.log.warn("run_log: prune steps: {s}", .{@errorName(err)});
            };
        }
    }

    /// The newest `limit` finished runs, newest first. Rows and strings live in `arena`.
    pub fn recentFinished(self: *RunLog, arena: Allocator, limit: u32) ![]FinishedRow {
        limits.assert(limit > 0);
        self.side.lock();
        defer self.side.unlock();
        var q = try self.side.db.query(FinishedRow,
            \\SELECT id, command, started_at, exit_code, duration_ms, stdout, stderr FROM runs
            \\WHERE finished_at > 0 ORDER BY started_at DESC, finished_at DESC, id DESC LIMIT ?1
        , .{limit});
        defer q.deinit();
        return collect(FinishedRow, arena, &q, limit);
    }

    /// Runs still going (`finished_at = 0`) that started within the last two hours, newest
    /// first; older ones were orphaned by a crash. Rows and strings live in `arena`.
    pub fn active(self: *RunLog, arena: Allocator, now: i64, limit: u32) ![]ActiveRow {
        limits.assert(limit > 0);
        self.side.lock();
        defer self.side.unlock();
        var q = try self.side.db.query(ActiveRow,
            \\SELECT id, command, started_at, stdout, stderr FROM runs
            \\WHERE finished_at = 0 AND started_at >= ?1 ORDER BY started_at DESC, id LIMIT ?2
        , .{ now - orphan_after_s, limit });
        defer q.deinit();
        return collect(ActiveRow, arena, &q, limit);
    }

    /// Closes runs orphaned by a dead worker (open past `orphan_sweep_after_s`): exit code -1 and
    /// an "orphaned" note, so they stop looking live forever. Returns how many were closed.
    pub fn sweepOrphans(self: *RunLog, now: i64) !u32 {
        limits.assert(now > orphan_sweep_after_s);
        self.side.lock();
        defer self.side.unlock();
        const n = try self.side.db.run(
            \\UPDATE runs SET finished_at = ?1, exit_code = -1, stderr = stderr || ?2
            \\WHERE finished_at = 0 AND started_at < ?3
        , .{ now, "\n[kobo] orphaned: its worker died before the run finished", now - orphan_sweep_after_s });
        limits.assert(n >= 0);
        return @intCast(n);
    }
};

pub const orphan_after_s: i64 = 2 * 3600;
/// The runner kills every subprocess at `max_subprocess_seconds`, so a run open this long lost its
/// process (worker killed by a rollout or crash) and will never finish on its own.
pub const orphan_sweep_after_s: i64 = limits.max_subprocess_seconds + 15 * 60;

/// About one finish in `run_log_prune_every` also deletes runs past retention.
fn prunesOnFinish(run_id: []const u8) bool {
    return std.hash.Wyhash.hash(0, run_id) % limits.run_log_prune_every == 0;
}

pub const Finished = struct {
    run_id: []const u8,
    finished_at: i64,
    exit_code: u8,
    duration_ms: i64,
    stdout: []const u8,
    stderr: []const u8,
};

pub const FinishedRow = struct {
    run_id: []const u8,
    command: []const u8,
    started_at: i64,
    exit_code: i64,
    duration_ms: i64,
    stdout: []const u8,
    stderr: []const u8,
};

pub const StepRow = struct { seq: i64, at: i64, doc: []const u8 };

pub const ActiveRow = struct {
    run_id: []const u8,
    command: []const u8,
    started_at: i64,
    stdout: []const u8,
    stderr: []const u8,
};

/// Copies every row (borrowed text is only valid until the next step) into `arena`.
fn collect(comptime Row: type, arena: Allocator, q: *db_mod.Query(Row), limit: u32) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    while (try q.next()) |r| {
        limits.assert(rows.items.len < limit);
        var owned = r;
        inline for (std.meta.fields(Row)) |f| {
            if (f.type == []const u8) @field(owned, f.name) = try arena.dupe(u8, @field(r, f.name));
        }
        try rows.append(arena, owned);
    }
    return rows.items;
}

/// The last at most `max_bytes` of `input`, starting on a UTF-8 character boundary.
pub fn utf8Tail(input: []const u8, max_bytes: usize) []const u8 {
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

test "run log records a run from start to finish and lists active and finished runs" {
    const store_mod = @import("../store.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-run-log";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const log = s.runs;

    log.start("old", "sleep", 1_000);
    log.start("r1", "zig build", 10_000);
    log.progress("r1", "building...", "");
    const live = try log.active(a, 10_005, 16);
    try std.testing.expectEqual(@as(usize, 1), live.len); // "old" is an orphan
    try std.testing.expectEqualStrings("r1", live[0].run_id);
    try std.testing.expectEqualStrings("building...", live[0].stdout);
    try std.testing.expectEqual(@as(usize, 0), (try log.recentFinished(a, 10)).len);

    const big = try gpa.alloc(u8, limits.max_run_log_tail_bytes + 10);
    defer gpa.free(big);
    @memset(big, 'A');
    big[9] = 0xE2; // a 3-byte character straddling the cut at byte 10
    big[10] = 0x82;
    big[11] = 0xAC;
    try log.finish(.{ .run_id = "r1", .finished_at = 10_009, .exit_code = 2, .duration_ms = 9000, .stdout = big, .stderr = "boom" });
    log.progress("r1", "late", "late"); // a finished run is never reopened

    const done = try log.recentFinished(a, 10);
    try std.testing.expectEqual(@as(usize, 1), done.len);
    try std.testing.expectEqual(@as(i64, 2), done[0].exit_code);
    try std.testing.expectEqualStrings("boom", done[0].stderr);
    try std.testing.expectEqual(@as(usize, limits.max_run_log_tail_bytes - 2), done[0].stdout.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(done[0].stdout));
    try std.testing.expectEqual(@as(usize, 0), (try log.active(a, 10_010, 16)).len);

    log.start("r1", "zig build", 20_000); // same id again: a fresh run
    try std.testing.expectEqual(@as(usize, 0), (try log.recentFinished(a, 10)).len);
}

test "the orphan sweep closes runs whose worker died, and leaves live and finished runs alone" {
    const store_mod = @import("../store.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-run-log-orphans";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const log = s.runs;
    const now: i64 = 10 * 24 * 3600;

    log.start("dead", "codex exec", now - orphan_sweep_after_s - 1);
    log.progress("dead", "half", "way");
    log.start("live", "zig build", now - limits.max_subprocess_seconds + 60);
    log.start("done", "true", now - orphan_sweep_after_s - 100);
    try log.finish(.{ .run_id = "done", .finished_at = now - orphan_sweep_after_s - 90, .exit_code = 0, .duration_ms = 1, .stdout = "", .stderr = "" });

    try std.testing.expectEqual(@as(u32, 1), try log.sweepOrphans(now));
    try std.testing.expectEqual(@as(u32, 0), try log.sweepOrphans(now + 1)); // idempotent

    const done = try log.recentFinished(arena.allocator(), 10);
    try std.testing.expectEqual(@as(usize, 2), done.len);
    const dead = if (std.mem.eql(u8, done[0].run_id, "dead")) done[0] else done[1];
    try std.testing.expectEqualStrings("dead", dead.run_id);
    try std.testing.expectEqual(@as(i64, -1), dead.exit_code);
    try std.testing.expect(std.mem.startsWith(u8, dead.stderr, "way\n[kobo] orphaned"));
    const live = try log.active(arena.allocator(), now, 16);
    try std.testing.expectEqual(@as(usize, 1), live.len);
    try std.testing.expectEqualStrings("live", live[0].run_id);
}

test "a throttled finish prunes runs older than the retention window" {
    const store_mod = @import("../store.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = ".factory/test-run-log-prune";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var s = try store_mod.Store.init(gpa, io, dir);
    defer s.deinit();
    const log = s.runs;
    const now: i64 = 100 * 24 * 3600;

    log.start("ancient", "old", now - limits.run_log_retention_s - 10);
    try log.finish(.{ .run_id = "ancient", .finished_at = now - limits.run_log_retention_s - 5, .exit_code = 0, .duration_ms = 1, .stdout = "", .stderr = "" });
    log.start("recent", "new", now - 3600);
    try log.finish(.{ .run_id = "recent", .finished_at = now - 3500, .exit_code = 0, .duration_ms = 1, .stdout = "", .stderr = "" });

    // The first run id whose finish triggers pruning (about 1 in run_log_prune_every).
    var buf: [32]u8 = undefined;
    const pruner = for (0..10 * limits.run_log_prune_every) |i| {
        const id = try std.fmt.bufPrint(&buf, "run-{d}", .{i});
        if (prunesOnFinish(id)) break id;
    } else unreachable;
    log.start(pruner, "prune", now);
    try log.finish(.{ .run_id = pruner, .finished_at = now, .exit_code = 0, .duration_ms = 1, .stdout = "", .stderr = "" });

    try std.testing.expectEqual(@as(i64, 0), try log.side.db.scalarInt("SELECT count(*) FROM runs WHERE id = ?1", .{"ancient"}));
    try std.testing.expectEqual(@as(i64, 2), try log.side.db.scalarInt("SELECT count(*) FROM runs", .{}));
}
