const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const ledger_mod = @import("ledger.zig");
const gateway_mod = @import("gateway.zig");
const planner_mod = @import("planner.zig");
const ops = @import("ops.zig");

pub const RouteResponse = struct {
    status: http.Status,
    content_type: []const u8,
    body: []u8,

    pub fn deinit(self: *RouteResponse, gpa: Allocator) void {
        gpa.free(self.body);
    }
};

pub fn serve(l: *ledger_mod.Ledger, host: []const u8, port: u16) !void {
    const addr = try Io.net.IpAddress.parse(host, port);
    var tcp_server = try addr.listen(l.io, .{ .reuse_address = true });
    defer tcp_server.deinit(l.io);

    std.debug.print("Meta-Factory Control Plane listening on http://{s}:{d}\n", .{ host, port });

    while (true) {
        const stream = tcp_server.accept(l.io) catch |err| {
            std.debug.print("accept error: {s}\n", .{@errorName(err)});
            continue;
        };
        defer stream.close(l.io);

        handleConnection(l, stream) catch |err| {
            std.debug.print("connection error: {s}\n", .{@errorName(err)});
        };
    }
}

fn handleConnection(l: *ledger_mod.Ledger, stream: Io.net.Stream) !void {
    var in_buf: [16 * 1024]u8 = undefined;
    var out_buf: [16 * 1024]u8 = undefined;
    var net_reader = stream.reader(l.io, &in_buf);
    var net_writer = stream.writer(l.io, &out_buf);

    var http_server = http.Server.init(&net_reader.interface, &net_writer.interface);
    var req = http_server.receiveHead() catch return;

    const method = req.head.method;
    const target_copy = try l.gpa.dupe(u8, req.head.target);
    defer l.gpa.free(target_copy);

    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(l.gpa);

    if (method == .POST or method == .PUT) {
        var read_buf: [8192]u8 = undefined;
        const body_reader = req.readerExpectContinue(&read_buf) catch return;
        const max_body: usize = 256 * 1024;
        var chunk: [4096]u8 = undefined;
        while (body_buf.items.len < max_body) {
            const n = body_reader.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try body_buf.appendSlice(l.gpa, chunk[0..n]);
        }
    }

    var resp = try routeRequest(l, l.gpa, method, target_copy, body_buf.items);
    defer resp.deinit(l.gpa);

    try req.respond(resp.body, .{
        .status = resp.status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = resp.content_type },
            .{ .name = "x-meta-factory", .value = "zig-0.16" },
        },
    });
}

