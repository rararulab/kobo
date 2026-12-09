const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Vendored SQLite amalgamation (vendor/sqlite, 3.54.1): the ledger store. Zig ships libc for
    // every target, so the static x86_64-linux cross-compile keeps working.
    const sqlite_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/sqlite/sqlite3.h"),
        .target = target,
        .optimize = optimize,
    });
    // Vendored pg.zig (vendor/pg.zig + buffer.zig + metrics.zig, versions in vendor/PG_VERSIONS):
    // pure-Zig Postgres client for the multi-host store. Built without TLS (in-cluster traffic),
    // so no system OpenSSL and the cross-compile stays static.
    const pg_opts = b.addOptions();
    pg_opts.addOption(bool, "openssl", false);
    pg_opts.addOption(bool, "column_names", false);
    const buffer_mod = b.createModule(.{ .root_source_file = b.path("vendor/buffer.zig/src/buffer.zig"), .target = target, .optimize = optimize });
    const metrics_mod = b.createModule(.{ .root_source_file = b.path("vendor/metrics.zig/src/metrics.zig"), .target = target, .optimize = optimize });
    const pg_mod = b.createModule(.{
        .root_source_file = b.path("vendor/pg.zig/src/pg.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "buffer", .module = buffer_mod },
            .{ .name = "metrics", .module = metrics_mod },
            .{ .name = "openssl", .module = b.createModule(.{ .root_source_file = b.path("vendor/pg.zig/src/openssl_stub.zig") }) },
        },
    });
    pg_mod.addOptions("config", pg_opts);
    // Vendored zig-clap (vendor/zig-clap, pinned in its VERSION): CLI argument parsing.
    const clap_mod = b.createModule(.{ .root_source_file = b.path("vendor/zig-clap/clap.zig"), .target = target, .optimize = optimize });
    // `zig build test -Dpg-test-url=postgres://...` also runs the store against a live Postgres
    // (src/runtime/store/pg_test.zig); empty skips it.
    const test_opts = b.addOptions();
    test_opts.addOption([]const u8, "pg_url", b.option([]const u8, "pg-test-url", "Postgres URL for store tests") orelse "");

    // `kobo version`: the semver in build.zig.zon (bumped by release-please) and the commit.
    const info_opts = b.addOptions();
    info_opts.addOption([]const u8, "version", @import("build.zig.zon").version);
    info_opts.addOption([]const u8, "git_sha", b.option([]const u8, "git-sha", "Commit embedded in `kobo version`") orelse "dev");

    const mod = b.addModule("factory", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sqlite_c", .module = sqlite_c.createModule() },
            .{ .name = "pg", .module = pg_mod },
            .{ .name = "clap", .module = clap_mod },
            .{ .name = "test_config", .module = test_opts.createModule() },
            .{ .name = "build_info", .module = info_opts.createModule() },
        },
    });
    mod.addIncludePath(b.path("vendor/sqlite"));
    mod.addCSourceFile(.{
        .file = b.path("vendor/sqlite/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0", "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_DEFAULT_FOREIGN_KEYS=1" },
    });

    const exe_root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "factory", .module = mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "kobo",
        .root_module = exe_root,
    });
    b.installArtifact(exe);

    // Compatibility alias binary so scripts invoking `./zig-out/bin/factory` continue working seamlessly.
    const factory_alias = b.addExecutable(.{
        .name = "factory",
        .root_module = exe_root,
    });
    b.installArtifact(factory_alias);

    const lint_exe = b.addExecutable(.{
        .name = "arch-lint",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/lint.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(lint_exe);

    const run_step = b.step("run", "Run the Meta-Factory CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    run_step.dependOn(&run_cmd.step);

    const bootstrap_step = b.step("bootstrap", "Run a full end-to-end self-bootstrap verification");
    const bootstrap_cmd = b.addRunArtifact(exe);
    bootstrap_cmd.step.dependOn(b.getInstallStep());
    bootstrap_cmd.addArg("bootstrap");
    bootstrap_step.dependOn(&bootstrap_cmd.step);

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const lint_tests = b.addTest(.{ .root_module = lint_exe.root_module });
    const run_lint_tests = b.addRunArtifact(lint_tests);

    const test_step = b.step("test", "Run all unit and integration tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_lint_tests.step);

    const fmt_cmd = b.addSystemCommand(&.{ "zig", "fmt", "--check", "build.zig", "src/" });
    const run_lint = b.addRunArtifact(lint_exe);
    const style_cmd = b.addSystemCommand(&.{ "sh", "tools/check_zig_style.sh" });

    const check_step = b.step("check", "Enforce zig fmt, AST architectural lint, TigerStyle rules, and all tests");
    check_step.dependOn(&fmt_cmd.step);
    check_step.dependOn(&run_lint.step);
    check_step.dependOn(&style_cmd.step);
    check_step.dependOn(test_step);
}
