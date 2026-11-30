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

## Strict 4-Layer Acyclic Architecture (`interface -> engine -> runtime -> core`)

Mechanically enforced by our compiler-grade Zig AST linter ([src/tools/lint.zig](src/tools/lint.zig)) on every `zig build check`:

- **`src/core/`**: `limits.zig` (hard bounds + always-on `limits.assert`), `model.zig` (zero `usize` wire types), `transition.zig` (pure Push-I/O state machine + SHA pinning), `ledger.zig` (event-sourced JSONL + atomic snapshot).
- **`src/runtime/`**: `runner.zig` (subprocess receipts), `sandbox.zig` (`docker`/`k8s`/`seatbelt` drivers + `git clone --no-hardlinks` + Seatbelt kernel read-denial on hidden holdouts), `worktree.zig`, `gateway.zig` (multi-agent router for `agy`/`gemini`/`codex`/`claude`/`goose` + optional `yetone/magpie` LLM proxy bridge).
- **`src/engine/`**: `blueprint.zig` (stage orchestrator), `acceptance.zig` (protected-path diff guard + external isolated holdouts + Red-Green falsification), `planner.zig` (requirement decomposer + hidden acceptance generator), `scheduler.zig` (parallel coding pool + serialized heavy verify slot), `research.zig` (`Research-to-Unblock` PoC + ADR), `ops.zig` (P0 auto-rollback + regression holdout ratchet), `audit.zig` (nightly postmortem + 3-strikes graduation), `self_upgrade.zig` (A/B dual-slot binary canary + 2-failure freeze breaker), `templates.zig` (Zig/Rust/Go/TS Quality Packs), `bootstrap.zig`.
- **`src/interface/`**: `args.zig` (`ArgView`), `cli.zig` (`StaticStringMap` subcommand table), `http_server.zig` (`std.http.Server` + declarative routes + Bearer auth + mobile gate UI), `mcp.zig` (JSON-RPC 2.0 stdio MCP server).
- **`src/tools/lint.zig` & `src/sim_test.zig`**: AST architectural gate (`<= 75` lines/fn, `<= 600` lines/file, acyclic DAG, TigerBeetle `DeadFilesDetector`) and seeded deterministic simulation test.

## Governance & Living Docs

- [SPEC.md](SPEC.md) — Architecture & lifecycle contracts
- [INVARIANTS.md](INVARIANTS.md) — Mechanical invariants
- [LESSONS.md](LESSONS.md) — Nightly postmortem & 3-strikes graduation log
- [docs/subsystems/README.md](docs/subsystems/README.md) — Subsystem design references
- [docs/ZIG_STANDARDS.md](docs/ZIG_STANDARDS.md) — matklad / TigerStyle rules
- [.agents/skills/](.agents/skills/) — Vendored community `zig-0-16` & `zig-tiger-style` agent skills
