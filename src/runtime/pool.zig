const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const scheduler = @import("../engine/scheduler.zig");
const budget = @import("../engine/budget.zig");
const store_mod = @import("store.zig");
const driver = @import("driver.zig");
const gateway_mod = @import("gateway.zig");
const leases = @import("leases.zig");
const model = @import("../core/model.zig");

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
    /// This process's lease owner id ("<host>:<random>").
    owner: []u8,
    /// Renews workers' leases during long steps; slot `worker_id - 1` is that worker's.
    keeper: leases.Keeper,

    fn deinit(self: *SharedPoolState) void {
        self.queue.deinit();
        self.out_buf.deinit(self.gpa);
        self.gpa.free(self.owner);
    }

    /// Next ticket this worker may run: scheduler order, then a lease so other worker processes
    /// skip it. A ticket leased elsewhere stays in `in_flight`, so it is not retried this run.
    fn claimNext(self: *SharedPoolState) !?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (0..limits.max_tickets) |_| {
            const id = (try self.queue.claimNext(&self.store.ledger, self.options.project_filter)) orelse return null;
            if (try leases.tryAcquire(self.store, id, self.owner, leases.default_ttl_s)) return id;
            self.gpa.free(id);
        }
        return null;
    }

    fn releaseLease(self: *SharedPoolState, ticket_id: []const u8, slot: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.keeper.drop(slot);
        leases.release(self.store, ticket_id, self.owner) catch {}; // owner-scoped: never another's
    }
};

pub fn runParallelPool(
    store: *store_mod.Store,
    opts: PoolOptions,
    out: *Io.Writer,
) !PoolSummary {
    const max_workers: usize = @as(usize, limits.max_workers);
    const worker_count = @max(@as(usize, 1), @min(opts.concurrency, max_workers));
    limits.assert(worker_count >= 1);
    limits.assert(worker_count <= limits.max_workers);

    // Allocation-free until the first claim, so it moves into `shared` below without a deinit here.
    var queue = scheduler.ScheduleQueue.init(store.gpa, 1);
    queue.skip_stages = try agentStarvedStages(store, opts.hooks);
    const runnable_count = queue.countClaimable(&store.ledger, opts.project_filter);
    if (runnable_count == 0) {
        const starved = scheduler.countRunnable(&store.ledger, opts.project_filter);
        if (starved > 0) {
            try out.print("{d} runnable ticket(s) wait on cooling-down agents (quota/auth), unfinished dependencies, or a daily spend cap.\n", .{starved});
        } else try out.writeAll("No runnable tickets.\n");
        return .{
            .workers_spawned = 0,
            .tickets_processed = 0,
            .steps_executed = 0,
            .tickets_live = scheduler.countStage(&store.ledger, .live),
            .tickets_waiting_human = scheduler.countStage(&store.ledger, .waiting_human),
        };
    }

    const actual_workers = @min(worker_count, runnable_count);
    const steps_per_ticket_max = @min(
        opts.max_steps_per_ticket,
        @as(usize, limits.max_steps_per_ticket),
    );
    limits.assert(actual_workers >= 1);
    limits.assert(actual_workers <= limits.max_workers);
    limits.assert(steps_per_ticket_max <= limits.max_steps_per_ticket);
    var bounded_opts = opts;
    bounded_opts.max_steps_per_ticket = steps_per_ticket_max;
    const owner = try leases.newOwnerId(store.gpa, store.io);
    var shared: SharedPoolState = .{
        .gpa = store.gpa,
        .io = store.io,
        .store = store,
        .queue = queue,
        .options = bounded_opts,
        .owner = owner,
        .keeper = .{ .store = store, .owner = owner },
    };
    defer shared.deinit();

    const keeper_thread = try std.Thread.spawn(.{}, leases.Keeper.run, .{ &shared.keeper, &shared.mutex });
    defer {
        shared.keeper.stop.store(true, .release);
        keeper_thread.join();
    }
    {
        var threads: std.ArrayList(std.Thread) = .empty;
        defer threads.deinit(store.gpa);
        try threads.ensureTotalCapacity(store.gpa, actual_workers);
        defer for (threads.items) |th| th.join();
        for (0..actual_workers) |wid| {
            const th = try std.Thread.spawn(.{}, workerLoop, .{ &shared, wid + 1 });
            threads.appendAssumeCapacity(th);
        }
    }

    if (shared.out_buf.items.len > 0) try out.writeAll(shared.out_buf.items);
    return .{
        .workers_spawned = actual_workers,
        .tickets_processed = shared.tickets_processed,
        .steps_executed = shared.steps_executed,
        .tickets_live = scheduler.countStage(&store.ledger, .live),
        .tickets_waiting_human = scheduler.countStage(&store.ledger, .waiting_human),
    };
}

