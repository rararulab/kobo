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
pub const max_http_body_bytes: u32 = 256 * 1024;
pub const max_mcp_line_bytes: u32 = 64 * 1024;
pub const max_subprocess_output_bytes: u32 = 2 * 1024 * 1024;
pub const max_telemetry_runs: u32 = 25;
pub const max_telemetry_run_scan: u32 = 512;
pub const max_telemetry_run_output_bytes: u32 = 4096;
pub const max_telemetry_run_file_bytes: u32 = 4 * 1024 * 1024;
pub const default_healthz_timeout_secs: u32 = 10;
pub const max_healthz_timeout_secs: u32 = 60;
pub const default_healthz_poll_ms: u32 = 250;
pub const max_healthz_probes: u32 = 256;
pub const max_budget_cents: u64 = 100_000_000; // $1,000,000 hard sanity ceiling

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
    if (max_telemetry_runs == 0 or max_telemetry_runs > max_telemetry_run_scan) {
        @compileError("max_telemetry_runs out of safe range");
    }
    if (max_telemetry_run_output_bytes == 0 or max_telemetry_run_output_bytes > max_telemetry_run_file_bytes) {
        @compileError("max_telemetry_run_output_bytes out of safe range");
    }
    if (default_healthz_timeout_secs == 0 or
        default_healthz_timeout_secs > max_healthz_timeout_secs)
    {
        @compileError("default_healthz_timeout_secs out of safe range");
    }
    if (default_healthz_poll_ms == 0 or max_healthz_probes == 0) {
        @compileError("healthz probe limits must be positive");
    }
    if (max_healthz_probes < (max_healthz_timeout_secs * 1000) / default_healthz_poll_ms) {
        @compileError("max_healthz_probes too small for max_healthz_timeout_secs");
    }
}

test "limits comptime bounds and always-on assert" {
    assert(max_workers >= 1 and max_workers <= 64);
    assert(max_tickets > max_projects);
    assertFmt(max_budget_cents > 0, "budget ceiling must be positive: {d}", .{max_budget_cents});
}
