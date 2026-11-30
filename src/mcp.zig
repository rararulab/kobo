const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const ledger_mod = @import("ledger.zig");
const gateway_mod = @import("gateway.zig");
const planner_mod = @import("planner.zig");
const blueprint = @import("blueprint.zig");
const research_mod = @import("research.zig");
const ops = @import("ops.zig");

/// Runs the Model Context Protocol (MCP) JSON-RPC 2.0 server over stdin/stdout.
/// Enables Magpie / Claude Code / Codex / Gemini agents to operate the Meta-Factory directly.
pub fn serveStdio(l: *ledger_mod.Ledger) !void {
    var in_buf: [64 * 1024]u8 = undefined;
    var out_buf: [64 * 1024]u8 = undefined;

    var stdin_reader: Io.File.Reader = .init(.stdin(), l.io, &in_buf);
    var stdout_writer: Io.File.Writer = .init(.stdout(), l.io, &out_buf);
    const reader = &stdin_reader.interface;
    const writer = &stdout_writer.interface;

    while (true) {
        const line_opt = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                try writeJsonError(writer, null, -32600, "JSON-RPC line exceeds 64KiB buffer");
                try writer.flush();
                continue;
            },
            error.ReadFailed => break,
        };
        const raw_line = line_opt orelse break;
        const line = std.mem.trim(u8, raw_line, " \r\n\t");
        if (line.len == 0) continue;

        const resp_opt = try handleRpcLine(l, l.gpa, line);
        if (resp_opt) |resp| {
            defer l.gpa.free(resp);
            try writer.writeAll(resp);
            try writer.writeByte('\n');
            try writer.flush();
        }
    }
}

pub fn handleRpcLine(l: *ledger_mod.Ledger, gpa: Allocator, line: []const u8) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch {
        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try writeJsonError(&out.writer, null, -32700, "Parse error");
        return try out.toOwnedSlice();
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try writeJsonError(&out.writer, null, -32600, "Invalid Request");
        return try out.toOwnedSlice();
    }

    const obj = parsed.value.object;
    const id_val = obj.get("id");
    const method_val = obj.get("method") orelse {
        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try writeJsonError(&out.writer, id_val, -32600, "Missing method");
        return try out.toOwnedSlice();
    };
    if (method_val != .string) {
        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try writeJsonError(&out.writer, id_val, -32600, "Invalid method");
        return try out.toOwnedSlice();
    }
    const method = method_val.string;

    // Notifications carry no id and expect no reply.
    if (id_val == null or std.mem.startsWith(u8, method, "notifications/")) {
        return null;
    }

    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;

    if (std.mem.eql(u8, method, "initialize")) {
        try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try std.json.Stringify.value(id_val.?, .{}, w);
        try w.writeAll(",\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"meta-factory-zig\",\"version\":\"0.1.0\"}}}");
        return try out.toOwnedSlice();
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try std.json.Stringify.value(id_val.?, .{}, w);
        try w.writeAll(
            \\,"result":{"tools":[
            \\{"name":"factory_status","description":"Return the full Meta-Factory ledger snapshot","inputSchema":{"type":"object","properties":{}}},
            \\{"name":"factory_gateway_status","description":"Return Unified Agent Gateway profiles, routing groups, cooldowns, and Magpie endpoint","inputSchema":{"type":"object","properties":{}}},
            \\{"name":"factory_intake","description":"Accept a natural-language requirement and auto-decompose it into atomic tickets via the Planner Agent","inputSchema":{"type":"object","required":["project_id","requirement"],"properties":{"project_id":{"type":"string"},"requirement":{"type":"string"}}}},
            \\{"name":"factory_create_ticket","description":"Create a ticket in a managed project","inputSchema":{"type":"object","required":["project_id","title"],"properties":{"project_id":{"type":"string"},"title":{"type":"string"},"brief":{"type":"string"},"kind":{"type":"string"},"priority":{"type":"integer"}}}},
            \\{"name":"factory_tick_ticket","description":"Advance a ticket one deterministic blueprint step","inputSchema":{"type":"object","required":["ticket_id"],"properties":{"ticket_id":{"type":"string"},"verify_cmd":{"type":"string"},"implement_cmd":{"type":"string"}}}},
            \\{"name":"factory_record_research","description":"Execute a PoC command and write an ADR + Knowledge entry","inputSchema":{"type":"object","required":["project_id","ticket_id","question","poc_cmd"],"properties":{"project_id":{"type":"string"},"ticket_id":{"type":"string"},"question":{"type":"string"},"hypothesis":{"type":"string"},"poc_cmd":{"type":"string"}}}},
            \\{"name":"factory_record_knowledge","description":"Persist reusable team knowledge with source link","inputSchema":{"type":"object","required":["project_id","title","summary"],"properties":{"project_id":{"type":"string"},"title":{"type":"string"},"summary":{"type":"string"},"source":{"type":"string"}}}},
            \\{"name":"factory_ingest_alert","description":"Ingest a production alert with dedup and P0 auto-rollback","inputSchema":{"type":"object","required":["project_id","fingerprint","release_sha","severity","summary"],"properties":{"project_id":{"type":"string"},"fingerprint":{"type":"string"},"release_sha":{"type":"string"},"severity":{"type":"string"},"summary":{"type":"string"}}}},
            \\{"name":"factory_open_human_gate","description":"Escalate a ticket to an asynchronous Human Gate without blocking other work","inputSchema":{"type":"object","required":["project_id","ticket_id","category","prompt"],"properties":{"project_id":{"type":"string"},"ticket_id":{"type":"string"},"category":{"type":"string"},"prompt":{"type":"string"}}}}
            \\]}}
        );
        return try out.toOwnedSlice();
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params = obj.get("params") orelse {
            try writeJsonError(w, id_val, -32602, "Missing params");
            return try out.toOwnedSlice();
        };
        if (params != .object) {
            try writeJsonError(w, id_val, -32602, "Invalid params");
            return try out.toOwnedSlice();
        }
        const name_val = params.object.get("name") orelse {
            try writeJsonError(w, id_val, -32602, "Missing tool name");
            return try out.toOwnedSlice();
        };
        if (name_val != .string) {
            try writeJsonError(w, id_val, -32602, "Invalid tool name");
            return try out.toOwnedSlice();
        }
        const args_map: ?std.json.ObjectMap = if (params.object.get("arguments")) |a|
            (if (a == .object) a.object else null)
        else
            null;

        const text_res = dispatchTool(l, gpa, name_val.string, args_map) catch |err| {
            const msg = try std.fmt.allocPrint(gpa, "Tool error: {s}", .{@errorName(err)});
            defer gpa.free(msg);
            try writeToolTextResult(w, id_val.?, msg, true);
            return try out.toOwnedSlice();
        };
        defer gpa.free(text_res);
        try writeToolTextResult(w, id_val.?, text_res, false);
        return try out.toOwnedSlice();
    }

    try writeJsonError(w, id_val, -32601, "Method not found");
    return try out.toOwnedSlice();
}

