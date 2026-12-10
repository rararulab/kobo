# Lessons From Merged Work (`LESSONS.md`)

Inspired by `yetone/magpie`'s autonomous engineering loop: Meta-Factory code is written, reviewed, verified, and released by autonomous agents. Run `factory audit` nightly to review recurring failures, retries, tamper blocks, and rollbacks.

> **3-Strikes Graduation Rule**: Any failure pattern observed on **3 or more separate occurrences** (`Seen >= 3×`) MUST graduate into `docs/ZIG_STANDARDS.md` AND a mechanical guard in `src/tools/lint.zig` or an external Holdout test.

## Active Engineering Lessons

### 1. Flat files and `else if` command ladders decay rapidly under multi-agent edits
- **Why**: Agents append new commands/routes into existing `main.zig` / `if/else if` chains, creating 600+ line monoliths.
- **Mechanical Guard (Graduated)**: `src/tools/lint.zig` enforces 4-layer acyclic DAG (`interface -> engine -> runtime -> core`), `<= 75` lines/function, `<= 600` lines/file, zero `else if` in `src/interface/`, and TigerBeetle `DeadFilesDetector`.
- **Seen**: 3× (Graduated into `arch-lint`).

### 2. A fix must come with a test that fails without it (Red-Green Falsification)
- **Why**: Agents frequently write vacuous tests that pass even on unmodified buggy code.
- **Mechanical Guard (Graduated)**: `src/engine/blueprint/acceptance.zig` (`verifyRedGreenOnBase`) runs ticket holdout scripts on `origin/HEAD` first and rejects any bug/incident holdout that already passes on base.
- **Seen**: 3× (Graduated into `acceptance.zig`).

### 3. Never trust an unpinned SHA across verification, review, and release
- **Why**: A push or dirty edit after review can ship unverified code.
- **Mechanical Guard (Graduated)**: `src/core/transition.zig` (`isShaPinnedForRelease`) and `src/engine/blueprint.zig` require `verified_sha == reviewed_sha == holdout_sha == candidate_sha` before release.
- **Seen**: 3× (Graduated into `blueprint.zig`).

### 4. Parse or read failures mean "unknown" (Fail-Closed), never "empty"
- **Why**: Treating a corrupted config or missing auth file as an empty allowlist silently bypasses security or wipes state.
- **Rule**: Always distinguish "file missing" from "parse error", and fail closed on security/budget/gate checks.
- **Seen**: 1× (Watching).

### 5. One heavy verification suite per machine at a time
- **Why**: Parallel coding sandboxes are fast, but running multiple full build/test suites concurrently saturates CPU/RAM and causes flaky timeouts.
- **Mechanical Guard (Graduated)**: `src/engine/scheduler.zig` runs implementation concurrently across workers while serializing heavy `verifying`/`holdout` slots via `verify_mutex`.
- **Seen**: 3× (Graduated into `scheduler.zig`).

