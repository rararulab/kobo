const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ledger_mod = @import("../core/ledger.zig");

/// Imperative Disk Persistence Shell for the pure Sans-I/O `core/ledger.Ledger`.
/// Owns `state_dir`, wall-clock injection, atomic `ledger.state.json` snapshots,
/// and append-only `ledger.events.jsonl` flushing.
pub const Store = struct {
    gpa: Allocator,
    io: Io,
    state_dir: []u8,
    ledger: ledger_mod.Ledger,

    pub fn init(gpa: Allocator, io: Io, state_dir: []const u8) !Store {
        var self: Store = .{
            .gpa = gpa,
            .io = io,
            .state_dir = try gpa.dupe(u8, state_dir),
            .ledger = ledger_mod.Ledger.init(gpa),
        };
        errdefer self.deinit();

        try Io.Dir.cwd().createDirPath(io, state_dir);
        const runs_dir = try std.fmt.allocPrint(gpa, "{s}/runs", .{state_dir});
        defer gpa.free(runs_dir);
        try Io.Dir.cwd().createDirPath(io, runs_dir);

        self.syncClock();
        try self.loadIfExists();
        return self;
    }

    pub fn deinit(self: *Store) void {
        self.ledger.deinit();
        self.gpa.free(self.state_dir);
    }

    pub fn syncClock(self: *Store) void {
        const ts = Io.Timestamp.now(self.io, .real);
        const secs: i64 = @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
        self.ledger.setClock(secs);
    }

    pub fn loadIfExists(self: *Store) !void {
        const path = try std.fmt.allocPrint(self.gpa, "{s}/ledger.state.json", .{self.state_dir});
        defer self.gpa.free(path);

        var file = Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close(self.io);

        const stat = try file.stat(self.io);
        if (stat.size == 0) return;

        const buf = try self.gpa.alloc(u8, @intCast(stat.size));
        defer self.gpa.free(buf);
        const n = try file.readPositionalAll(self.io, buf, 0);
        try self.ledger.loadSnapshotBytes(buf[0..n]);
    }

    pub fn save(self: *Store) !void {
        self.syncClock();
        try self.flushPendingEvents();

        const path = try std.fmt.allocPrint(self.gpa, "{s}/ledger.state.json", .{self.state_dir});
        defer self.gpa.free(path);

        const json_bytes = try self.ledger.serializeJsonAlloc(self.gpa);
        defer self.gpa.free(json_bytes);
        const with_nl = try std.fmt.allocPrint(self.gpa, "{s}\n", .{json_bytes});
        defer self.gpa.free(with_nl);

        var atomic = try Io.Dir.cwd().createFileAtomic(self.io, path, .{
            .make_path = true,
            .replace = true,
        });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, with_nl);
        try atomic.replace(self.io);
    }

    fn flushPendingEvents(self: *Store) !void {
        if (self.ledger.pending_events.items.len == 0) return;
        const jsonl = try self.ledger.drainPendingEventsJsonlAlloc(self.gpa);
        defer self.gpa.free(jsonl);
        if (jsonl.len == 0) return;

        const path = try std.fmt.allocPrint(self.gpa, "{s}/ledger.events.jsonl", .{self.state_dir});
        defer self.gpa.free(path);

        var file = try Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false });
        defer file.close(self.io);
        const end = try file.length(self.io);
        try file.writePositionalAll(self.io, jsonl, end);
    }
};

test "runtime Store persists and reloads Sans-I/O core Ledger atomically" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-store-roundtrip";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    {
        var s = try Store.init(gpa, io, tmp_dir);
        defer s.deinit();
        _ = try s.ledger.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = ".", .budget_cents = 1000 });
        const t = try s.ledger.createTicket("META", "Boot", "Boot", .bootstrap, 1, 200);
        _ = try s.ledger.openHumanGate("META", t.id, .billing_budget, "Approve");
        _ = try s.ledger.resolveHumanGate("GATE-1", true, "Approved", 500);
        try s.save();
    }
    {
        var reloaded = try Store.init(gpa, io, tmp_dir);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 1), reloaded.ledger.projects.items.len);
        try std.testing.expectEqual(@as(u64, 700), reloaded.ledger.findTicket("META-T1").?.budget_cents);
    }
}
