/// Meta-Factory layered architecture (strict acyclic dependency direction: interface -> engine -> runtime -> core).
pub const core = struct {
    pub const limits = @import("core/limits.zig");
    pub const model = @import("core/model.zig");
    pub const transition = @import("core/transition.zig");
    pub const machines = @import("core/machines.zig");
    pub const ledger = @import("core/ledger.zig");
};

pub const runtime = struct {
    pub const runner = @import("runtime/runner.zig");
    pub const worktree = @import("runtime/worktree.zig");
    pub const sandbox = @import("runtime/sandbox.zig");
    pub const gateway = @import("runtime/gateway.zig");
};

pub const engine = struct {
    pub const acceptance = @import("engine/acceptance.zig");
    pub const audit = @import("engine/audit.zig");
    pub const ci_watch = @import("engine/ci_watch.zig");
    pub const self_upgrade = @import("engine/self_upgrade.zig");
    pub const templates = @import("engine/templates.zig");
    pub const research = @import("engine/research.zig");
    pub const planner = @import("engine/planner.zig");
    pub const ops = @import("engine/ops.zig");
    pub const blueprint = @import("engine/blueprint.zig");
    pub const scheduler = @import("engine/scheduler.zig");
    pub const bootstrap = @import("engine/bootstrap.zig");
};

pub const interface = struct {
    pub const args = @import("interface/args.zig");
    pub const cli = @import("interface/cli.zig");
    pub const http_server = @import("interface/http_server.zig");
    pub const mcp = @import("interface/mcp.zig");
};

test {
    _ = core.limits;
    _ = core.model;
    _ = core.transition;
    _ = core.machines;
    _ = core.ledger;
    _ = runtime.runner;
    _ = runtime.worktree;
    _ = runtime.sandbox;
    _ = runtime.gateway;
    _ = engine.acceptance;
    _ = engine.audit;
    _ = engine.ci_watch;
    _ = engine.self_upgrade;
    _ = engine.templates;
    _ = engine.research;
    _ = engine.planner;
    _ = engine.ops;
    _ = engine.blueprint;
    _ = engine.scheduler;
    _ = engine.bootstrap;
    _ = interface.args;
    _ = interface.cli;
    _ = interface.http_server;
    _ = interface.mcp;
    _ = @import("sim_test.zig");
}