/// Stages to skip because the agent group their next step dispatches to is entirely cooling down.
/// Shell overrides (tests, local commands) never starve. `queued` may route to implement, so it
/// follows the implement group.
fn agentStarvedStages(store: *store_mod.Store, hooks: driver.StepHooks) !std.EnumSet(model.Stage) {
    var set: std.EnumSet(model.Stage) = .initEmpty();
    var gw = try gateway_mod.Gateway.init(store.gpa, store.io, store.state_dir, &store.state);
    defer gw.deinit();
    if (hooks.implement_cmd == null and !gw.groupAvailable("implement")) {
        set.insert(.implementing);
        set.insert(.queued);
    }
    if (hooks.review_cmd == null and !gw.groupAvailable("review")) set.insert(.reviewing);
    if (hooks.research_poc_cmd == null and !gw.groupAvailable("research")) set.insert(.researching);
    return set;
}

fn workerLoop(shared: *SharedPoolState, worker_id: usize) void {
    var hooks = shared.options.hooks;
    hooks.ledger_mutex = &shared.mutex;
    if (shared.options.serialize_verify) {
        hooks.verify_mutex = &shared.verify_mutex;
    } else {
        hooks.verify_mutex = null;
    }
    limits.assert(shared.options.max_steps_per_ticket <= limits.max_steps_per_ticket);

    const slot = worker_id - 1;
    for (0..limits.max_tickets) |_| {
        const ticket_id = (shared.claimNext() catch return) orelse break;
        defer shared.gpa.free(ticket_id);
        defer shared.releaseLease(ticket_id, slot);
        shared.mutex.lockUncancelable(shared.io);
        hooks.lease = shared.keeper.hold(slot, ticket_id);
        shared.mutex.unlock(shared.io);
        // Claimed tickets stay in `in_flight` for the whole pool run: a ticket that errors or
        // stays runnable is retried next cycle, never re-claimed in a hot loop up to max_tickets.

        shared.mutex.lockUncancelable(shared.io);
        shared.tickets_processed += 1;
        shared.mutex.unlock(shared.io);

        for (0..shared.options.max_steps_per_ticket) |_| {
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);

            // Renew before every step; a lost lease (expired, then taken by another worker) means
            // this worker must stop, or two workers would run the same ticket.
            if (!shared.keeper.renewNow(slot)) {
                appendLog(shared, "[worker-{d}] {s}: lease lost, stopping\n", .{ worker_id, ticket_id });
                break;
            }
            const res = driver.tickTicket(shared.store, ticket_id, hooks) catch |err| {
                appendLog(
                    shared,
                    "[worker-{d}] {s}: error {s}\n",
                    .{ worker_id, ticket_id, @errorName(err) },
                );
                break;
            };
            shared.steps_executed += 1;
            appendLog(
                shared,
                "[worker-{d}] {s}: {s} -> {s} ({s})\n",
                .{
                    worker_id,
                    res.ticket_id,
                    @tagName(res.previous_stage),
                    @tagName(res.new_stage),
                    res.note,
                },
            );
            if (!res.new_stage.isRunnable() or budget.capBlocksTicket(&shared.store.ledger, ticket_id)) break;
        }
    }
}

