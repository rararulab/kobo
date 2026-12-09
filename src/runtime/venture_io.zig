const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("../core/limits.zig");
const templates = @import("../engine/venture/templates.zig");
const venture_gitops = @import("../engine/venture/gitops.zig");
const repo_sync = @import("../engine/github/repo_sync.zig");
const promotion = @import("../engine/venture/promotion.zig");
const store_mod = @import("store.zig");
const bootstrap_io = @import("bootstrap_io.zig");

/// Ventures are their own GitHub repos (rararulab/<name>). `kobo project adopt` takes one over,
/// new (`--create`) or existing: clone it next to the state dir, register it, open a PR that adds
/// the missing paved-road files (docs, holdout, CI, release), a PR on kobo-gitops with its
/// paper/live deploy directory, and one on rararulab/gitops with their namespaces. Nothing merges
/// here: every PR waits for review.
pub const AdoptOptions = struct {
    slug: []const u8, // owner/name
    id: ?[]const u8 = null,
    create: bool = false,
    /// One line on what it is; "" keeps the one it has.
    description: []const u8 = "",
    gitops_slug: []const u8 = default_gitops_slug,
    /// The cluster's own GitOps repo: a venture's namespaces need a PR there (see engine/venture/gitops.zig).
    access_slug: []const u8 = "rararulab/gitops",
};

pub const default_gitops_slug = "rararulab/kobo-gitops";

pub const AdoptResult = struct { project_id: []u8, repo_path: []u8, paved_pr: bool, gitops_pr: bool, namespaces_pr: bool };

pub fn adopt(store: *store_mod.Store, opts: AdoptOptions) !AdoptResult {
    const gpa = store.gpa;
    const io = store.io;
    const slash = std.mem.indexOfScalar(u8, opts.slug, '/') orelse return error.SlugNeedsOwner;
    const name = opts.slug[slash + 1 ..];
    if (!venture_gitops.validName(name)) return error.InvalidVentureName;

    if (opts.create and !run(gpa, io, ".", &.{ "gh", "repo", "create", opts.slug, "--private", "--add-readme" })) return error.RepoCreateFailed;
    const dir = try cloneOrPull(gpa, io, store.state_dir, opts.slug, name);
    errdefer gpa.free(dir);
    const ctx = try detectContext(gpa, io, dir); // on main, before the paved road adds files
    defer gpa.free(ctx.agent_docs);
    const release_cmd = try releaseCmd(gpa, io);
    defer gpa.free(release_cmd);

    const assets = bootstrap_io.readHostAssets(gpa, io);
    defer bootstrap_io.freeHostAssets(gpa, assets);
    var bp = try templates.generateProjectBlueprint(gpa, .{ .service_name = name, .stack = .zig }, assets);
    defer bp.deinit(gpa);
    const paved = try propose(gpa, io, dir, "kobo/paved-road", "chore: adopt the Kobo paved road (docs, holdout, CI, release)", bp.files.items, &.{});

    const pid = try std.ascii.allocUpperString(gpa, opts.id orelse name);
    errdefer gpa.free(pid);
    const prev = store.ledger.findProject(pid); // re-adopting keeps the human's release settings
    // ...and their budget: registerProject overwrites it with defaults otherwise.
    const Kept = struct { budget: u64, cap: ?u64, bp: @TypeOf(prev.?.blueprint) };
    const kept: ?Kept = if (prev) |e| .{ .budget = e.budget_cents, .cap = e.daily_cap_cents, .bp = e.blueprint } else null;
    const proj = try store.ledger.registerProject(.{
        .id = pid,
        .name = name,
        .repo_path = dir,
        .repo_slug = opts.slug,
        .description = opts.description,
        .verify_cmd = bp.config.verify_cmd,
        .holdout_cmd = bp.config.holdout_cmd,
        .gitops_deploy_cmd = release_cmd,
        .agent_docs = ctx.agent_docs,
        .stack = ctx.stack,
        .auto_merge_releases = if (prev) |e| e.auto_merge_releases else true,
        .promote_after_days = if (prev) |e| e.promote_after_days else 3,
    });
    if (kept) |k| {
        proj.budget_cents = k.budget;
        proj.daily_cap_cents = k.cap;
        proj.blueprint = k.bp;
    }
    try store.save();

    const gitops = try proposeGitops(gpa, io, store.state_dir, store.node_name, opts, name);
    return .{ .project_id = pid, .repo_path = dir, .paved_pr = paved, .gitops_pr = gitops.workloads, .namespaces_pr = gitops.namespaces };
}

