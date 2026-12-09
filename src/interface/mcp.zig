const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const model = @import("../core/model.zig");
const store_mod = @import("../runtime/store.zig");
const gateway_mod = @import("../runtime/gateway.zig");
const driver = @import("../runtime/driver.zig");
const intake_io = @import("../runtime/intake_io.zig");
const platform_ops = @import("../runtime/platform_ops.zig");

const ToolFn = *const fn (s: *store_mod.Store, gpa: Allocator, args: ?std.json.ObjectMap) anyerror![]u8;

/// Compile-time MCP tool dispatch table (zero `if/else if` ladders).
const tool_table = std.StaticStringMap(ToolFn).initComptime(.{
    .{ "factory_status", toolStatus },
    .{ "factory_gateway_status", toolGatewayStatus },
    .{ "factory_intake", toolIntake },
    .{ "factory_create_ticket", toolCreateTicket },
    .{ "factory_tick_ticket", toolTickTicket },
    .{ "factory_record_research", toolRecordResearch },
    .{ "factory_record_knowledge", toolRecordKnowledge },
    .{ "factory_ingest_alert", toolIngestAlert },
    .{ "factory_open_human_gate", toolOpenHumanGate },
});

pub fn serveStdio(s: *store_mod.Store) !void {
    var in_buf: [limits.max_mcp_line_bytes]u8 = undefined;
    var out_buf: [limits.max_mcp_line_bytes]u8 = undefined;

    var stdin_reader: Io.File.Reader = .init(.stdin(), s.io, &in_buf);
    var stdout_writer: Io.File.Writer = .init(.stdout(), s.io, &out_buf);
    const reader = &stdin_reader.interface;
    const writer = &stdout_writer.interface;

    while (true) { // unbounded: daemon loop
        const line_opt = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                try writeJsonError(writer, null, -32600, "JSON-RPC line exceeds buffer");
                try writer.flush();
                continue;
            },
            error.ReadFailed => break,
        };
        const raw_line = line_opt orelse break;
        const line = std.mem.trim(u8, raw_line, " \r\n\t");
        if (line.len == 0) continue;

        if (try handleRpcLine(s, s.gpa, line)) |resp| {
            defer s.gpa.free(resp);
            try writer.writeAll(resp);
            try writer.writeByte('\n');
            try writer.flush();
        }
    }
}

pub fn handleRpcLine(s: *store_mod.Store, gpa: Allocator, line: []const u8) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch {
        return try makeErrorAlloc(gpa, null, -32700, "Parse error");
    };
    defer parsed.deinit();
    if (parsed.value != .object) return try makeErrorAlloc(gpa, null, -32600, "Invalid Request");

    const obj = parsed.value.object;
    const id_val = obj.get("id");
    const method_val = obj.get("method") orelse return try makeErrorAlloc(gpa, id_val, -32600, "Missing method");
    if (method_val != .string) return try makeErrorAlloc(gpa, id_val, -32600, "Invalid method");
    const method = method_val.string;

    if (id_val == null or std.mem.startsWith(u8, method, "notifications/")) return null;

    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;

    if (std.mem.eql(u8, method, "initialize")) {
        try writeInitialize(w, id_val.?);
        return try out.toOwnedSlice();
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        try writeToolsList(w, id_val.?);
        return try out.toOwnedSlice();
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        try handleToolsCall(s, gpa, w, id_val.?, obj.get("params"));
        return try out.toOwnedSlice();
    }
    try writeJsonError(w, id_val, -32601, "Method not found");
    return try out.toOwnedSlice();
}

