const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const clap = @import("clap");
const model = @import("../../core/model.zig");
const templates = @import("../../engine/venture/templates.zig");
const sandbox_mod = @import("../../runtime/sandbox.zig");
const cli = @import("../cli.zig");

const enumeration = clap.parsers.enumeration;
const int = clap.parsers.int;

/// The value names a command spec may use, and what each parses to. Names with `|` list the
/// accepted values, so the generated usage line shows them.
const value_parsers = .{
    .id = clap.parsers.string,
    .text = clap.parsers.string,
    .cmd = clap.parsers.string,
    .path = clap.parsers.string,
    .url = clap.parsers.string,
    .@"owner/repo" = clap.parsers.string,
    .host = clap.parsers.string,
    .cents = int(u64, 10),
    .n = int(u32, 10),
    .port = int(u16, 10),
    .@"0-3" = int(u8, 10),
    .kind = enumeration(model.TicketKind),
    .runner = enumeration(model.RunnerKind),
    .@"p0|p1|p2" = enumeration(model.Severity),
    .@"zig|rust|go|typescript" = enumeration(templates.Stack),
    .@"auto|docker|k8s|seatbelt|ssh|none" = enumeration(sandbox_mod.SandboxBackend),
    .@"on|off" = enumeration(enum { on, off }),
    .@"true|false" = enumeration(enum { true, false }),
    .@"approve|reject" = enumeration(enum { approve, reject }),
};

fn Spec(comptime spec: []const u8) type {
    return struct {
        const params = blk: {
            @setEvalBranchQuota(100_000);
            break :blk clap.parseParamsComptime("-h, --help\n" ++ spec ++ if (takes_any) "" else "<text>...\n");
        };
        /// clap stores surplus positionals over the last one; a trailing catch-all collects them instead.
        const takes_any = std.mem.endsWith(u8, spec, ">...\n");
        const shown = if (takes_any) params.len else params.len - 1;
        const Result = clap.ResultEx(clap.Help, &params, value_parsers);
    };
}

pub fn Parsed(comptime spec: []const u8) type {
    return Spec(spec).Result;
}

/// Parses `argv` against `spec`, one clap parameter per line. Every `<value>` positional is
/// required (so `.?` is safe on it); `<value>...` takes any number. A bad argument prints the
/// reason and the usage line and returns `error.Usage`; `--help` prints it and returns
/// `error.Help`. Nothing is freed: `arena` outlives the command.
pub fn parse(out: *Io.Writer, arena: Allocator, comptime name: []const u8, comptime spec: []const u8, argv: []const []const u8) !Parsed(spec) {
    const S = Spec(spec);
    var it: clap.args.SliceIterator = .{ .args = argv };
    var diag: clap.Diagnostic = .{};
    const res = clap.parseEx(clap.Help, &S.params, value_parsers, &it, .{ .allocator = arena, .diagnostic = &diag }) catch |err| {
        try diag.report(out, err);
        return usage(out, name, S.params[0..S.shown]);
    };
    if (res.args.help != 0) {
        try writeUsage(out, name, S.params[0..S.shown]);
        return error.Help;
    }
    inline for (res.positionals) |p| {
        if (@typeInfo(@TypeOf(p)) == .optional and p == null) return usage(out, name, S.params[0..S.shown]);
    }
    if (!S.takes_any and res.positionals[res.positionals.len - 1].len > 0) {
        try out.print("Unexpected argument '{s}' (quote text with spaces)\n", .{res.positionals[res.positionals.len - 1][0]});
        return usage(out, name, S.params[0..S.shown]);
    }
    return res;
}

pub const Global = struct { state_dir: []const u8, help: bool, version: bool, command: []const u8, rest: []const []const u8 };

/// `kobo [--state-dir <path>] <command> ...`: stops at the command, whose own arguments are `rest`.
pub fn parseGlobal(out: *Io.Writer, arena: Allocator, argv: []const []const u8) !Global {
    const params = comptime clap.parseParamsComptime("-h, --help\n--version\n--state-dir <path>\n<cmd>\n");
    var it: clap.args.SliceIterator = .{ .args = argv };
    var diag: clap.Diagnostic = .{};
    const res = clap.parseEx(clap.Help, &params, value_parsers, &it, .{ .allocator = arena, .diagnostic = &diag, .terminating_positional = 0 }) catch |err| {
        try diag.report(out, err);
        return error.Usage;
    };
    return .{
        .state_dir = res.args.@"state-dir" orelse ".factory",
        .help = res.args.help != 0,
        .version = res.args.version != 0,
        .command = res.positionals[0] orelse if (res.args.version != 0) "version" else "",
        .rest = argv[it.index..],
    };
}

/// Prints the usage line; always fails, with `error.Usage` once it is printed.
fn usage(out: *Io.Writer, name: []const u8, params: []const clap.Param(clap.Help)) error{ Usage, WriteFailed } {
    writeUsage(out, name, params) catch return error.WriteFailed;
    return error.Usage;
}

fn writeUsage(out: *Io.Writer, name: []const u8, params: []const clap.Param(clap.Help)) !void {
    try out.print("Usage: kobo {s} ", .{name});
    try clap.usage(out, clap.Help, params);
    try out.writeByte('\n');
}

/// Runs the subcommand `argv[0]` names in `table` (`.{ .{ "list", cmdList }, ... }`).
pub fn dispatch(ctx: *cli.Context, comptime name: []const u8, comptime table: anytype, argv: []const []const u8) !void {
    const map = std.StaticStringMap(cli.CommandFn).initComptime(table);
    if (argv.len > 0) if (map.get(argv[0])) |f| return f(ctx, argv[1..]);
    comptime var names: []const u8 = "";
    inline for (table) |entry| names = names ++ (if (names.len > 0) "|" else "") ++ entry[0];
    try ctx.out.writeAll("Usage: kobo " ++ name ++ " " ++ names ++ " [--help]\n");
    return error.Usage;
}

test "parse types values, requires positionals, and rejects typos instead of ignoring them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: Io.Writer.Allocating = .init(a);
    const spec = "--budget <cents>\n--run\n--release <true|false>\n<id>\n<id>...\n";

    const ok = try parse(&aw.writer, a, "demo", spec, &.{ "T1", "--budget", "500", "--release=false", "--run", "T2", "T3" });
    try std.testing.expectEqual(@as(?u64, 500), ok.args.budget);
    try std.testing.expect(ok.args.run != 0 and ok.args.release.? == .false);
    try std.testing.expectEqualStrings("T1", ok.positionals[0].?);
    try std.testing.expectEqual(@as(usize, 2), ok.positionals[1].len);
    try std.testing.expectEqualStrings("", aw.written());

    const bad = [_][]const []const u8{ &.{}, &.{ "T1", "--bugdet", "5" }, &.{ "T1", "--budget", "abc" }, &.{ "T1", "--release", "no" }, &.{ "T1", "--budget" } };
    for (bad) |argv| try std.testing.expectError(error.Usage, parse(&aw.writer, a, "demo", spec, argv));
    try std.testing.expectError(error.Usage, parse(&aw.writer, a, "ask", "<id>\n<text>\n", &.{ "META", "fix", "the", "bug" }));
    try std.testing.expectError(error.Help, parse(&aw.writer, a, "demo", spec, &.{"--help"}));
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "bugdet") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "[--budget <cents>]") != null);
}
