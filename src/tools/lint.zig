const std = @import("std");
const Io = std.Io;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

/// Compiler-grade Zig AST Architectural Linter (matklad / TigerStyle + TigerBeetle tidy).
/// Uses Zig's official `std.zig.Ast` parser to mechanically block low-quality agent code:
///   1. Max function length <= 75 lines (TigerStyle anti-monolith rule)
///   2. Max file length <= 600 lines (anti-God-file rule)
///   3. No flat file sprawl in `src/` (only root.zig, main.zig, sim_test.zig at root)
///   4. Zero `else if` chains in `src/interface/`, max chain depth <= 2 everywhere else
///   5. Strict acyclic 4-layer DAG (`interface -> runtime -> engine -> core`)
///   6. Zero unannotated `while (true)` loops
///   7. Zero `usize` in `src/core/model.zig` and zero `std.debug.assert` in `src/`
///   8. TigerBeetle `DeadFilesDetector`: zero orphaned `.zig` files ignored by lazy compilation
///   9. Strict 100% Sans-I/O Core & Engine: EVERY file in `src/core/` and `src/engine/`
///      MUST NOT touch `std.Io`, `std.fs`, `std.process`, `std.posix`, `std.Thread`, or `std.c`
///  10. Zero implicit libc (`std.c.*`) calls so static Linux & macOS builds stay portable
const max_fn_lines: u32 = 75;
const max_file_lines: u32 = 600;
const max_else_if_depth_general: u32 = 2;

const build_entrypoints = [_][]const u8{
    "root.zig",
    "main.zig",
    "tools/lint.zig",
};

const Layer = enum {
    root_top,
    core,
    runtime,
    engine,
    interface,
    tools,
};

const LintState = struct {
    gpa: Allocator,
    io: Io,
    out: *Io.Writer,
    files_checked: u32 = 0,
    functions_checked: u32 = 0,
    violations: u32 = 0,
    discovered_files: std.StringHashMapUnmanaged(void) = .empty,
    referenced_files: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *LintState) void {
        freeStringSet(self.gpa, &self.discovered_files);
        freeStringSet(self.gpa, &self.referenced_files);
    }

    fn recordDiscovered(self: *LintState, rel_path: []const u8) !void {
        try putOwnedKey(self.gpa, &self.discovered_files, rel_path);
    }

    fn recordReferenced(self: *LintState, rel_path: []const u8) !void {
        try putOwnedKey(self.gpa, &self.referenced_files, rel_path);
    }

    fn fail(self: *LintState, path: []const u8, line: usize, comptime fmt: []const u8, args: anytype) void {
        self.violations += 1;
        self.out.print("LINT FAIL {s}:{d}: " ++ fmt ++ "\n", .{ path, line } ++ args) catch {};
    }
};

fn putOwnedKey(gpa: Allocator, set: *std.StringHashMapUnmanaged(void), key: []const u8) !void {
    if (set.contains(key)) return;
    const owned = try gpa.dupe(u8, key);
    errdefer gpa.free(owned);
    try set.put(gpa, owned, {});
}

fn freeStringSet(gpa: Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    set.deinit(gpa);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_fw.interface;
    defer out.flush() catch {};

    var state: LintState = .{ .gpa = gpa, .io = io, .out = out };
    defer state.deinit();

    for (build_entrypoints) |ep| try state.recordReferenced(ep);
    try walkSrcDir(&state, "src");
    checkDeadFiles(&state);

    if (state.violations > 0) {
        try out.print("\n[arch-lint] FAILED: {d} violation(s) across {d} files ({d} functions checked)\n", .{
            state.violations, state.files_checked, state.functions_checked,
        });
        try out.flush();
        std.process.exit(1);
    }

    try out.print("[arch-lint] PASSED: {d} files, {d} functions verified, 0 dead files (0 violations)\n", .{
        state.files_checked, state.functions_checked,
    });
}