fn appendLog(shared: *SharedPoolState, comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.allocPrint(shared.gpa, fmt, args) catch return;
    defer shared.gpa.free(line);
    shared.out_buf.appendSlice(shared.gpa, line) catch {};
}

const RendezvousOptions = struct {
    barrier_dir: []const u8,
    target_workers: u32,
    polls_max: u32,
};

fn isSafeShellPath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '-') return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    for (path) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or
            ch == '/' or ch == '.' or ch == '-' or ch == '_';
        if (!ok) return false;
    }
    return true;
}

fn buildRendezvousCmd(gpa: Allocator, options: RendezvousOptions) ![]u8 {
    limits.assert(isSafeShellPath(options.barrier_dir));
    limits.assert(options.target_workers >= 2);
    limits.assert(options.polls_max >= 1);
    return std.fmt.allocPrint(
        gpa,
        "f={s}/w.$$; : > \"$f\"; i=0; " ++
            "while [ \"$i\" -lt {d} ]; do " ++
            "set -- {s}/w.*; " ++
            "if [ \"$#\" -ge {d} ] || [ -f {s}/ok ]; then " ++
            ": > {s}/ok; rm -f \"$f\"; exit 0; " ++
            "fi; " ++
            "sleep 0.01; i=$((i + 1)); " ++
            "done; rm -f \"$f\"; exit 1",
        .{
            options.barrier_dir,
            options.polls_max,
            options.barrier_dir,
            options.target_workers,
            options.barrier_dir,
            options.barrier_dir,
        },
    );
}

test "runtime parallel worker pool processes multiple tickets concurrently across workers" {
    // Goal: prove 3 workers overlap simultaneously in `implement_cmd` (via a 3-way
    // rendezvous barrier) while `verify_mutex` strictly serializes `verify_cmd` and
    // `holdout_cmd` (via an atomic lock directory + sticky overlap witness), without
    // wall-clock caps.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-pool";
    const barrier_dir = ".factory/test-pool/barrier";
    const ok_path = ".factory/test-pool/barrier/ok";
    const verify_lock_dir = ".factory/test-pool/verify.lock";
    const verify_overlap_path = ".factory/test-pool/verify.overlap";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    try std.testing.expect(isSafeShellPath(barrier_dir));
    try std.testing.expect(!isSafeShellPath(""));
    try std.testing.expect(!isSafeShellPath("-bad"));
    try std.testing.expect(!isSafeShellPath("../escape"));
    try std.testing.expect(!isSafeShellPath("bad;path"));

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    try Io.Dir.cwd().createDirPath(io, barrier_dir);
    _ = try store.ledger.registerProject(.{
        .id = "MULTI",
        .name = "Multi",
        .repo_path = ".",
        .budget_cents = 5000,
    });
    _ = try store.ledger.createTicket("MULTI", "Task A", "A", .feature, 1, 300);
    _ = try store.ledger.createTicket("MULTI", "Task B", "B", .feature, 1, 300);
    _ = try store.ledger.createTicket("MULTI", "Task C", "C", .feature, 2, 300);

    const impl_cmd = try buildRendezvousCmd(gpa, .{
        .barrier_dir = barrier_dir,
        .target_workers = 3,
        .polls_max = 1000,
    });
    defer gpa.free(impl_cmd);
    const verify_cmd = try std.fmt.allocPrint(
        gpa,
        "mkdir {s} || {{ : > {s}; exit 1; }}; sleep 0.02; rmdir {s}",
        .{ verify_lock_dir, verify_overlap_path, verify_lock_dir },
    );
    defer gpa.free(verify_cmd);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const summary = try runParallelPool(&store, .{
        .project_filter = "MULTI",
        .concurrency = 3,
        .hooks = .{
            .implement_cmd = impl_cmd,
            .verify_cmd = verify_cmd,
            .review_cmd = "echo 'KOBO_VERDICT: APPROVE'",
            .holdout_cmd = verify_cmd,
            .release_cmd = "true",
            .adr_dir = ".factory/test-pool/adr",
            .candidate_sha_override = "sha-p",
        },
    }, &out.writer);

    try std.testing.expectEqual(@as(usize, 3), summary.workers_spawned);
    try std.testing.expectEqual(@as(usize, 3), summary.tickets_processed);
    try std.testing.expectEqual(@as(usize, 18), summary.steps_executed);
    try std.testing.expectEqual(@as(usize, 3), summary.tickets_live);
    try Io.Dir.cwd().access(io, ok_path, .{});
    try std.testing.expectError(
        error.FileNotFound,
        Io.Dir.cwd().access(io, verify_overlap_path, .{}),
    );
    try std.testing.expectError(
        error.FileNotFound,
        Io.Dir.cwd().access(io, verify_lock_dir, .{}),
    );
}

