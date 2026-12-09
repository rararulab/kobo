const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const runner = @import("../runner.zig");
const RunLog = @import("../store/run_log.zig").RunLog;

/// Imperative SSH Remote Machine Control Plane (`kobo remote status|bootstrap|exec`).
/// Allows a local Kobo controller to inspect, bootstrap, and dispatch work onto remote
/// dev machines (e.g. `local-rara`) using login shells so Homebrew / ~/.local/bin are on PATH.
pub const RemoteHostStatus = struct {
    host: []u8,
    reachable: bool = false,
    hostname: []u8,
    arch: []u8,
    zig_version: []u8,
    gh_authed: bool = false,
    codex_available: bool = false,
    agy_available: bool = false,
    claude_available: bool = false,
    docker_available: bool = false,
    raw_output: []u8,

    pub fn deinit(self: *RemoteHostStatus, gpa: Allocator) void {
        gpa.free(self.host);
        gpa.free(self.hostname);
        gpa.free(self.arch);
        gpa.free(self.zig_version);
        gpa.free(self.raw_output);
    }
};

const probe_script =
    \\zsh -lc 'export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin:$PATH"; if [ -z "${GH_TOKEN:-}" ] && [ -f "$HOME/.zshrc" ]; then eval "$(grep -E "^[[:space:]]*export[[:space:]]+(GH_TOKEN|GITHUB_TOKEN)=" "$HOME/.zshrc" 2>/dev/null || true)"; fi; echo "HOST=$(hostname)"; echo "ARCH=$(uname -m)"; echo "ZIG=$(zig version 2>/dev/null || echo missing)"; for b in codex agy claude docker; do if command -v "$b" >/dev/null 2>&1; then echo "BIN_${b}=yes"; else echo "BIN_${b}=no"; fi; done; if gh auth status >/dev/null 2>&1; then echo "GH_AUTH=yes"; else echo "GH_AUTH=no"; fi'
;

pub fn probeHost(gpa: Allocator, io: Io, host: []const u8) !RemoteHostStatus {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host, probe_script },
    }) catch {
        return parseProbeOutput(gpa, host, false, "");
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    return parseProbeOutput(gpa, host, ok, res.stdout);
}

pub fn parseProbeOutput(gpa: Allocator, host: []const u8, reachable: bool, stdout: []const u8) !RemoteHostStatus {
    var hostname: []const u8 = "";
    var arch: []const u8 = "";
    var zig_ver: []const u8 = "missing";
    var gh_authed = false;
    var codex_ok = false;
    var agy_ok = false;
    var claude_ok = false;
    var docker_ok = false;

    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (std.mem.startsWith(u8, line, "HOST=")) hostname = line["HOST=".len..];
        if (std.mem.startsWith(u8, line, "ARCH=")) arch = line["ARCH=".len..];
        if (std.mem.startsWith(u8, line, "ZIG=")) zig_ver = line["ZIG=".len..];
        if (std.mem.eql(u8, line, "GH_AUTH=yes")) gh_authed = true;
        if (std.mem.eql(u8, line, "BIN_codex=yes")) codex_ok = true;
        if (std.mem.eql(u8, line, "BIN_agy=yes")) agy_ok = true;
        if (std.mem.eql(u8, line, "BIN_claude=yes")) claude_ok = true;
        if (std.mem.eql(u8, line, "BIN_docker=yes")) docker_ok = true;
    }
    return .{
        .host = try gpa.dupe(u8, host),
        .reachable = reachable,
        .hostname = try gpa.dupe(u8, hostname),
        .arch = try gpa.dupe(u8, arch),
        .zig_version = try gpa.dupe(u8, zig_ver),
        .gh_authed = gh_authed,
        .codex_available = codex_ok,
        .agy_available = agy_ok,
        .claude_available = claude_ok,
        .docker_available = docker_ok,
        .raw_output = try gpa.dupe(u8, stdout),
    };
}

pub fn buildLoginShellCmd(gpa: Allocator, remote_dir: ?[]const u8, cmd: []const u8) ![]u8 {
    const path_prefix = "export PATH=\"/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin:$PATH\"; ";
    const inner = if (remote_dir) |dir|
        if (dir.len > 0) try std.fmt.allocPrint(gpa, "{s}cd {s} && {s}", .{ path_prefix, dir, cmd }) else try std.fmt.allocPrint(gpa, "{s}{s}", .{ path_prefix, cmd })
    else
        try std.fmt.allocPrint(gpa, "{s}{s}", .{ path_prefix, cmd });
    defer gpa.free(inner);

    const quoted = try shellSingleQuote(gpa, inner);
    defer gpa.free(quoted);
    return std.fmt.allocPrint(gpa, "zsh -lc {s}", .{quoted});
}

pub fn shellSingleQuote(gpa: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(gpa, "'\"'\"'");
        } else {
            try out.append(gpa, ch);
        }
    }
    try out.append(gpa, '\'');
    return out.toOwnedSlice(gpa);
}

pub fn execRemote(
    gpa: Allocator,
    io: Io,
    host: []const u8,
    remote_dir: ?[]const u8,
    cmd: []const u8,
    log: *RunLog,
    run_id: []const u8,
) !runner.RunOutcome {
    const remote_cmd = try buildLoginShellCmd(gpa, remote_dir, cmd);
    defer gpa.free(remote_cmd);
    return runner.runArgv(
        gpa,
        io,
        &.{ "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, remote_cmd },
        ".",
        log,
        run_id,
        cmd,
        &.{},
    );
}

pub fn bootstrapRemote(
    gpa: Allocator,
    io: Io,
    host: []const u8,
    repo_url: []const u8,
    remote_dir: []const u8,
    log: *RunLog,
) !runner.RunOutcome {
    const script = try std.fmt.allocPrint(
        gpa,
        "set -eu; mkdir -p \"$(dirname {s})\"; if [ -d {s}/.git ]; then cd {s} && git fetch origin && git pull --ff-only origin main; else git clone {s} {s} && cd {s}; fi; zig build && zig build check",
        .{ remote_dir, remote_dir, remote_dir, repo_url, remote_dir, remote_dir },
    );
    defer gpa.free(script);
    return execRemote(gpa, io, host, null, script, log, "remote-bootstrap");
}

test "remote probe parser and single-quote builder work deterministically offline" {
    const gpa = std.testing.allocator;
    const sample =
        \\HOST=raratekiMacBook-Air.local
        \\ARCH=arm64
        \\ZIG=0.16.0
        \\BIN_codex=yes
        \\BIN_agy=no
        \\BIN_claude=no
        \\BIN_docker=yes
        \\GH_AUTH=no
    ;
    var st = try parseProbeOutput(gpa, "local-rara", true, sample);
    defer st.deinit(gpa);
    try std.testing.expect(st.reachable);
    try std.testing.expectEqualStrings("raratekiMacBook-Air.local", st.hostname);
    try std.testing.expectEqualStrings("0.16.0", st.zig_version);
    try std.testing.expect(st.codex_available and st.docker_available and !st.gh_authed);

    const wrapped = try buildLoginShellCmd(gpa, "~/code/rararulab/kobo", "zig version && echo 'ok'");
    defer gpa.free(wrapped);
    try std.testing.expect(std.mem.indexOf(u8, wrapped, "cd ~/code/rararulab/kobo && zig version") != null);
}
