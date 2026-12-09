const std = @import("std");

/// Centralized hard bounds and always-on assertions (matklad / TigerStyle).
/// Every loop, queue, buffer, and concurrency limit in Meta-Factory MUST reference
/// an explicit upper bound from this module.
pub const max_projects: u32 = 256;
pub const max_tickets: u32 = 16_384;
pub const max_workers: u32 = 16;
pub const max_steps_per_ticket: u32 = 64;
pub const max_verify_retries: u32 = 8;
pub const max_research_rounds: u32 = 8;
pub const max_routing_members: u32 = 32;
pub const max_ticket_deps: u32 = 8;
pub const max_http_body_bytes: u32 = 256 * 1024;
pub const max_console_asset_bytes: u32 = 8 * 1024 * 1024;
pub const max_mcp_line_bytes: u32 = 64 * 1024;
pub const max_subprocess_output_bytes: u32 = 2 * 1024 * 1024;
pub const max_subprocess_seconds: i64 = 45 * 60; // agent/verify/release wall-clock ceiling
pub const max_telemetry_runs: u32 = 25;
pub const max_telemetry_active_runs: u32 = 16;
pub const max_telemetry_run_output_bytes: u32 = 4096;
pub const max_run_log_tail_bytes: u32 = 16 * 1024; // per stream, stored in the `runs` table
pub const max_agent_login_output_bytes: u32 = 64 * 1024; // what an agent CLI prints while signing in
pub const max_run_steps: u32 = 4000; // readable steps kept per agent run (`run_steps` table)
pub const max_run_step_bytes: u32 = 16 * 1024; // one step's text, when the agent speaks
pub const max_run_tool_bytes: u32 = 2 * 1024; // one tool call's argument or output
pub const max_run_steps_page: u32 = 500; // `GET /api/v1/runs/steps`
pub const max_agent_stream_line_bytes: u32 = 16 * 1024 * 1024; // one `stream-json` line (a tool may return images)
pub const run_log_retention_s: i64 = 30 * 24 * 3600; // `runs` rows older than this are pruned
pub const run_log_prune_every: u32 = 50; // prune on ~1 in N finishes (by run id hash)
pub const events_retention_s: i64 = 90 * 24 * 3600; // `events` rows older than this are swept
pub const usage_retention_s: i64 = 180 * 24 * 3600; // `usage` rows (spend reads at most 90 days)
pub const audits_retention_s: i64 = 90 * 24 * 3600; // nightly `audits` reports
pub const retention_sweep_interval_s: i64 = 24 * 3600; // the coordinator sweeps at most once a day
pub const stuck_ticket_after_s: i64 = 6 * 3600; // non-terminal and untouched this long: `/metrics` stuck
pub const max_holdouts_per_project: u32 = 4096;
pub const max_holdout_script_bytes: u32 = 256 * 1024;
pub const max_budget_cents: u64 = 100_000_000; // $1,000,000 hard sanity ceiling
pub const max_promote_days: u32 = 365; // paper soak before a live promotion gate
pub const max_project_description_bytes: u32 = 300; // one line, about 100 Chinese characters
pub const max_intake_count_rows: u32 = 16_384; // newest planner requests one telemetry snapshot counts
pub const max_project_intake_jobs: u32 = 2048; // newest planner requests `GET /api/v1/intake` lists
pub const max_intake_title_chars: u32 = 300; // of each listed request's text
pub const max_spend_scan_rows: u32 = 200_000; // usage rows one `GET /api/v1/spend` may read

/// Always-on assertion (never stripped in ReleaseSafe / ReleaseFast).
/// Following TigerStyle: invariant violations crash immediately and loudly
/// rather than silently corrupting ledger or production state.
pub inline fn assert(ok: bool) void {
    if (!ok) {
        @branchHint(.cold);
        @panic("meta-factory invariant assertion failed");
    }
}

/// Always-on assertion with explicit diagnostic context.
pub inline fn assertFmt(ok: bool, comptime fmt: []const u8, args: anytype) void {
    if (!ok) {
        @branchHint(.cold);
        std.debug.panic("meta-factory invariant failed: " ++ fmt, args);
    }
}

comptime {
    if (max_workers == 0 or max_workers > 64) @compileError("max_workers out of safe range");
    if (max_steps_per_ticket == 0) @compileError("max_steps_per_ticket must be positive");
    if (max_http_body_bytes < 1024) @compileError("max_http_body_bytes too small");
    if (max_telemetry_runs == 0 or max_telemetry_active_runs == 0) @compileError("telemetry run limits must be positive");
    if (max_telemetry_run_output_bytes == 0 or max_telemetry_run_output_bytes > max_run_log_tail_bytes) {
        @compileError("max_telemetry_run_output_bytes out of safe range");
    }
    // Spend reports read up to 90 days of usage; the nightly audit reads the last week of events.
    if (usage_retention_s < 90 * 24 * 3600 or events_retention_s < 7 * 24 * 3600) @compileError("retention shorter than its readers' windows");
    if (retention_sweep_interval_s <= 0 or audits_retention_s <= 0) @compileError("retention bounds must be positive");
}

test "limits comptime bounds and always-on assert" {
    assert(max_workers >= 1 and max_workers <= 64);
    assert(max_tickets > max_projects);
    assertFmt(max_budget_cents > 0, "budget ceiling must be positive: {d}", .{max_budget_cents});
}