test "runtime parallel worker pool rendezvous fails when serialized to single worker" {
    // Regression test (negative space): ensures the rendezvous barrier is non-vacuous
    // and fails `implement_cmd` (tripping retry + research breakers, not budget cap)
    // when concurrency = 1.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-pool-serial";
    const barrier_dir = ".factory/test-pool-serial/barrier";
    const ok_path = ".factory/test-pool-serial/barrier/ok";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    try Io.Dir.cwd().createDirPath(io, barrier_dir);
    _ = try store.ledger.registerProject(.{
        .id = "SERIAL",
        .name = "Serial",
        .repo_path = ".",
        .budget_cents = 5000,
    });
    _ = try store.ledger.createTicket("SERIAL", "Task A", "A", .feature, 1, 300);
    _ = try store.ledger.createTicket("SERIAL", "Task B", "B", .feature, 2, 300);

    const impl_cmd = try buildRendezvousCmd(gpa, .{
        .barrier_dir = barrier_dir,
        .target_workers = 2,
        .polls_max = 3,
    });
    defer gpa.free(impl_cmd);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const summary = try runParallelPool(&store, .{
        .project_filter = "SERIAL",
        .concurrency = 1,
        .hooks = .{
            .implement_cmd = impl_cmd,
            .verify_cmd = "true",
            .review_cmd = "echo 'KOBO_VERDICT: APPROVE'",
            .holdout_cmd = "true",
            .research_poc_cmd = "false",
            .release_cmd = "true",
            .adr_dir = ".factory/test-pool-serial/adr",
            .candidate_sha_override = "sha-s",
        },
    }, &out.writer);

    try std.testing.expectEqual(@as(usize, 1), summary.workers_spawned);
    try std.testing.expectEqual(@as(usize, 2), summary.tickets_processed);
    try std.testing.expectEqual(@as(usize, 10), summary.steps_executed);
    try std.testing.expectEqual(@as(usize, 0), summary.tickets_live);
    try std.testing.expectEqual(@as(usize, 2), summary.tickets_waiting_human);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, ok_path, .{}));
    try std.testing.expectEqual(@as(usize, 2), store.ledger.gates.items.len);
    for (store.ledger.gates.items) |gate| {
        try std.testing.expectEqual(.strategic_decision, gate.category);
    }
    for ([_][]const u8{ "SERIAL-T1", "SERIAL-T2" }) |tid| {
        const ticket = store.ledger.findTicket(tid).?;
        try std.testing.expectEqual(@as(u32, 2), ticket.verify_retries);
        try std.testing.expectEqual(@as(u32, 2), ticket.research_rounds);
    }
}

