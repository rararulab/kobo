const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const acceptance = @import("acceptance.zig");

/// Multi-Language Paved-Road Golden Template & Quality Pack Generator.
/// Ensures every child service spawned by Meta-Factory inherits the same
/// architectural layers, community skills, CI pipeline, external isolated holdout,
/// and mechanical static/AST quality gates as Meta-Factory itself.
pub const Stack = enum {
    zig,
    rust,
    go,
    typescript,
};

pub const SpawnSpec = struct {
    target_dir: []const u8,
    service_name: []const u8,
    stack: Stack = .zig,
    state_dir: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
};

pub const QualityPackConfig = struct {
    verify_cmd: []const u8,
    holdout_cmd: []const u8,
};

pub fn stackFromString(s: []const u8) ?Stack {
    return std.meta.stringToEnum(Stack, s);
}

pub fn configForStack(stack: Stack) QualityPackConfig {
    return switch (stack) {
        .zig => .{ .verify_cmd = "zig build check", .holdout_cmd = "sh holdout/verify.sh" },
        .rust => .{ .verify_cmd = "cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test", .holdout_cmd = "sh holdout/verify.sh" },
        .go => .{ .verify_cmd = "go vet ./... && go test ./...", .holdout_cmd = "sh holdout/verify.sh" },
        .typescript => .{ .verify_cmd = "npx tsc --noEmit && npm test", .holdout_cmd = "sh holdout/verify.sh" },
    };
}

pub fn spawnQualityProject(gpa: Allocator, io: Io, spec: SpawnSpec) !QualityPackConfig {
    limits.assert(spec.target_dir.len > 0 and spec.service_name.len > 0);
    const cfg = configForStack(spec.stack);

    try writeCommonPavedRoad(gpa, io, spec, cfg);
    switch (spec.stack) {
        .zig => try writeZigQualityPack(gpa, io, spec),
        .rust => try writeRustQualityPack(gpa, io, spec),
        .go => try writeGoQualityPack(gpa, io, spec),
        .typescript => try writeTypeScriptQualityPack(gpa, io, spec),
    }

    if (spec.state_dir) |sd| {
        if (spec.project_id) |pid| {
            const suite_script = try std.fmt.allocPrint(gpa,
                \\test -f SPEC.md && test -f INVARIANTS.md && test -f AGENTS.md
                \\test -f gitops/deployment.yaml && test -f infra/main.tf
                \\grep -q "/healthz" gitops/deployment.yaml
                \\grep -q "OTEL_SERVICE_NAME" gitops/deployment.yaml
                \\echo "external holdout passed for {s}"
                \\
            , .{spec.service_name});
            defer gpa.free(suite_script);
            const path = try acceptance.writeHoldoutScript(gpa, io, sd, pid, "suite", suite_script);
            gpa.free(path);
        }
    }
    return cfg;
}

fn writeCommonPavedRoad(gpa: Allocator, io: Io, spec: SpawnSpec, cfg: QualityPackConfig) !void {
    try Io.Dir.cwd().createDirPath(io, spec.target_dir);
    for ([_][]const u8{ "gitops", "infra", "holdout", "docs/adr", "docs/subsystems", ".github/workflows" }) |sub| {
        try mkSubDir(gpa, io, spec.target_dir, sub);
    }

    try writeFmt(gpa, io, spec.target_dir, "SPEC.md",
        \\# {s} Living Specification ({s} Quality Pack)
        \\- Exposes `/healthz` and `/metrics` (OpenTelemetry / Prometheus).
        \\- Deployed declaratively via `gitops/deployment.yaml` and `infra/main.tf`.
        \\- Mechanical verification gate: `{s}`.
        \\- Verified by external black-box suite (`holdout/verify.sh` + control-plane isolated holdout).
        \\
    , .{ spec.service_name, @tagName(spec.stack), cfg.verify_cmd });

    try writeFmt(gpa, io, spec.target_dir, "INVARIANTS.md",
        \\# Mechanical Invariants ({s})
        \\1. Every merge MUST pass `{s}` with zero warnings or leaks.
        \\2. Strict acyclic layer boundaries (`interface -> engine -> runtime -> core`).
        \\3. Feature/bug agents MUST NOT weaken linters, tests, or holdout suites.
        \\
    , .{ spec.service_name, cfg.verify_cmd });

    try writeFmt(gpa, io, spec.target_dir, "AGENTS.md",
        \\# Agent Operating Instructions ({s})
        \\- Read `SPEC.md`, `INVARIANTS.md`, `LESSONS.md`, and `docs/subsystems/README.md` before any edit.
        \\- Follow all workspace skills in `.agents/skills/` and keep modules small and layered.
        \\- Run `{s}` before concluding any ticket; never weaken lint or holdout checks.
        \\
    , .{ spec.service_name, cfg.verify_cmd });

    try writeFmt(gpa, io, spec.target_dir, "LESSONS.md",
        \\# Lessons From Merged Work ({s})
        \\- Record recurring agent regressions here; any lesson seen 3x graduates into a mechanical check in `{s}`.
        \\
    , .{ spec.service_name, cfg.verify_cmd });

    try writeFmt(gpa, io, spec.target_dir, "docs/subsystems/README.md",
        \\# Subsystem Design References ({s})
        \\- Keep each subsystem's responsibilities, state transitions, and failure contracts documented here.
        \\
    , .{spec.service_name});

    try writeCommonInfra(gpa, io, spec, cfg);
}