/// Where the container image installs Kobo's PR release hook (see deploy/Dockerfile).
pub const image_release_script = "/usr/local/share/kobo/pr_release.sh";

/// The venture's release command: the image's copy of `tools/pr_release.sh`, or outside a container
/// the one in this Kobo checkout (absolute: the release step runs in the venture's repo).
fn releaseCmd(gpa: Allocator, io: Io) ![]u8 {
    if (Io.Dir.cwd().access(io, image_release_script, .{})) |_| return gpa.dupe(u8, image_release_script) else |_| {}
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const path = try std.fs.path.join(gpa, &.{ cwd, "tools/pr_release.sh" });
    limits.assert(std.fs.path.isAbsolute(path));
    return path;
}

const RepoContext = struct { stack: []const u8, agent_docs: []u8 };

/// First marker found names the stack; none means the zig paved road `adopt` proposes.
const stack_markers = [_]struct { file: []const u8, stack: []const u8 }{
    .{ .file = "build.zig", .stack = "zig" },
    .{ .file = "Cargo.toml", .stack = "rust" },
    .{ .file = "go.mod", .stack = "go" },
    .{ .file = "package.json", .stack = "ts" },
};
const doc_files = [_][]const u8{ "AGENTS.md", "README.md" };

/// What the venture's agents should read and which toolchain it uses, from its repo files.
fn detectContext(gpa: Allocator, io: Io, dir: []const u8) !RepoContext {
    var d = try Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    var stack: []const u8 = "zig";
    for (stack_markers) |m| {
        if (d.access(io, m.file, .{})) |_| {
            stack = m.stack;
            break;
        } else |_| {}
    }
    var docs: std.ArrayList(u8) = .empty;
    errdefer docs.deinit(gpa);
    for (doc_files) |f| {
        if (d.access(io, f, .{})) |_| {
            if (docs.items.len > 0) try docs.append(gpa, ',');
            try docs.appendSlice(gpa, f);
        } else |_| {}
    }
    return .{ .stack = stack, .agent_docs = try docs.toOwnedSlice(gpa) };
}

/// Keeps every adopted venture's clone on main (coordinator cycle). Kobo's own repo is pulled by
/// the entrypoint, and non-git dirs (tests, bootstrap demos) are skipped.
pub fn pullVentures(store: *store_mod.Store) u32 {
    var pulled: u32 = 0;
    for (store.ledger.projects.items) |p| {
        if (std.mem.eql(u8, p.repo_path, ".") or !isGit(store.gpa, store.io, p.repo_path)) continue;
        if (run(store.gpa, store.io, p.repo_path, &.{ "git", "pull", "--ff-only", "-q" })) pulled += 1;
    }
    return pulled;
}

/// Ventures adopted before `repo_slug` existed learn it from their clone's `origin` remote, so CI
/// and issue sync reach them. Kobo's own checkout (".") is the home repo and stays unset.
pub fn backfillRepoSlugs(store: *store_mod.Store) !u32 {
    const gpa = store.gpa;
    var filled: u32 = 0;
    for (store.ledger.projects.items) |*p| {
        if (p.repo_slug.len > 0 or std.mem.eql(u8, p.repo_path, ".")) continue;
        // Only a clone's own root: a plain dir inside Kobo's checkout would report Kobo's remote.
        const dot_git = try std.fs.path.join(gpa, &.{ p.repo_path, ".git" });
        defer gpa.free(dot_git);
        Io.Dir.cwd().access(store.io, dot_git, .{}) catch continue;
        const res = std.process.run(gpa, store.io, .{ .argv = &.{ "git", "remote", "get-url", "origin" }, .cwd = .{ .path = p.repo_path } }) catch continue;
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        const ok = switch (res.term) {
            .exited => |c| c == 0,
            else => false,
        };
        const slug = (if (ok) repo_sync.slugFromRemote(res.stdout) else null) orelse continue;
        p.repo_slug = try store.ledger.dupeStr(slug);
        filled += 1;
    }
    if (filled > 0) try store.save();
    return filled;
}

