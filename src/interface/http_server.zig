const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const http_stream = @import("http_stream.zig");
const store_mod = @import("../runtime/store.zig");
const loop_kick = @import("loop_kick.zig");
const gateway_mod = @import("../runtime/gateway.zig");
const telemetry = @import("../runtime/telemetry.zig");
const driver = @import("../runtime/driver.zig");
const platform_ops = @import("../runtime/platform_ops.zig");
const commands = @import("../engine/commands.zig");
const budget_io = @import("../runtime/budget_io.zig");
const metrics_io = @import("../runtime/metrics_io.zig");
const http_agent = @import("http_agent.zig");

pub const RouteResponse = struct {
    status: http.Status,
    content_type: []const u8,
    body: []u8,

    pub fn deinit(self: *RouteResponse, gpa: Allocator) void {
        gpa.free(self.body);
    }
};

/// `body` is the request body, or for GET routes the query string (after `?`).
const RouteFn = *const fn (s: *store_mod.Store, gpa: Allocator, body: []const u8) anyerror!RouteResponse;

const Route = struct {
    method: http.Method,
    path: []const u8,
    mutating: bool = false,
    handler: RouteFn,
};

/// Declarative HTTP Control Plane routing table (zero `if/else if` route chains).
const routes = [_]Route{
    .{ .method = .GET, .path = "/healthz", .handler = handleHealthz },
    .{ .method = .GET, .path = "/auth/me", .handler = handleAuthMe },
    .{ .method = .GET, .path = "/metrics", .handler = handleMetrics },
    .{ .method = .GET, .path = "/api/v1/state", .handler = handleState },
    .{ .method = .GET, .path = "/api/v1/gateway", .handler = handleGateway },
    .{ .method = .GET, .path = "/api/v1/telemetry", .handler = handleTelemetry },
    .{ .method = .GET, .path = "/api/v1/nodes", .handler = handleNodes },
    .{ .method = .GET, .path = "/api/v1/spend", .handler = handleSpend },
    .{ .method = .GET, .path = "/api/v1/intake", .handler = handleIntakeList },
    .{ .method = .GET, .path = "/", .handler = handleUiIndex },
    .{ .method = .POST, .path = "/api/v1/intake", .mutating = true, .handler = handleIntake },
    .{ .method = .POST, .path = "/api/v1/tickets", .mutating = true, .handler = handleCreateTicket },
    .{ .method = .POST, .path = "/api/v1/ops/alerts", .mutating = true, .handler = handleOpsAlert },
    .{ .method = .POST, .path = "/api/v1/tickets/comment", .mutating = true, .handler = handleComment },
    .{ .method = .POST, .path = "/api/v1/tickets/actions", .mutating = true, .handler = handleTicketAction },
    .{ .method = .POST, .path = "/api/v1/gates/resolve", .mutating = true, .handler = handleGateResolve },
    .{ .method = .POST, .path = "/api/v1/projects/description", .mutating = true, .handler = handleDescribeProject },
    .{ .method = .POST, .path = "/api/v1/loop/trigger", .mutating = true, .handler = handleLoopTrigger },
    .{ .method = .POST, .path = "/api/v1/agents/credentials", .mutating = true, .handler = handleAgentCredentials },
    .{ .method = .POST, .path = "/api/v1/agents/enabled", .mutating = true, .handler = handleAgentEnabled },
};

fn handleAgentCredentials(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    const r = try http_agent.credentials(s, gpa, body);
    return .{ .status = r.status, .content_type = "application/json", .body = r.body };
}

fn handleAgentEnabled(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    const r = try http_agent.enabled(s, gpa, body);
    return .{ .status = r.status, .content_type = "application/json", .body = r.body };
}

