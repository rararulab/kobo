const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("../../core/model.zig");
const agent_context = @import("../agent/context.zig");

/// The implementer's prompt: the ticket, the project's context, its budget, and any human feedback or
/// previous failure to fix first.
pub fn buildPrompt(gpa: Allocator, t: *const model.Ticket, p: *const model.Project) ![]u8 {
    const ctx = try agent_context.clause(gpa, p);
    defer gpa.free(ctx);
    const base = "Implement ticket {s} ({s}): {s}. {s} Keep changes minimal, layered, and tested.{s}";
    const fb = "\n\n## Human feedback (newest last; follow it over the brief)\n";
    const err = "\n\n## Previous attempt failed — fix this first\n";
    var budget_buf: [128]u8 = undefined;
    const budget_left = if (t.budget_cents == 0) "" else try std.fmt.bufPrint(&budget_buf, " This ticket has {d} of its {d} cents of budget left; every agent run is charged for its time.", .{ t.budget_cents -| t.spent_cents, t.budget_cents });
    return std.fmt.allocPrint(gpa, base ++ "{s}{s}{s}{s}", .{
        t.id,                                     t.title,          t.brief,                               ctx,          budget_left,
        if (t.human_feedback.len > 0) fb else "", t.human_feedback, if (t.last_error.len > 0) err else "", t.last_error,
    });
}

test "implement prompt carries the budget left, and none without a budget" {
    const gpa = std.testing.allocator;
    const p: model.Project = .{ .id = "V", .name = "v", .repo_path = "/v" };
    const with = try buildPrompt(gpa, &.{ .id = "V-T1", .project_id = "V", .title = "Add", .brief = "b", .budget_cents = 500, .spent_cents = 120 }, &p);
    defer gpa.free(with);
    try std.testing.expect(std.mem.indexOf(u8, with, "380 of its 500 cents") != null);
    const without = try buildPrompt(gpa, &.{ .id = "V-T1", .project_id = "V", .title = "Add", .brief = "b", .budget_cents = 0 }, &p);
    defer gpa.free(without);
    try std.testing.expect(std.mem.indexOf(u8, without, "cents") == null);
}
