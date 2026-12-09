# Kobo (`工房`) — Self-Bootstrapping Zig 0.16 Software Factory

> **`rararulab/kobo`** — A zero-dependency **Zig 0.16.0** autonomous software factory for One-Person Companies (OPC), built with TigerStyle invariants, Magpie-inspired engineering governance, sandboxed multi-agent orchestration, and tamper-proof external holdout acceptance.

```text
Idea / Ask ──► Planner + Hidden Holdouts ──► Sandboxed Parallel Workers ──► Deterministic Verify (zig build check)
                                                                                     │
  ┌── Day-2 Ops Auto-Rollback & Regression Ratchet ◄── A/B Canary Self-Upgrade ◄─────┴── Tamper Diff Guard + Independent Review + Isolated Holdout
  └── Nightly Audit (LESSONS.md -> 3-Strikes Graduation into AST Lint / Guard Tests)
```

## Quickstart

```sh
# 1. Build `kobo` (+ `factory` compat alias) & enforce fmt + AST lint + DeadFilesDetector + all unit/DST tests
zig build && zig build check

# 2. Run the full black-box external holdout suite (CLI, HTTP, MCP, Ops, Quality Pack spawn, Audit, Loop)
./holdout/verify.sh

# 3. Spawn a new child service with built-in Quality Pack (layered skeleton, skills, CI, AST lint, external holdout)
./zig-out/bin/kobo spawn BILL billing-api ./services/billing-api --stack zig

# 4. Drop a natural-language requirement -> autonomous decomposition + hidden holdouts -> parallel sandboxed delivery
./zig-out/bin/kobo ask BILL "Add /v1/invoices endpoint with idempotency key" --run --concurrency 3 --sandbox auto

# 5. Run a single autonomous cycle (pool + nightly audit + A/B canary self-upgrade)
./zig-out/bin/kobo loop --once --audit --self-upgrade

# 6. Generate a macOS launchd plist for unattended 24/7 operation
./zig-out/bin/kobo daemon --interval 300 --out ~/Library/LaunchAgents/com.rararulab.kobo.plist
```

## Strict 4-Layer Sans-I/O Architecture (`interface -> runtime -> engine -> core`)

Mechanically enforced by our compiler-grade Zig AST linter ([src/tools/lint.zig](src/tools/lint.zig)) on every `zig build check` — **100% of `src/core/` and `src/engine/` are Zero-I/O (Sans-I/O)** (`std.Io`/`std.fs`/`std.process`/`std.posix`/`std.Thread`/`std.c` forbidden by AST Rule #9):

- **`src/core/` (100% Sans-I/O)**: `limits.zig` (hard bounds + always-on `limits.assert`), `model.zig` (zero `usize` wire types), `ledger.zig` (pure in-memory ledger + byte serialization).
- **`src/engine/` (100% Sans-I/O)**: `blueprint.zig` (effect-emitting state machine + SHA pinning), `scheduler.zig` (`ScheduleQueue`), `blueprint/acceptance.zig` (tamper guard + Red-Green verdict), `ops.zig` (alert dedup + P0 rollback state machine), `intake/planner.zig` (JSON plan + hidden holdout specs), `blueprint/research.zig` (ADR formatter), `ops/audit.zig` (`AuditMachine` 3-strikes graduation), `self_upgrade.zig` (`SelfUpgradeMachine` A/B freeze breaker), `github/ci_watch.zig` (CI failure decisions), `venture/templates.zig` (virtual Quality Pack manifests).
- **`src/runtime/` (The ONLY Imperative I/O Shell)**: `store.zig` (atomic disk snapshots + JSONL flushing), `driver.zig` (effect executor), `lifecycle.zig` (audit/CI/self-upgrade/templates/bootstrap I/O), `pool.zig` (multi-threaded worker pool + `verify_mutex`), `holdout_io.zig` (isolated holdouts + git diff/Red-Green replay), `sandbox.zig` (`docker`/`k8s`/`seatbelt`), `gateway.zig` (`agy`/`gemini`/`codex`/`claude` + Magpie bridge), `runner.zig`, `sandbox/worktree.zig`.
- **`src/interface/`**: `cli/args.zig`, `cli.zig` (`StaticStringMap`), `http_server.zig` (`std.http.Server` + declarative routes + Bearer auth), `mcp.zig` (JSON-RPC 2.0 stdio MCP server).
- **`src/tools/lint.zig` & `src/sim_test.zig`**: 10-rule AST architectural gate + 2,000-event **100% Zero-I/O Full-Stack DST** across `core/` + `engine/` including in-memory crash-reload roundtrips.

## Governance & Living Docs

- [SPEC.md](SPEC.md) — Architecture & lifecycle contracts
- [INVARIANTS.md](INVARIANTS.md) — Mechanical invariants
- [LESSONS.md](LESSONS.md) — Nightly postmortem & 3-strikes graduation log
- [docs/subsystems/README.md](docs/subsystems/README.md) — Subsystem design references
- [docs/ZIG_STANDARDS.md](docs/ZIG_STANDARDS.md) — matklad / TigerStyle rules
- [.agents/skills/](.agents/skills/) — Vendored community `zig-0-16` & `zig-tiger-style` agent skills
