//! Pure: turns the lines of `claude -p --output-format stream-json` into short steps a person can
//! read in the console: what the agent said, which tool it called, what came back.
const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");

pub const Kind = enum { text, thinking, tool, output };

pub const Step = struct {
    kind: Kind,
    /// Pairs a `tool` with its `output`.
    id: []const u8 = "",
    /// The tool's name.
    name: []const u8 = "",
    /// What was said, the tool's main argument, or what the tool returned; clipped.
    text: []const u8 = "",
    failed: bool = false,
    /// Done by a subagent.
    sub: bool = false,
};

pub const Line = struct {
    steps: []const Step = &.{},
    /// The final envelope that `usage.parseClaudeJson` reads.
    result: bool = false,
    /// Not JSON: something the CLI printed on its own.
    plain: bool = false,
};

/// Every stream opens with a `system` line, so the runner can tell from the output itself,
/// whichever sandbox wraps the command.
pub const stream_marker = "{\"type\":\"system\",";

/// The argument that says what a call is about, in order of preference.
const main_args = [_][]const u8{ "command", "file_path", "notebook_path", "pattern", "url", "query", "description", "prompt", "skill", "path" };

/// `arena` owns the steps.
pub fn parseLine(arena: Allocator, line: []const u8) Allocator.Error!Line {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .plain = true },
    };
    const kind = str(value, "type");
    if (std.mem.eql(u8, kind, "result")) return .{ .result = true };
    if (!std.mem.eql(u8, kind, "assistant") and !std.mem.eql(u8, kind, "user")) return .{};
    const content = get(get(value, "message") orelse return .{}, "content") orelse return .{};
    if (content != .array) return .{};
    const sub = str(value, "parent_tool_use_id").len > 0;

    var steps: std.ArrayList(Step) = .empty;
    for (content.array.items) |block| {
        var step = try blockStep(arena, block) orelse continue;
        step.sub = sub;
        limits.assert(step.text.len <= limits.max_run_step_bytes);
        try steps.append(arena, step);
    }
    return .{ .steps = steps.items };
}

fn blockStep(arena: Allocator, block: std.json.Value) Allocator.Error!?Step {
    const kind = std.meta.stringToEnum(enum { text, thinking, tool_use, tool_result }, str(block, "type")) orelse return null;
    switch (kind) {
        .text, .thinking => {
            const text = str(block, @tagName(kind));
            if (std.mem.trim(u8, text, " \r\n\t").len == 0) return null;
            return .{ .kind = if (kind == .text) .text else .thinking, .text = try clip(arena, text, limits.max_run_step_bytes) };
        },
        .tool_use => return .{
            .kind = .tool,
            .id = str(block, "id"),
            .name = str(block, "name"),
            .text = try clip(arena, try mainArg(arena, get(block, "input")), limits.max_run_tool_bytes),
        },
        .tool_result => {
            const failed = get(block, "is_error") orelse .null;
            return .{
                .kind = .output,
                .id = str(block, "tool_use_id"),
                .text = try clip(arena, try resultText(arena, get(block, "content")), limits.max_run_tool_bytes),
                .failed = failed == .bool and failed.bool,
            };
        },
    }
}

fn mainArg(arena: Allocator, input: ?std.json.Value) Allocator.Error![]const u8 {
    const in = input orelse return "";
    for (main_args) |key| {
        const s = str(in, key);
        if (s.len > 0) return s;
    }
    return std.json.Stringify.valueAlloc(arena, in, .{});
}

/// A tool returns a string or a list of blocks; images and the like are left out.
fn resultText(arena: Allocator, content: ?std.json.Value) Allocator.Error![]const u8 {
    const c = content orelse return "";
    if (c == .string) return c.string;
    if (c != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (c.array.items) |block| {
        const s = str(block, "text");
        if (s.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, s);
    }
    return out.items;
}

fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(key) else null;
}

fn str(v: std.json.Value, key: []const u8) []const u8 {
    const f = get(v, key) orelse return "";
    return if (f == .string) f.string else "";
}

/// At most `max` bytes: the start and the end, cut between characters.
fn clip(arena: Allocator, text: []const u8, max: usize) Allocator.Error![]const u8 {
    const gap = "\n…\n";
    limits.assert(max > gap.len * 2);
    if (text.len <= max) return text;
    const half = (max - gap.len) / 2;
    var head = half;
    while (head > 0 and isContinuation(text[head])) head -= 1;
    var tail = text.len - half;
    while (tail < text.len and isContinuation(text[tail])) tail += 1;
    return std.mem.concat(arena, u8, &.{ text[0..head], gap, text[tail..] });
}

fn isContinuation(byte: u8) bool {
    return (byte & 0b1100_0000) == 0b1000_0000;
}

test "a real claude stream becomes tool, output and text steps" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const init_line = "{\"type\":\"system\",\"subtype\":\"init\",\"tools\":[\"Read\"]}";
    try std.testing.expect(std.mem.startsWith(u8, init_line, stream_marker));
    try std.testing.expectEqual(@as(usize, 0), (try parseLine(a, init_line)).steps.len);

    const call = try parseLine(a, "{\"type\":\"assistant\",\"parent_tool_use_id\":null,\"message\":{\"content\":[{\"type\":\"thinking\",\"thinking\":\"\"},{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{\"description\":\"List\",\"command\":\"ls nope\"}}]}}");
    try std.testing.expectEqual(@as(usize, 1), call.steps.len); // empty thinking is left out
    try std.testing.expectEqualStrings("ls nope", call.steps[0].text);
    try std.testing.expect(!call.steps[0].sub);

    const back = try parseLine(a, "{\"type\":\"user\",\"parent_tool_use_id\":\"t0\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":[{\"type\":\"text\",\"text\":\"Exit code 2\"},{\"type\":\"image\"}],\"is_error\":true,\"tool_use_id\":\"t1\"}]}}");
    try std.testing.expectEqualDeep(Step{ .kind = .output, .id = "t1", .text = "Exit code 2", .failed = true, .sub = true }, back.steps[0]);

    try std.testing.expect((try parseLine(a, "{\"duration_ms\":1,\"type\":\"result\",\"result\":\"done\"}")).result);
    try std.testing.expect((try parseLine(a, "Segmentation fault")).plain);
    for ([_][]const u8{ "[]", "{\"type\":\"user\",\"message\":{\"content\":\"hi\"}}", "{\"type\":\"assistant\"}" }) |odd| {
        try std.testing.expectEqualDeep(Line{}, try parseLine(a, odd));
    }
}

test "long text keeps its start and end and stays valid UTF-8" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const long = "工" ** 100;
    for (20..40) |max| {
        const out = try clip(arena.allocator(), long, max);
        try std.testing.expect(out.len <= max);
        try std.testing.expect(std.unicode.utf8ValidateSlice(out));
        try std.testing.expect(std.mem.endsWith(u8, out, "工"));
    }
}