fn walkSrcDir(state: *LintState, rel_dir: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(state.io, rel_dir, .{ .iterate = true });
    defer dir.close(state.io);

    var walker = try dir.walk(state.gpa);
    defer walker.deinit();

    while (try walker.next(state.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;

        const full_path = try std.fmt.allocPrint(state.gpa, "{s}/{s}", .{ rel_dir, entry.path });
        defer state.gpa.free(full_path);

        try checkFile(state, full_path, entry.path);
    }
}

fn classifyLayer(rel_under_src: []const u8) Layer {
    if (std.mem.startsWith(u8, rel_under_src, "core/")) return .core;
    if (std.mem.startsWith(u8, rel_under_src, "runtime/")) return .runtime;
    if (std.mem.startsWith(u8, rel_under_src, "engine/")) return .engine;
    if (std.mem.startsWith(u8, rel_under_src, "interface/")) return .interface;
    if (std.mem.startsWith(u8, rel_under_src, "tools/")) return .tools;
    return .root_top;
}

fn isAllowedRootFile(rel: []const u8) bool {
    const allowed = [_][]const u8{ "root.zig", "main.zig", "sim_test.zig" };
    for (allowed) |name| {
        if (std.mem.eql(u8, rel, name)) return true;
    }
    return false;
}

fn checkFile(state: *LintState, full_path: []const u8, rel_under_src: []const u8) !void {
    state.files_checked += 1;
    try state.recordDiscovered(rel_under_src);
    const layer = classifyLayer(rel_under_src);

    if (layer == .root_top and !isAllowedRootFile(rel_under_src)) {
        state.fail(full_path, 1, "flat file sprawl forbidden: place module under src/core/, src/runtime/, src/engine/, or src/interface/", .{});
    }

    const source = try readFileSentinel(state.gpa, state.io, full_path);
    defer state.gpa.free(source);

    const line_count = countLines(source);
    if (line_count > max_file_lines) {
        state.fail(full_path, line_count, "file has {d} lines (max {d}); split into focused modules", .{ line_count, max_file_lines });
    }

    var tree = try Ast.parse(state.gpa, source, .zig);
    defer tree.deinit(state.gpa);
    if (tree.errors.len > 0) {
        state.fail(full_path, 1, "Zig syntax parse error ({d} errors)", .{tree.errors.len});
        return;
    }

    checkAstNodes(state, &tree, source, full_path, rel_under_src, layer);
}

fn checkAstNodes(
    state: *LintState,
    tree: *const Ast,
    source: [:0]const u8,
    full_path: []const u8,
    rel_under_src: []const u8,
    layer: Layer,
) void {
    for (0..tree.nodes.len) |idx| {
        const node: Ast.Node.Index = @enumFromInt(idx);
        const tag = tree.nodeTag(node);

        if (tag == .fn_decl) checkFunctionDecl(state, tree, node, full_path);
        if (tag == .if_simple or tag == .@"if") checkIfChain(state, tree, node, full_path, layer);
        if (tag == .while_simple or tag == .while_cont or tag == .@"while") checkWhileLoop(state, tree, source, node, full_path);
        if (tag == .builtin_call_two or tag == .builtin_call_two_comma or tag == .builtin_call or tag == .builtin_call_comma) {
            checkBuiltinImport(state, tree, node, full_path, rel_under_src, layer);
        }
        if (tag == .field_access and layer != .tools) checkDebugAssert(state, tree, node, full_path);
        if (tag == .field_access and layer != .tools) checkImplicitLibc(state, tree, node, full_path);
        if (tag == .field_access and isSansIoCoreFile(rel_under_src)) checkSansIoPurity(state, tree, node, full_path);
        if (std.mem.eql(u8, rel_under_src, "core/model.zig") and tag == .identifier) {
            const tok = tree.nodeMainToken(node);
            if (std.mem.eql(u8, tree.tokenSlice(tok), "usize")) {
                const loc = tree.tokenLocation(0, tok);
                state.fail(full_path, loc.line + 1, "usize forbidden in serialized domain model; use u32/u64", .{});
            }
        }
    }
}

fn checkFunctionDecl(state: *LintState, tree: *const Ast, node: Ast.Node.Index, full_path: []const u8) void {
    state.functions_checked += 1;
    const first_tok = tree.firstToken(node);
    const last_tok = tree.lastToken(node);
    const start_line = tree.tokenLocation(0, first_tok).line + 1;
    const end_line = tree.tokenLocation(0, last_tok).line + 1;
    const span: u32 = @intCast(end_line - start_line + 1);
    if (span <= max_fn_lines) return;

    var buf: [1]Ast.Node.Index = undefined;
    const proto_node = tree.nodeData(node).node_and_node[0];
    const fn_name = if (tree.fullFnProto(&buf, proto_node)) |fp|
        (if (fp.name_token) |nt| tree.tokenSlice(nt) else "<anon>")
    else
        "<fn>";

    state.fail(full_path, start_line, "function '{s}' is {d} lines (max {d}); decompose into focused helpers", .{ fn_name, span, max_fn_lines });
}

fn checkIfChain(state: *LintState, tree: *const Ast, node: Ast.Node.Index, full_path: []const u8, layer: Layer) void {
    const full_if = tree.fullIf(node) orelse return;
    const else_node = full_if.ast.else_expr.unwrap() orelse return;
    const else_tag = tree.nodeTag(else_node);
    if (else_tag != .if_simple and else_tag != .@"if") return;

    // Count chained `else if` depth starting from this node.
    var depth: u32 = 1;
    var cur = else_node;
    for (0..32) |_| {
        const next_if = tree.fullIf(cur) orelse break;
        const next_else = next_if.ast.else_expr.unwrap() orelse break;
        const t = tree.nodeTag(next_else);
        if (t != .if_simple and t != .@"if") break;
        depth += 1;
        cur = next_else;
    }

    const limit: u32 = if (layer == .interface) 0 else max_else_if_depth_general;
    if (depth > limit) {
        const line = tree.tokenLocation(0, tree.nodeMainToken(node)).line + 1;
        state.fail(full_path, line, "chained else-if depth {d} exceeds limit {d}; use StaticStringMap, route table, or switch", .{ depth, limit });
    }
}

fn checkWhileLoop(state: *LintState, tree: *const Ast, source: [:0]const u8, node: Ast.Node.Index, full_path: []const u8) void {
    const w = tree.fullWhile(node) orelse return;
    const cond = std.mem.trim(u8, tree.getNodeSource(w.ast.cond_expr), " \t\r\n");
    if (!std.mem.eql(u8, cond, "true")) return;

    const tok = tree.nodeMainToken(node);
    const loc = tree.tokenLocation(0, tok);
    const line_slice = source[loc.line_start..loc.line_end];
    if (std.mem.indexOf(u8, line_slice, "// unbounded: daemon loop") == null) {
        state.fail(full_path, loc.line + 1, "unbounded 'while (true)' loop forbidden; use explicit bounded 'for (0..limit)'", .{});
    }
}

fn checkBuiltinImport(
    state: *LintState,
    tree: *const Ast,
    node: Ast.Node.Index,
    full_path: []const u8,
    rel_under_src: []const u8,
    layer: Layer,
) void {
    const builtin_name = tree.tokenSlice(tree.nodeMainToken(node));
    if (!std.mem.eql(u8, builtin_name, "@import")) return;
    const src = tree.getNodeSource(node);
    recordZigImportTarget(state, rel_under_src, src);

    const forbidden: []const []const u8 = switch (layer) {
        .core => &.{ "engine/", "runtime/", "interface/" },
        .engine => &.{ "runtime/", "interface/" },
        .runtime => &.{"interface/"},
        else => &.{},
    };
    for (forbidden) |bad| {
        if (std.mem.indexOf(u8, src, bad) != null) {
            const line = tree.tokenLocation(0, tree.nodeMainToken(node)).line + 1;
            state.fail(full_path, line, "layer violation in {s}: cannot import '{s}' ({s})", .{ @tagName(layer), bad, src });
        }
    }
}

fn recordZigImportTarget(state: *LintState, importer_rel: []const u8, import_src: []const u8) void {
    const first_q = std.mem.indexOfScalar(u8, import_src, '"') orelse return;
    const last_q = std.mem.lastIndexOfScalar(u8, import_src, '"') orelse return;
    if (last_q <= first_q + 1) return;
    const raw_target = import_src[first_q + 1 .. last_q];
    if (!std.mem.endsWith(u8, raw_target, ".zig")) return;

    const resolved = resolveRelativeImport(state.gpa, importer_rel, raw_target) catch return;
    defer state.gpa.free(resolved);
    state.recordReferenced(resolved) catch {};
}

fn resolveRelativeImport(gpa: Allocator, importer_rel: []const u8, target: []const u8) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);

    if (std.mem.lastIndexOfScalar(u8, importer_rel, '/')) |slash| {
        var dir_it = std.mem.splitScalar(u8, importer_rel[0..slash], '/');
        while (dir_it.next()) |seg| {
            if (seg.len > 0) try parts.append(gpa, seg);
        }
    }

    var target_it = std.mem.splitScalar(u8, target, '/');
    while (target_it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(gpa, seg);
    }

    return std.mem.join(gpa, "/", parts.items);
}

