//! Which requests need the API token, and whether one carries it.
const std = @import("std");

/// With a token set, everything else needs it: `/` and `/metrics` show projects, gates and spend.
pub fn isPublicPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/healthz") or std.mem.eql(u8, path, "/auth/me");
}

pub fn isAuthorized(auth_header: ?[]const u8, expected_token: ?[]const u8) bool {
    const token = expected_token orelse return true;
    if (token.len == 0) return true;
    const hdr = auth_header orelse return false;
    if (!std.mem.startsWith(u8, hdr, "Bearer ")) return false;
    const provided = hdr["Bearer ".len..];
    return provided.len == token.len and std.crypto.timing_safe.compare(u8, provided, token, .big) == .eq;
}
