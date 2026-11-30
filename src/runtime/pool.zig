const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const scheduler = @import("../engine/scheduler.zig");
const store_mod = @import("store.zig");
const driver = @import("driver.zig");

/// Imperative Multi-Threaded Worker Pool driving pure Sans-I/O `engine/scheduler.ScheduleQueue`.
/// Parallelizes isolated sandbox coding while serializing heavy `verify_mutex` suites.
pub const PoolOptions = struct {
    project_filter: ?[]const u8 = null,
    concurrency: usize = 3,
    max_steps_per_ticket: usize = 12,
    serialize_verify: bool = true,
    hooks: driver.StepHooks = .{},
};

pub const PoolSummary = struct {
    workers_spawned: usize,
    tickets_processed: usize,
    steps_executed: usize,
    tickets_live: usize,
    tickets_waiting_human: usize,
};

const SharedPoolState = struct {
    gpa: Allocator,
    io: Io,
    store: *store_mod.Store,
    mutex: Io.Mutex = .init,
    verify_mutex: Io.Mutex = .init,
    queue: scheduler.ScheduleQueue,
    options: PoolOptions,
    tickets_processed: usize = 0,
    steps_executed: usize = 0,
    out_buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *SharedPoolState) void {
        self.queue.deinit();
        self.out_buf.deinit(self.gpa);
    }

    fn claimNext(self: *SharedPoolState) !?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queue.claimNext(&self.store.ledger, self.options.project_filter);
    }

    fn release(self: *SharedPoolState, tid: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.queue.releaseTicket(tid);
    }
};

pub fn runParallelPool(store: *store_mod.Store, opts: PoolOptions, out: *Io.Writer) !PoolSummary {
    const worker_count = @max(@as(usize, 1), @min(opts.concurrency, @as(usize, limits.max_workers)));
    limits.assert(worker_count >= 1 and worker_count <= limits.max_workers);

    const runnable_count = scheduler.countRunnable(&store.ledger, opts.project_filter);
    if (runnable_count == 0) {
        try out.writeAll("No runnable tickets.\n");
        return .{ .workers_spawned = 0, .tickets_processed = 0, .steps_executed = 0, .tickets_live = scheduler.countStage(&store.ledger, .live), .tickets_waiting_human = scheduler.countStage(&store.ledger, .waiting_human) };
    }

    const actual_workers = @min(worker_count, runnable_count);
    var shared: SharedPoolState = .{ .gpa = store.gpa, .io = store.io, .store = store, .queue = scheduler.ScheduleQueue.init(store.gpa, 1), .options = opts };
    defer shared.deinit();

    var threads: std.ArrayList(std.Thread) = .empty;
    defer threads.deinit(store.gpa);
    for (0..actual_workers) |wid| try threads.append(store.gpa, try std.Thread.spawn(.{}, workerLoop, .{ &shared, wid + 1 }));
    for (threads.items) |th| th.join();

    if (shared.out_buf.items.len > 0) try out.writeAll(shared.out_buf.items);
    return .{
        .workers_spawned = actual_workers,
        .tickets_processed = shared.tickets_processed,
        .steps_executed = shared.steps_executed,
        .tickets_live = scheduler.countStage(&store.ledger, .live),
        .tickets_waiting_human = scheduler.countStage(&store.ledger, .waiting_human),
    };
}

fn workerLoop(shared: *SharedPoolState, worker_id: usize) void {
    var hooks = shared.options.hooks;
    hooks.ledger_mutex = &shared.mutex;
    if (shared.options.serialize_verify) hooks.verify_mutex = &shared.verify_mutex;

    for (0..limits.max_tickets) |_| {
        const ticket_id = (shared.claimNext() catch return) orelse break;
        defer shared.gpa.free(ticket_id);
        defer shared.release(ticket_id);

        shared.mutex.lockUncancelable(shared.io);
        shared.tickets_processed += 1;
        shared.mutex.unlock(shared.io);

        for (0..shared.options.max_steps_per_ticket) |_| {
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);

            const res = driver.tickTicket(shared.store, ticket_id, hooks) catch |err| {
                appendLog(shared, "[worker-{d}] {s}: error {s}\n", .{ worker_id, ticket_id, @errorName(err) });
                break;
            };
            shared.steps_executed += 1;
            appendLog(shared, "[worker-{d}] {s}: {s} -> {s} ({s})\n", .{ worker_id, res.ticket_id, @tagName(res.previous_stage), @tagName(res.new_stage), res.note });
            if (!res.new_stage.isRunnable()) break;
        }
    }
}

fn appendLog(shared: *SharedPoolState, comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.allocPrint(shared.gpa, fmt, args) catch return;
    defer shared.gpa.free(line);
    shared.out_buf.appendSlice(shared.gpa, line) catch {};
}

test "runtime parallel worker pool processes multiple tickets concurrently across workers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-pool";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    _ = try store.ledger.registerProject(.{ .id = "MULTI", .name = "Multi", .repo_path = ".", .budget_cents = 5000 });
    _ = try store.ledger.createTicket("MULTI", "Task A", "A", .feature, 1, 300);
    _ = try store.ledger.createTicket("MULTI", "Task B", "B", .feature, 1, 300);
    _ = try store.ledger.createTicket("MULTI", "Task C", "C", .feature, 2, 300);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const summary = try runParallelPool(&store, .{
        .project_filter = "MULTI",
        .concurrency = 3,
        .hooks = .{ .implement_cmd = "sleep 0.4", .verify_cmd = "true", .review_cmd = "true", .holdout_cmd = "true", .release_cmd = "true", .candidate_sha_override = "sha-p" },
    }, &out.writer);
    const elapsed_ms: i64 = @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds - start_ns, std.time.ns_per_ms));

    try std.testing.expectEqual(@as(usize, 3), summary.workers_spawned);
    try std.testing.expectEqual(@as(usize, 3), summary.tickets_live);
    try std.testing.expect(elapsed_ms < 1100);
}
