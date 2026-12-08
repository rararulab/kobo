const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const templates = @import("templates.zig");

/// Release path for a spawned Zig service, the same one Kobo itself uses: release-please keeps a
/// release PR open; merging it tags vX.Y.Z, reruns the gates and publishes
/// `ghcr.io/rararulab/<name>:X.Y.Z` (static musl binaries, linux amd64+arm64, scratch image).
/// Flux in rararulab/kobo-gitops then deploys it (`venture_gitops.zig`). Sans-I/O.
pub fn appendZigRelease(gpa: Allocator, files: *std.ArrayList(templates.GeneratedFile), name: []const u8) !void {
    limits.assert(name.len > 0);
    try templates.addRaw(gpa, files, "version.txt", "0.0.0\n");
    try templates.addRaw(gpa, files, ".release-please-manifest.json", "{ \".\": \"0.0.0\" }\n");
    try templates.addRaw(gpa, files, "release-please-config.json",
        \\{
        \\  "packages": {
        \\    ".": { "release-type": "simple", "initial-version": "0.1.0", "bump-minor-pre-major": true }
        \\  }
        \\}
        \\
    );
    try templates.addFmt(gpa, files, "Dockerfile",
        \\# Binaries are cross-compiled by release.yml into bin/<arch>/; no RUN, so no emulation.
        \\FROM scratch
        \\ARG TARGETARCH
        \\COPY bin/${{TARGETARCH}}/{s} /{s}
        \\USER 65534:65534
        \\EXPOSE 8080
        \\ENTRYPOINT ["/{s}"]
        \\
    , .{ name, name, name });
    try templates.addFmt(gpa, files, ".github/workflows/release.yml", release_yml, .{ name, name, name });
}

const release_yml =
    \\name: Release
    \\
    \\# Merging the release-please PR tags vX.Y.Z; the gates rerun on the tag, then the image
    \\# ghcr.io/rararulab/{s}:X.Y.Z is published and Flux (rararulab/kobo-gitops) rolls it to paper.
    \\on:
    \\  push:
    \\    branches: [main]
    \\
    \\permissions:
    \\  contents: write
    \\  pull-requests: write
    \\  packages: write
    \\
    \\jobs:
    \\  release-please:
    \\    runs-on: ubuntu-latest
    \\    outputs:
    \\      created: ${{{{ steps.rp.outputs.release_created }}}}
    \\      version: ${{{{ steps.rp.outputs.version }}}}
    \\    steps:
    \\      - id: rp
    \\        uses: googleapis/release-please-action@v4
    \\        with:
    \\          config-file: release-please-config.json
    \\          manifest-file: .release-please-manifest.json
    \\
    \\  image:
    \\    needs: release-please
    \\    if: needs.release-please.outputs.created == 'true'
    \\    runs-on: ubuntu-latest
    \\    steps:
    \\      - uses: actions/checkout@v4
    \\      - uses: goto-bus-stop/setup-zig@v2
    \\        with:
    \\          version: 0.16.0
    \\      - run: zig build check && sh holdout/verify.sh
    \\      - name: Cross-compile
    \\        run: |
    \\          for a in amd64:x86_64 arm64:aarch64; do
    \\            zig build -Doptimize=ReleaseSafe -Dtarget=${{a#*:}}-linux-musl -Dcpu=baseline --prefix "out/${{a%%:*}}"
    \\            mkdir -p "bin/${{a%%:*}}" && cp "out/${{a%%:*}}/bin/{s}" "bin/${{a%%:*}}/"
    \\          done
    \\      - uses: docker/setup-buildx-action@v3
    \\      - uses: docker/login-action@v3
    \\        with:
    \\          registry: ghcr.io
    \\          username: ${{{{ github.actor }}}}
    \\          password: ${{{{ secrets.GITHUB_TOKEN }}}}
    \\      - uses: docker/build-push-action@v6
    \\        with:
    \\          context: .
    \\          platforms: linux/amd64,linux/arm64
    \\          push: true
    \\          tags: ghcr.io/rararulab/{s}:${{{{ needs.release-please.outputs.version }}}}
    \\
;

/// The spawned service's entrypoint: `/healthz` for the probes; logic stays in src/engine.
pub const zig_main =
    \\const std = @import("std");
    \\const Io = std.Io;
    \\const svc = @import("service");
    \\
    \\/// The deployable process: `/healthz` on PORT (default 8080) for the k8s probes. APP_MODE is
    \\/// `paper` or `live` (set per namespace in kobo-gitops). Keep logic in src/engine (Sans-I/O);
    \\/// this file only wires I/O.
    \\pub fn main(init: std.process.Init) !void {
    \\    const io = init.io;
    \\    const port = std.fmt.parseInt(u16, init.environ_map.get("PORT") orelse "8080", 10) catch 8080;
    \\    const addr = try Io.net.IpAddress.parse("0.0.0.0", port);
    \\    var server = try addr.listen(io, .{ .reuse_address = true });
    \\    defer server.deinit(io);
    \\    std.debug.print("listening on :{d} (mode {s})\n", .{ port, init.environ_map.get("APP_MODE") orelse "dev" });
    \\    while (true) { // unbounded: daemon loop
    \\        const stream = server.accept(io) catch continue;
    \\        serve(io, stream) catch {};
    \\        stream.close(io);
    \\    }
    \\}
    \\
    \\fn serve(io: Io, stream: Io.net.Stream) !void {
    \\    var in_buf: [4096]u8 = undefined;
    \\    var out_buf: [4096]u8 = undefined;
    \\    var r = stream.reader(io, &in_buf);
    \\    var w = stream.writer(io, &out_buf);
    \\    var http = std.http.Server.init(&r.interface, &w.interface);
    \\    var req = try http.receiveHead();
    \\    const ok = std.mem.eql(u8, req.head.target, "/healthz") and svc.engine.service.healthStatus().healthy;
    \\    try req.respond(if (ok) "ok\n" else "not found\n", .{ .status = if (ok) .ok else .not_found });
    \\}
    \\
;