test "runtime parallel worker pool verify_mutex blocks concurrent verify rendezvous" {
    // Regression test (negative space): synchronizes 2 workers at `implement_cmd` so
    // both race into `verify_cmd` simultaneously, then proves `verify_mutex` blocks a
    // 2-way rendezvous inside `verify_cmd`.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-pool-verify-serial";
    const impl_barrier_dir = ".factory/test-pool-verify-serial/impl-barrier";
    const impl_ok_path = ".factory/test-pool-verify-serial/impl-barrier/ok";
    const verify_barrier_dir = ".factory/test-pool-verify-serial/verify-barrier";
    const verify_ok_path = ".factory/test-pool-verify-serial/verify-barrier/ok";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    try Io.Dir.cwd().createDirPath(io, impl_barrier_dir);
    try Io.Dir.cwd().createDirPath(io, verify_barrier_dir);
    _ = try store.ledger.registerProject(.{
        .id = "VSER",
        .name = "VerifySerial",
        .repo_path = ".",
        .budget_cents = 5000,
    });
    _ = try store.ledger.createTicket("VSER", "Task A", "A", .feature, 1, 300);
    _ = try store.ledger.createTicket("VSER", "Task B", "B", .feature, 1, 300);

    const impl_cmd = try buildRendezvousCmd(gpa, .{
        .barrier_dir = impl_barrier_dir,
        .target_workers = 2,
        .polls_max = 1000,
    });
    defer gpa.free(impl_cmd);
    const verify_cmd = try buildRendezvousCmd(gpa, .{
        .barrier_dir = verify_barrier_dir,
        .target_workers = 2,
        .polls_max = 10,
    });
    defer gpa.free(verify_cmd);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const summary = try runParallelPool(&store, .{
        .project_filter = "VSER",
        .concurrency = 2,
        .serialize_verify = true,
        .hooks = .{
            .implement_cmd = impl_cmd,
            .verify_cmd = verify_cmd,
            .review_cmd = "echo 'KOBO_VERDICT: APPROVE'",
            .holdout_cmd = "true",
            .research_poc_cmd = "false",
            .release_cmd = "true",
            .adr_dir = ".factory/test-pool-verify-serial/adr",
            .candidate_sha_override = "sha-v",
        },
    }, &out.writer);

    try std.testing.expectEqual(@as(usize, 2), summary.workers_spawned);
    try std.testing.expectEqual(@as(usize, 2), summary.tickets_processed);
    try std.testing.expectEqual(@as(usize, 14), summary.steps_executed);
    try std.testing.expectEqual(@as(usize, 0), summary.tickets_live);
    try std.testing.expectEqual(@as(usize, 2), summary.tickets_waiting_human);
    try Io.Dir.cwd().access(io, impl_ok_path, .{});
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, verify_ok_path, .{}));
    try std.testing.expectEqual(@as(usize, 2), store.ledger.gates.items.len);
    for (store.ledger.gates.items) |gate| {
        try std.testing.expectEqual(.strategic_decision, gate.category);
    }
    for ([_][]const u8{ "VSER-T1", "VSER-T2" }) |tid| {
        const ticket = store.ledger.findTicket(tid).?;
        try std.testing.expectEqual(@as(u32, 2), ticket.verify_retries);
        try std.testing.expectEqual(@as(u32, 2), ticket.research_rounds);
    }
}