pub fn serve(s: *store_mod.Store, host: []const u8, port: u16, expected_token: ?[]const u8) !void {
    const addr = try Io.net.IpAddress.parse(host, port);
    var tcp_server = try addr.listen(s.io, .{ .reuse_address = true });
    defer tcp_server.deinit(s.io);

    std.debug.print("Kobo Control Plane listening on http://{s}:{d}\n", .{ host, port });

    // Connections run concurrently (a slow client or an event stream must not stall the rest);
    // the store is single-connection state, so every store access holds `shared.mutex`.
    var shared: Shared = .{ .store = s, .token = expected_token };
    var group: Io.Group = .init;
    defer group.cancel(s.io);
    while (true) { // unbounded: daemon loop
        const stream = tcp_server.accept(s.io) catch |err| {
            std.debug.print("accept error: {s}\n", .{@errorName(err)});
            continue;
        };
        group.concurrent(s.io, serveConnection, .{ &shared, stream }) catch serveConnection(&shared, stream);
    }
}

const Shared = struct {
    store: *store_mod.Store,
    token: ?[]const u8,
    mutex: Io.Mutex = .init,
};

fn serveConnection(sh: *Shared, stream: Io.net.Stream) void {
    defer stream.close(sh.store.io);
    handleConnection(sh, stream) catch |err| {
        std.debug.print("connection error: {s}\n", .{@errorName(err)});
    };
}

fn handleConnection(sh: *Shared, stream: Io.net.Stream) !void {
    const s = sh.store;
    const expected_token = sh.token;
    var in_buf: [16 * 1024]u8 = undefined;
    var out_buf: [16 * 1024]u8 = undefined;
    var net_reader = stream.reader(s.io, &in_buf);
    var net_writer = stream.writer(s.io, &out_buf);

    var http_server = http.Server.init(&net_reader.interface, &net_writer.interface);
    var req = http_server.receiveHead() catch return;

    const method = req.head.method;
    const target_copy = try s.gpa.dupe(u8, req.head.target);
    defer s.gpa.free(target_copy);

    var auth_header_copy: ?[]u8 = null;
    defer if (auth_header_copy) |a| s.gpa.free(a);
    var last_event_id: ?[]u8 = null;
    defer if (last_event_id) |v| s.gpa.free(v);
    var it = req.iterateHeaders();
    while (it.next()) |hdr| {
        if (auth_header_copy == null and std.ascii.eqlIgnoreCase(hdr.name, "authorization")) auth_header_copy = try s.gpa.dupe(u8, hdr.value);
        if (last_event_id == null and std.ascii.eqlIgnoreCase(hdr.name, "last-event-id")) last_event_id = try s.gpa.dupe(u8, hdr.value);
    }

    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(s.gpa);
    const has_body = req.head.transfer_encoding != .none or (req.head.content_length orelse 0) > 0;
    if ((method == .POST or method == .PUT) and has_body) {
        var read_buf: [8192]u8 = undefined;
        const body_reader = req.readerExpectContinue(&read_buf) catch return;
        var chunk: [4096]u8 = undefined;
        while (body_buf.items.len < limits.max_http_body_bytes) {
            const n = body_reader.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try body_buf.appendSlice(s.gpa, chunk[0..n]);
        }
    }

    const path_only = if (std.mem.indexOfScalar(u8, target_copy, '?')) |q| target_copy[0..q] else target_copy;
    const is_public_health = std.mem.eql(u8, path_only, "/healthz");
    const is_unauth_api = std.mem.startsWith(u8, path_only, "/api/") and !isAuthorized(auth_header_copy, expected_token);
    if (method == .GET and !is_unauth_api and std.mem.eql(u8, path_only, "/api/v1/stream")) {
        return http_stream.serve(s, &sh.mutex, &req, last_event_id);
    }

    var resp = blk: {
        sh.mutex.lockUncancelable(s.io);
        defer sh.mutex.unlock(s.io);
        if (!is_public_health and !is_unauth_api) try s.reload();
        break :blk try routeRequestWithAuth(s, s.gpa, method, target_copy, body_buf.items, auth_header_copy, expected_token);
    };
    defer resp.deinit(s.gpa);

    try req.respond(resp.body, .{
        .status = resp.status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = resp.content_type },
            .{ .name = "x-kobo", .value = "zig-0.16-sans-io" },
        },
    });
}