/// Merges every open release-please PR of every project that keeps `auto_merge_releases` (Kobo
/// itself included): releasing is part of autonomous iteration, not a human step. Safe because each
/// repo's release.yml reruns its gates on the tag before publishing an image, so a bad release never
/// deploys, and a release reaches only paper: live needs a `promote_live` gate. Returns PRs merged.
pub fn mergeReleasePrs(store: *store_mod.Store) u32 {
    const gpa = store.gpa;
    const io = store.io;
    var merged: u32 = 0;
    for (store.ledger.projects.items) |p| {
        if (!p.auto_merge_releases or !isGit(gpa, io, p.repo_path)) continue;
        const res = std.process.run(gpa, io, .{
            .argv = &.{ "gh", "pr", "list", "--state", "open", "--label", "autorelease: pending", "--json", "number", "-q", ".[].number" },
            .cwd = .{ .path = p.repo_path },
        }) catch continue;
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        var it = std.mem.tokenizeAny(u8, res.stdout, " \r\n");
        var n: u32 = 0;
        while (it.next()) |num| : (n += 1) {
            limits.assert(n < 16); // release-please keeps one release PR per package
            if (!run(gpa, io, p.repo_path, &.{ "gh", "pr", "merge", num, "--squash" })) continue;
            store.ledger.appendEvent("release.pr_merged", "kobo", p.id, "", num) catch {};
            merged += 1;
        }
    }
    return merged;
}

fn cloneOrPull(gpa: Allocator, io: Io, state_dir: []const u8, slug: []const u8, name: []const u8) ![]u8 {
    const dir = try std.fmt.allocPrint(gpa, "{s}/projects/{s}", .{ state_dir, name });
    errdefer gpa.free(dir);
    if (isGit(gpa, io, dir)) {
        if (!run(gpa, io, dir, &.{ "git", "pull", "--ff-only", "-q" })) return error.PullFailed;
    } else if (!run(gpa, io, ".", &.{ "gh", "repo", "clone", slug, dir })) return error.CloneFailed;
    return dir;
}

/// Proposes the files the repo lacks as a PR from `branch` (an open PR is updated by the push).
/// Returns false when nothing changed. A repo that already has a build keeps it and its sources;
/// an empty one gets the template's. `lists` are app lists the branch adds an entry to.
fn propose(gpa: Allocator, io: Io, dir: []const u8, branch: []const u8, title: []const u8, files: []const templates.GeneratedFile, lists: []const venture_gitops.ListEntry) !bool {
    if (!run(gpa, io, dir, &.{ "git", "checkout", "-q", "-B", branch, "origin/HEAD" })) return error.BranchFailed;
    defer _ = run(gpa, io, dir, &.{ "git", "checkout", "-q", "-" });
    for (lists) |l| try listApp(gpa, io, dir, l.path, l.entry);
    const keep_sources = hasBuild(io, dir);
    for (files) |f| {
        if (keep_sources and isSource(f.rel_path)) continue;
        const full = try std.fs.path.join(gpa, &.{ dir, f.rel_path });
        defer gpa.free(full);
        if (Io.Dir.cwd().access(io, full, .{})) |_| continue else |_| {}
        if (std.fs.path.dirname(full)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = f.content });
    }
    if (!try commitAndPush(gpa, io, dir, branch, title)) return false;
    _ = run(gpa, io, dir, &.{ "gh", "pr", "create", "--head", branch, "--title", title, "--body", "Opened by `kobo project adopt`; merging it is the review gate." });
    return true;
}

