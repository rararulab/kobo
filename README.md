# Meta-Factory (`factory`) — Zig Self-Bootstrapping Factory of Factories

A zero-dependency **Zig 0.16** autonomous software meta-factory designed for One-Person Companies (OPC). It orchestrates heterogeneous coding agents (`agy`, `gemini`, `codex`, `claude`, `goose`, or custom cloud shell runners) through a **Magpie-inspired Unified Agent Gateway** across the full software lifecycle:

`Idea/Spec → Research-to-Unblock (PoC + ADR) → Isolated Worktree Implementation → Deterministic Verification → Independent Cross-Agent Review → External Holdout Gate → GitOps Release → Day-2 Ops Auto-Rollback & Self-Healing → Continuous Iteration`

## Two-Layer Gateway Architecture (Meta-Factory + `yetone/magpie`)

- **Layer 1 — Meta-Factory Unified Agent Gateway (`src/gateway.zig`)**: Sits *above* coding CLIs (`agy`, `gemini`, `codex`, `claude`, `goose`). Provides role-based Routing Groups (`implement`, `review`, `research`, `sre`), `agy-impl` (`--mode auto --dangerously-skip-permissions`) / `agy-plan` (`--mode plan`) primary routing, automatic 429/quota detection + failover + per-profile cooldown, and structured usage logging (`.factory/gateway.usage.jsonl`).
- **Layer 2 — `yetone/magpie` LLM Gateway (Optional)**: Sits *below* coding CLIs (`http://127.0.0.1:3425/v1` or remote Magpie). Configure once via `factory gateway set-magpie http://127.0.0.1:3425/v1` and Meta-Factory injects the proper base URL env overrides into spawned agents so Magpie pools all your subscriptions, translates APIs across vendors, and masks secrets.

## Quickstart

```sh
# 1. Build & run all 12 unit/integration tests (<1s in Zig 0.16)
zig build test

# 2. Run the end-to-end self-bootstrap ("Factory of Factories") loop
zig build bootstrap

# 3. Inspect Unified Agent Gateway (Gemini primary + Codex/Claude failover)
./zig-out/bin/factory gateway status

# 4. Dispatch a real Gemini review pass through the Unified Gateway
./zig-out/bin/factory gateway dispatch review "Review SPEC.md and INVARIANTS.md"

# 5. Wire an optional yetone/magpie LLM proxy endpoint
./zig-out/bin/factory gateway set-magpie http://127.0.0.1:3425/v1

# 6. Run the isolated black-box Holdout Verification Suite (CLI + HTTP + MCP + Ops + Gateway)
./holdout/verify.sh
```

## Core Modules

- **`SPEC.md` & `INVARIANTS.md`**: Living specification and mechanical invariants dogfooded by the factory itself.
- **`src/ledger.zig`**: Crash-safe event-sourced JSONL (`ledger.events.jsonl`) + atomic JSON snapshot (`ledger.state.json`) control-plane ledger.
- **`src/gateway.zig`**: Unified Multi-Agent Gateway (`gemini-impl` / `gemini-plan` primary, `codex-impl` / `claude-impl` failover, cooldowns, `gateway.usage.jsonl`, Magpie bridge).
- **`src/worktree.zig`**: Git worktree isolation (`.factory/worktrees/<ticket-id>` on `factory/<ticket-id>`) so parallel agents never corrupt `main`.
- **`src/blueprint.zig`**: Deterministic state machine with hard retry & budget circuit breakers (2 consecutive verify failures automatically trip `Research-to-Unblock`; budget caps open non-blocking `HumanGate`).
- **`src/research.zig`**: Time-boxed `Research-to-Unblock` engine executing empirical PoCs, generating Markdown ADRs, and storing reusable `Knowledge`.
- **`src/ops.zig`**: Day-2 Ops alert router with `(project, fingerprint, release_sha)` deduplication, immediate deterministic P0 GitOps rollback, and automatic SRE Incident ticket creation.
- **`src/http_server.zig`**: HTTP Control Plane (`GET /` mobile Human Gate UI, `/healthz`, `/metrics`, `/api/v1/state`, `/api/v1/gateway`, `POST /api/v1/tickets`, `POST /api/v1/ops/alerts`, `POST /api/v1/gates/resolve`).
- **`src/mcp.zig`**: Model Context Protocol (MCP) JSON-RPC 2.0 stdio server (`factory mcp`).
- **`src/bootstrap.zig`**: Self-bootstrap loop + Paved-Road multi-cloud GitOps service generator (`factory spawn`).