test "runtime parallel worker pool allows concurrent verify when serialize_verify is false" {
    // Regression test (positive control): proves the 2-way `verify_cmd` rendezvous
    // succeeds when `serialize_verify` is false, showing the `verify_mutex` negative-space
    // test is non-vacuous.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-pool-verify-parallel";
    const impl_barrier_dir = ".factory/test-pool-verify-parallel/impl-barrier";
    const impl_ok_path = ".factory/test-pool-verify-parallel/impl-barrier/ok";
    const verify_barrier_dir = ".factory/test-pool-verify-parallel/verify-barrier";
    const verify_ok_path = ".factory/test-pool-verify-parallel/verify-barrier/ok";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    try Io.Dir.cwd().createDirPath(io, impl_barrier_dir);
    try Io.Dir.cwd().createDirPath(io, verify_barrier_dir);
    _ = try store.ledger.registerProject(.{
        .id = "VPAR",
        .name = "VerifyParallel",
        .repo_path = ".",
        .budget_cents = 5000,
    });
    _ = try store.ledger.createTicket("VPAR", "Task A", "A", .feature, 1, 300);
    _ = try store.ledger.createTicket("VPAR", "Task B", "B", .feature, 1, 300);

    const impl_cmd = try buildRendezvousCmd(gpa, .{
        .barrier_dir = impl_barrier_dir,
        .target_workers = 2,
        .polls_max = 1000,
    });
    defer gpa.free(impl_cmd);
    const verify_cmd = try buildRendezvousCmd(gpa, .{
        .barrier_dir = verify_barrier_dir,
        .target_workers = 2,
        .polls_max = 1000,
    });
    defer gpa.free(verify_cmd);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const summary = try runParallelPool(&store, .{
        .project_filter = "VPAR",
        .concurrency = 2,
        .serialize_verify = false,
        .hooks = .{
            .implement_cmd = impl_cmd,
            .verify_cmd = verify_cmd,
            .review_cmd = "echo 'KOBO_VERDICT: APPROVE'",
            .holdout_cmd = "true",
            .release_cmd = "true",
            .adr_dir = ".factory/test-pool-verify-parallel/adr",
            .candidate_sha_override = "sha-vp",
        },
    }, &out.writer);

    try std.testing.expectEqual(@as(usize, 2), summary.workers_spawned);
    try std.testing.expectEqual(@as(usize, 2), summary.tickets_processed);
    try std.testing.expectEqual(@as(usize, 12), summary.steps_executed);
    try std.testing.expectEqual(@as(usize, 2), summary.tickets_live);
    try std.testing.expectEqual(@as(usize, 0), summary.tickets_waiting_human);
    try Io.Dir.cwd().access(io, impl_ok_path, .{});
    try Io.Dir.cwd().access(io, verify_ok_path, .{});
}

test "runtime pool claims an erroring ticket once per run instead of hot-looping to max_tickets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-pool-claim-once";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer store.deinit();
    {
        // Only agent is out of quota -> every implement dispatch fails with AllAgentsUnavailable.
        var gw = try gateway_mod.Gateway.init(gpa, io, tmp_dir, &store.state);
        defer gw.deinit();
        const a = gw.arena.allocator();
        gw.profiles.clearRetainingCapacity();
        try gw.profiles.append(gpa, .{ .id = try a.dupe(u8, "dead"), .kind = .shell, .shell_cmd = try a.dupe(u8, "echo 'quota reached' >&2; exit 3") });
        gw.groups.clearRetainingCapacity();
        try gw.groups.append(gpa, .{ .name = try a.dupe(u8, "implement"), .members = try a.dupe([]const u8, &.{try a.dupe(u8, "dead")}) });
        try gw.save();
    }
    _ = try store.ledger.registerProject(.{ .id = "ONCE", .name = "Once", .repo_path = ".", .budget_cents = 5000 });
    _ = try store.ledger.createTicket("ONCE", "Task", "T", .feature, 1, 300);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const summary = try runParallelPool(&store, .{ .project_filter = "ONCE", .concurrency = 2 }, &out.writer);

    try std.testing.expectEqual(@as(usize, 1), summary.tickets_processed);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "AllAgentsUnavailable") != null);

    // Next cycle: the only agent is cooling down, so the ticket is left alone without a dispatch.
    var out2: Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    const again = try runParallelPool(&store, .{ .project_filter = "ONCE", .concurrency = 2 }, &out2.writer);
    try std.testing.expectEqual(@as(usize, 0), again.tickets_processed);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), "cooling-down agents") != null);
}