/// Commits everything on `branch` and force-pushes it. False when there was nothing to commit.
fn commitAndPush(gpa: Allocator, io: Io, dir: []const u8, branch: []const u8, title: []const u8) !bool {
    if (!run(gpa, io, dir, &.{ "git", "add", "-A" })) return error.GitAddFailed;
    if (run(gpa, io, dir, &.{ "git", "diff", "--cached", "--quiet" })) return false;
    // Same identity as ticket commits (worktree.zig): containers have no global git config.
    if (!run(gpa, io, dir, &.{ "git", "-c", "user.name=Meta-Factory Agent", "-c", "user.email=agent@meta-factory.local", "commit", "-q", "-m", title })) return error.GitCommitFailed;
    if (!run(gpa, io, dir, &.{ "git", "push", "-q", "-f", "-u", "origin", branch })) return error.GitPushFailed;
    return true;
}

/// The venture's workloads (kobo-gitops, this node's cluster) and their namespaces (`access_slug`).
fn proposeGitops(gpa: Allocator, io: Io, state_dir: []const u8, cluster: []const u8, opts: AdoptOptions, name: []const u8) !GitopsPrs {
    if (!venture_gitops.validName(cluster)) return error.InvalidNodeName;
    const branch = try std.fmt.allocPrint(gpa, "kobo/app-{s}", .{name});
    defer gpa.free(branch);
    const title = try std.fmt.allocPrint(gpa, "feat: deploy {s} (paper follows releases, live pinned at 0)", .{name});
    defer gpa.free(title);

    const dir = try cloneOrPull(gpa, io, state_dir, opts.gitops_slug, "kobo-gitops");
    defer gpa.free(dir);
    var files = try venture_gitops.generate(gpa, cluster, name);
    defer venture_gitops.freeFiles(gpa, &files);
    const apps = try std.fmt.allocPrint(gpa, "clusters/{s}/apps/kustomization.yaml", .{cluster});
    defer gpa.free(apps);
    const root = try std.fmt.allocPrint(gpa, "clusters/{s}/kustomization.yaml", .{cluster});
    defer gpa.free(root);
    const workloads = try propose(gpa, io, dir, branch, title, files.items, &.{ .{ .path = apps, .entry = name }, .{ .path = root, .entry = "apps" } });

    const access_dir = try cloneOrPull(gpa, io, state_dir, opts.access_slug, "cluster-gitops");
    defer gpa.free(access_dir);
    var access = try venture_gitops.generateAccess(gpa, name);
    defer venture_gitops.freeFiles(gpa, &access);
    const access_title = try std.fmt.allocPrint(gpa, "feat: namespaces for Kobo venture {s} (paper, live)", .{name});
    defer gpa.free(access_title);
    const namespaces = try propose(gpa, io, access_dir, branch, access_title, access.items, &.{.{ .path = venture_gitops.access_list, .entry = name }});
    return .{ .workloads = workloads, .namespaces = namespaces };
}

const GitopsPrs = struct { workloads: bool, namespaces: bool };

/// Adds `entry` to the app list at `rel` (created when missing) unless it is listed.
fn listApp(gpa: Allocator, io: Io, dir: []const u8, rel: []const u8, entry: []const u8) !void {
    const path = try std.fs.path.join(gpa, &.{ dir, rel });
    defer gpa.free(path);
    const list = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024)) catch |e| switch (e) {
        error.FileNotFound => try gpa.dupe(u8, venture_gitops.empty_list),
        else => return e,
    };
    defer gpa.free(list);
    const next = try venture_gitops.addResource(gpa, list, entry) orelse return;
    defer gpa.free(next);
    if (std.fs.path.dirname(path)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = next });
}

pub const PromotionSummary = struct { paper_moved: u32 = 0, gates_opened: u32 = 0, prs_opened: u32 = 0, failed: u32 = 0 };