fn checkDeadFiles(state: *LintState) void {
    var it = state.discovered_files.keyIterator();
    while (it.next()) |key_ptr| {
        const rel = key_ptr.*;
        if (state.referenced_files.contains(rel)) continue;
        var path_buf: [512]u8 = undefined;
        const full_path = std.fmt.bufPrint(&path_buf, "src/{s}", .{rel}) catch rel;
        state.fail(full_path, 1, "dead/orphan Zig file not imported by any module or build entrypoint (TigerBeetle DeadFilesDetector)", .{});
    }
}

fn checkDebugAssert(state: *LintState, tree: *const Ast, node: Ast.Node.Index, full_path: []const u8) void {
    const src = tree.getNodeSource(node);
    if (std.mem.eql(u8, src, "std.debug.assert")) {
        const line = tree.tokenLocation(0, tree.nodeMainToken(node)).line + 1;
        state.fail(full_path, line, "use always-on 'limits.assert' instead of 'std.debug.assert'", .{});
    }
}

fn checkImplicitLibc(state: *LintState, tree: *const Ast, node: Ast.Node.Index, full_path: []const u8) void {
    const src = tree.getNodeSource(node);
    if (std.mem.startsWith(u8, src, "std.c.")) {
        const line = tree.tokenLocation(0, tree.nodeMainToken(node)).line + 1;
        state.fail(full_path, line, "implicit libc call '{s}' breaks static Linux builds; inject via std.process.Init.environ_map", .{src});
    }
}