pub fn routeRequest(s: *store_mod.Store, gpa: Allocator, method: http.Method, target: []const u8, body: []const u8) !RouteResponse {
    return routeRequestWithAuth(s, gpa, method, target, body, null, null);
}

pub fn routeRequestWithAuth(
    s: *store_mod.Store,
    gpa: Allocator,
    method: http.Method,
    target: []const u8,
    body: []const u8,
    auth_header: ?[]const u8,
    expected_token: ?[]const u8,
) !RouteResponse {
    const path_only = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target;
    if (std.mem.startsWith(u8, path_only, "/api/") and !isAuthorized(auth_header, expected_token)) {
        return jsonResponse(gpa, .unauthorized, "{\"error\":\"unauthorized\"}\n");
    }
    for (routes) |r| {
        if (r.method != method or !std.mem.eql(u8, r.path, path_only)) continue;
        if (r.mutating and !isAuthorized(auth_header, expected_token)) {
            return jsonResponse(gpa, .unauthorized, "{\"error\":\"unauthorized\"}\n");
        }
        const query = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[q + 1 ..] else "";
        return r.handler(s, gpa, if (method == .GET) query else body);
    }
    const ticket_prefix = "/api/v1/tickets/";
    if (method == .GET and std.mem.startsWith(u8, path_only, ticket_prefix)) {
        return handleTicketDetail(s, gpa, path_only[ticket_prefix.len..]);
    }
    if (method == .GET and std.mem.startsWith(u8, path_only, "/assets/")) {
        return handleDistAsset(s, gpa, path_only);
    }
    return jsonResponse(gpa, .not_found, "{\"error\":\"not found\"}\n");
}

fn isAuthorized(auth_header: ?[]const u8, expected_token: ?[]const u8) bool {
    const token = expected_token orelse return true;
    if (token.len == 0) return true;
    const hdr = auth_header orelse return false;
    if (!std.mem.startsWith(u8, hdr, "Bearer ")) return false;
    const provided = hdr[7..];
    if (provided.len != token.len) return false;
    var diff: u8 = 0;
    for (provided, token) |a, b| {
        diff |= a ^ b;
    }
    return diff == 0;
}

fn jsonResponse(gpa: Allocator, status: http.Status, body: []const u8) !RouteResponse {
    return .{ .status = status, .content_type = "application/json", .body = try gpa.dupe(u8, body) };
}

fn handleHealthz(_: *store_mod.Store, gpa: Allocator, _: []const u8) !RouteResponse {
    return jsonResponse(gpa, .ok, "{\"status\":\"ok\",\"service\":\"kobo\"}\n");
}

fn handleAuthMe(_: *store_mod.Store, gpa: Allocator, _: []const u8) !RouteResponse {
    return jsonResponse(gpa, .ok, "{\"authenticated\":true,\"oauth_configured\":false,\"mode\":\"local\",\"user\":{\"login\":\"local\",\"name\":\"Local Operator\",\"avatar_url\":\"\"}}\n");
}

fn handleMetrics(s: *store_mod.Store, gpa: Allocator, _: []const u8) !RouteResponse {
    return .{ .status = .ok, .content_type = "text/plain; version=0.0.4", .body = try metrics_io.renderAlloc(s, gpa) };
}

fn handleState(s: *store_mod.Store, gpa: Allocator, _: []const u8) !RouteResponse {
    return .{ .status = .ok, .content_type = "application/json", .body = try s.ledger.serializeJsonAlloc(gpa) };
}