/// Coordinator cycle: record the release each venture's paper deploy now follows, open a
/// `promote_live` gate for ventures whose paper run became eligible, and open the live PR for each
/// approved gate. The PR is never merged here: merging it is the human's live switch.
pub fn syncPromotions(store: *store_mod.Store) !PromotionSummary {
    var sum: PromotionSummary = .{};
    try store.syncCounters();
    sum.paper_moved = try observePaper(store);
    sum.gates_opened = try promotion.openGates(&store.ledger);
    for (0..store.ledger.gates.items.len) |i| {
        const g = store.ledger.gates.items[i];
        const version = promotion.awaitingPr(&store.ledger, g) orelse continue;
        const p = store.ledger.findProject(g.project_id) orelse continue;
        const url = proposeLive(store.gpa, store.io, store.state_dir, default_gitops_slug, store.node_name, p.name, version) catch |e| {
            try store.ledger.appendEvent("promotion.failed", "kobo", g.project_id, g.id, @errorName(e));
            sum.failed += 1;
            continue;
        };
        defer store.gpa.free(url);
        // The queued receipt marks the gate as acted on; merging the PR is what puts it live.
        _ = try store.ledger.recordRelease(g.project_id, g.id, version, version, .queued, url);
        try store.ledger.appendEvent("promotion.pr_opened", "kobo", g.project_id, g.id, url);
        sum.prs_opened += 1;
    }
    if (sum.paper_moved + sum.gates_opened + sum.prs_opened + sum.failed > 0) try store.save();
    return sum;
}

/// Paper follows the newest release tag (Flux image policy), so the repo's latest GitHub release is
/// what paper runs. A tag seen for the first time gets a paper receipt dated now: the soak clock
/// starts when Kobo saw it, never earlier. Kobo itself (repo ".") has no paper deploy.
fn observePaper(store: *store_mod.Store) !u32 {
    const gpa = store.gpa;
    var moved: u32 = 0;
    for (store.ledger.projects.items) |p| {
        if (std.mem.eql(u8, p.repo_path, ".") or !isGit(gpa, store.io, p.repo_path)) continue;
        const out = runOut(gpa, store.io, p.repo_path, &.{ "gh", "release", "view", "--json", "tagName", "-q", ".tagName" }) orelse continue;
        defer gpa.free(out);
        const tag = std.mem.trim(u8, out, " \r\n");
        if (!promotion.validVersion(tag)) continue;
        if (promotion.currentPaper(store.ledger.releases.items, p.id)) |cur| if (std.mem.eql(u8, cur.version, tag)) continue;
        _ = try store.ledger.recordRelease(p.id, promotion.paper_marker, tag, tag, .released, "paper deploy follows this release tag");
        moved += 1;
    }
    return moved;
}

/// Opens (or refreshes) the kobo-gitops PR that pins `<name>-live` to `version` at one replica and
/// returns its URL. When main already has exactly that, returns the repo URL instead of a PR.
fn proposeLive(gpa: Allocator, io: Io, state_dir: []const u8, slug: []const u8, cluster: []const u8, name: []const u8, version: []const u8) ![]u8 {
    limits.assert(venture_gitops.validName(name) and promotion.validVersion(version));
    if (!venture_gitops.validName(cluster)) return error.InvalidNodeName;
    const dir = try cloneOrPull(gpa, io, state_dir, slug, "kobo-gitops");
    defer gpa.free(dir);
    const branch = try std.fmt.allocPrint(gpa, "kobo/live-{s}-{s}", .{ name, version });
    defer gpa.free(branch);
    if (!run(gpa, io, dir, &.{ "git", "checkout", "-q", "-B", branch, "origin/HEAD" })) return error.BranchFailed;
    defer _ = run(gpa, io, dir, &.{ "git", "checkout", "-q", "-" });

    const rel = try venture_gitops.livePath(gpa, cluster, name);
    defer gpa.free(rel);
    const path = try std.fs.path.join(gpa, &.{ dir, rel });
    defer gpa.free(path);
    const live = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024));
    defer gpa.free(live);
    const next = try venture_gitops.pinLive(gpa, live, name, version);
    defer gpa.free(next);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = next });

    const title = try std.fmt.allocPrint(gpa, "feat: put {s} {s} live (real money, 1 replica)", .{ name, version });
    defer gpa.free(title);
    if (!try commitAndPush(gpa, io, dir, branch, title)) return std.fmt.allocPrint(gpa, "https://github.com/{s}", .{slug});
    const body = "Opened by Kobo after a human approved the `promote_live` gate: paper ran this release incident-free. Merging this PR switches live trading on; Kobo never merges it.";
    if (runOut(gpa, io, dir, &.{ "gh", "pr", "create", "--head", branch, "--title", title, "--body", body })) |url| return trimOwned(gpa, url);
    const url = runOut(gpa, io, dir, &.{ "gh", "pr", "view", branch, "--json", "url", "-q", ".url" }) orelse return error.PrCreateFailed;
    return trimOwned(gpa, url);
}

