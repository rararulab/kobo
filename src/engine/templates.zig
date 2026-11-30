const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");

/// 100% Sans-I/O Multi-Language Paved-Road Golden Template & Quality Pack Generator.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO disk writes.
/// Produces pure in-memory `GeneratedFile` manifests that `src/runtime/driver.zig` materializes to disk.
pub const Stack = enum {
    zig,
    rust,
    go,
    typescript,
};

pub const SpawnSpec = struct {
    service_name: []const u8,
    stack: Stack = .zig,
};

pub const HostAssets = struct {
    lint_zig: ?[]const u8 = null,
    zig_0_16_skill: ?[]const u8 = null,
    tiger_style_skill: ?[]const u8 = null,
};

pub const QualityPackConfig = struct {
    verify_cmd: []const u8,
    holdout_cmd: []const u8,
};

pub const GeneratedFile = struct {
    rel_path: []u8,
    content: []u8,
};

pub const ProjectBlueprint = struct {
    config: QualityPackConfig,
    files: std.ArrayList(GeneratedFile),
    external_holdout_suite: []u8,

    pub fn deinit(self: *ProjectBlueprint, gpa: Allocator) void {
        for (self.files.items) |f| {
            gpa.free(f.rel_path);
            gpa.free(f.content);
        }
        self.files.deinit(gpa);
        gpa.free(self.external_holdout_suite);
    }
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

pub fn generateProjectBlueprint(gpa: Allocator, spec: SpawnSpec, assets: HostAssets) !ProjectBlueprint {
    limits.assert(spec.service_name.len > 0);
    const cfg = configForStack(spec.stack);
    var files: std.ArrayList(GeneratedFile) = .empty;
    errdefer {
        for (files.items) |f| {
            gpa.free(f.rel_path);
            gpa.free(f.content);
        }
        files.deinit(gpa);
    }

    try appendCommonDocs(gpa, &files, spec, cfg);
    try appendCommonInfra(gpa, &files, spec, cfg);
    switch (spec.stack) {
        .zig => try appendZigFiles(gpa, &files, spec, assets),
        .rust => try appendRustFiles(gpa, &files, spec),
        .go => try appendGoFiles(gpa, &files, spec),
        .typescript => try appendTsFiles(gpa, &files, spec),
    }

    const suite = try std.fmt.allocPrint(gpa,
        \\test -f SPEC.md && test -f INVARIANTS.md && test -f AGENTS.md
        \\test -f gitops/deployment.yaml && test -f infra/main.tf
        \\grep -q "/healthz" gitops/deployment.yaml
        \\grep -q "OTEL_SERVICE_NAME" gitops/deployment.yaml
        \\echo "external holdout passed for {s}"
        \\
    , .{spec.service_name});

    return .{ .config = cfg, .files = files, .external_holdout_suite = suite };
}

fn addFmt(gpa: Allocator, files: *std.ArrayList(GeneratedFile), rel: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const p = try gpa.dupe(u8, rel);
    errdefer gpa.free(p);
    const c = try std.fmt.allocPrint(gpa, fmt, args);
    errdefer gpa.free(c);
    try files.append(gpa, .{ .rel_path = p, .content = c });
}

fn addRaw(gpa: Allocator, files: *std.ArrayList(GeneratedFile), rel: []const u8, data: []const u8) !void {
    const p = try gpa.dupe(u8, rel);
    errdefer gpa.free(p);
    const c = try gpa.dupe(u8, data);
    errdefer gpa.free(c);
    try files.append(gpa, .{ .rel_path = p, .content = c });
}

fn appendCommonDocs(gpa: Allocator, files: *std.ArrayList(GeneratedFile), spec: SpawnSpec, cfg: QualityPackConfig) !void {
    try addFmt(gpa, files, "SPEC.md",
        \\# {s} Living Specification ({s} Quality Pack)
        \\- Exposes `/healthz` and `/metrics` (OpenTelemetry / Prometheus).
        \\- Deployed declaratively via `gitops/deployment.yaml` and `infra/main.tf`.
        \\- Mechanical verification gate: `{s}`.
        \\
    , .{ spec.service_name, @tagName(spec.stack), cfg.verify_cmd });

    try addFmt(gpa, files, "INVARIANTS.md",
        \\# Mechanical Invariants ({s})
        \\1. Every merge MUST pass `{s}` with zero warnings or leaks.
        \\2. Strict Sans-I/O boundaries (`interface -> runtime -> engine -> core`).
        \\3. Feature/bug agents MUST NOT weaken linters, tests, or holdout suites.
        \\
    , .{ spec.service_name, cfg.verify_cmd });

    try addFmt(gpa, files, "AGENTS.md",
        \\# Agent Operating Instructions ({s})
        \\- Read `SPEC.md`, `INVARIANTS.md`, `LESSONS.md`, and `docs/subsystems/README.md` before any edit.
        \\- Run `{s}` before concluding any ticket; never weaken lint or holdout checks.
        \\
    , .{ spec.service_name, cfg.verify_cmd });

    try addFmt(gpa, files, "LESSONS.md", "# Lessons From Merged Work ({s})\n- Record recurring agent regressions here; any lesson seen 3x graduates into `{s}`.\n", .{ spec.service_name, cfg.verify_cmd });
    try addFmt(gpa, files, "docs/subsystems/README.md", "# Subsystem Design References ({s})\n- Keep each subsystem's responsibilities, state transitions, and contracts documented here.\n", .{spec.service_name});
}

fn appendCommonInfra(gpa: Allocator, files: *std.ArrayList(GeneratedFile), spec: SpawnSpec, cfg: QualityPackConfig) !void {
    try addFmt(gpa, files, "gitops/deployment.yaml",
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

    try addFmt(gpa, files, "infra/main.tf",
        \\variable "cloud_provider" {{
        \\  type    = string
        \\  default = "kubernetes"
        \\}}
        \\output "service" {{
        \\  value = "{s}"
        \\}}
        \\
    , .{spec.service_name});

    try addFmt(gpa, files, ".github/workflows/ci.yml",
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

    try addFmt(gpa, files, "holdout/verify.sh",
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

fn appendZigFiles(gpa: Allocator, files: *std.ArrayList(GeneratedFile), spec: SpawnSpec, assets: HostAssets) !void {
    try appendZigBuildFile(gpa, files, spec);
    try appendZigSources(gpa, files, assets);
}

fn appendZigBuildFile(gpa: Allocator, files: *std.ArrayList(GeneratedFile), spec: SpawnSpec) !void {
    try addFmt(gpa, files, "build.zig",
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

fn appendZigSources(gpa: Allocator, files: *std.ArrayList(GeneratedFile), assets: HostAssets) !void {
    try addRaw(gpa, files, "src/root.zig",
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
    try addRaw(gpa, files, "src/main.zig",
        \\const std = @import("std");
        \\const svc = @import("service");
        \\
        \\pub fn main(_: std.process.Init) !void {
        \\    svc.core.limits.assert(svc.engine.service.healthStatus().healthy);
        \\}
        \\
    );
    try addRaw(gpa, files, "src/core/limits.zig", "pub const max_items: u32 = 4096;\n\npub inline fn assert(ok: bool) void {\n    if (!ok) @panic(\"service invariant failed\");\n}\n");
    try addRaw(gpa, files, "src/core/model.zig", "pub const HealthStatus = struct {\n    healthy: bool = true,\n    version: u32 = 1,\n};\n");
    try addRaw(gpa, files, "src/engine/service.zig",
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
    try addRaw(gpa, files, "src/tools/lint.zig", assets.lint_zig orelse "const std = @import(\"std\");\npub fn main(_: std.process.Init) !void {}\n");
    try addRaw(gpa, files, ".agents/skills/zig-0-16/SKILL.md", assets.zig_0_16_skill orelse "# Zig 0.16 Skill\nUse Zig 0.16.0 std.Io idioms.\n");
    try addRaw(gpa, files, ".agents/skills/zig-tiger-style/SKILL.md", assets.tiger_style_skill orelse "# TigerStyle Skill\nEnforce Sans-I/O, assertions, bounded loops, and <= 75 line functions.\n");
}

fn appendRustFiles(gpa: Allocator, files: *std.ArrayList(GeneratedFile), spec: SpawnSpec) !void {
    try addFmt(gpa, files, "Cargo.toml", "[package]\nname = \"{s}\"\nversion = \"0.1.0\"\nedition = \"2024\"\n", .{spec.service_name});
    try addRaw(gpa, files, "src/main.rs", "fn main() { println!(\"ok\"); }\n");
}

fn appendGoFiles(gpa: Allocator, files: *std.ArrayList(GeneratedFile), spec: SpawnSpec) !void {
    try addFmt(gpa, files, "go.mod", "module {s}\n\ngo 1.24\n", .{spec.service_name});
    try addRaw(gpa, files, "cmd/service/main.go", "package main\n\nfunc main() {}\n");
}

fn appendTsFiles(gpa: Allocator, files: *std.ArrayList(GeneratedFile), spec: SpawnSpec) !void {
    try addFmt(gpa, files, "package.json", "{{\"name\":\"{s}\",\"private\":true,\"scripts\":{{\"test\":\"node --test\"}}}}\n", .{spec.service_name});
    try addRaw(gpa, files, "tsconfig.json", "{\"compilerOptions\":{\"strict\":true,\"noUncheckedIndexedAccess\":true,\"noEmit\":true}}\n");
}

test "Sans-I/O template generator builds pure virtual Quality Pack manifest without disk I/O" {
    const gpa = std.testing.allocator;
    var bp = try generateProjectBlueprint(gpa, .{ .service_name = "billing-api", .stack = .zig }, .{});
    defer bp.deinit(gpa);
    try std.testing.expectEqualStrings("zig build check", bp.config.verify_cmd);
    try std.testing.expect(bp.files.items.len >= 15);
}
