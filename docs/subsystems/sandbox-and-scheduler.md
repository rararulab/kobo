# Sandbox & Parallel Scheduler Subsystem

## Source of Truth
- Pluggable sandbox drivers: `src/runtime/sandbox.zig` (`BackendDriver`, `provision`, `execInSandbox`, `buildMacosSeatbeltProfile`, `fetchVerifiedCommitToHost`)
- Pure scheduler queue: `src/engine/scheduler.zig` (`ScheduleQueue`, `countRunnable`, `countStage`)
- Parallel worker pool & verify slot serialization: `src/runtime/pool.zig` (`runParallelPool`, `workerLoop`)

## Contracts & Invariants
1. **Isolated Workspace Clones**: Each ticket runs in `<state_dir>/sandboxes/<ticket_id>/workspace` created via `git clone --no-hardlinks` (zero shared `.git` hooks with host). Verified commits are pulled back exclusively by trusted host code via `fetchVerifiedCommitToHost`.
2. **Kernel/Container Boundaries**: Supports `docker` (`--cap-drop=ALL`, `--security-opt=no-new-privileges:true`, CPU/RAM/PIDs caps), `k8s` (hardened non-root Job manifests), and macOS `seatbelt` (`(deny file-write*)` outside sandbox root + toolchain cache allowlist `~/.cache/zig`, `~/.bun`, `~/.gemini`, `~/.codex` + `(deny file-read*)` on `<state_dir>/holdouts` during implementation).
3. **Parallel Coding, Serialized Heavy Verification**: Workers unlock `ledger_mutex` during slow agent I/O so multiple tickets code concurrently, while acquiring `verify_mutex` during heavy `verifying`/`holdout` suites so full builds never thrash a single host machine.

## Verification
- `zig build test` (`runtime.sandbox`, `engine.scheduler`, `runtime.pool`)