fn trimOwned(gpa: Allocator, s: []u8) ![]u8 {
    defer gpa.free(s);
    return gpa.dupe(u8, std.mem.trim(u8, s, " \r\n"));
}

/// Stdout of a successful command (caller frees), or null.
fn runOut(gpa: Allocator, io: Io, cwd: []const u8, argv: []const []const u8) ?[]u8 {
    limits.assert(argv.len > 0);
    const res = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = cwd } }) catch return null;
    gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (ok) return res.stdout;
    gpa.free(res.stdout);
    return null;
}

fn isSource(path: []const u8) bool {
    const sources = [_][]const u8{ "src/", "build.zig", "Cargo.toml", "go.mod", "package.json", "tsconfig.json", "cmd/" };
    for (sources) |s| if (std.mem.startsWith(u8, path, s)) return true;
    return false;
}

fn hasBuild(io: Io, dir: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, dir, .{}) catch return false;
    defer d.close(io);
    for ([_][]const u8{ "build.zig", "Cargo.toml", "go.mod", "package.json" }) |f| {
        if (d.access(io, f, .{})) |_| return true else |_| {}
    }
    return false;
}

fn isGit(gpa: Allocator, io: Io, dir: []const u8) bool {
    return run(gpa, io, dir, &.{ "git", "rev-parse", "--git-dir" });
}

fn run(gpa: Allocator, io: Io, cwd: []const u8, argv: []const []const u8) bool {
    limits.assert(argv.len > 0);
    const res = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = cwd } }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

test "an existing codebase keeps its own build and sources" {
    try std.testing.expect(isSource("src/main.zig") and isSource("build.zig") and isSource("build.zig.zon"));
    try std.testing.expect(!isSource("holdout/verify.sh") and !isSource(".github/workflows/release.yml") and !isSource("Dockerfile"));
}

test "adopt points ventures at a real release command and their own docs and stack" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cmd = try releaseCmd(gpa, io);
    defer gpa.free(cmd);
    try std.testing.expect(std.mem.endsWith(u8, cmd, "pr_release.sh"));
    try Io.Dir.cwd().access(io, cmd, .{}); // the image copy or this checkout's: it exists

    const dir = ".factory/test-venture-detect";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    const empty = try detectContext(gpa, io, dir);
    defer gpa.free(empty.agent_docs);
    try std.testing.expectEqualStrings("zig", empty.stack);
    try std.testing.expectEqualStrings("", empty.agent_docs);

    inline for (.{ "Cargo.toml", "README.md", "AGENTS.md" }) |f| try Io.Dir.cwd().writeFile(io, .{ .sub_path = dir ++ "/" ++ f, .data = "x" });
    const rust = try detectContext(gpa, io, dir);
    defer gpa.free(rust.agent_docs);
    try std.testing.expectEqualStrings("rust", rust.stack);
    try std.testing.expectEqualStrings("AGENTS.md,README.md", rust.agent_docs);
}
