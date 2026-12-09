# Kobo (`工房`) Living Specification (`SPEC.md`)

> This repository is **Kobo (`rararulab/kobo`, CLI: `kobo` / compat alias `factory`)** — a self-bootstrapping, Zig 0.16 "Factory of Factories" designed for One-Person Companies (OPC). It orchestrates external coding agents (`agy`, `gemini`, `codex`, `claude`, `goose`) across the full software lifecycle with minimal human intervention.

## 1. Mission & Non-Goals

- **Mission**: Turn raw product ideas, technical goals, and production signals into verified, GitOps-deployed, self-healing software services across multiple clouds with autonomous research-driven unblocking.
- **Self-Bootstrap ("Factory of Factories")**: `factory` manages itself as Project `META`. It uses its own ledger, blueprint state machine, research engine, independent review, external holdout suite (`holdout/verify.sh`), GitOps release receipts, and Day-2 Ops auto-rollback loop to evolve itself and spawn child factories/services.
- **Non-Goals**: Re-implementing an LLM coding agent loop from scratch (we orchestrate mature BYOA CLIs via our own gateway adapters) or managing ad-hoc manual SSH mutations in production (all mutations flow through GitOps).

## 2. Lifecycle State Machine (Deterministic Blueprint)

Every work unit (`Ticket`) transitions strictly through deterministic gates alternating with agent steps:

```text
queued -> researching -> implementing -> verifying -> reviewing -> holdout -> releasing -> live
                ^                            |            |          |
                |____ (retry >= max_retries) |            |          |
                                 (retry < max) -> implementing <-----+
```

- **Circuit Breakers**:
  1. **Verify Retry Breaker**: When `verifying` fails `max_verify_retries` times (default `2`), the orchestrator **halts blind retries** and automatically routes the ticket into `researching` (`Research-to-Unblock`).
  2. **Research Breaker**: If `researching` exceeds `max_research_rounds` (default `2`) without verified PoC evidence, the ticket moves to `waiting_human` (`strategic_decision`).
  3. **Budget Breaker**: Every project and ticket enforces a hard `budget_cents` cap. Exceeding the cap halts only that workstream and raises a non-blocking `HumanGate` (`billing_budget`). A project may opt out with `blueprint.soft_budget` (notify only). Every step is charged: a cost the CLI reports, else a duration estimate (`engine/billing/cost.zig`).
  4. **Daily Cap**: A project's spend per UTC day is capped by `daily_cap_cents` (unset: $20 for ventures, none for META; `0` = none). At the cap the scheduler stops claiming the project's tickets until the next UTC day, and one `budget.daily_cap_reached` event is recorded per day (`engine/billing/budget.zig`).

## 3. Core Subsystems

1. **Durable Event-Sourced Ledger (`src/ledger.zig`)**:
   - Persists the ledger in SQLite (`.factory/kobo.db`, WAL): one table per entity (`id` + JSON `doc` + generated query columns such as `tickets.stage`), `meta` counters, and an append-only `events` table. Each save is one transaction that writes only the rows this process changed. Every row carries a `version`; if another process changed a row since it was loaded, the two edits are merged per field (theirs wins a true conflict and a `store.merge_conflict` event is logged), and the merged row is patched back into memory. `leases` gives each ticket a single worker across processes, and `intake_jobs` holds planner requests. Legacy `ledger.state.json`/`ledger.events.jsonl` are imported once and kept as `*.migrated`. `kobo db stats|backup <dest>` inspect and snapshot it online.
   - Tracks `Projects`, `Tickets`, `ResearchRecords`, `KnowledgeEntries`, `ReleaseReceipts`, `Incidents`, and `HumanGates`.
2. **Two-Layer Unified Agent Gateway & Worktree Isolation (`src/gateway.zig`, `src/worktree.zig`, `src/runner.zig`)**:
   - **Above coding agents**: Role-based Routing Groups (`implement`, `review`, `research`, `sre`) dispatch tasks across heterogeneous CLIs (`agy` primary, `gemini`/`codex`/`claude`/`goose` failover) with automatic 429/quota detection, cooldown tracking, and per-attempt logging to the `usage` table.
   - **Account pools (inside our gateway)**: Each profile may point at its own login via `account_dir` (`CODEX_HOME` / `CLAUDE_CONFIG_DIR`); several accounts of one agent kind form a failover pool, and quota/auth health is shared per account. No external LLM proxy is used.
   - **Git Worktree Isolation**: Each ticket implementation runs in its own isolated worktree (`.factory/worktrees/<ticket-id>`) on branch `factory/<ticket-id>` so parallel agents never corrupt `main`.
3. **Research-to-Unblock Engine (`src/research.zig`)**:
   - Frames concrete technical questions, dispatches the `research` agent in the ticket's workspace (title, brief and `last_error` in the prompt), writes structured ADRs into that workspace (`docs/adr/`), records reusable `Knowledge`, and returns the ticket to `implementing` only on an explicit `KOBO_RESEARCH: RESOLVED` verdict.
4. **Day-2 Ops & Self-Healing (`src/ops.zig`)**:
   - Ingests production alerts via CLI or HTTP (`POST /api/v1/ops/alerts`).
   - Deduplicates alert storms by `(project_id, fingerprint, release_sha)`.
   - On `p0` severity: immediately executes the project's deterministic GitOps rollback hook to `previous_good_sha`, records a `rolled_back` `ReleaseReceipt`, and opens a high-priority SRE `Incident` ticket.
5. **Minimal Non-Blocking Human Gate**:
   - Only 7 categories may escalate to a human: `billing_budget`, `external_auth_domain`, `destructive_op`, `compliance_security`, `strategic_decision`, `promote_live`, `plan_approval`.
   - `plan_approval` has no ticket (`src/engine/intake/plan_approval.zig`): unless the project sets `blueprint.auto_approve_plans`, a planner intake opens one gate listing the tickets it created (titles, budgets). They stay `queued` and the scheduler skips them until it is approved; rejecting cancels them. MCP cannot open this category. `deploy/entrypoint.sh` turns it on for the home project at every start (`kobo project auto-approve-plans <id> on|off`; `KOBO_HOME_AUTO_APPROVE_PLANS=off` keeps the gate).
   - Gated tickets enter `waiting_human` without blocking other tickets or projects.
   - `promote_live` has no ticket (`src/engine/venture/promotion.zig`): Kobo opens it once per release when a venture's paper deploy has run that release for `promote_after_days` (default 3) with no P0/P1 incident in the window. Approving opens a kobo-gitops PR pinning `<name>-live` to the release at 1 replica; Kobo never merges it (`promotion.pr_opened` event, queued release receipt). MCP cannot open this category.
6. **Interfaces**:
   - **CLI** (`factory ...`) for scripting, cron/GitOps hooks, and bootstrapping.
   - **HTTP Control Plane** (`factory serve --port 8787`) providing REST JSON APIs + a lightweight mobile-ready Human Gate inbox (`GET /`) + `/healthz` + `/metrics`. With an API token set, only `/healthz` and `/auth/me` answer without it.
   - **MCP Server** (`factory mcp`) over JSON-RPC 2.0 stdio so external agents can natively read/advance tickets, log research/knowledge, and trigger ops/gates.