fn handleGateway(s: *store_mod.Store, gpa: Allocator, _: []const u8) !RouteResponse {
    var gw = try gateway_mod.Gateway.init(gpa, s.io, s.state_dir, &s.state);
    defer gw.deinit();
    return .{ .status = .ok, .content_type = "application/json", .body = try gw.serializeJsonAlloc(gpa) };
}

fn handleTelemetry(s: *store_mod.Store, _: Allocator, _: []const u8) !RouteResponse {
    return .{ .status = .ok, .content_type = "application/json", .body = try telemetry.buildTelemetryJsonAlloc(s, s.node_name) };
}

fn handleNodes(s: *store_mod.Store, gpa: Allocator, _: []const u8) !RouteResponse {
    s.syncClock();
    const body = try std.fmt.allocPrint(gpa, "{{\"nodes\":[{{\"name\":\"local\",\"timestamp\":{d}}}]}}\n", .{s.ledger.clock_unix});
    return .{ .status = .ok, .content_type = "application/json", .body = body };
}

fn handleSpend(s: *store_mod.Store, gpa: Allocator, query: []const u8) !RouteResponse {
    return .{ .status = .ok, .content_type = "application/json", .body = try budget_io.spendJsonAlloc(gpa, s.io, &s.state, query) };
}

fn handleIntake(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    const job = platform_ops.enqueueIntake(s, body) catch {
        return jsonResponse(gpa, .bad_request, "{\"error\":\"invalid intake request\"}\n");
    };
    _ = loop_kick.kickLoop(s, gpa);
    const resp = try std.fmt.allocPrint(gpa, "{{\"queued\":true,\"job_id\":{d}}}\n", .{job});
    return .{ .status = .accepted, .content_type = "application/json", .body = resp };
}

/// `?project=<id>`: one project's planner requests (the telemetry blob has the newest 20 of all).
fn handleIntakeList(s: *store_mod.Store, gpa: Allocator, query: []const u8) !RouteResponse {
    const key = "project=";
    if (!std.mem.startsWith(u8, query, key)) return jsonResponse(gpa, .bad_request, "{\"error\":\"project is required\"}\n");
    const raw = try gpa.dupe(u8, query[key.len..]);
    defer gpa.free(raw);
    const body = platform_ops.projectIntakeJsonAlloc(s, gpa, std.Uri.percentDecodeInPlace(raw)) catch |err| switch (err) {
        error.ProjectNotFound => return jsonResponse(gpa, .not_found, "{\"error\":\"project not found\"}\n"),
        else => |e| return e,
    };
    return .{ .status = .ok, .content_type = "application/json", .body = body };
}

/// `GET /api/v1/tickets/:id`: the ticket, its newest 200 events (the telemetry blob carries
/// only the newest 80 events across all tickets).
fn handleTicketDetail(s: *store_mod.Store, gpa: Allocator, id: []const u8) !RouteResponse {
    const t = s.ledger.findTicketConst(id) orelse return jsonResponse(gpa, .not_found, "{\"error\":\"ticket not found\"}\n");
    const ticket_json = try std.json.Stringify.valueAlloc(gpa, t.*, .{});
    defer gpa.free(ticket_json);
    const events = try s.entityEventsJsonAlloc(gpa, id, 200);
    defer gpa.free(events);
    const body = try std.fmt.allocPrint(gpa, "{{\"ticket\":{s},\"events\":{s}}}\n", .{ ticket_json, events });
    return .{ .status = .ok, .content_type = "application/json", .body = body };
}

fn handleCreateTicket(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    return applyOp(s, gpa, .create_ticket, body, .created);
}

fn handleComment(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    return applyOp(s, gpa, .comment, body, .ok);
}

fn handleDescribeProject(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    return applyOp(s, gpa, .describe_project, body, .ok);
}

/// `{ticket_id, action, ...}`: cancel | retry | hold | resume | set_priority | edit | set_budget.
fn handleTicketAction(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    const op = commands.ticketActionOp(gpa, body) catch return jsonResponse(gpa, .bad_request, "{\"error\":\"UnknownAction\"}\n");
    return applyOp(s, gpa, op, body, .ok);
}

