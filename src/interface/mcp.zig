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
const commands = @import("../engine/commands.zig");

const ToolFn = *const fn (s: *store_mod.Store, gpa: Allocator, args: ?std.json.Value) anyerror![]u8;

/// One MCP tool. Its arguments are the third parameter of its function, a struct, so the
/// advertised `inputSchema` and the parsing come from one declaration; fields with a default are
/// optional.
const Tool = struct { name: []const u8, description: []const u8, schema: []const u8, call: ToolFn };

const tools = [_]Tool{
    tool("factory_status", "Return full Meta-Factory ledger snapshot", toolStatus),
    tool("factory_gateway_status", "Return Unified Agent Gateway profiles and routing groups", toolGatewayStatus),
    tool("factory_intake", "Auto-decompose natural-language requirement into atomic tickets", toolIntake),
    tool("factory_create_ticket", "Create a ticket in a managed project", toolCreateTicket),
    tool("factory_tick_ticket", "Advance a ticket one deterministic blueprint step", toolTickTicket),
    tool("factory_record_research", "Execute PoC command and write ADR + Knowledge", toolRecordResearch),
    tool("factory_record_knowledge", "Persist reusable team knowledge", toolRecordKnowledge),
    tool("factory_ingest_alert", "Ingest prod alert with dedup and P0 rollback", toolIngestAlert),
    tool("factory_open_human_gate", "Escalate ticket to non-blocking Human Gate", toolOpenHumanGate),
};

/// Compile-time MCP tool dispatch table (zero `if/else if` ladders).
const tool_table = blk: {
    var kvs: [tools.len]struct { []const u8, ToolFn } = undefined;
    for (tools, &kvs) |t, *kv| kv.* = .{ t.name, t.call };
    break :blk std.StaticStringMap(ToolFn).initComptime(kvs);
};

/// Wraps `run`: parses the call's `arguments` (absent: `{}`) into its `Args` struct.
fn tool(comptime name: []const u8, comptime description: []const u8, comptime run: anytype) Tool {
    const Args = @typeInfo(@TypeOf(run)).@"fn".params[2].type.?;
    const Call = struct {
        fn call(s: *store_mod.Store, gpa: Allocator, args: ?std.json.Value) anyerror![]u8 {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
            const a = if (args) |v|
                try std.json.parseFromValueLeaky(Args, arena.allocator(), v, opts)
            else
                try std.json.parseFromSliceLeaky(Args, arena.allocator(), "{}", opts);
            return run(s, gpa, a);
        }
    };
    return .{ .name = name, .description = description, .schema = objectSchema(Args), .call = Call.call };
}

/// The `tools/list` result body, built from `tools` at compile time.
const tools_list_json = blk: {
    var out: []const u8 = "";
    for (tools, 0..) |t, i| {
        out = out ++ (if (i > 0) "," else "") ++ "{\"name\":\"" ++ t.name ++ "\",\"description\":\"" ++ t.description ++ "\",\"inputSchema\":" ++ t.schema ++ "}";
    }
    break :blk "[" ++ out ++ "]";
};

fn objectSchema(comptime Args: type) []const u8 {
    var props: []const u8 = "";
    var required: []const u8 = "";
    for (std.meta.fields(Args), 0..) |f, i| {
        props = props ++ (if (i > 0) "," else "") ++ "\"" ++ f.name ++ "\":" ++ valueSchema(f.type);
        if (f.default_value_ptr == null) required = required ++ (if (required.len > 0) "," else "") ++ "\"" ++ f.name ++ "\"";
    }
    return "{\"type\":\"object\",\"required\":[" ++ required ++ "],\"properties\":{" ++ props ++ "}}";
}

fn valueSchema(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .optional => |o| valueSchema(o.child),
        .bool => "{\"type\":\"boolean\"}",
        .int => "{\"type\":\"integer\"}",
        .@"enum" => blk: {
            var names: []const u8 = "";
            for (std.meta.fieldNames(T), 0..) |n, i| names = names ++ (if (i > 0) "," else "") ++ "\"" ++ n ++ "\"";
            break :blk "{\"type\":\"string\",\"enum\":[" ++ names ++ "]}";
        },
        .pointer => |p| if (p.child == u8) "{\"type\":\"string\"}" else "{\"type\":\"array\",\"items\":" ++ valueSchema(p.child) ++ "}",
        else => @compileError("MCP argument type not mapped to a JSON schema: " ++ @typeName(T)),
    };
}

const IntakeArgs = struct { project_id: []const u8, requirement: []const u8 };
const TickArgs = struct { ticket_id: []const u8, implement_cmd: ?[]const u8 = null, verify_cmd: ?[]const u8 = null };
const ResearchArgs = struct { project_id: []const u8, ticket_id: []const u8, question: []const u8, hypothesis: []const u8 = "Verify via empirical PoC", poc_cmd: []const u8 };
const KnowledgeArgs = struct { project_id: []const u8, title: []const u8, summary: []const u8, source: []const u8 = "mcp" };
const AlertArgs = struct { project_id: []const u8, fingerprint: []const u8, release_sha: []const u8, severity: model.Severity = .p1, summary: ?[]const u8 = null };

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
    const args = params.object.get("arguments");

    // Another process (the loop, the API) writes the same store: act on its current state.
    try s.reload();
    const text_res = handler(s, gpa, args) catch |err| {
        const msg = try std.fmt.allocPrint(gpa, "Tool error: {s}", .{@errorName(err)});
        defer gpa.free(msg);
        return writeToolTextResult(w, id, msg, true);
    };
    defer gpa.free(text_res);
    try writeToolTextResult(w, id, text_res, false);
}

