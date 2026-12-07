# Agent Gateway, Intake Planner & Quality Pack Subsystem

## Source of Truth
- Multi-agent gateway & account pools: `src/runtime/gateway.zig` (`Gateway`, `dispatchWithSandbox`, `AgentAdapter`)
- Requirement decomposer & hidden holdout generator: `src/engine/planner.zig` (`intakeRequirement`)
- Multi-language Paved-Road Quality Pack generator: `src/engine/templates.zig` (`spawnQualityProject`)

## Contracts & Invariants
1. **Decoupled Agent Orchestration**: `Gateway` dispatches across heterogeneous CLI coding agents (`agy`, `gemini`, `codex`, `claude`, `goose`) with role routing groups (`implement`, `review`, `research`), 429/quota cooldown failover.
2. **Three-Way Separation at Intake**: `factory ask` splits founder requirements into public ticket briefs (visible to Implementer) AND hidden black-box `acceptance_script` files locked under `<state_dir>/holdouts/<project_id>/<ticket_id>.sh`.
3. **Quality Inheritance for Child Projects**: `factory spawn --stack zig|rust|go|typescript` stamps layered architecture, `AGENTS.md`, `LESSONS.md`, `docs/subsystems/README.md`, CI workflows, external holdout `suite.sh`, and stack-native lint/AST gates (`zig build check` including `arch-lint` + `DeadFilesDetector` for Zig).
4. **Agent Health Awareness**: `src/engine/agent_health.zig` classifies failures as `quota` (cooldown parsed from `Resets in …`), `auth`, `missing`, or ordinary `task`. Unusable agents get `unavailable_reason` + cooldown in `gateway.json` and are skipped entirely; when every agent is unusable, dispatch returns `error.AllAgentsUnavailable` (ticket untouched, no budget/retry charge) and `kobo loop` skips the pool with a per-agent reason.
5. **Account Pools**: `AgentProfile.account_dir` points a profile at one login (`CODEX_HOME` for codex, `CLAUDE_CONFIG_DIR` for claude), kept under `~/.kobo/accounts/<name>` so the seatbelt sandbox can persist refreshed tokens. Several profiles of one kind with different `account_dir`s form a pool that the routing group fails over across. Quota/auth/missing health is shared by every profile with the same `(kind, account_dir, bin)`, so one exhausted account cools down all its roles at once. Add an account with `CODEX_HOME=~/.kobo/accounts/codex-2 codex login` and a profile pointing at it.
6. **Session Continuity**: CLI adapters live in `src/runtime/agent_cli.zig`. A retried `implement` step (e.g. after a verify failure) continues the previous session when the same profile ran the last agent step in that ticket's sandbox (`<sandbox>/session.last`). claude uses `-c` and gemini uses `--resume latest`. Both are cwd-scoped, and each ticket has its own workspace. A review in between, a failover to another profile, or a codex/agy profile starts fresh.

## Verification
- `zig build test` (`runtime.gateway`, `runtime.agent_cli`, `engine.planner`, `engine.templates`)