fn handleToolsCall(s: *store_mod.Store, gpa: Allocator, w: *Io.Writer, id: std.json.Value, params_opt: ?std.json.Value) !void {
    const params = params_opt orelse return writeJsonError(w, id, -32602, "Missing params");
    if (params != .object) return writeJsonError(w, id, -32602, "Invalid params");
    const name_val = params.object.get("name") orelse return writeJsonError(w, id, -32602, "Missing tool name");
    if (name_val != .string) return writeJsonError(w, id, -32602, "Invalid tool name");

    const handler = tool_table.get(name_val.string) orelse return writeToolTextResult(w, id, "Tool error: UnknownTool", true);
    const args_map: ?std.json.ObjectMap = if (params.object.get("arguments")) |a| (if (a == .object) a.object else null) else null;

    // Another process (the loop, the API) writes the same store: act on its current state.
    try s.reload();
    const text_res = handler(s, gpa, args_map) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "Tool error: {s}", .{@errorName(err)});
        defer gpa.free(msg);
        return writeToolTextResult(w, id, msg, true);
    };
    defer gpa.free(text_res);
    try writeToolTextResult(w, id, text_res, false);
}

fn toolStatus(s: *store_mod.Store, gpa: Allocator, _: ?std.json.ObjectMap) ![]u8 {
    return s.ledger.serializeJsonAlloc(gpa);
}

fn toolGatewayStatus(s: *store_mod.Store, gpa: Allocator, _: ?std.json.ObjectMap) ![]u8 {
    var gw = try gateway_mod.Gateway.init(gpa, s.io, s.state_dir, &s.state);
    defer gw.deinit();
    return gw.serializeJsonAlloc(gpa);
}

