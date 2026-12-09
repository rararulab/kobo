//! Pure half of signing an agent in from the console: what to run, and what its output says. The
//! CLI does its own sign-in (a link to open, a code to enter or to paste back); Kobo only relays it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const utf8 = @import("../../core/utf8.zig");
const Kind = @import("connect.zig").Kind;

pub const Method = struct {
    argv: []const []const u8,
    /// The page ends with a code to paste back; otherwise the CLI shows one to enter on the page.
    paste_back: bool,
};

/// Null: the kind has no sign-in that works without a terminal.
pub fn method(kind: Kind) ?Method {
    return switch (kind) {
        .claude => .{ .argv = &.{ "claude", "auth", "login", "--claudeai" }, .paste_back = true },
        .codex => .{ .argv = &.{ "codex", "login", "--device-auth" }, .paste_back = false },
        .gemini, .agy, .goose, .shell => null,
    };
}

/// The console turns the link into a button, so only the vendors' own pages pass.
const link_prefixes = [_][]const u8{ "https://claude.ai/", "https://claude.com/", "https://auth.openai.com/" };

pub const Prompt = struct { url: []const u8 = "", code: []const u8 = "" };

/// The link and the one-time code in `plain` output (`plainAlloc`).
pub fn parsePrompt(plain: []const u8) Prompt {
    limits.assert(plain.len <= limits.max_agent_login_output_bytes);
    var out: Prompt = .{};
    var words = std.mem.tokenizeAny(u8, plain, " \r\n\t");
    while (words.next()) |w| {
        if (out.url.len == 0) {
            for (link_prefixes) |p| if (std.mem.startsWith(u8, w, p)) {
                out.url = w;
            };
        } else if (out.code.len == 0 and isCode(w)) out.code = w;
    }
    return out;
}

/// "ABCD-12345"
fn isCode(w: []const u8) bool {
    if (w.len < 8 or w.len > 12 or std.mem.count(u8, w, "-") != 1) return false;
    for (w) |ch| if (!std.ascii.isUpper(ch) and !std.ascii.isDigit(ch) and ch != '-') return false;
    return w[0] != '-' and w[w.len - 1] != '-';
}

/// Output without terminal colors.
pub fn plainAlloc(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != 0x1b) {
            try out.append(gpa, raw[i]);
            continue;
        }
        if (i + 1 < raw.len and raw[i + 1] == '[') i += 1;
        while (i + 1 < raw.len and !std.ascii.isAlphabetic(raw[i + 1])) i += 1;
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Why a sign-in ended without a login: the last thing the CLI said.
pub fn failureLine(plain: []const u8) []const u8 {
    var last: []const u8 = "";
    var lines = std.mem.tokenizeAny(u8, plain, "\r\n");
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len > 0) last = t;
    }
    const prompt = "Paste code here if prompted >";
    if (std.mem.startsWith(u8, last, prompt)) last = std.mem.trim(u8, last[prompt.len..], " ");
    return utf8.head(last, 300);
}

test "agent login: the link and code of the real CLIs" {
    const gpa = std.testing.allocator;
    const codex = try plainAlloc(gpa, "Welcome to Codex [v\x1b[90m0.174.0\x1b[0m]\n1. Open this link\n   \x1b[94mhttps://auth.openai.com/codex/device\x1b[0m\n2. Enter this one-time code \x1b[90m(expires in 15 minutes)\x1b[0m\n   \x1b[94mAB12-CD345\x1b[0m\n");
    defer gpa.free(codex);
    const c = parsePrompt(codex);
    try std.testing.expectEqualStrings("https://auth.openai.com/codex/device", c.url);
    try std.testing.expectEqualStrings("AB12-CD345", c.code);

    const claude = "If the browser didn't open, visit:\nhttps://claude.ai/oauth/authorize?code=true&x=1\nPaste code here if prompted > Couldn't log in: That code wasn't accepted.";
    try std.testing.expectEqualStrings("https://claude.ai/oauth/authorize?code=true&x=1", parsePrompt(claude).url);
    try std.testing.expectEqualStrings("", parsePrompt(claude).code);
    try std.testing.expectEqualStrings("Couldn't log in: That code wasn't accepted.", failureLine(claude));
    try std.testing.expectEqualStrings("", parsePrompt("see https://claude.ai.evil.test/ now").url);
    try std.testing.expectEqualStrings("", failureLine("\n"));
}
