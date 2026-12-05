# Subsystem Design References

Modeled on `yetone/magpie`'s living subsystem index. Before editing a subsystem, read its reference and verify the linked source files. Keep each fact in one reference and link to real symbols rather than duplicating volatile code.

| Subsystem | Scope & Source of Truth | Reference |
| --- | --- | --- |
| **Blueprint & Acceptance** | `src/core/transition.zig`, `src/engine/blueprint.zig`, `src/engine/acceptance.zig`, `src/engine/audit.zig` | [blueprint-and-acceptance.md](blueprint-and-acceptance.md) |
| **Sandbox & Parallel Scheduler** | `src/runtime/sandbox.zig`, `src/engine/scheduler.zig`, `src/runtime/worktree.zig` | [sandbox-and-scheduler.md](sandbox-and-scheduler.md) |
| **Agent Gateway & Intake Planner** | `src/runtime/gateway.zig`, `src/engine/agent_health.zig`, `src/engine/planner.zig`, `src/engine/templates.zig` | [gateway-and-intake.md](gateway-and-intake.md) |

## Rules for Updating References

1. Update the owning subsystem doc in the same commit whenever a change alters responsibilities, state transitions, failure modes, or security boundaries.
2. Internal refactors that preserve documented contracts do not require prose changes.
3. Describe **before/after observable behavior** and cite exact verification commands run (explicitly mark any check not run).
