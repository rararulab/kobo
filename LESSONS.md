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
- **Mechanical Guard (Graduated)**: `src/engine/acceptance.zig` (`verifyRedGreenOnBase`) runs ticket holdout scripts on `origin/HEAD` first and rejects any bug/incident holdout that already passes on base.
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