fn toolIntake(s: *store_mod.Store, gpa: Allocator, args: ?std.json.ObjectMap) ![]u8 {
    const a = args orelse return error.InvalidArguments;
    // The local MCP server has no sandbox flags: the planner still gets a throwaway clone.
    var res = try intake_io.intakeRequirement(s, reqStr(a, "project_id") orelse return error.MissingProjectId, reqStr(a, "requirement") orelse return error.MissingRequirement, null, .{ .backend = .none });
    defer res.deinit(gpa);
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try std.json.Stringify.value(.{ .project_id = res.project_id, .rationale = res.rationale, .tickets = res.created_ticket_ids.items }, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn toolCreateTicket(s: *store_mod.Store, gpa: Allocator, args: ?std.json.ObjectMap) ![]u8 {
    const a = args orelse return error.InvalidArguments;
    // The same command as `POST /api/v1/tickets`: its checks, fresh ids, and the collision retry.
    const body = try std.json.Stringify.valueAlloc(gpa, std.json.Value{ .object = a }, .{});
    defer gpa.free(body);
    const id = try platform_ops.apply(s, .create_ticket, body);
    return std.json.Stringify.valueAlloc(gpa, .{ .ticket_id = id, .stage = model.Stage.queued }, .{});
}

fn toolTickTicket(s: *store_mod.Store, gpa: Allocator, args: ?std.json.ObjectMap) ![]u8 {
    const a = args orelse return error.InvalidArguments;
    const res = try driver.tickTicket(s, reqStr(a, "ticket_id") orelse return error.MissingTicketId, .{
        .implement_cmd = reqStr(a, "implement_cmd"),
        .verify_cmd = reqStr(a, "verify_cmd"),
    });
    return std.json.Stringify.valueAlloc(gpa, .{ .ticket_id = res.ticket_id, .previous_stage = res.previous_stage, .new_stage = res.new_stage, .note = res.note }, .{});
}

fn toolRecordResearch(s: *store_mod.Store, gpa: Allocator, args: ?std.json.ObjectMap) ![]u8 {
    const a = args orelse return error.InvalidArguments;
    const adr_dir = try std.fmt.allocPrint(gpa, "{s}/adrs", .{s.state_dir});
    defer gpa.free(adr_dir);
    const res = try driver.executeResearch(s, .{
        .project_id = reqStr(a, "project_id") orelse return error.MissingProjectId,
        .ticket_id = reqStr(a, "ticket_id") orelse return error.MissingTicketId,
        .question = reqStr(a, "question") orelse return error.MissingQuestion,
        .hypothesis = reqStr(a, "hypothesis") orelse "Verify via empirical PoC",
        .poc_cmd = reqStr(a, "poc_cmd") orelse return error.MissingPocCmd,
        .adr_dir = adr_dir,
    });
    return std.json.Stringify.valueAlloc(gpa, .{ .record_id = res.record_id, .poc_passed = res.poc_passed, .adr_path = res.adr_path }, .{});
}

fn toolRecordKnowledge(s: *store_mod.Store, gpa: Allocator, args: ?std.json.ObjectMap) ![]u8 {
    const a = args orelse return error.InvalidArguments;
    const k = try s.ledger.recordKnowledge(
        reqStr(a, "project_id") orelse return error.MissingProjectId,
        reqStr(a, "title") orelse return error.MissingTitle,
        reqStr(a, "summary") orelse return error.MissingSummary,
        reqStr(a, "source") orelse "mcp",
    );
    try s.save();
    return std.json.Stringify.valueAlloc(gpa, .{ .knowledge_id = k.id }, .{});
}

fn toolIngestAlert(s: *store_mod.Store, gpa: Allocator, args: ?std.json.ObjectMap) ![]u8 {
    const a = args orelse return error.InvalidArguments;
    const fp = reqStr(a, "fingerprint") orelse return error.MissingFingerprint;
    const res = try driver.ingestAlert(s, .{
        .project_id = reqStr(a, "project_id") orelse return error.MissingProjectId,
        .fingerprint = fp,
        .release_sha = reqStr(a, "release_sha") orelse return error.MissingReleaseSha,
        .severity = std.meta.stringToEnum(model.Severity, reqStr(a, "severity") orelse "p1") orelse .p1,
        .summary = reqStr(a, "summary") orelse fp,
    });
    return std.json.Stringify.valueAlloc(gpa, .{ .incident_id = res.incident_id, .deduplicated = res.deduplicated, .rolled_back = res.rolled_back, .ticket_id = res.ticket_id, .occurrences = res.occurrences }, .{});
}

fn toolOpenHumanGate(s: *store_mod.Store, gpa: Allocator, args: ?std.json.ObjectMap) ![]u8 {
    const a = args orelse return error.InvalidArguments;
    const category = std.meta.stringToEnum(model.GateCategory, reqStr(a, "category") orelse "strategic_decision") orelse .strategic_decision;
    if (category == .promote_live) return error.PromoteGateIsKoboOnly; // opened from paper evidence only
    if (category == .plan_approval) return error.PlanGateIsKoboOnly; // opened by planner intake only
    const g = try s.ledger.openHumanGate(
        reqStr(a, "project_id") orelse return error.MissingProjectId,
        reqStr(a, "ticket_id") orelse return error.MissingTicketId,
        category,
        reqStr(a, "prompt") orelse return error.MissingPrompt,
    );
    try s.save();
    return std.json.Stringify.valueAlloc(gpa, .{ .gate_id = g.id, .status = g.status }, .{});
}

fn writeInitialize(w: *Io.Writer, id: std.json.Value) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"meta-factory-zig\",\"version\":\"0.2.0\"}}}");
}