/// Writes straight to the store (versioned, field-merged saves make that safe next to a running
/// worker) and kicks a loop so new or unblocked work starts now.
fn applyOp(s: *store_mod.Store, gpa: Allocator, op: platform_ops.Op, body: []const u8, ok: http.Status) !RouteResponse {
    const id = platform_ops.apply(s, op, body) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "{{\"error\":\"{s}\"}}\n", .{@errorName(err)});
        const status: http.Status = switch (err) {
            error.TicketNotFound, error.GateNotFound => .not_found,
            error.InvalidTransition, error.GateAlreadyResolved => .conflict,
            else => .bad_request,
        };
        return .{ .status = status, .content_type = "application/json", .body = msg };
    };
    const resp = try std.fmt.allocPrint(gpa, "{{\"ok\":true,\"op\":\"{s}\",\"id\":\"{s}\"}}\n", .{ @tagName(op), id });
    _ = loop_kick.kickLoop(s, gpa);
    return .{ .status = ok, .content_type = "application/json", .body = resp };
}

fn handleOpsAlert(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    const AlertReq = struct { project_id: []const u8, fingerprint: []const u8, release_sha: []const u8, severity: []const u8 = "p1", summary: []const u8 };
    var parsed = std.json.parseFromSlice(AlertReq, gpa, body, .{ .ignore_unknown_fields = true }) catch {
        return jsonResponse(gpa, .bad_request, "{\"error\":\"invalid alert json\"}\n");
    };
    defer parsed.deinit();

    const a = parsed.value;
    const res = driver.ingestAlert(s, .{
        .project_id = a.project_id,
        .fingerprint = a.fingerprint,
        .release_sha = a.release_sha,
        .severity = model.severityFromString(a.severity) orelse .p1,
        .summary = a.summary,
    }) catch return jsonResponse(gpa, .not_found, "{\"error\":\"project not found\"}\n");

    const resp = try std.fmt.allocPrint(gpa, "{{\"incident_id\":\"{s}\",\"deduplicated\":{s},\"rolled_back\":{s},\"ticket_id\":\"{s}\",\"occurrences\":{d}}}\n", .{
        res.incident_id, if (res.deduplicated) "true" else "false", if (res.rolled_back) "true" else "false", res.ticket_id, res.occurrences,
    });
    return .{ .status = .ok, .content_type = "application/json", .body = resp };
}

fn handleGateResolve(s: *store_mod.Store, gpa: Allocator, body: []const u8) !RouteResponse {
    return applyOp(s, gpa, .resolve_gate, body, .ok);
}

fn handleLoopTrigger(s: *store_mod.Store, gpa: Allocator, _: []const u8) !RouteResponse {
    if (builtin.is_test and !s.state.wake_only) {
        return jsonResponse(gpa, .accepted, "{\"triggered\":true,\"note\":\"background kobo loop queued (test mode)\"}\n");
    }
    if (!loop_kick.kickLoop(s, gpa)) {
        return jsonResponse(gpa, .accepted, "{\"triggered\":true,\"note\":\"loop trigger accepted (background spawn unavailable)\"}\n");
    }
    if (s.state.wake_only) return jsonResponse(gpa, .accepted, "{\"triggered\":true,\"note\":\"wake requested: an idle worker starts a cycle within seconds\"}\n");
    return jsonResponse(gpa, .accepted, "{\"triggered\":true,\"note\":\"background kobo loop triggered\"}\n");
}

fn handleUiIndex(s: *store_mod.Store, gpa: Allocator, _: []const u8) !RouteResponse {
    if (readAssetAlloc(gpa, s.io, "web/apps/console/dist/index.html")) |html| {
        return .{ .status = .ok, .content_type = "text/html; charset=utf-8", .body = html };
    } else |_| {}
    return handleFallbackUi(s, gpa);
}

