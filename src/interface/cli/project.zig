const std = @import("std");
const model = @import("../../core/model.zig");
const limits = @import("../../core/limits.zig");
const lifecycle = @import("../../runtime/lifecycle.zig");
const venture_io = @import("../../runtime/venture_io.zig");
const cli = @import("../cli.zig");
const args = @import("args.zig");

/// `kobo project register|adopt` and `kobo spawn`: how a codebase becomes a Kobo project.
pub fn cmdSpawn(ctx: *cli.Context, argv: []const []const u8) !void {
    const p = try ctx.parse("spawn", "--stack <zig|rust|go|typescript>\n<id>\n<text>\n<path>\n", argv);
    const pid = p.positionals[0].?;
    const name = p.positionals[1].?;
    const dir = p.positionals[2].?;
    const stack = p.args.stack orelse .zig;

    const cfg = try lifecycle.spawnQualityProject(ctx.gpa, ctx.io, dir, name, stack, ctx.store, pid);
    _ = try ctx.store.ledger.registerProject(.{ .id = pid, .name = name, .repo_path = dir, .verify_cmd = cfg.verify_cmd, .holdout_cmd = cfg.holdout_cmd });
    try ctx.store.save();
    try ctx.out.print("Spawned Paved-Road {s} project {s} ({s}) at {s}\n  verify_cmd:  {s}\n  holdouts:    kobo holdout list {s}\n", .{
        @tagName(stack), pid, name, dir, cfg.verify_cmd, pid,
    });
}

const register_spec =
    \\--verify <cmd>
    \\--holdout <cmd>
    \\--deploy <cmd>
    \\--cloud <text>
    \\--description <text>
    \\--docs <text>
    \\--stack <text>
    \\--runner <runner>
    \\--budget <cents>
    \\--daily-cap <cents>
    \\--soft-budget
    \\--auto-merge-releases <true|false>
    \\--promote-after-days <n>
    \\--auto-approve-plans
    \\<id>
    \\<text>
    \\<path>
    \\
;

const bad_description = std.fmt.comptimePrint("--description must be one line of at most {d} bytes\n", .{limits.max_project_description_bytes});

pub fn cmdProject(ctx: *cli.Context, argv: []const []const u8) !void {
    return args.dispatch(ctx, "project", .{ .{ "register", cmdRegister }, .{ "adopt", cmdAdopt }, .{ "auto-approve-plans", cmdAutoApprovePlans } }, argv);
}

/// `--daily-cap 0` means no cap; `--docs` is a comma-separated list.
fn cmdRegister(ctx: *cli.Context, argv: []const []const u8) !void {
    const parsed = try ctx.parse("project register", register_spec, argv);
    const a = parsed.args;
    var proj: model.Project = .{
        .id = parsed.positionals[0].?,
        .name = parsed.positionals[1].?,
        .repo_path = parsed.positionals[2].?,
        .verify_cmd = a.verify orelse "zig build check",
        .holdout_cmd = a.holdout orelse "./holdout/verify.sh",
        .gitops_deploy_cmd = a.deploy orelse "./tools/pr_release.sh",
        .cloud_target = a.cloud orelse "multi-cloud-gitops",
        .description = a.description orelse "",
        .agent_docs = a.docs orelse "",
        .stack = a.stack orelse "",
        .budget_cents = a.budget orelse 5000,
        .auto_merge_releases = (a.@"auto-merge-releases" orelse .true) == .true,
        .promote_after_days = a.@"promote-after-days" orelse 3,
        .daily_cap_cents = a.@"daily-cap",
    };
    if (proj.promote_after_days < 1 or proj.promote_after_days > limits.max_promote_days) return ctx.out.writeAll("--promote-after-days must be 1..365\n");
    if (!model.validDescription(proj.description)) return ctx.out.writeAll(bad_description);
    proj.blueprint.soft_budget = a.@"soft-budget" != 0;
    proj.blueprint.auto_approve_plans = a.@"auto-approve-plans" != 0;
    if (a.runner) |r| proj.blueprint.implementer_runner = r;
    const p = try ctx.store.ledger.registerProject(proj);
    try ctx.store.save();
    try ctx.out.print("Registered project {s} ({s}) repo={s} runner={s} auto_merge_releases={} promote_after_days={d}\n", .{ p.id, p.name, p.repo_path, @tagName(p.blueprint.implementer_runner), p.auto_merge_releases, p.promote_after_days });
}

/// Whether the project's planner tickets start without a `plan_approval` gate. Writes only on
/// a change, so `deploy/entrypoint.sh` can assert the home project's setting on every start.
fn cmdAutoApprovePlans(ctx: *cli.Context, argv: []const []const u8) !void {
    const args_pos = (try ctx.parse("project auto-approve-plans", "<id>\n<on|off>\n", argv)).positionals;
    const pid = args_pos[0].?;
    const value = args_pos[1].?;
    const on = value == .on;
    const p = ctx.store.ledger.findProject(pid) orelse return ctx.out.print("Unknown project {s}\n", .{pid});
    if (p.blueprint.auto_approve_plans != on) {
        p.blueprint.auto_approve_plans = on;
        try ctx.store.ledger.appendEvent("project.updated", "operator", p.id, p.id, if (on) "auto_approve_plans=on" else "auto_approve_plans=off");
        try ctx.store.save();
    }
    try ctx.out.print("Project {s}: auto_approve_plans={t}\n", .{ p.id, value });
}

fn cmdAdopt(ctx: *cli.Context, argv: []const []const u8) !void {
    const p = try ctx.parse("project adopt", "--id <id>\n--create\n--gitops <owner/repo>\n--description <text>\n<owner/repo>\n", argv);
    const slug = p.positionals[0].?;
    const description = p.args.description orelse "";
    if (!model.validDescription(description)) return ctx.out.writeAll(bad_description);
    const res = try venture_io.adopt(ctx.store, .{
        .slug = slug,
        .id = p.args.id,
        .create = p.args.create != 0,
        .description = description,
        .gitops_slug = p.args.gitops orelse "rararulab/kobo-gitops",
    });
    defer ctx.gpa.free(res.project_id);
    defer ctx.gpa.free(res.repo_path);
    try ctx.out.print("Adopted {s} as project {s} at {s}\n  paved-road PR: {s}\n  kobo-gitops PR: {s}\n  namespaces PR (rararulab/gitops): {s}\n", .{
        slug,                                              res.project_id,                                      res.repo_path,
        if (res.paved_pr) "opened" else "nothing missing", if (res.gitops_pr) "opened" else "already deployed", if (res.namespaces_pr) "opened" else "already there",
    });
}
