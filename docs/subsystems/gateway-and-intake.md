# Agent Gateway, Intake Planner & Quality Pack Subsystem

## Source of Truth
- Multi-agent gateway & Magpie bridge: `src/runtime/gateway.zig` (`Gateway`, `dispatchWithSandbox`, `AgentAdapter`)
- Requirement decomposer & hidden holdout generator: `src/engine/planner.zig` (`intakeRequirement`)
- Multi-language Paved-Road Quality Pack generator: `src/engine/templates.zig` (`spawnQualityProject`)

## Contracts & Invariants
1. **Decoupled Agent Orchestration**: `Gateway` dispatches across heterogeneous CLI coding agents (`agy`, `gemini`, `codex`, `claude`, `goose`) with role routing groups (`implement`, `review`, `research`), 429/quota cooldown failover, and optional `yetone/magpie` LLM proxy injection below.
2. **Three-Way Separation at Intake**: `factory ask` splits founder requirements into public ticket briefs (visible to Implementer) AND hidden black-box `acceptance_script` files locked under `<state_dir>/holdouts/<project_id>/<ticket_id>.sh`.
3. **Quality Inheritance for Child Projects**: `factory spawn --stack zig|rust|go|typescript` stamps layered architecture, `AGENTS.md`, `LESSONS.md`, `docs/subsystems/README.md`, CI workflows, external holdout `suite.sh`, and stack-native lint/AST gates (`zig build check` including `arch-lint` + `DeadFilesDetector` for Zig).
4. **Agent Health Awareness**: `src/engine/agent_health.zig` classifies failures as `quota` (cooldown parsed from `Resets in …`), `auth`, `missing`, or ordinary `task`. Unusable agents get `unavailable_reason` + cooldown in `gateway.json` and are skipped entirely; when every agent is unusable, dispatch returns `error.AllAgentsUnavailable` (ticket untouched, no budget/retry charge) and `kobo loop` skips the pool with a per-agent reason.

## Verification
- `zig build test` (`runtime.gateway`, `engine.planner`, `engine.templates`)
