const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");

pub const Request = struct {
    url: []const u8,
    body: []const u8,
    content_type: []const u8 = "application/json",
    /// Sent as `Authorization: Bearer <token>`.
    bearer_token: []const u8 = "",
    /// ntfy's `Title` header.
    title: []const u8 = "",
    timeout_s: u32,
};

/// stdin holds curl config lines, a blank line, then the body. `read` takes no more than its
/// line, so curl finds the body next on fd 3. URL and headers may hold tokens: in an argv every
/// user on the host could read them.
const script = "exec 3<&0; while IFS= read -r l && [ -n \"$l\" ]; do printf '%s\\n' \"$l\"; done | exec curl -K - -sf --max-time \"$1\" -X POST --data-binary @/dev/fd/3";

/// POSTs with curl; true on a 2xx/3xx reply within `timeout_s`. Not `std.http.Client`: in Zig 0.16
/// it sends HTTPS requests through a proxy in plain text and ignores `no_proxy`.
pub fn post(gpa: Allocator, io: Io, req: Request) !bool {
    limits.assert(req.timeout_s > 0);
    var head: Io.Writer.Allocating = .init(gpa);
    defer head.deinit();
    try option(&head.writer, "url", "", req.url);
    try option(&head.writer, "header", "Content-Type: ", req.content_type);
    if (req.bearer_token.len > 0) try option(&head.writer, "header", "Authorization: Bearer ", req.bearer_token);
    if (req.title.len > 0) try option(&head.writer, "header", "Title: ", req.title);
    try head.writer.writeByte('\n');

    var secs: [16]u8 = undefined;
    const argv = [_][]const u8{ "/bin/sh", "-c", script, "kobo-post", try std.fmt.bufPrint(&secs, "{d}", .{req.timeout_s}) };
    var child = try std.process.spawn(io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, head.written());
    try child.stdin.?.writeStreamingAll(io, req.body);
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    return term == .exited and term.exited == 0;
}

/// One `name = "value"` curl config line.
fn option(w: *Io.Writer, name: []const u8, prefix: []const u8, value: []const u8) !void {
    if (std.mem.indexOfAny(u8, value, "\r\n\x00") != null) return error.InvalidHeaderValue;
    try w.print("{s} = \"{s}", .{ name, prefix });
    for (value) |ch| {
        if (ch == '"' or ch == '\\') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeAll("\"\n");
}

/// Answers one request: 200 when its token and whole body arrived. Without `want_body` it never answers.
fn serveOne(io: Io, server: *Io.net.Server, want_body: ?[]const u8) anyerror!void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var in: [4096]u8 = undefined;
    var out: [256]u8 = undefined;
    var r = stream.reader(io, &in);
    var w = stream.writer(io, &out);
    var http = std.http.Server.init(&r.interface, &w.interface);
    var req = try http.receiveHead();
    const want = want_body orelse return Io.sleep(io, .fromSeconds(30), .awake);
    var authorized = false;
    var it = req.iterateHeaders();
    while (it.next()) |h| authorized = authorized or (std.ascii.eqlIgnoreCase(h.name, "authorization") and std.mem.eql(u8, h.value, "Bearer t\"0\\k"));
    var body_buf: [4096]u8 = undefined;
    const body = try (try req.readerExpectContinue(&body_buf)).allocRemaining(std.testing.allocator, .limited(1 << 21));
    defer std.testing.allocator.free(body);
    const ok = authorized and std.mem.eql(u8, body, want);
    try req.respond("", .{ .status = if (ok) .ok else .bad_request, .keep_alive = false });
}

test "post delivers token and a large body over stdin, and gives up on a server that never answers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{server.socket.address.getPort()});
    const body = "\n\nline\\n \"q\"\n" ** 60_000; // blank lines and quotes must pass untouched

    var answered = try io.concurrent(serveOne, .{ io, &server, body });
    try std.testing.expect(try post(gpa, io, .{ .url = url, .body = body, .bearer_token = "t\"0\\k", .timeout_s = 20 }));
    try answered.await(io);

    var hung = try io.concurrent(serveOne, .{ io, &server, null });
    defer hung.cancel(io) catch {};
    try std.testing.expect(!try post(gpa, io, .{ .url = url, .body = "{}", .timeout_s = 1 }));
    try std.testing.expectError(error.InvalidHeaderValue, post(gpa, io, .{ .url = url, .body = "", .bearer_token = "a\nb", .timeout_s = 1 }));
}
