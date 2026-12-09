//! Pure Sans-I/O half of the console's write-only agent credentials (`POST
//! /api/v1/agents/credentials`): which keys a profile may set, value checks, the kubectl argv and
//! the secret it applies to `kobo-agent-<id>`, the kubectl outcome, and the key names recorded in
//! kv (never the value). The kubectl run lives in `runtime/agent/credentials_io.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const agent_connect = @import("connect.zig");

pub const max_value_len = 2048;
/// Key names recorded per profile; a kind reads at most two.
pub const max_recorded_keys = 8;

pub const ValidationError = error{ UnknownKey, EmptyValue, ValueTooLong, InvalidValue };

/// `key` must be one the profile's kind reads (`agent_connect.credentialKeys`). The value is one
/// line of printable ASCII without spaces: API keys and `claude setup-token` tokens are.
pub fn validate(kind: agent_connect.Kind, key: []const u8, value: []const u8) ValidationError!void {
    if (!allowedKey(kind, key)) return error.UnknownKey;
    return validateValue(value);
}

/// Also what a sign-in code pasted back may be (`login_io`).
pub fn validateValue(value: []const u8) ValidationError!void {
    if (value.len == 0) return error.EmptyValue;
    if (value.len > max_value_len) return error.ValueTooLong;
    for (value) |ch| if (ch <= ' ' or ch > '~') return error.InvalidValue;
}