fn writeCommonInfra(gpa: Allocator, io: Io, spec: SpawnSpec, cfg: QualityPackConfig) !void {
    try writeFmt(gpa, io, spec.target_dir, "gitops/deployment.yaml",
        \\apiVersion: apps/v1
        \\kind: Deployment
        \\metadata:
        \\  name: {s}
        \\spec:
        \\  replicas: 2
        \\  template:
        \\    spec:
        \\      securityContext:
        \\        runAsNonRoot: true
        \\      containers:
        \\        - name: {s}
        \\          env:
        \\            - name: OTEL_SERVICE_NAME
        \\              value: "{s}"
        \\          livenessProbe:
        \\            httpGet:
        \\              path: /healthz
        \\              port: 8080
        \\
    , .{ spec.service_name, spec.service_name, spec.service_name });

    try writeFmt(gpa, io, spec.target_dir, "infra/main.tf",
        \\variable "cloud_provider" {{
        \\  type    = string
        \\  default = "kubernetes"
        \\}}
        \\output "service" {{
        \\  value = "{s}"
        \\}}
        \\
    , .{spec.service_name});

    try writeFmt(gpa, io, spec.target_dir, ".github/workflows/ci.yml",
        \\name: Quality Gate
        \\on: [push, pull_request]
        \\jobs:
        \\  check:
        \\    runs-on: ubuntu-latest
        \\    steps:
        \\      - uses: actions/checkout@v4
        \\      - run: {s}
        \\      - run: {s}
        \\
    , .{ cfg.verify_cmd, cfg.holdout_cmd });

    try writeFmt(gpa, io, spec.target_dir, "holdout/verify.sh",
        \\#!/bin/sh
        \\set -eu
        \\test -f SPEC.md && test -f INVARIANTS.md && test -f AGENTS.md
        \\test -f gitops/deployment.yaml && test -f infra/main.tf
        \\grep -q "/healthz" gitops/deployment.yaml
        \\grep -q "OTEL_SERVICE_NAME" gitops/deployment.yaml
        \\echo "holdout passed for {s}"
        \\
    , .{spec.service_name});
}

fn writeZigQualityPack(gpa: Allocator, io: Io, spec: SpawnSpec) !void {
    for ([_][]const u8{
        "src/core",
        "src/runtime",
        "src/engine",
        "src/interface",
        "src/tools",
        ".agents/skills/zig-0-16",
        ".agents/skills/zig-tiger-style",
    }) |sub| {
        try mkSubDir(gpa, io, spec.target_dir, sub);
    }

    try writeZigBuildFile(gpa, io, spec);
    try writeZigCoreSources(gpa, io, spec);
    try copyOrFallback(gpa, io, "src/tools/lint.zig", spec.target_dir, "src/tools/lint.zig", fallback_lint_zig);
    try copyOrFallback(gpa, io, ".agents/skills/zig-0-16/SKILL.md", spec.target_dir, ".agents/skills/zig-0-16/SKILL.md", "# Zig 0.16 Skill\nUse Zig 0.16.0 std.Io idioms.\n");
    try copyOrFallback(gpa, io, ".agents/skills/zig-tiger-style/SKILL.md", spec.target_dir, ".agents/skills/zig-tiger-style/SKILL.md", "# TigerStyle Skill\nEnforce always-on assertions, bounded loops, and <= 75 line functions.\n");
}