pub fn routeRequest(
    l: *ledger_mod.Ledger,
    gpa: Allocator,
    method: http.Method,
    target: []const u8,
    body: []const u8,
) !RouteResponse {
    if (method == .GET and std.mem.eql(u8, target, "/healthz")) {
        return .{
            .status = .ok,
            .content_type = "application/json",
            .body = try gpa.dupe(u8, "{\"status\":\"ok\",\"service\":\"meta-factory\"}\n"),
        };
    }

    if (method == .GET and std.mem.eql(u8, target, "/metrics")) {
        var pending_gates: usize = 0;
        for (l.gates.items) |g| {
            if (g.status == .pending) pending_gates += 1;
        }
        var open_incidents: usize = 0;
        for (l.incidents.items) |inc| {
            if (inc.status != .resolved) open_incidents += 1;
        }
        const metrics = try std.fmt.allocPrint(gpa,
            \\# TYPE factory_projects_total gauge
            \\factory_projects_total {d}
            \\# TYPE factory_tickets_total gauge
            \\factory_tickets_total {d}
            \\# TYPE factory_gates_pending gauge
            \\factory_gates_pending {d}
            \\# TYPE factory_incidents_open gauge
            \\factory_incidents_open {d}
            \\# TYPE factory_releases_total counter
            \\factory_releases_total {d}
            \\# TYPE factory_research_total counter
            \\factory_research_total {d}
            \\
        , .{
            l.projects.items.len,
            l.tickets.items.len,
            pending_gates,
            open_incidents,
            l.releases.items.len,
            l.research.items.len,
        });
        return .{
            .status = .ok,
            .content_type = "text/plain; version=0.0.4",
            .body = metrics,
        };
    }

    if (method == .GET and std.mem.eql(u8, target, "/api/v1/state")) {
        const json = try l.serializeJsonAlloc(gpa);
        return .{
            .status = .ok,
            .content_type = "application/json",
            .body = json,
        };
    }

    if (method == .GET and std.mem.eql(u8, target, "/api/v1/gateway")) {
        var gw = try gateway_mod.Gateway.init(gpa, l.io, l.state_dir);
        defer gw.deinit();
        const json = try gw.serializeJsonAlloc(gpa);
        return .{
            .status = .ok,
            .content_type = "application/json",
            .body = json,
        };
    }

    if (method == .GET and std.mem.eql(u8, target, "/")) {
        const html = try renderMobileInboxHtml(l, gpa);
        return .{
            .status = .ok,
            .content_type = "text/html; charset=utf-8",
            .body = html,
        };
    }

    if (method == .POST and std.mem.eql(u8, target, "/api/v1/intake")) {
        const IntakeReq = struct {
            project_id: []const u8,
            requirement: []const u8,
        };
        var parsed = std.json.parseFromSlice(IntakeReq, gpa, body, .{ .ignore_unknown_fields = true }) catch {
            return .{ .status = .bad_request, .content_type = "application/json", .body = try gpa.dupe(u8, "{\"error\":\"invalid intake json\"}\n") };
        };
        defer parsed.deinit();

        var plan_res = planner_mod.intakeRequirement(l, parsed.value.project_id, parsed.value.requirement, null) catch |err| {
            const msg = try std.fmt.allocPrint(gpa, "{{\"error\":\"{s}\"}}\n", .{@errorName(err)});
            return .{ .status = .bad_request, .content_type = "application/json", .body = msg };
        };
        defer plan_res.deinit(gpa);

        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        const w = &out.writer;
        try w.writeAll("{\"project_id\":");
        try std.json.Stringify.value(plan_res.project_id, .{}, w);
        try w.writeAll(",\"winner_profile\":");
        try std.json.Stringify.value(plan_res.winner_profile, .{}, w);
        try w.writeAll(",\"rationale\":");
        try std.json.Stringify.value(plan_res.rationale, .{}, w);
        try w.writeAll(",\"tickets\":");
        try std.json.Stringify.value(plan_res.created_ticket_ids.items, .{}, w);
        try w.writeAll("}\n");
        return .{ .status = .created, .content_type = "application/json", .body = try out.toOwnedSlice() };
    }

    if (method == .POST and std.mem.eql(u8, target, "/api/v1/tickets")) {
        const CreateReq = struct {
            project_id: []const u8,
            title: []const u8,
            brief: []const u8 = "",
            kind: []const u8 = "feature",
            priority: u8 = 2,
            budget_cents: ?u64 = null,
        };
        var parsed = std.json.parseFromSlice(CreateReq, gpa, body, .{ .ignore_unknown_fields = true }) catch {
            return .{ .status = .bad_request, .content_type = "application/json", .body = try gpa.dupe(u8, "{\"error\":\"invalid json\"}\n") };
        };
        defer parsed.deinit();

        const req_v = parsed.value;
        const kind = model.ticketKindFromString(req_v.kind) orelse .feature;
        const t = l.createTicket(
            req_v.project_id,
            req_v.title,
            if (req_v.brief.len > 0) req_v.brief else req_v.title,
            kind,
            req_v.priority,
            req_v.budget_cents,
        ) catch {
            return .{ .status = .not_found, .content_type = "application/json", .body = try gpa.dupe(u8, "{\"error\":\"project not found\"}\n") };
        };
        const resp_body = try std.fmt.allocPrint(gpa, "{{\"ticket_id\":\"{s}\",\"stage\":\"{s}\"}}\n", .{ t.id, @tagName(t.stage) });
        return .{ .status = .created, .content_type = "application/json", .body = resp_body };
    }

    if (method == .POST and std.mem.eql(u8, target, "/api/v1/ops/alerts")) {
        const AlertReq = struct {
            project_id: []const u8,
            fingerprint: []const u8,
            release_sha: []const u8,
            severity: []const u8 = "p1",
            summary: []const u8,
        };
        var parsed = std.json.parseFromSlice(AlertReq, gpa, body, .{ .ignore_unknown_fields = true }) catch {
            return .{ .status = .bad_request, .content_type = "application/json", .body = try gpa.dupe(u8, "{\"error\":\"invalid alert json\"}\n") };
        };
        defer parsed.deinit();

        const a = parsed.value;
        const sev = model.severityFromString(a.severity) orelse .p1;
        const res = ops.ingestAlert(l, .{
            .project_id = a.project_id,
            .fingerprint = a.fingerprint,
            .release_sha = a.release_sha,
            .severity = sev,
            .summary = a.summary,
        }) catch {
            return .{ .status = .not_found, .content_type = "application/json", .body = try gpa.dupe(u8, "{\"error\":\"project not found\"}\n") };
        };
        const resp_body = try std.fmt.allocPrint(
            gpa,
            "{{\"incident_id\":\"{s}\",\"deduplicated\":{s},\"rolled_back\":{s},\"ticket_id\":\"{s}\",\"occurrences\":{d}}}\n",
            .{
                res.incident_id,
                if (res.deduplicated) "true" else "false",
                if (res.rolled_back) "true" else "false",
                res.ticket_id,
                res.occurrences,
            },
        );
        return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
    }

    if (method == .POST and std.mem.eql(u8, target, "/api/v1/gates/resolve")) {
        const ResolveReq = struct {
            gate_id: []const u8,
            approve: bool,
            note: []const u8 = "Resolved via API",
            extra_budget_cents: u64 = 0,
        };
        var parsed = std.json.parseFromSlice(ResolveReq, gpa, body, .{ .ignore_unknown_fields = true }) catch {
            return .{ .status = .bad_request, .content_type = "application/json", .body = try gpa.dupe(u8, "{\"error\":\"invalid gate json\"}\n") };
        };
        defer parsed.deinit();

        const r = parsed.value;
        const g = l.resolveHumanGate(r.gate_id, r.approve, r.note, r.extra_budget_cents) catch {
            return .{ .status = .not_found, .content_type = "application/json", .body = try gpa.dupe(u8, "{\"error\":\"gate not found or already resolved\"}\n") };
        };
        const resp_body = try std.fmt.allocPrint(gpa, "{{\"gate_id\":\"{s}\",\"status\":\"{s}\"}}\n", .{ g.id, @tagName(g.status) });
        return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
    }

    return .{
        .status = .not_found,
        .content_type = "application/json",
        .body = try gpa.dupe(u8, "{\"error\":\"not found\"}\n"),
    };
}