fn dispatchTool(
    l: *ledger_mod.Ledger,
    gpa: Allocator,
    name: []const u8,
    args: ?std.json.ObjectMap,
) ![]u8 {
    if (std.mem.eql(u8, name, "factory_status")) {
        return l.serializeJsonAlloc(gpa);
    }

    if (std.mem.eql(u8, name, "factory_gateway_status")) {
        var gw = try gateway_mod.Gateway.init(gpa, l.io, l.state_dir);
        defer gw.deinit();
        return gw.serializeJsonAlloc(gpa);
    }

    const a = args orelse return error.InvalidArguments;

    if (std.mem.eql(u8, name, "factory_intake")) {
        const project_id = getString(a, "project_id") orelse return error.MissingProjectId;
        const requirement = getString(a, "requirement") orelse return error.MissingRequirement;
        var res = try planner_mod.intakeRequirement(l, project_id, requirement, null);
        defer res.deinit(gpa);

        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll("{\"project_id\":");
        try std.json.Stringify.value(res.project_id, .{}, &out.writer);
        try out.writer.writeAll(",\"rationale\":");
        try std.json.Stringify.value(res.rationale, .{}, &out.writer);
        try out.writer.writeAll(",\"tickets\":");
        try std.json.Stringify.value(res.created_ticket_ids.items, .{}, &out.writer);
        try out.writer.writeByte('}');
        return out.toOwnedSlice();
    }

    if (std.mem.eql(u8, name, "factory_create_ticket")) {
        const project_id = getString(a, "project_id") orelse return error.MissingProjectId;
        const title = getString(a, "title") orelse return error.MissingTitle;
        const brief = getString(a, "brief") orelse title;
        const kind_str = getString(a, "kind") orelse "feature";
        const kind = model.ticketKindFromString(kind_str) orelse .feature;
        const prio_i = getInt(a, "priority") orelse 2;
        const prio: u8 = @intCast(@max(@as(i64, 0), @min(@as(i64, 3), prio_i)));

        const t = try l.createTicket(project_id, title, brief, kind, prio, null);
        return std.fmt.allocPrint(gpa, "{{\"ticket_id\":\"{s}\",\"stage\":\"{s}\"}}", .{ t.id, @tagName(t.stage) });
    }

    if (std.mem.eql(u8, name, "factory_tick_ticket")) {
        const ticket_id = getString(a, "ticket_id") orelse return error.MissingTicketId;
        const res = try blueprint.tickTicket(l, ticket_id, .{
            .implement_cmd = getString(a, "implement_cmd"),
            .verify_cmd = getString(a, "verify_cmd"),
        });
        return std.fmt.allocPrint(gpa, "{{\"ticket_id\":\"{s}\",\"previous_stage\":\"{s}\",\"new_stage\":\"{s}\",\"note\":\"{s}\"}}", .{
            res.ticket_id,
            @tagName(res.previous_stage),
            @tagName(res.new_stage),
            res.note,
        });
    }

    if (std.mem.eql(u8, name, "factory_record_research")) {
        const project_id = getString(a, "project_id") orelse return error.MissingProjectId;
        const ticket_id = getString(a, "ticket_id") orelse return error.MissingTicketId;
        const question = getString(a, "question") orelse return error.MissingQuestion;
        const hypothesis = getString(a, "hypothesis") orelse "Verify via empirical PoC";
        const poc_cmd = getString(a, "poc_cmd") orelse return error.MissingPocCmd;
        const adr_dir = try std.fmt.allocPrint(gpa, "{s}/adrs", .{l.state_dir});
        defer gpa.free(adr_dir);

        const res = try research_mod.executeResearch(l, .{
            .project_id = project_id,
            .ticket_id = ticket_id,
            .question = question,
            .hypothesis = hypothesis,
            .poc_cmd = poc_cmd,
            .adr_dir = adr_dir,
        });
        return std.fmt.allocPrint(gpa, "{{\"record_id\":\"{s}\",\"poc_passed\":{s},\"adr_path\":\"{s}\"}}", .{
            res.record_id,
            if (res.poc_passed) "true" else "false",
            res.adr_path,
        });
    }

    if (std.mem.eql(u8, name, "factory_record_knowledge")) {
        const project_id = getString(a, "project_id") orelse return error.MissingProjectId;
        const title = getString(a, "title") orelse return error.MissingTitle;
        const summary = getString(a, "summary") orelse return error.MissingSummary;
        const source = getString(a, "source") orelse "mcp";
        const k = try l.recordKnowledge(project_id, title, summary, source);
        return std.fmt.allocPrint(gpa, "{{\"knowledge_id\":\"{s}\"}}", .{k.id});
    }

    if (std.mem.eql(u8, name, "factory_ingest_alert")) {
        const project_id = getString(a, "project_id") orelse return error.MissingProjectId;
        const fingerprint = getString(a, "fingerprint") orelse return error.MissingFingerprint;
        const release_sha = getString(a, "release_sha") orelse return error.MissingReleaseSha;
        const sev_str = getString(a, "severity") orelse "p1";
        const severity = model.severityFromString(sev_str) orelse .p1;
        const summary = getString(a, "summary") orelse fingerprint;

        const res = try ops.ingestAlert(l, .{
            .project_id = project_id,
            .fingerprint = fingerprint,
            .release_sha = release_sha,
            .severity = severity,
            .summary = summary,
        });
        return std.fmt.allocPrint(gpa, "{{\"incident_id\":\"{s}\",\"deduplicated\":{s},\"rolled_back\":{s},\"ticket_id\":\"{s}\",\"occurrences\":{d}}}", .{
            res.incident_id,
            if (res.deduplicated) "true" else "false",
            if (res.rolled_back) "true" else "false",
            res.ticket_id,
            res.occurrences,
        });
    }

    if (std.mem.eql(u8, name, "factory_open_human_gate")) {
        const project_id = getString(a, "project_id") orelse return error.MissingProjectId;
        const ticket_id = getString(a, "ticket_id") orelse return error.MissingTicketId;
        const cat_str = getString(a, "category") orelse "strategic_decision";
        const category = model.gateCategoryFromString(cat_str) orelse .strategic_decision;
        const prompt = getString(a, "prompt") orelse return error.MissingPrompt;

        const g = try l.openHumanGate(project_id, ticket_id, category, prompt);
        return std.fmt.allocPrint(gpa, "{{\"gate_id\":\"{s}\",\"status\":\"{s}\"}}", .{ g.id, @tagName(g.status) });
    }

    return error.UnknownTool;
}