fn handleDistAsset(s: *store_mod.Store, gpa: Allocator, path_only: []const u8) !RouteResponse {
    if (std.mem.indexOf(u8, path_only, "..") != null) {
        return jsonResponse(gpa, .bad_request, "{\"error\":\"invalid asset path\"}\n");
    }
    const rel = try std.fmt.allocPrint(gpa, "web/apps/console/dist{s}", .{path_only});
    defer gpa.free(rel);
    const data = readAssetAlloc(gpa, s.io, rel) catch {
        return jsonResponse(gpa, .not_found, "{\"error\":\"asset not found\"}\n");
    };
    return .{ .status = .ok, .content_type = contentTypeForAsset(path_only), .body = data };
}

fn contentTypeForAsset(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".js")) return "application/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    return "application/octet-stream";
}

fn readAssetAlloc(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size: usize = @intCast(@min(stat.size, 512 * 1024));
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    return buf[0..n];
}

fn handleFallbackUi(s: *store_mod.Store, gpa: Allocator) !RouteResponse {
    const l = &s.ledger;
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(
        \\<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        \\<title>Meta-Factory OPC Control Plane</title>
        \\<style>body{font-family:-apple-system,system-ui,sans-serif;max-width:760px;margin:24px auto;padding:0 16px;background:#0b0d12;color:#e8ecf1}.card{background:#151923;border:1px solid #262c3d;border-radius:12px;padding:14px;margin:10px 0}.badge{display:inline-block;padding:2px 8px;border-radius:999px;font-size:12px;background:#232a3b;color:#9cc2ff}button{background:#2d6cdf;color:#fff;border:none;border-radius:8px;padding:8px 12px;margin-right:8px;cursor:pointer}button.reject{background:#a93232}</style></head><body>
        \\<h1>Meta-Factory Control Plane</h1>
        \\<p>API: <code>/api/v1/state</code> | <code>/api/v1/gateway</code> | <code>/api/v1/intake</code> | <code>/healthz</code> | <code>/metrics</code></p>
        \\<h2>Ask Factory Agent</h2><div class="card"><input id="req_pid" value="META" style="width:90px;padding:6px;background:#0b0d12;color:#fff;border:1px solid #333;border-radius:6px"/> <input id="req_text" placeholder="Drop an idea..." style="width:65%;padding:6px;background:#0b0d12;color:#fff;border:1px solid #333;border-radius:6px"/> <button onclick="submitIntake()">Ask</button></div>
        \\<h2>Pending Human Gates</h2>
    );
    var any_pending = false;
    for (l.gates.items) |g| {
        if (g.status != .pending) continue;
        any_pending = true;
        try w.print("<div class=\"card\"><span class=\"badge\">{s}</span> <strong>{s}</strong> ({s}/{s})<p>{s}</p><button onclick=\"resolveGate('{s}',true)\">Approve (+500c)</button><button class=\"reject\" onclick=\"resolveGate('{s}',false)\">Reject</button></div>", .{
            @tagName(g.category), g.id, g.project_id, g.ticket_id, g.prompt, g.id, g.id,
        });
    }
    if (!any_pending) try w.writeAll("<div class=\"card\">All clear — no pending human decisions.</div>");
    try w.writeAll("<h2>Projects</h2>");
    for (l.projects.items) |p| {
        try w.print("<div class=\"card\"><strong>{s}</strong> — {s}<br>Active: <code>{s}</code> | Budget: {d}/{d}c</div>", .{ p.id, p.name, p.active_sha, p.spent_cents, p.budget_cents });
    }
    try w.writeAll("<script>async function submitIntake(){const pid=document.getElementById('req_pid').value,req=document.getElementById('req_text').value;if(!req)return;await fetch('/api/v1/intake',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({project_id:pid,requirement:req})});location.reload();}async function resolveGate(id,approve){await fetch('/api/v1/gates/resolve',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({gate_id:id,approve,note:approve?'Approved':'Rejected',extra_budget_cents:approve?500:0})});location.reload();}</script></body></html>");
    return .{ .status = .ok, .content_type = "text/html; charset=utf-8", .body = try out.toOwnedSlice() };
}

test "http router serves routes and enforces optional Bearer auth on mutating endpoints" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-http";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var s = try store_mod.Store.init(gpa, io, tmp_dir);
    defer s.deinit();
    _ = try s.ledger.registerProject(.{ .id = "META", .name = "Meta", .repo_path = ".", .active_sha = "sha-2", .previous_good_sha = "sha-1" });

    var h = try routeRequest(&s, gpa, .GET, "/healthz", "");
    defer h.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, h.status);

    var unauth = try routeRequestWithAuth(&s, gpa, .POST, "/api/v1/ops/alerts", "{}", "Bearer wrong", "secret-123");
    defer unauth.deinit(gpa);
    try std.testing.expectEqual(http.Status.unauthorized, unauth.status);

    var auth_ok = try routeRequestWithAuth(&s, gpa, .POST, "/api/v1/ops/alerts", "{\"project_id\":\"META\",\"fingerprint\":\"oom\",\"release_sha\":\"sha-2\",\"severity\":\"p0\",\"summary\":\"OOM\"}", "Bearer secret-123", "secret-123");
    defer auth_ok.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, auth_ok.status);
    try std.testing.expect(std.mem.indexOf(u8, auth_ok.body, "\"rolled_back\":true") != null);

    const cases = [_]struct { body: []const u8, status: http.Status }{
        .{ .body = "{\"ticket_id\":\"META-T1\",\"action\":\"set_priority\",\"priority\":0}", .status = .ok },
        .{ .body = "{\"ticket_id\":\"META-T1\",\"action\":\"resume\"}", .status = .conflict },
        .{ .body = "{\"ticket_id\":\"META-T9\",\"action\":\"cancel\"}", .status = .not_found },
        .{ .body = "{\"ticket_id\":\"META-T1\",\"action\":\"explode\"}", .status = .bad_request },
    };
    for (cases) |c| {
        var r = try routeRequest(&s, gpa, .POST, "/api/v1/tickets/actions", c.body);
        defer r.deinit(gpa);
        try std.testing.expectEqual(c.status, r.status);
    }

    var described = try routeRequest(&s, gpa, .POST, "/api/v1/projects/description", "{\"project_id\":\"META\",\"description\":\"The factory\"}");
    defer described.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, described.status);
    try std.testing.expectEqualStrings("The factory", s.ledger.findProjectConst("META").?.description);
    const lists = [_]struct { target: []const u8, status: http.Status }{
        .{ .target = "/api/v1/intake?project=%4DETA", .status = .ok },
        .{ .target = "/api/v1/intake?project=NOPE", .status = .not_found },
        .{ .target = "/api/v1/intake", .status = .bad_request },
    };
    for (lists) |c| {
        var r = try routeRequest(&s, gpa, .GET, c.target, "");
        defer r.deinit(gpa);
        try std.testing.expectEqual(c.status, r.status);
    }
}

