//! 100% Sans-I/O: the per-project context sentence every agent prompt (implement, review,
//! research) carries, so a venture's agent reads that venture's docs instead of Kobo's.
const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../../core/limits.zig");
const model = @import("../../core/model.zig");

/// Kobo's own docs, the default for the control-plane project when none are configured.
pub const kobo_agent_docs = "SPEC.md, INVARIANTS.md, LESSONS.md, docs/ZIG_STANDARDS.md, .agents/skills/zig-0-16/SKILL.md, .agents/skills/zig-tiger-style/SKILL.md";
pub const kobo_project_id = "META";

pub fn agentDocs(p: *const model.Project) []const u8 {
    if (p.agent_docs.len > 0) return p.agent_docs;
    if (std.mem.eql(u8, p.id, kobo_project_id)) return kobo_agent_docs;
    return "";
}

/// "Read and follow <docs>. The stack is <stack>; ..." — caller owns the result.
pub fn clause(gpa: Allocator, p: *const model.Project) ![]u8 {
    const docs = agentDocs(p);
    const docs_part = if (docs.len > 0) "Read and follow the project docs: " else "Read the repository's README and follow its existing conventions";
    const stack_pre = if (p.stack.len > 0) ". The stack is " else "";
    const stack_post = if (p.stack.len > 0) "; use its idiomatic build, test and lint tools" else "";
    const out = try std.fmt.allocPrint(gpa, "{s}{s}{s}{s}{s}.", .{ docs_part, docs, stack_pre, p.stack, stack_post });
    limits.assert(out.len > 0 and out[out.len - 1] == '.');
    return out;
}

test "META keeps Kobo's docs; a venture gets its own docs and stack; unknown falls back to README" {
    const gpa = std.testing.allocator;
    const meta = try clause(gpa, &.{ .id = "META", .name = "Kobo", .repo_path = "." });
    defer gpa.free(meta);
    try std.testing.expect(std.mem.indexOf(u8, meta, "docs/ZIG_STANDARDS.md") != null);

    const v = try clause(gpa, &.{ .id = "TRADER", .name = "trader", .repo_path = "/w", .agent_docs = "AGENTS.md,README.md", .stack = "rust" });
    defer gpa.free(v);
    try std.testing.expectEqualStrings("Read and follow the project docs: AGENTS.md,README.md. The stack is rust; use its idiomatic build, test and lint tools.", v);
    try std.testing.expect(std.mem.indexOf(u8, v, "ZIG_STANDARDS") == null);

    const bare = try clause(gpa, &.{ .id = "X", .name = "x", .repo_path = "/x" });
    defer gpa.free(bare);
    try std.testing.expectEqualStrings("Read the repository's README and follow its existing conventions.", bare);
}