fn renderMobileInboxHtml(l: *const ledger_mod.Ledger, gpa: Allocator) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll(
        \\<!doctype html><html lang="en"><head><meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<title>Meta-Factory OPC Control Plane</title>
        \\<style>
        \\body{font-family:-apple-system,system-ui,sans-serif;max-width:760px;margin:24px auto;padding:0 16px;background:#0b0d12;color:#e8ecf1}
        \\h1,h2{font-weight:600} .card{background:#151923;border:1px solid #262c3d;border-radius:12px;padding:14px;margin:10px 0}
        \\.badge{display:inline-block;padding:2px 8px;border-radius:999px;font-size:12px;background:#232a3b;color:#9cc2ff}
        \\button{background:#2d6cdf;color:#fff;border:none;border-radius:8px;padding:8px 12px;margin-right:8px;cursor:pointer}
        \\button.reject{background:#a93232}
        \\</style></head><body>
        \\<h1>Meta-Factory Control Plane</h1>
        \\<p>JSON API: <code>/api/v1/state</code> | <code>/api/v1/gateway</code> | <code>/api/v1/intake</code> | <code>/healthz</code> | <code>/metrics</code></p>
        \\<h2>Ask Factory Agent (Auto-Decompose)</h2>
        \\<div class="card">
        \\<input id="req_pid" value="META" style="width:90px;padding:6px;border-radius:6px;border:1px solid #333;background:#0b0d12;color:#fff" />
        \\<input id="req_text" placeholder="Drop an idea or requirement..." style="width:70%;padding:6px;border-radius:6px;border:1px solid #333;background:#0b0d12;color:#fff" />
        \\<button onclick="submitIntake()">Ask Agent</button>
        \\</div>
        \\<h2>Pending Human Gates</h2>
    );

    var any_pending = false;
    for (l.gates.items) |g| {
        if (g.status != .pending) continue;
        any_pending = true;
        try w.print(
            \\<div class="card"><span class="badge">{s}</span> <strong>{s}</strong> ({s} / {s})<p>{s}</p>
            \\<button onclick="resolveGate('{s}',true)">Approve (+500c)</button>
            \\<button class="reject" onclick="resolveGate('{s}',false)">Reject</button></div>
        , .{ @tagName(g.category), g.id, g.project_id, g.ticket_id, g.prompt, g.id, g.id });
    }
    if (!any_pending) {
        try w.writeAll("<div class=\"card\">All clear — no pending human decisions.</div>");
    }

    try w.writeAll("<h2>Projects</h2>");
    for (l.projects.items) |p| {
        try w.print(
            \\<div class="card"><strong>{s}</strong> — {s}<br>Active SHA: <code>{s}</code> | Budget: {d}/{d}c</div>
        , .{ p.id, p.name, p.active_sha, p.spent_cents, p.budget_cents });
    }

    try w.writeAll(
        \\<script>
        \\async function submitIntake(){
        \\  const pid=document.getElementById('req_pid').value;
        \\  const req=document.getElementById('req_text').value;
        \\  if(!req) return;
        \\  await fetch('/api/v1/intake',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({project_id:pid,requirement:req})});
        \\  location.reload();
        \\}
        \\async function resolveGate(id,approve){
        \\  await fetch('/api/v1/gates/resolve',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({gate_id:id,approve:approve,note:approve?'Approved via mobile UI':'Rejected via mobile UI',extra_budget_cents:approve?500:0})});
        \\  location.reload();
        \\}
        \\</script></body></html>
    );

    return out.toOwnedSlice();
}

test "http router serves healthz, metrics, state, alerts, and gate resolution" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-http";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();
    _ = try l.registerProject(.{
        .id = "META",
        .name = "Meta",
        .repo_path = ".",
        .active_sha = "sha-2",
        .previous_good_sha = "sha-1",
    });

    var h = try routeRequest(&l, gpa, .GET, "/healthz", "");
    defer h.deinit(gpa);
    try std.testing.expectEqual(http.Status.ok, h.status);

    var m = try routeRequest(&l, gpa, .GET, "/metrics", "");
    defer m.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, m.body, "factory_projects_total 1") != null);

    var a = try routeRequest(&l, gpa, .POST, "/api/v1/ops/alerts", "{\"project_id\":\"META\",\"fingerprint\":\"oom\",\"release_sha\":\"sha-2\",\"severity\":\"p0\",\"summary\":\"OOM kill\"}");
    defer a.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, a.body, "\"rolled_back\":true") != null);
}