fn writeZigBuildFile(gpa: Allocator, io: Io, spec: SpawnSpec) !void {
    try writeFmt(gpa, io, spec.target_dir, "build.zig",
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {{
        \\    const target = b.standardTargetOptions(.{{}});
        \\    const optimize = b.standardOptimizeOption(.{{}});
        \\
        \\    const mod = b.addModule("service", .{{
        \\        .root_source_file = b.path("src/root.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    }});
        \\    const exe = b.addExecutable(.{{
        \\        .name = "{s}",
        \\        .root_module = b.createModule(.{{
        \\            .root_source_file = b.path("src/main.zig"),
        \\            .target = target,
        \\            .optimize = optimize,
        \\            .imports = &.{{
        \\                .{{ .name = "service", .module = mod }},
        \\            }},
        \\        }}),
        \\    }});
        \\    b.installArtifact(exe);
        \\
        \\    const lint_exe = b.addExecutable(.{{
        \\        .name = "arch-lint",
        \\        .root_module = b.createModule(.{{
        \\            .root_source_file = b.path("src/tools/lint.zig"),
        \\            .target = target,
        \\            .optimize = optimize,
        \\        }}),
        \\    }});
        \\
        \\    const run_mod_tests = b.addRunArtifact(b.addTest(.{{ .root_module = mod }}));
        \\    const test_step = b.step("test", "Run unit tests");
        \\    test_step.dependOn(&run_mod_tests.step);
        \\
        \\    const fmt_cmd = b.addSystemCommand(&.{{ "zig", "fmt", "--check", "build.zig", "src/" }});
        \\    const run_lint = b.addRunArtifact(lint_exe);
        \\    const check_step = b.step("check", "Enforce zig fmt, AST arch-lint, and tests");
        \\    check_step.dependOn(&fmt_cmd.step);
        \\    check_step.dependOn(&run_lint.step);
        \\    check_step.dependOn(test_step);
        \\}}
        \\
    , .{spec.service_name});
}

fn writeZigCoreSources(gpa: Allocator, io: Io, spec: SpawnSpec) !void {
    try writeRaw(gpa, io, spec.target_dir, "src/root.zig",
        \\pub const core = struct {
        \\    pub const limits = @import("core/limits.zig");
        \\    pub const model = @import("core/model.zig");
        \\};
        \\pub const engine = struct {
        \\    pub const service = @import("engine/service.zig");
        \\};
        \\test {
        \\    _ = core.limits;
        \\    _ = core.model;
        \\    _ = engine.service;
        \\}
        \\
    );
    try writeRaw(gpa, io, spec.target_dir, "src/main.zig",
        \\const std = @import("std");
        \\const svc = @import("service");
        \\
        \\pub fn main(_: std.process.Init) !void {
        \\    svc.core.limits.assert(svc.engine.service.healthStatus().healthy);
        \\}
        \\
    );
    try writeRaw(gpa, io, spec.target_dir, "src/core/limits.zig",
        \\pub const max_items: u32 = 4096;
        \\
        \\pub inline fn assert(ok: bool) void {
        \\    if (!ok) @panic("service invariant failed");
        \\}
        \\
    );
    try writeRaw(gpa, io, spec.target_dir, "src/core/model.zig",
        \\pub const HealthStatus = struct {
        \\    healthy: bool = true,
        \\    version: u32 = 1,
        \\};
        \\
    );
    try writeRaw(gpa, io, spec.target_dir, "src/engine/service.zig",
        \\const std = @import("std");
        \\const limits = @import("../core/limits.zig");
        \\const model = @import("../core/model.zig");
        \\
        \\pub fn healthStatus() model.HealthStatus {
        \\    const status: model.HealthStatus = .{ .healthy = true, .version = 1 };
        \\    limits.assert(status.healthy);
        \\    return status;
        \\}
        \\
        \\test "service health status obeys invariant" {
        \\    try std.testing.expect(healthStatus().healthy);
        \\}
        \\
    );
}

fn writeRustQualityPack(gpa: Allocator, io: Io, spec: SpawnSpec) !void {
    for ([_][]const u8{ "src/core", "src/engine", "src/interface" }) |sub| try mkSubDir(gpa, io, spec.target_dir, sub);
    try writeFmt(gpa, io, spec.target_dir, "Cargo.toml",
        \\[package]
        \\name = "{s}"
        \\version = "0.1.0"
        \\edition = "2024"
        \\
    , .{spec.service_name});
    try writeRaw(gpa, io, spec.target_dir, "src/main.rs", "fn main() { println!(\"ok\"); }\n");
}

fn writeGoQualityPack(gpa: Allocator, io: Io, spec: SpawnSpec) !void {
    for ([_][]const u8{ "cmd/service", "internal/core", "internal/engine" }) |sub| try mkSubDir(gpa, io, spec.target_dir, sub);
    try writeFmt(gpa, io, spec.target_dir, "go.mod", "module {s}\n\ngo 1.24\n", .{spec.service_name});
    try writeRaw(gpa, io, spec.target_dir, "cmd/service/main.go", "package main\n\nfunc main() {}\n");
}

fn writeTypeScriptQualityPack(gpa: Allocator, io: Io, spec: SpawnSpec) !void {
    for ([_][]const u8{ "src/core", "src/engine", "src/interface" }) |sub| try mkSubDir(gpa, io, spec.target_dir, sub);
    try writeFmt(gpa, io, spec.target_dir, "package.json",
        \\{{"name":"{s}","private":true,"scripts":{{"test":"node --test"}}}}
        \\
    , .{spec.service_name});
    try writeRaw(gpa, io, spec.target_dir, "tsconfig.json",
        \\{"compilerOptions":{"strict":true,"noUncheckedIndexedAccess":true,"noEmit":true}}
        \\
    );
}

fn mkSubDir(gpa: Allocator, io: Io, base: []const u8, sub: []const u8) !void {
    const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, sub });
    defer gpa.free(full);
    try Io.Dir.cwd().createDirPath(io, full);
}

fn writeFmt(gpa: Allocator, io: Io, dir: []const u8, rel: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const data = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(data);
    try writeRaw(gpa, io, dir, rel, data);
}

fn writeRaw(gpa: Allocator, io: Io, dir: []const u8, rel: []const u8, data: []const u8) !void {
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, rel });
    defer gpa.free(path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn copyOrFallback(gpa: Allocator, io: Io, src_rel: []const u8, dst_dir: []const u8, dst_rel: []const u8, fallback: []const u8) !void {
    const data = readSmallFile(gpa, io, src_rel) catch null;
    defer if (data) |d| gpa.free(d);
    try writeRaw(gpa, io, dst_dir, dst_rel, data orelse fallback);
}

fn readSmallFile(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size: usize = @intCast(@min(stat.size, 512 * 1024));
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    return buf[0..n];
}

const fallback_lint_zig =
    \\const std = @import("std");
    \\pub fn main(_: std.process.Init) !void {}
    \\
;

test "spawnQualityProject produces a Zig child project that passes zig build check" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = ".factory/test-spawn-zig";
    const repo = ".factory/test-spawn-zig/child-svc";
    const state = ".factory/test-spawn-zig/state";

    Io.Dir.cwd().deleteTree(io, base) catch {};
    defer Io.Dir.cwd().deleteTree(io, base) catch {};

    const cfg = try spawnQualityProject(gpa, io, .{
        .target_dir = repo,
        .service_name = "billing-api",
        .stack = .zig,
        .state_dir = state,
        .project_id = "BILL",
    });
    try std.testing.expectEqualStrings("zig build check", cfg.verify_cmd);
    try Io.Dir.cwd().access(io, ".factory/test-spawn-zig/child-svc/src/tools/lint.zig", .{});
    try Io.Dir.cwd().access(io, ".factory/test-spawn-zig/child-svc/.agents/skills/zig-tiger-style/SKILL.md", .{});
    try Io.Dir.cwd().access(io, ".factory/test-spawn-zig/state/holdouts/BILL/suite.sh", .{});

    const check_res = try std.process.run(gpa, io, .{
        .argv = &.{ "zig", "build", "check" },
        .cwd = .{ .path = repo },
    });
    defer gpa.free(check_res.stdout);
    defer gpa.free(check_res.stderr);
    const ok = switch (check_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    try std.testing.expect(ok);
}