fn toolStatus(s: *store_mod.Store, gpa: Allocator, _: struct {}) ![]u8 {
    return s.ledger.serializeJsonAlloc(gpa);
}

fn toolGatewayStatus(s: *store_mod.Store, gpa: Allocator, _: struct {}) ![]u8 {
    var gw = try gateway_mod.Gateway.init(gpa, s.io, s.state_dir, &s.state);
    defer gw.deinit();
    return gw.serializeJsonAlloc(gpa);
}

fn toolIntake(s: *store_mod.Store, gpa: Allocator, a: IntakeArgs) ![]u8 {
    // The local MCP server has no sandbox flags: the planner still gets a throwaway clone.
    var res = try intake_io.intakeRequirement(s, a.project_id, a.requirement, null, .{ .backend = .none });
    defer res.deinit(gpa);
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try std.json.Stringify.value(.{ .project_id = res.project_id, .rationale = res.rationale, .tickets = res.created_ticket_ids.items }, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn toolCreateTicket(s: *store_mod.Store, gpa: Allocator, a: commands.CreateTicketReq) ![]u8 {
    // The same command as `POST /api/v1/tickets`: its checks, fresh ids, and the collision retry.
    const id = try platform_ops.applyTyped(s, commands.createTicket, a);
    return std.json.Stringify.valueAlloc(gpa, .{ .ticket_id = id, .stage = model.Stage.queued }, .{});
}

fn toolTickTicket(s: *store_mod.Store, gpa: Allocator, a: TickArgs) ![]u8 {
    const res = try driver.tickTicket(s, a.ticket_id, .{ .implement_cmd = a.implement_cmd, .verify_cmd = a.verify_cmd });
    return std.json.Stringify.valueAlloc(gpa, .{ .ticket_id = res.ticket_id, .previous_stage = res.previous_stage, .new_stage = res.new_stage, .note = res.note }, .{});
}

fn toolRecordResearch(s: *store_mod.Store, gpa: Allocator, a: ResearchArgs) ![]u8 {
    const adr_dir = try std.fmt.allocPrint(gpa, "{s}/adrs", .{s.state_dir});
    defer gpa.free(adr_dir);
    const res = try driver.executeResearch(s, .{
        .project_id = a.project_id,
        .ticket_id = a.ticket_id,
        .question = a.question,
        .hypothesis = a.hypothesis,
        .poc_cmd = a.poc_cmd,
        .adr_dir = adr_dir,
    });
    return std.json.Stringify.valueAlloc(gpa, .{ .record_id = res.record_id, .poc_passed = res.poc_passed, .adr_path = res.adr_path }, .{});
}

fn toolRecordKnowledge(s: *store_mod.Store, gpa: Allocator, a: KnowledgeArgs) ![]u8 {
    const k = try s.ledger.recordKnowledge(a.project_id, a.title, a.summary, a.source);
    try s.save();
    return std.json.Stringify.valueAlloc(gpa, .{ .knowledge_id = k.id }, .{});
}

fn toolIngestAlert(s: *store_mod.Store, gpa: Allocator, a: AlertArgs) ![]u8 {
    const res = try driver.ingestAlert(s, .{
        .project_id = a.project_id,
        .fingerprint = a.fingerprint,
        .release_sha = a.release_sha,
        .severity = a.severity,
        .summary = a.summary orelse a.fingerprint,
    });
    return std.json.Stringify.valueAlloc(gpa, .{ .incident_id = res.incident_id, .deduplicated = res.deduplicated, .rolled_back = res.rolled_back, .ticket_id = res.ticket_id, .occurrences = res.occurrences }, .{});
}

fn toolOpenHumanGate(s: *store_mod.Store, gpa: Allocator, a: commands.OpenGateReq) ![]u8 {
    const id = try platform_ops.applyTyped(s, commands.openGate, a);
    return std.json.Stringify.valueAlloc(gpa, .{ .gate_id = id, .status = model.GateStatus.pending }, .{});
}

fn writeInitialize(w: *Io.Writer, id: std.json.Value) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"meta-factory-zig\",\"version\":\"0.2.0\"}}}");
}

fn writeToolsList(w: *Io.Writer, id: std.json.Value) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":{\"tools\":" ++ tools_list_json ++ "}}");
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
    // The advertised schema is the argument struct: optional fields are listed but not required.
    const List = struct { result: struct { tools: []const struct { name: []const u8, inputSchema: struct { required: []const []const u8, properties: std.json.Value } } } };
    const list = try std.json.parseFromSlice(List, gpa, r2, .{ .ignore_unknown_fields = true });
    defer list.deinit();
    try std.testing.expectEqual(tools.len, list.value.result.tools.len);
    const alert = list.value.result.tools[7];
    try std.testing.expectEqualStrings("factory_ingest_alert", alert.name);
    try std.testing.expectEqual(@as(usize, 3), alert.inputSchema.required.len);
    try std.testing.expect(alert.inputSchema.properties.object.get("severity") != null);

    const bad = (try handleRpcLine(&s, gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"factory_create_ticket\",\"arguments\":{\"title\":\"no project\"}}}")).?;
    defer gpa.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "\"isError\":true") != null);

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
