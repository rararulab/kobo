const std = @import("std");
const model = @import("../../core/model.zig");
const limits = @import("../../core/limits.zig");
const templates = @import("../../engine/venture/templates.zig");
const lifecycle = @import("../../runtime/lifecycle.zig");
const venture_io = @import("../../runtime/venture_io.zig");
const cli = @import("../cli.zig");
const args_mod = @import("args.zig");

/// `kobo project register|adopt` and `kobo spawn`: how a codebase becomes a Kobo project.
pub fn cmdSpawn(ctx: *cli.Context, argv: args_mod.ArgView) !void {
    if (argv.items.len < 3) return ctx.out.writeAll("Usage: kobo spawn <project_id> <service_name> <target_dir> [--stack zig|rust|go|typescript]\n");
    const pid = argv.items[0];
    const name = argv.items[1];
    const dir = argv.items[2];
    const flags = args_mod.ArgView.init(argv.items[3..]);
    const stack = templates.stackFromString(flags.strOr("--stack", "zig")) orelse .zig;

    const cfg = try lifecycle.spawnQualityProject(ctx.gpa, ctx.io, dir, name, stack, ctx.store, pid);
    _ = try ctx.store.ledger.registerProject(.{ .id = pid, .name = name, .repo_path = dir, .verify_cmd = cfg.verify_cmd, .holdout_cmd = cfg.holdout_cmd });
    try ctx.store.save();
    try ctx.out.print("Spawned Paved-Road {s} project {s} ({s}) at {s}\n  verify_cmd:  {s}\n  holdouts:    kobo holdout list {s}\n", .{
        @tagName(stack), pid, name, dir, cfg.verify_cmd, pid,
    });
}

const usage =
    \\Usage: kobo project register <id> <name> <repo_path> [--verify <cmd>] [--holdout <cmd>] [--budget <cents>] [--daily-cap <cents, 0 = none>] [--soft-budget] [--runner <kind>] [--docs <a.md,b.md>] [--stack <zig|rust|go|ts>]
    \\         [--auto-merge-releases=false] [--promote-after-days <n>] [--auto-approve-plans] [--description <one line>]
    \\       kobo project auto-approve-plans <id> on|off
    \\       kobo project adopt <owner/repo> [--id <ID>] [--create] [--gitops <owner/repo>] [--description <one line>]
    \\
;

const bad_description = std.fmt.comptimePrint("--description must be one line of at most {d} bytes\n", .{limits.max_project_description_bytes});

pub fn cmdProject(ctx: *cli.Context, argv: args_mod.ArgView) !void {
    const sub = if (argv.items.len > 0) argv.items[0] else "";
    if (std.mem.eql(u8, sub, "adopt") and argv.items.len >= 2) return adopt(ctx, argv);
    if (std.mem.eql(u8, sub, "auto-approve-plans") and argv.items.len == 3) return setAutoApprovePlans(ctx, argv.items[1], argv.items[2]);
    if (!std.mem.eql(u8, sub, "register") or argv.items.len < 4) return ctx.out.writeAll(usage);
    const flags = args_mod.ArgView.init(argv.items[4..]);
    var proj: model.Project = .{
        .id = argv.items[1],
        .name = argv.items[2],
        .repo_path = argv.items[3],
        .verify_cmd = flags.strOr("--verify", "zig build check"),
        .holdout_cmd = flags.strOr("--holdout", "./holdout/verify.sh"),
        .gitops_deploy_cmd = flags.strOr("--deploy", "./tools/pr_release.sh"),
        .cloud_target = flags.strOr("--cloud", "multi-cloud-gitops"),
        .description = flags.strOr("--description", ""),
        .agent_docs = flags.strOr("--docs", ""),
        .stack = flags.strOr("--stack", ""),
        .budget_cents = flags.intOr(u64, "--budget", 5000),
        .auto_merge_releases = !(flags.has("--auto-merge-releases=false") or std.mem.eql(u8, flags.strOr("--auto-merge-releases", "true"), "false")),
        .promote_after_days = flags.intOr(u32, "--promote-after-days", 3),
        .daily_cap_cents = flags.int(u64, "--daily-cap"),
    };
    if (proj.promote_after_days < 1 or proj.promote_after_days > limits.max_promote_days) return ctx.out.writeAll("--promote-after-days must be 1..365\n");
    if (!model.validDescription(proj.description)) return ctx.out.writeAll(bad_description);
    proj.blueprint.soft_budget = flags.has("--soft-budget");
    proj.blueprint.auto_approve_plans = flags.has("--auto-approve-plans");
    if (flags.str("--runner")) |r| proj.blueprint.implementer_runner = model.runnerKindFromString(r) orelse .agy;
    const p = try ctx.store.ledger.registerProject(proj);
    try ctx.store.save();
    try ctx.out.print("Registered project {s} ({s}) repo={s} runner={s} auto_merge_releases={} promote_after_days={d}\n", .{ p.id, p.name, p.repo_path, @tagName(p.blueprint.implementer_runner), p.auto_merge_releases, p.promote_after_days });
}

/// Whether the project's planner tickets start without a `plan_approval` gate. Writes only on
/// a change, so `deploy/entrypoint.sh` can assert the home project's setting on every start.
fn setAutoApprovePlans(ctx: *cli.Context, pid: []const u8, value: []const u8) !void {
    const on = std.mem.eql(u8, value, "on");
    if (!on and !std.mem.eql(u8, value, "off")) return ctx.out.writeAll(usage);
    const p = ctx.store.ledger.findProject(pid) orelse return ctx.out.print("Unknown project {s}\n", .{pid});
    if (p.blueprint.auto_approve_plans != on) {
        p.blueprint.auto_approve_plans = on;
        try ctx.store.ledger.appendEvent("project.updated", "operator", p.id, p.id, if (on) "auto_approve_plans=on" else "auto_approve_plans=off");
        try ctx.store.save();
    }
    try ctx.out.print("Project {s}: auto_approve_plans={s}\n", .{ p.id, value });
}

fn adopt(ctx: *cli.Context, argv: args_mod.ArgView) !void {
    const flags = args_mod.ArgView.init(argv.items[2..]);
    const description = flags.strOr("--description", "");
    if (!model.validDescription(description)) return ctx.out.writeAll(bad_description);
    const res = try venture_io.adopt(ctx.store, .{
        .slug = argv.items[1],
        .id = flags.str("--id"),
        .create = flags.has("--create"),
        .description = description,
        .gitops_slug = flags.strOr("--gitops", "rararulab/kobo-gitops"),
    });
    defer ctx.gpa.free(res.project_id);
    defer ctx.gpa.free(res.repo_path);
    try ctx.out.print("Adopted {s} as project {s} at {s}\n  paved-road PR: {s}\n  kobo-gitops PR: {s}\n", .{
        argv.items[1],                                     res.project_id,                                      res.repo_path,
        if (res.paved_pr) "opened" else "nothing missing", if (res.gitops_pr) "opened" else "already deployed",
    });
}
