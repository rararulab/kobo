# Blueprint & Acceptance Subsystem

## Source of Truth
- Pure state machine & SHA pinning: `src/core/transition.zig` (`isLegalTransition`, `isShaPinnedForRelease`, `onImplement`, `onVerify`, `onReview`, `onHoldout`, `onRelease`)
- Stage orchestration: `src/engine/blueprint.zig` (`tickTicket`, `stepImplementing`, `stepVerifying`, `stepReviewing`, `stepHoldout`, `stepReleasing`)
- Anti-tamper guard & external holdout runner: `src/engine/acceptance.zig` (`auditWorkspaceDiff`, `runExternalHoldouts`, `verifyRedGreenOnBase`)
- Nightly audit & 3-strikes graduation: `src/engine/audit.zig` (`runNightlyAudit`)
- Magpie-style GitHub Issue lifecycle feedback: `src/engine/github.zig` (`planStageFeedback`, `planPrOpenFeedback`), `src/runtime/github_io.zig` (`updateIssueLifecycle`, `updateIssueLifecycleInDir`), `src/runtime/driver.zig` (`maybeSyncGitHubIssueLifecycle`)
- Safe A/B binary canary self-upgrade with SHA dedup: `src/engine/self_upgrade.zig` (`shouldSkipUpgrade`, `renderLaunchdPlist`), `src/runtime/self_upgrade_io.zig` (`runSelfUpgrade`), `tools/kobo_loop_wrapper.sh`

## Contracts & Invariants
1. **No Gate Skipping**: `queued -> implementing -> verifying -> reviewing -> holdout -> releasing -> live` is enforced by paired `limits.assert(transition.isLegalTransition(...))`.
2. **Exact SHA Pinning (`--match-head-commit`)**: Every candidate produced in `stepImplementing` clears `verified_sha`, `reviewed_sha`, and `holdout_sha`. Each subsequent gate stamps its SHA; `stepReleasing` refuses to ship unless all three match `candidate_sha`.
3. **Tamper-Proof Protected Paths**: Before invoking the LLM reviewer, `auditWorkspaceDiff` inspects candidate git diffs. Non-maintenance/non-bootstrap tickets modifying `holdout/`, `tools/`, `src/tools/`, `.agents/skills/`, `.github/workflows/`, `INVARIANTS.md`, or `docs/ZIG_STANDARDS.md` immediately trip a `.compliance_security` Human Gate.
4. **External Isolated Holdouts + Red-Green Proof**: Hidden scripts live under `<state_dir>/holdouts/<project_id>/` and are kernel-denied for read during implementation. Bug/incident tickets with a `<ticket_id>.sh` scenario must fail on unmodified `origin/HEAD` before passing on the candidate.

## Verification
- `zig build check`
- `./holdout/verify.sh`
