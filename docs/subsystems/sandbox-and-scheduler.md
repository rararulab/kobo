# Sandbox & Parallel Scheduler Subsystem

## Source of Truth
- Pluggable sandbox drivers: `src/runtime/sandbox.zig` (`BackendDriver`, `provision`, `execInSandbox`, `buildMacosSeatbeltProfile`, `fetchVerifiedCommitToHost`)
- Pure scheduler queue: `src/engine/scheduler.zig` (`ScheduleQueue`, `isClaimable`, `depsSatisfied`, `countRunnable`, `countStage`)
- Parallel worker pool & verify slot serialization: `src/runtime/pool.zig` (`runParallelPool`, `workerLoop`)

## Contracts & Invariants
1. **Isolated Workspace Clones**: Each ticket runs in `<state_dir>/sandboxes/<ticket_id>/workspace` created via `git clone --no-hardlinks` (zero shared `.git` hooks with host). Verified commits are pulled back exclusively by trusted host code via `fetchVerifiedCommitToHost`. A reused workspace (a retry) is refreshed before implement (`refreshWorkspace`, decisions in `engine/workspace_refresh.zig`): the host pushes its default branch in as `origin/<branch>` with the workspace's hooks off, and the rebase runs inside the sandbox; a conflict aborts the rebase and becomes the first section of the implement prompt plus a `sandbox.rebase_conflict` event. In k8s, an agent pod mounts `agent-homes/<profile>` as `$HOME` when it exists on the volume, else the shared `agent-home`.
2. **Kernel/Container Boundaries**: Supports `docker` (`--cap-drop=ALL`, `--security-opt=no-new-privileges:true`, CPU/RAM/PIDs caps), `k8s` (hardened non-root Job manifests), and macOS `seatbelt` (`(deny file-write*)` outside sandbox root + `(deny file-read*)` on `<state_dir>/kobo.db{,-wal,-shm}` and `<state_dir>/holdout-runs` (legacy holdout run dirs) during implementation; docker and k8s mount only the ticket workspace).
3. **Parallel Coding, Serialized Heavy Verification**: Workers unlock `ledger_mutex` during slow agent I/O so multiple tickets code concurrently, while acquiring `verify_mutex` during heavy `verifying`/`holdout` suites so full builds never thrash a single host machine.
4. **Dependency Gating**: A ticket with `blocked_by` is claimed only after every listed ticket is `.live`. The planner writes it from `depends_on` and keeps only backward references, so plans cannot form cycles. A failed or cancelled dependency keeps blocking until a human re-plans. Unknown ids never block.
5. **Quota-Aware Claims**: When every member of a gateway routing group is cooling down (quota/auth), tickets in the stages that dispatch to it (`queued`/`implementing` → `implement`, `reviewing` → `review`, `researching` → `research`) stay unclaimed for the cycle. Agent-free stages keep moving.
6. **Worker Leases**: Before running a ticket, a worker takes a row in `leases` (`owner` = `<host>:<random>`, 30 min TTL) and renews it before every step; a failed renewal (the lease expired and another worker took it) stops this worker on that ticket. SQL lives in `src/runtime/store_queues.zig`, reached only through `Store`. Other worker processes skip a leased ticket, a crashed worker's tickets free up when the lease expires, and the console shows who holds what (`telemetry.leases`). A step's outcome is applied with refreshed id counters (`driver.applyAndSave`), so gates, research, and release ids do not collide across processes.

## Verification
- `zig build test` (`runtime.sandbox`, `engine.scheduler`, `runtime.pool`)
