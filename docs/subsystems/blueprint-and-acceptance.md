# Blueprint & Acceptance Subsystem

## Source of Truth
- Pure state machine & SHA pinning: `src/core/transition.zig` (`isLegalTransition`, `isShaPinnedForRelease`, `onImplement`, `onVerify`, `onReview`, `onHoldout`, `onRelease`)
- Stage orchestration: `src/engine/blueprint.zig` (`tickTicket`, `stepImplementing`, `stepVerifying`, `stepReviewing`, `stepHoldout`, `stepReleasing`)
- Anti-tamper guard & external holdout runner: `src/engine/acceptance.zig` (`auditWorkspaceDiff`, `runExternalHoldouts`, `verifyRedGreenOnBase`)
- Nightly audit & 3-strikes graduation: `src/engine/audit.zig` (`runNightlyAudit`)
- Safe A/B binary canary self-upgrade & daemon restart: `src/engine/self_upgrade.zig` (`SelfUpgradeMachine`, `.restart_fail`, `renderLaunchdPlist`), `src/runtime/lifecycle.zig` (`runSelfUpgrade`), `src/runtime/daemon_ops.zig` (`restartAndVerify`, `kickstartOnly`), `tools/self_upgrade.sh`, `tools/restart_kobo_api.sh`
- Web console continuous deployment & auto-rollback: `.github/workflows/deploy-web.yml`

## Contracts & Invariants
1. **No Gate Skipping**: `queued -> implementing -> verifying -> reviewing -> holdout -> releasing -> live` is enforced by paired `limits.assert(transition.isLegalTransition(...))`.
2. **Exact SHA Pinning (`--match-head-commit`)**: Every candidate produced in `stepImplementing` clears `verified_sha`, `reviewed_sha`, and `holdout_sha`. Each subsequent gate stamps its SHA; `stepReleasing` refuses to ship unless all three match `candidate_sha`.
3. **Tamper-Proof Protected Paths**: Before invoking the LLM reviewer, `auditWorkspaceDiff` inspects candidate git diffs. Non-maintenance/non-bootstrap tickets modifying `holdout/`, `tools/`, `src/tools/`, `.agents/skills/`, `.github/workflows/`, `INVARIANTS.md`, or `docs/ZIG_STANDARDS.md` immediately trip a `.compliance_security` Human Gate.
4. **External Isolated Holdouts + Red-Green Proof**: Hidden scripts live under `<state_dir>/holdouts/<project_id>/` and are kernel-denied for read during implementation. Bug/incident tickets with a `<ticket_id>.sh` scenario must fail on unmodified `origin/HEAD` before passing on the candidate.
5. **Autonomous Production CD & Self-Upgrade Rollback**: After `kobo self-upgrade` atomically swaps `kobo.next -> kobo.live` on macOS, if `com.rararulab.kobo-api` is installed it kickstarts `gui/<uid>/com.rararulab.kobo-api` and polls `http://127.0.0.1:8787/healthz` for HTTP 200 within 10s; any restart or healthz failure atomically rolls back `kobo.live` from `kobo.prev` and re-kickstarts the daemon (or removes `kobo.live` on an initial swap with no prior binary), and transitions `SelfUpgradeMachine` via `.restart_fail`. Web deploys (`.github/workflows/deploy-web.yml`) fail closed when `CLOUDFLARE_API_TOKEN` is absent and run `wrangler rollback --yes` on smoke failure.

## Verification
- `zig build check`
- `./holdout/verify.sh`
- `cd web && bun run check`