### 6. Implicit `std.c.*` compiles on macOS but breaks static Linux CI
- **Why**: macOS links `libSystem` implicitly, hiding `std.c.getenv` dependencies that fail on Linux without `-lc`.
- **Mechanical Guard (Graduated)**: `src/tools/lint.zig` (Rule #10) forbids `std.c.*` calls across `src/`; environment values are injected explicitly from `std.process.Init.environ_map`, and `tools/check_zig_style.sh` cross-compiles `x86_64-linux` locally.
- **Seen**: 1× (Graduated immediately due to Linux CI red on `b259c0f`).

### 7. Wall-clock timing assertions flake on shared CI runners
- **Why**: Asserting tight wall-clock bounds (e.g. `elapsed_ms < 700` across multi-worker subprocess & atomic-save tests) fails spuriously under 2-vCPU CI contention while loosening the timeout makes concurrency assertions vacuous.
- **Rule**: Prove concurrency and mutual exclusion deterministically via synchronization primitives (rendezvous barriers and atomic lock directories) paired with negative-space tests rather than wall-clock thresholds.
- **Seen**: 1× (Watching — triggered by Linux CI red on `08c9a76`).

### 8. Hand-typed cross-stack JSON schemas silently drift between Zig and TypeScript
- **Why**: `src/core/model.zig` serialized `LedgerEvent.message` and `src/runtime/ops/telemetry.zig` stuffed raw `.factory/runs/*.json` strings into `tail`, while `web/packages/sdk` read `ev.payload` and expected plain text — producing blank event details and unreadable escaped JSON in the Dashboard UI.
- **Rule**: Never write hand-maintained cross-language JSON types without a golden contract test that generates real JSON from Zig and validates + parses it in `@kobo/sdk` (`bun test`). Always expose structured domain records (`runs[]` with parsed `command/exit_code/duration_ms/stdout/stderr`), never double-encoded JSON strings.
- **Seen**: 1× (Tracked in Issue #3).

### 9. Monolithic JSON state files break under concurrent daemon + API server processes
- **Why**: Storing all projects, tickets, runs, and events in one `ledger.state.json` and serving them via one unpaginated `/api/v1/telemetry` blob causes multi-process read-modify-write contention between `kobo loop` and `kobo serve` and degrades observability as history grows.
- **Rule**: Keep `src/core/` and `src/engine/` 100% Sans-I/O, but back `src/runtime/store.zig` with concurrent ACID storage (SQLite WAL) and expose normalized, paginated REST/SSE endpoints (`/api/v1/tickets`, `/api/v1/tickets/:id`, `/api/v1/runs/:id`, `/api/v1/stream`).
- **Seen**: 1× (Tracked in Issue #5; SQLite WAL store landed, paginated endpoints still open).

### 10. Unattended daemons require single-instance locks, pre-loop `git pull`, and SHA-pinned self-upgrade dedup
- **Why**: Without a `loop.lock` directory lock, a slow cycle (>300s) overlapped with the next `launchd` tick and spawned duplicate `kobo.live` workers; without pre-loop `git pull --ff-only origin main`, sandboxes branched off stale commits; without passing `HEAD` SHA to `self-upgrade`, idle ticks rebuilt `kobo.live` every 5 minutes.
- **Rule**: Every daemon wrapper must acquire an atomic lock, fast-forward `origin/main` before provisioning sandboxes, and skip `self-upgrade` when `HEAD == last_good_sha`.
- **Seen**: 2× (`loop.lock` fixed; pre-pull & SHA dedup tracked in Issue #4).

### 11. Non-interactive SSH and macOS `launchd` hide `~/.zshrc` secrets and user-local toolchains
- **Why**: `launchd` and `zsh -lc` do not source `~/.zshrc` or include `/opt/homebrew/bin` + `~/.local/bin` + `~/.bun/bin`, causing `gh`, `agy`, `claude`, and `GH_TOKEN` to appear missing in background runs.
- **Rule**: Never rely on interactive shell profiles. Always inject explicit `PATH` and load machine secrets from dedicated `0600` env files (`~/.config/kobo/env`) via a checked-in wrapper script.
- **Seen**: 2× (Fixed in `tools/kobo_loop_wrapper.sh` and `src/runtime/sandbox/remote.zig`).

### 12. Sandbox write allowlists must cover every language toolchain cache used by tickets
- **Why**: macOS Seatbelt allowed `~/.cache/zig`, `~/.gemini`, and `~/.codex`, but not `~/.bun`, causing `agy` running `cd web && bun install` inside `META-T2` to fail/timeout until it manually overrode `--cache-dir`.
- **Rule**: Keep sandbox write allowlists synchronized with repo toolchains (`~/.cache/zig`, `~/.bun`, `~/.gemini`, `~/.codex`) and ensure Gateway only enables profiles whose binaries exist and are authenticated on the host.
- **Seen**: 1× (Tracked in Issue #4).

### 13. Never expose a control plane publicly before Fail-Closed authentication is active, and never run Issues as a black box
- **Why**: Deploying `kobo-control-plane` before GitHub OAuth exposed read-only telemetry briefly; silent `kobo:auto` ingestion gave no status feedback on GitHub Issues.
- **Rule**: (1) Default every public edge Worker and backend `/api/*` route to Fail-Closed auth (GitHub OAuth + allowlist + Bearer token on all `/api/*` GET & POST); (2) Adopt Magpie's transparent Issue state machine (`kobo:auto → kobo:in-progress → kobo:pr-open → kobo:done/blocked`) with automated GitHub Issue progress comments.
- **Seen**: 1× (Auth deployed on `44b437c`; Issue lifecycle tracked in Issue #4).

### 14. `gh pr checks --watch` immediately after `gh pr create` races GitHub Actions registration
- **Why**: Calling `gh pr checks --watch` right after `gh pr create` fails with `no checks reported on the branch` during the 2–10s window before GitHub Actions registers the workflow run, wasting an entire retry cycle.
- **Mechanical Guard (Graduated)**: `tools/pr_release.sh` polls `gh pr checks` up to 36s for checks to register before invoking `gh pr checks --watch`.
- **Seen**: 1× (Caught supervising `META-T2` PR #6; fixed in `tools/pr_release.sh`).

### 15. Approving a `compliance_security` Human Gate must authorize the ticket's protected-path edits
- **Why**: `resolveHumanGate` resumed `waiting_human` tickets back to `implementing` without changing `ticket.kind`, causing `.feature` tickets that legitimately edit `tools/` or `.github/workflows/` (`META-T3`, `META-T5`) to re-trigger the exact same tamper guard in an infinite loop even after founder approval.
- **Mechanical Guard (Graduated)**: `Ledger.resolveHumanGate` promotes approved `.compliance_security` gates on non-bootstrap tickets to `kind = .maintenance`, granting explicit founder authorization for protected governance/CI paths.
- **Seen**: 1× (Caught supervising `META-T3` / `META-T5`; fixed & unit-tested in `src/core/ledger.zig`).

### 16. Polling unfiltered GitHub Actions runs turns PR candidate-branch retries into production incident storms
- **Why**: Unscoped `gh run list` ingested `pull_request` failures on `factory/*` candidate branches (`factory/META-T5` runs `46503732969`, `46501805446`, `46487578681`) as separate P1 production incidents (`META-T7`, `META-T8`, `META-T9`) while `main` remained green; additionally, non-verdict conclusions (`cancelled`, `skipped`, `stale`) must not mask active failures on default branches.
- **Mechanical Guard (Graduated)**: `src/runtime/lifecycle.zig` scopes `gh run list` to the default branch (`main`/`master`) with `event`, and `src/engine/github/ci_watch.zig` + `src/sim_test.zig` enforce ignoring `factory/*` branches, `pull_request*` events, and non-verdict conclusions.
- **Seen**: 3× (`META-T7`, `META-T8`, `META-T9`; graduated into `src/engine/github/ci_watch.zig`, `src/runtime/lifecycle.zig`, and `src/sim_test.zig`).

### 17. PR release hooks running inside git worktrees must be idempotent, refresh remote refs, and never `git checkout main`
- **Why**: Running `git checkout main` after `gh pr merge --delete-branch` inside a sandbox worktree failed because `main` was already checked out in the parent repo, causing an already-merged ticket (`META-T7` / PR #14) to retry release and fail forever with `git push --force-with-lease (stale info)`; conflicting PRs (`META-T3` / PR #12) also hung waiting for CI checks GitHub never schedules.
- **Mechanical Guard (Graduated)**: `tools/pr_release.sh` short-circuits cleanly if the branch's PR is already `MERGED`, runs `git fetch --prune` before pushing, fails fast on `mergeable == CONFLICTING`, and skips `git checkout main` inside worktrees.
- **Seen**: 1× (Caught morning after overnight run on `META-T7` / `META-T3`; fixed in `tools/pr_release.sh`).

### 18. Behind a fake-ip proxy, Cloudflare Tunnel must use `--protocol http2`, and the console must survive origin loss
- **Symptom**: `kobo.crownni.com` returned 530 for ~4h (2026-12-07). `kobo serve` and `cloudflared` were both up, but every QUIC dial to the edge (resolved to 198.18.x.x fake IPs by the local proxy) timed out.
- **Fix**: `cloudflared tunnel --protocol http2 run` (TCP; in `~/.config/kobo/run_tunnel.sh` on the node). The loop wrapper restarts cloudflared when the public health check fails but the local one passes. The worker now serves the last pushed snapshot, marked read-only, instead of passing an origin error to the browser.
- **Kubernetes follow-up (same day)**: in OrbStack's k8s the same tunnel still failed (TLS EOF to 198.18.x) because OrbStack's `network_proxy: auto` sent pod TCP through the host's HTTP proxy, which cannot route a fake IP. `orb config set network_proxy none` makes pod traffic take the host stack (where the TUN maps fake IPs) and fixes it. The sidecar's liveness probe on cloudflared `/ready` replaces the wrapper's self-heal.
- **Zig 0.16 streaming HTTP (2026-12-08)**: `http.BodyWriter.flush()` only sends what already reached the protocol writer. For SSE, call `body.writer.flush()` first (it chunk-encodes the body's own buffer), then `body.flush()`. Otherwise headers arrive and the stream stays silent. Also: `kobo serve` was single-threaded, so any long-lived request stalls the API. Connections now run in an `Io.Group`, with one mutex around the store.
- **Typed SQL, not an ORM (2026-12-08)**: Zig has no mature ORM, and an ORM would hide the two dialects we must control. Following TigerBeetle, the Zig type is the contract and comptime does the plumbing. `db.run(sql, .{args})` and `db.query(Row, sql, .{args})` bind by position and decode columns into struct fields in order. Tables are declared once in `runtime/store/schema.zig` (`DocTable`), and the SQLite and Postgres DDL are both derived from that declaration. `tools/check_zig_style.sh` rejects raw `bindText`/`columnText` calls outside `db.zig`.

### 19. Always-on asserts guard Kobo's own invariants, never outside input
- **Symptom (2026-12-09)**: `POST /api/v1/tickets` with `{"project_id":"","title":"x"}` killed `kobo serve`: `Ledger.createTicket` asserted a non-empty project id. The same class: a profile's `cents_per_minute` typo, a CLI's `total_cost_usd`, a quota hint's digits, a venture manifest's length.
- **Rule**: text from an API body, an MCP call, a model's plan, an agent CLI's output or edited config is refused with an error (or clamped), and has a test with the bad value. `limits.assert` is for what Kobo's own code guarantees.
- **Also**: cut text with `core/utf8.zig` (`head`/`tail`), never `s[0..n]`. A split character makes `std.json.Stringify` write the field as an array of numbers.

### 20. A CI run that never started is an outage, not a code failure
- **Symptom (2026-12-08/09)**: GitHub refused to start any Actions job (payment / spending limit). The runs said `failure` with zero steps, so ci-sync opened P0 incidents and tickets for code nobody had tested, and main read as red.
- **Mechanical Guard**: ci-sync reads the jobs of each failed main push run (`ci_watch.outageCandidates` / `neverStarted`). A run whose jobs ran no step is no verdict: no incident, not red, no notification; `ci_outage` only holds self-upgrade until jobs run again. A run whose jobs cannot be read still counts as red.
- **Seen**: 1× (2026-12-08).
