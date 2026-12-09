# Blueprint & Acceptance Subsystem

## Source of Truth
- Pure state machine & SHA pinning: `src/core/transition.zig` (`isLegalTransition`, `isShaPinnedForRelease`, `onImplement`, `onVerify`, `onReview`, `onHoldout`, `onRelease`)
- Stage orchestration: `src/engine/blueprint.zig` (`tickTicket`, `stepImplementing`, `stepVerifying`, `stepReviewing`, `stepHoldout`, `stepReleasing`)
- Anti-tamper guard & external holdout runner: `src/engine/blueprint/acceptance.zig` (`auditWorkspaceDiff`, `runExternalHoldouts`, `verifyRedGreenOnBase`)
- Nightly audit & 3-strikes graduation: `src/engine/ops/audit.zig` (`runNightlyAudit`)
- Safe A/B binary canary self-upgrade: `src/engine/self_upgrade.zig` (`runSelfUpgrade`, `renderLaunchdPlist`), `tools/self_upgrade.sh`

## Contracts & Invariants
1. **No Gate Skipping**: `queued -> implementing -> verifying -> reviewing -> holdout -> releasing -> live` is enforced by paired `limits.assert(transition.isLegalTransition(...))`.
2. **Exact SHA Pinning (`--match-head-commit`)**: Every candidate produced in `stepImplementing` clears `verified_sha`, `reviewed_sha`, and `holdout_sha`. Each subsequent gate stamps its SHA; `stepReleasing` refuses to ship unless all three match `candidate_sha`.
3. **Tamper-Proof Protected Paths**: Before invoking the LLM reviewer, `auditWorkspaceDiff` inspects candidate git diffs. Non-maintenance/non-bootstrap tickets modifying `holdout/`, `tools/`, `src/tools/`, `.agents/skills/`, `.github/workflows/`, `INVARIANTS.md`, or `docs/ZIG_STANDARDS.md` immediately trip a `.compliance_security` Human Gate.
4. **External Isolated Holdouts + Red-Green Proof**: Hidden scripts live in the store's `holdouts` table (`project_id`, `name`), which no sandbox can reach. The scripts are model-written, so a holdout run passes each one inline (`sh -c`) to the ticket's sandbox, like implement (`holdout_io.ScriptRunner`); nothing is written to disk and the worker's secrets never reach them. The Red-Green base checkout sits beside the workspace inside the sandbox root. Opening the store moves a legacy `<state_dir>/holdouts/` tree into the table once (renamed `holdouts.imported`). Bug/incident tickets with a `<ticket_id>.sh` scenario must fail on unmodified `origin/HEAD` before passing on the candidate.
5. **Release Failure Feedback & Breaker**: A rejected GitOps release stores the release log tail (incl. failing CI job log) in `last_error`, which the next implementation prompt includes. `release_retries` (not reset by verify/holdout success) trips `releasing -> researching` at `max_verify_retries`.
6. **Bounded Subprocesses**: Every agent/verify/release subprocess is killed after `limits.max_subprocess_seconds`; a hung agent must never hold `loop.lock` indefinitely.
7. **Explicit Verdicts, Not Exit Codes**: Review passes only when the reviewer's output ends with `KOBO_VERDICT: APPROVE` (`src/engine/blueprint/review.zig`); `KOBO_VERDICT: REJECT <reason>`, a missing/malformed line ("no verdict"), or a non-zero exit rejects, and the reason goes into `last_error`. Research dispatches the `research` agent group in the ticket's workspace and passes only on `KOBO_RESEARCH: RESOLVED <summary>` (`BLOCKED <reason>` or anything else fails the round); its notes are written under the workspace's `adr_dir`. Shell overrides (`--review-cmd`, `--research-cmd`) must print the same lines.
8. **No Release Command, No Live**: A project without a deploy command (`gitops_deploy_cmd`) never reaches `live`: the release step opens a `strategic_decision` Human Gate ("project X has no release command configured"). `kobo project adopt` sets ventures to the image's `/usr/local/share/kobo/pr_release.sh`.
9. **Per-Project Agent Context**: Implement/review/research prompts name the project's own `agent_docs` and `stack` (`src/engine/agent/context.zig`). `META` with none configured keeps Kobo's SPEC/INVARIANTS/LESSONS/ZIG_STANDARDS/skills; adopt detects the stack from `build.zig`/`Cargo.toml`/`go.mod`/`package.json` and the docs from `AGENTS.md`/`README.md`.

## Verification
- `zig build check`
- `./holdout/verify.sh`