pub fn allowedKey(kind: agent_connect.Kind, key: []const u8) bool {
    for (agent_connect.credentialKeys(kind)) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

/// Every key has its own server-side-apply field manager, "kobo-api/<KEY>", owning only
/// `data.<KEY>`. Setting a key applies it under that manager (taking it over from whoever wrote
/// it before); clearing applies the secret without it under the same manager, which drops the
/// field. Other keys, including ones written with plain kubectl, stay. SSA is one PATCH: it needs
/// `patch` (and `create` for a new secret) but never `get`, so Kobo writes secrets it cannot read.
pub const max_field_manager_len = 64;
const field_manager_flag = "--field-manager=kobo-api/";

/// kubectl reads the secret on stdin, so the value never appears in an argv (`/proc/*/cmdline`).
pub fn applyArgv(buf: *[max_field_manager_len]u8, namespace: []const u8, key: []const u8) [10][]const u8 {
    limits.assert(namespace.len > 0 and key.len > 0);
    const manager = std.fmt.bufPrint(buf, field_manager_flag ++ "{s}", .{key}) catch unreachable;
    return .{ "kubectl", "apply", "--server-side", "--force-conflicts", manager, "-n", namespace, "-o=name", "-f", "-" };
}

/// The secret as one key's manager applies it: `data.<key>` (base64) to set, no data to clear.
pub fn applyJsonAlloc(gpa: Allocator, name: []const u8, namespace: []const u8, key: []const u8, value: ?[]const u8) ![]u8 {
    limits.assert(name.len > 0 and namespace.len > 0 and key.len > 0);
    var data: std.json.ArrayHashMap([]const u8) = .{};
    defer data.deinit(gpa);
    const enc = std.base64.standard.Encoder;
    var b64: [enc.calcSize(max_value_len)]u8 = undefined;
    if (value) |v| {
        limits.assert(v.len > 0 and v.len <= max_value_len);
        try data.map.put(gpa, key, enc.encode(&b64, v));
    }
    return std.json.Stringify.valueAlloc(gpa, .{
        .apiVersion = "v1",
        .kind = "Secret",
        .metadata = .{
            .name = name,
            .namespace = namespace,
            .labels = .{ .@"app.kubernetes.io/part-of" = "kobo", .@"app.kubernetes.io/managed-by" = "kobo-api" },
        },
        .type = if (value != null) @as(?[]const u8, "Opaque") else null,
        .data = if (value != null) @as(?std.json.ArrayHashMap([]const u8), data) else null,
    }, .{ .emit_null_optional_fields = false });
}

pub const Outcome = enum { ok, forbidden, failed };

/// One kubectl run's outcome from its exit and stderr ("Error from server (Forbidden): ...").
pub fn classify(exited_ok: bool, stderr: []const u8) Outcome {
    if (exited_ok) return .ok;
    if (std.mem.indexOf(u8, stderr, "(Forbidden)") != null) return .forbidden;
    return .failed;
}

/// What `kv agent_credentials:<id>` holds: the key names the API wrote, not their values.
pub const Record = struct { keys: []const []const u8 = &.{}, updated_at: i64 = 0 };

/// `stored` with `key` added (`set`) or removed, order kept. Slices borrow `stored` and `key`.
pub fn recordWith(arena: Allocator, stored: Record, key: []const u8, set: bool, now: i64) !Record {
    limits.assert(key.len > 0 and stored.keys.len <= max_recorded_keys);
    var keys: std.ArrayList([]const u8) = .empty;
    for (stored.keys) |k| if (!std.mem.eql(u8, k, key)) try keys.append(arena, k);
    if (set and keys.items.len < max_recorded_keys) try keys.append(arena, key);
    limits.assert(keys.items.len <= max_recorded_keys);
    return .{ .keys = keys.items, .updated_at = now };
}

test "agent credentials: keys follow the kind, values are one bounded token" {
    try validate(.claude, "CLAUDE_CODE_OAUTH_TOKEN", "sk-ant-oat01-abc_DEF-123");
    try validate(.claude, "ANTHROPIC_API_KEY", "sk-ant-api03-x");
    try validate(.codex, "CODEX_API_KEY", "sk-proj-x");
    try validate(.gemini, "GEMINI_API_KEY", "AIzaX");
    try std.testing.expectError(error.UnknownKey, validate(.codex, "OPENAI_API_KEY", "sk-x"));
    try std.testing.expectError(error.UnknownKey, validate(.claude, "GEMINI_API_KEY", "x"));
    try std.testing.expectError(error.UnknownKey, validate(.agy, "GEMINI_API_KEY", "x"));
    try std.testing.expectError(error.UnknownKey, validate(.shell, "PATH", "x"));
    try std.testing.expectError(error.EmptyValue, validate(.codex, "CODEX_API_KEY", ""));
    try std.testing.expectError(error.InvalidValue, validate(.codex, "CODEX_API_KEY", "sk-x\n"));
    try std.testing.expectError(error.InvalidValue, validate(.codex, "CODEX_API_KEY", "sk x"));
    try std.testing.expectError(error.InvalidValue, validate(.codex, "CODEX_API_KEY", "sk-\x00"));
    try std.testing.expectError(error.InvalidValue, validate(.codex, "CODEX_API_KEY", "sk-\xc3\xa9"));
    try validate(.codex, "CODEX_API_KEY", "k" ** max_value_len);
    try std.testing.expectError(error.ValueTooLong, validate(.codex, "CODEX_API_KEY", "k" ** (max_value_len + 1)));
}

test "agent credentials: kubectl argv keeps the value out, one field manager per key" {
    const gpa = std.testing.allocator;
    var buf: [max_field_manager_len]u8 = undefined;
    const argv = applyArgv(&buf, "kobo", "CLAUDE_CODE_OAUTH_TOKEN");
    try std.testing.expectEqualStrings("--server-side", argv[2]);
    try std.testing.expectEqualStrings("--field-manager=kobo-api/CLAUDE_CODE_OAUTH_TOKEN", argv[4]);
    try std.testing.expectEqualStrings("-", argv[9]);
    // The longest allowed key still fits the manager buffer.
    for ([_]agent_connect.Kind{ .claude, .codex, .gemini }) |kind| {
        for (agent_connect.credentialKeys(kind)) |k| try std.testing.expect(field_manager_flag.len + k.len <= max_field_manager_len);
    }

    const set = try applyJsonAlloc(gpa, "kobo-agent-claude-impl", "kobo", "CLAUDE_CODE_OAUTH_TOKEN", "tok\"en");
    defer gpa.free(set);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, set, .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try std.testing.expectEqualStrings("Secret", o.get("kind").?.string);
    try std.testing.expectEqualStrings("kobo-agent-claude-impl", o.get("metadata").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("dG9rImVu", o.get("data").?.object.get("CLAUDE_CODE_OAUTH_TOKEN").?.string);

    const clear = try applyJsonAlloc(gpa, "kobo-agent-claude-impl", "kobo", "CLAUDE_CODE_OAUTH_TOKEN", null);
    defer gpa.free(clear);
    const pc = try std.json.parseFromSlice(std.json.Value, gpa, clear, .{});
    defer pc.deinit();
    try std.testing.expect(pc.value.object.get("data") == null);
    try std.testing.expectEqualStrings("kobo", pc.value.object.get("metadata").?.object.get("namespace").?.string);
}

test "agent credentials: kubectl outcomes and recorded key names" {
    try std.testing.expectEqual(Outcome.ok, classify(true, ""));
    try std.testing.expectEqual(Outcome.forbidden, classify(false, "Error from server (Forbidden): secrets \"kobo-agent-x\" is forbidden"));
    try std.testing.expectEqual(Outcome.failed, classify(false, "Unable to connect to the server"));

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r1 = try recordWith(a, .{}, "CLAUDE_CODE_OAUTH_TOKEN", true, 10);
    const r2 = try recordWith(a, r1, "ANTHROPIC_API_KEY", true, 11);
    const r3 = try recordWith(a, r2, "CLAUDE_CODE_OAUTH_TOKEN", true, 12);
    try std.testing.expectEqual(@as(usize, 2), r3.keys.len);
    try std.testing.expectEqualStrings("CLAUDE_CODE_OAUTH_TOKEN", r3.keys[1]);
    const r4 = try recordWith(a, r3, "ANTHROPIC_API_KEY", false, 13);
    try std.testing.expectEqual(@as(usize, 1), r4.keys.len);
    try std.testing.expectEqual(@as(i64, 13), r4.updated_at);
}