test "under Kubernetes an API write only records a wake request for the workers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-http-wake";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    var s = try store_mod.Store.init(gpa, io, tmp_dir);
    defer s.deinit();
    s.state.wake_only = true;

    var r = try routeRequest(&s, gpa, .POST, "/api/v1/loop/trigger", "");
    defer r.deinit(gpa);
    try std.testing.expectEqual(http.Status.accepted, r.status);
    try std.testing.expect(try s.state.takeWake());
    try std.testing.expect(!try s.state.takeWake());
}

test "http router enforces Bearer auth on all /api/* routes while keeping healthz and auth/me public" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-http-api-auth";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var s = try store_mod.Store.init(gpa, io, tmp_dir);
    defer s.deinit();
    _ = try s.ledger.registerProject(.{ .id = "META", .name = "Meta", .repo_path = "." });

    const token = "tunnel-secret-xyz";

    // Public endpoints remain accessible without Bearer auth.
    var health = try routeRequestWithAuth(&s, gpa, .GET, "/healthz", "", null, token);
    defer health.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, health.status);

    var auth_me = try routeRequestWithAuth(&s, gpa, .GET, "/auth/me", "", null, token);
    defer auth_me.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, auth_me.status);

    // Unauthenticated GET /api/* routes return 401 when expected_token is set.
    const protected_gets = [_][]const u8{
        "/api/v1/telemetry",
        "/api/v1/nodes",
        "/api/v1/state",
        "/api/v1/gateway",
    };
    for (protected_gets) |path| {
        var missing = try routeRequestWithAuth(&s, gpa, .GET, path, "", null, token);
        defer missing.deinit(gpa);
        try std.testing.expectEqual(http.Status.unauthorized, missing.status);

        var wrong = try routeRequestWithAuth(&s, gpa, .GET, path, "", "Bearer wrong-token", token);
        defer wrong.deinit(gpa);
        try std.testing.expectEqual(http.Status.unauthorized, wrong.status);
    }

    // Authenticated GET /api/v1/telemetry returns 200.
    var tel_ok = try routeRequestWithAuth(&s, gpa, .GET, "/api/v1/telemetry", "", "Bearer tunnel-secret-xyz", token);
    defer tel_ok.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, tel_ok.status);
    try std.testing.expect(std.mem.indexOf(u8, tel_ok.body, "\"META\"") != null);

    // POST /api/v1/loop/trigger requires Bearer auth and returns 202 Accepted when authorized.
    var trig_unauth = try routeRequestWithAuth(&s, gpa, .POST, "/api/v1/loop/trigger", "{}", null, token);
    defer trig_unauth.deinit(gpa);
    try std.testing.expectEqual(http.Status.unauthorized, trig_unauth.status);

    var trig_ok = try routeRequestWithAuth(&s, gpa, .POST, "/api/v1/loop/trigger", "{}", "Bearer tunnel-secret-xyz", token);
    defer trig_ok.deinit(gpa);
    try std.testing.expectEqual(http.Status.accepted, trig_ok.status);
    try std.testing.expect(std.mem.indexOf(u8, trig_ok.body, "\"triggered\":true") != null);
}

