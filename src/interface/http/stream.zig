const std = @import("std");
const Io = std.Io;
const http = std.http;
const limits = @import("../../core/limits.zig");
const store_mod = @import("../../runtime/store.zig");

/// `GET /api/v1/stream`: Server-Sent Events of new ledger events, so clients refresh on change
/// instead of polling. Each event is one frame (`id:` = event row id, `data:` = the event JSON);
/// a reconnecting EventSource resumes from `Last-Event-ID`. The stream ends after
/// `max_seconds` (EventSource reconnects) and holds the store lock only while reading.
pub const max_seconds = 600;
pub const max_streams = 8;

var open_streams: std.atomic.Value(u32) = .init(0);

pub fn serve(s: *store_mod.Store, mutex: *Io.Mutex, req: *http.Server.Request, last_event_id: ?[]const u8) !void {
    if (open_streams.fetchAdd(1, .monotonic) >= max_streams) {
        _ = open_streams.fetchSub(1, .monotonic);
        return req.respond("too many streams\n", .{ .status = .service_unavailable, .keep_alive = false });
    }
    defer _ = open_streams.fetchSub(1, .monotonic);

    var after: i64 = if (last_event_id) |v| std.fmt.parseInt(i64, std.mem.trim(u8, v, " "), 10) catch -1 else -1;
    var buf: [8 * 1024]u8 = undefined;
    var body = try req.respondStreaming(&buf, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "x-accel-buffering", .value = "no" },
        },
    } });
    try body.writer.writeAll("retry: 3000\n\n");
    try push(&body);

    var tick: u32 = 0;
    while (tick < max_seconds) : (tick += 1) {
        const batch = blk: {
            mutex.lockUncancelable(s.io);
            defer mutex.unlock(s.io);
            break :blk try s.eventsSseAlloc(s.gpa, after, 200);
        };
        defer s.gpa.free(batch.text);
        limits.assert(batch.last_id >= after or after < 0);
        after = batch.last_id;
        // An idle stream still pings every 15s so proxies keep it open.
        if (batch.text.len == 0 and tick % 15 == 0) try body.writer.writeAll(": ping\n\n");
        try body.writer.writeAll(batch.text);
        try push(&body); // a write error means the client left
        try Io.sleep(s.io, .fromSeconds(1), .awake);
    }
    try body.end();
}

/// BodyWriter.flush sends only what already reached the HTTP layer: drain the body's own buffer
/// (chunk-encoding it) first.
fn push(body: *http.BodyWriter) !void {
    try body.writer.flush();
    try body.flush();
}