fn getString(map: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = map.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn getInt(map: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = map.get(key) orelse return null;
    return if (val == .integer) val.integer else null;
}

fn writeToolTextResult(w: *Io.Writer, id: std.json.Value, text: []const u8, is_error: bool) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text, .{}, w);
    try w.print("}}],\"isError\":{s}}}}}", .{if (is_error) "true" else "false"});
}

fn writeJsonError(w: *Io.Writer, id: ?std.json.Value, code: i32, message: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |v| {
        try std.json.Stringify.value(v, .{}, w);
    } else {
        try w.writeAll("null");
    }
    try w.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try std.json.Stringify.value(message, .{}, w);
    try w.writeAll("}}");
}

test "mcp handles initialize, tools/list, and tools/call" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-mcp";

    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var l = try ledger_mod.Ledger.init(gpa, io, tmp_dir);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "META", .name = "Meta", .repo_path = "." });

    const r1 = (try handleRpcLine(&l, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}")).?;
    defer gpa.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "meta-factory-zig") != null);

    const r2 = (try handleRpcLine(&l, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}")).?;
    defer gpa.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "factory_ingest_alert") != null);

    const r3 = (try handleRpcLine(&l, gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"factory_create_ticket\",\"arguments\":{\"project_id\":\"META\",\"title\":\"MCP created\"}}}")).?;
    defer gpa.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "META-T1") != null);
}