fn writeToolsList(w: *Io.Writer, id: std.json.Value) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(
        \\,"result":{"tools":[
        \\{"name":"factory_status","description":"Return full Meta-Factory ledger snapshot","inputSchema":{"type":"object","properties":{}}},
        \\{"name":"factory_gateway_status","description":"Return Unified Agent Gateway profiles and routing groups","inputSchema":{"type":"object","properties":{}}},
        \\{"name":"factory_intake","description":"Auto-decompose natural-language requirement into atomic tickets","inputSchema":{"type":"object","required":["project_id","requirement"],"properties":{"project_id":{"type":"string"},"requirement":{"type":"string"}}}},
        \\{"name":"factory_create_ticket","description":"Create a ticket in a managed project","inputSchema":{"type":"object","required":["project_id","title"],"properties":{"project_id":{"type":"string"},"title":{"type":"string"}}}},
        \\{"name":"factory_tick_ticket","description":"Advance a ticket one deterministic blueprint step","inputSchema":{"type":"object","required":["ticket_id"],"properties":{"ticket_id":{"type":"string"}}}},
        \\{"name":"factory_record_research","description":"Execute PoC command and write ADR + Knowledge","inputSchema":{"type":"object","required":["project_id","ticket_id","question","poc_cmd"],"properties":{"project_id":{"type":"string"},"ticket_id":{"type":"string"},"question":{"type":"string"},"poc_cmd":{"type":"string"}}}},
        \\{"name":"factory_record_knowledge","description":"Persist reusable team knowledge","inputSchema":{"type":"object","required":["project_id","title","summary"],"properties":{"project_id":{"type":"string"},"title":{"type":"string"},"summary":{"type":"string"}}}},
        \\{"name":"factory_ingest_alert","description":"Ingest prod alert with dedup and P0 rollback","inputSchema":{"type":"object","required":["project_id","fingerprint","release_sha","severity","summary"],"properties":{"project_id":{"type":"string"},"fingerprint":{"type":"string"},"release_sha":{"type":"string"},"severity":{"type":"string"},"summary":{"type":"string"}}}},
        \\{"name":"factory_open_human_gate","description":"Escalate ticket to non-blocking Human Gate","inputSchema":{"type":"object","required":["project_id","ticket_id","category","prompt"],"properties":{"project_id":{"type":"string"},"ticket_id":{"type":"string"},"category":{"type":"string"},"prompt":{"type":"string"}}}}
        \\]}}
    );
}

fn reqStr(map: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = map.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn reqInt(map: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = map.get(key) orelse return null;
    return if (val == .integer) val.integer else null;
}

fn makeErrorAlloc(gpa: Allocator, id: ?std.json.Value, code: i32, msg: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try writeJsonError(&out.writer, id, code, msg);
    return out.toOwnedSlice();
}

fn writeToolTextResult(w: *Io.Writer, id: std.json.Value, text: []const u8, is_error: bool) !void {
    const Content = struct { type: []const u8, text: []const u8 };
    try std.json.Stringify.value(.{
        .jsonrpc = "2.0",
        .id = id,
        .result = .{ .content = [_]Content{.{ .type = "text", .text = text }}, .isError = is_error },
    }, .{}, w);
}

fn writeJsonError(w: *Io.Writer, id: ?std.json.Value, code: i32, message: []const u8) !void {
    try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } }, .{}, w);
}

test "mcp dispatches initialize, tools/list, and tools/call via StaticStringMap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-mcp";
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var s = try store_mod.Store.init(gpa, io, tmp_dir);
    defer s.deinit();
    _ = try s.ledger.registerProject(.{ .id = "META", .name = "Meta", .repo_path = "." });
    try s.save();
    // Another process takes META-T1 after this server started.
    var other = try store_mod.Store.init(gpa, io, tmp_dir);
    defer other.deinit();
    _ = try other.ledger.createTicket("META", "From the loop", "b", .feature, 1, null);
    try other.save();

    const r1 = (try handleRpcLine(&s, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
    defer gpa.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "meta-factory-zig") != null);

    const r2 = (try handleRpcLine(&s, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}")).?;
    defer gpa.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "factory_ingest_alert") != null);

    const r3 = (try handleRpcLine(&s, gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"factory_create_ticket\",\"arguments\":{\"project_id\":\"META\",\"title\":\"MCP created\"}}}")).?;
    defer gpa.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "META-T2") != null);

    // Tool results are JSON inside a JSON string: text with quotes must survive both layers.
    const r4 = (try handleRpcLine(&s, gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"factory_tick_ticket\",\"arguments\":{\"ticket_id\":\"META-T1\"}}}")).?;
    defer gpa.free(r4);
    const Reply = struct { result: struct { content: []const struct { text: []const u8 } } };
    const reply = try std.json.parseFromSlice(Reply, gpa, r4, .{ .ignore_unknown_fields = true });
    defer reply.deinit();
    const tick = try std.json.parseFromSlice(struct { note: []const u8 }, gpa, reply.value.result.content[0].text, .{ .ignore_unknown_fields = true });
    defer tick.deinit();
}