fn isSansIoCoreFile(rel_under_src: []const u8) bool {
    return std.mem.startsWith(u8, rel_under_src, "core/") or
        std.mem.startsWith(u8, rel_under_src, "engine/");
}

fn checkSansIoPurity(state: *LintState, tree: *const Ast, node: Ast.Node.Index, full_path: []const u8) void {
    const src = tree.getNodeSource(node);
    const forbidden_io = [_][]const u8{ "std.Io", "std.fs", "std.process", "std.posix", "std.Thread", "std.c" };
    for (forbidden_io) |bad| {
        if (std.mem.eql(u8, src, bad)) {
            const line = tree.tokenLocation(0, tree.nodeMainToken(node)).line + 1;
            state.fail(full_path, line, "Sans-I/O violation in core/engine: forbidden '{s}' (push all I/O to src/runtime/)", .{bad});
        }
    }
}

fn readFileSentinel(gpa: Allocator, io: Io, path: []const u8) ![:0]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size: usize = @intCast(stat.size);
    const buf = try gpa.allocSentinel(u8, size, 0);
    errdefer gpa.free(buf);
    const n = try file.readPositionalAll(io, buf[0..size], 0);
    buf[n] = 0;
    return buf[0..n :0];
}

fn countLines(source: []const u8) u32 {
    var lines: u32 = 1;
    for (source) |ch| {
        if (ch == '\n') lines += 1;
    }
    return lines;
}

test "resolveRelativeImport normalizes parent, sibling, and root paths" {
    const gpa = std.testing.allocator;

    const p1 = try resolveRelativeImport(gpa, "engine/blueprint.zig", "../core/limits.zig");
    defer gpa.free(p1);
    try std.testing.expectEqualStrings("core/limits.zig", p1);

    const p2 = try resolveRelativeImport(gpa, "engine/blueprint.zig", "research.zig");
    defer gpa.free(p2);
    try std.testing.expectEqualStrings("engine/research.zig", p2);

    const p3 = try resolveRelativeImport(gpa, "root.zig", "sim_test.zig");
    defer gpa.free(p3);
    try std.testing.expectEqualStrings("sim_test.zig", p3);
}

test "DeadFilesDetector flags unimported orphan file and accepts referenced modules" {
    const gpa = std.testing.allocator;
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    var state: LintState = .{ .gpa = gpa, .io = std.testing.io, .out = &aw.writer };
    defer state.deinit();

    try state.recordDiscovered("root.zig");
    try state.recordDiscovered("core/limits.zig");
    try state.recordDiscovered("engine/orphan.zig");

    try state.recordReferenced("root.zig");
    recordZigImportTarget(&state, "root.zig", "@import(\"core/limits.zig\")");

    checkDeadFiles(&state);
    try std.testing.expectEqual(@as(u32, 1), state.violations);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "src/engine/orphan.zig") != null);
}
