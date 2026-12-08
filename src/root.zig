/// Kobo strict Sans-I/O layered architecture:
///   interface -> runtime (imperative I/O shell) -> engine (100% Sans-I/O) -> core (100% Sans-I/O)
pub const core = struct {
    pub const limits = @import("core/limits.zig");
    pub const model = @import("core/model.zig");
    pub const ledger = @import("core/ledger.zig");
};

pub const engine = struct {
    pub const acceptance = @import("engine/acceptance.zig");
    pub const agent_health = @import("engine/agent_health.zig");
    pub const audit = @import("engine/audit.zig");
    pub const blueprint = @import("engine/blueprint.zig");
    pub const ci_watch = @import("engine/ci_watch.zig");
    pub const k8s_sandbox = @import("engine/k8s_sandbox.zig");
    pub const feedback = @import("engine/feedback.zig");
    pub const row_merge = @import("engine/row_merge.zig");
    pub const commands = @import("engine/commands.zig");
    pub const agent_usage = @import("engine/agent_usage.zig");
    pub const agent_context = @import("engine/agent_context.zig");
    pub const review = @import("engine/review.zig");
    pub const github = @import("engine/github.zig");
    pub const ops = @import("engine/ops.zig");
    pub const planner = @import("engine/planner.zig");
    pub const research = @import("engine/research.zig");
    pub const scheduler = @import("engine/scheduler.zig");
    pub const self_upgrade = @import("engine/self_upgrade.zig");
    pub const templates = @import("engine/templates.zig");
    pub const venture_gitops = @import("engine/venture_gitops.zig");
    pub const workspace_refresh = @import("engine/workspace_refresh.zig");
};

pub const runtime = struct {
    pub const db = @import("runtime/db.zig");
    pub const store = @import("runtime/store.zig");
    pub const store_schema = @import("runtime/store_schema.zig");
    pub const store_queues = @import("runtime/store_queues.zig");
    pub const run_log = @import("runtime/run_log.zig");
    pub const store_copy = @import("runtime/store_copy.zig");
    pub const store_holdouts = @import("runtime/store_holdouts.zig");
    pub const state_db = @import("runtime/state_db.zig");
    pub const state_import = @import("runtime/state_import.zig");
    pub const store_side = @import("runtime/store_side.zig");
    pub const pg_db = @import("runtime/pg_db.zig");
    pub const runner = @import("runtime/runner.zig");
    pub const worktree = @import("runtime/worktree.zig");
    pub const remote = @import("runtime/remote.zig");
    pub const sandbox = @import("runtime/sandbox.zig");
    pub const gateway = @import("runtime/gateway.zig");
    pub const agent_cli = @import("runtime/agent_cli.zig");
    pub const holdout_io = @import("runtime/holdout_io.zig");
    pub const github_io = @import("runtime/github_io.zig");
    pub const telemetry = @import("runtime/telemetry.zig");
    pub const driver = @import("runtime/driver.zig");
    pub const bootstrap_io = @import("runtime/bootstrap_io.zig");
    pub const self_upgrade_io = @import("runtime/self_upgrade_io.zig");
    pub const lifecycle = @import("runtime/lifecycle.zig");
    pub const pool = @import("runtime/pool.zig");
    pub const leases = @import("runtime/leases.zig");
    pub const platform_ops = @import("runtime/platform_ops.zig");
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
    _ = core.ledger;
    _ = engine.acceptance;
    _ = engine.audit;
    _ = engine.blueprint;
    _ = engine.ci_watch;
    _ = engine.k8s_sandbox;
    _ = engine.feedback;
    _ = engine.row_merge;
    _ = engine.commands;
    _ = engine.agent_usage;
    _ = engine.agent_context;
    _ = engine.review;
    _ = engine.github;
    _ = engine.ops;
    _ = engine.planner;
    _ = engine.research;
    _ = engine.scheduler;
    _ = engine.self_upgrade;
    _ = engine.templates;
    _ = engine.venture_gitops;
    _ = engine.workspace_refresh;
    _ = runtime.db;
    _ = runtime.store;
    _ = runtime.store_schema;
    _ = runtime.store_queues;
    _ = runtime.run_log;
    _ = runtime.store_copy;
    _ = runtime.store_holdouts;
    _ = runtime.state_db;
    _ = runtime.state_import;
    _ = runtime.store_side;
    _ = runtime.pg_db;
    _ = @import("runtime/pg_store_test.zig");
    _ = runtime.runner;
    _ = runtime.worktree;
    _ = runtime.remote;
    _ = runtime.sandbox;
    _ = runtime.gateway;
    _ = runtime.agent_cli;
    _ = runtime.holdout_io;
    _ = runtime.github_io;
    _ = runtime.telemetry;
    _ = runtime.driver;
    _ = runtime.bootstrap_io;
    _ = runtime.self_upgrade_io;
    _ = runtime.lifecycle;
    _ = runtime.pool;
    _ = runtime.leases;
    _ = runtime.platform_ops;
    _ = interface.args;
    _ = interface.cli;
    _ = @import("interface/cli_holdout.zig");
    _ = interface.http_server;
    _ = interface.mcp;
    _ = @import("sim_test.zig");
}