test "Store.reload picks up externally saved ledger changes for HTTP telemetry and state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-http-reload";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var serve_store = try store_mod.Store.init(gpa, io, tmp_dir);
    defer serve_store.deinit();

    // Reloading before ledger.state.json exists is safe.
    try serve_store.reload();

    {
        var external = try store_mod.Store.init(gpa, io, tmp_dir);
        defer external.deinit();
        _ = try external.ledger.registerProject(.{ .id = "META", .name = "Meta", .repo_path = "." });
        _ = try external.ledger.createTicket("META", "External daemon ticket", "Written by kobo loop", .feature, 1, 250);
        try external.save();
    }

    try serve_store.reload();
    var resp = try routeRequest(&serve_store, gpa, .GET, "/api/v1/telemetry", "");
    defer resp.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, resp.status);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "External daemon ticket") != null);

    var detail = try routeRequest(&serve_store, gpa, .GET, "/api/v1/tickets/META-T1", "");
    defer detail.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, detail.status);
    try std.testing.expect(std.mem.startsWith(u8, detail.body, "{\"ticket\":{\"id\":\"META-T1\""));
    try std.testing.expect(std.mem.indexOf(u8, detail.body, "\"events\":[{") != null);
    var missing = try routeRequest(&serve_store, gpa, .GET, "/api/v1/tickets/NOPE-T9", "");
    defer missing.deinit(gpa);
    try std.testing.expectEqual(http.Status.not_found, missing.status);
}
