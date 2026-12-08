#!/bin/sh
# Kobo GitOps PR Release Hook:
# Pushes candidate branch, builds a human-readable PR title & Markdown description
# (summary, linked issue, commits, diff stat, verification checklist), watches remote CI,
# and squash-merges with --match-head-commit (Magpie SHA-pinning invariant).
#
# Usage:
#   ./tools/pr_release.sh <ticket_id> [base_branch]
# Exit 75: GitHub never started the failed checks (no Actions minutes, failed payment). Nothing was
# verified and nothing merged; Kobo keeps the ticket in `releasing` and tries again later.
set -eu

# Run ids of the PR's failed or cancelled checks, one per line.
failed_runs() {
  gh pr checks "$1" --json bucket,link \
    --jq '.[] | select(.bucket == "fail" or .bucket == "cancel") | .link | capture("/actions/runs/(?<id>[0-9]+)").id' 2>/dev/null | sort -u || true
}

# True when every run given was never started. Same rule as `classifyJobs` in src/engine/ci_outage.zig.
never_started() {
  [ "$#" -gt 0 ] || return 1
  for run in "$@"; do
    verdict="$(gh run view "$run" --json jobs --jq '
      [.jobs[] | select(.conclusion != "skipped")] as $jobs
      | [$jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "startup_failure")] as $failed
      | (if ($failed | length) > 0 then $failed else $jobs end) as $j
      | ($j | length) > 0 and all($j[]; (.steps | length) == 0)' 2>/dev/null || true)"
    [ "$verdict" = "true" ] || return 1
  done
}

TICKET_ID="${1:-${KOBO_TICKET_ID:-}}"
BASE_BRANCH="${2:-main}"

if [ -z "$TICKET_ID" ]; then
  echo "[pr-release] ERROR: missing ticket_id argument or KOBO_TICKET_ID env" >&2
  exit 2
fi

BRANCH="factory/${TICKET_ID}"

# Idempotency guard: if this ticket's branch was already squash-merged, succeed immediately.
MERGED_URL="$(gh pr list --head "${BRANCH}" --state merged --limit 1 --json url --jq '.[0].url // empty' 2>/dev/null || true)"
if [ -n "$MERGED_URL" ]; then
  echo "[pr-release] Already merged: ${MERGED_URL}"
  git fetch --prune origin "${BASE_BRANCH}" >/dev/null 2>&1 || true
  exit 0
fi

HEAD_SHA="$(git rev-parse --verify "refs/heads/${BRANCH}")"
SHORT_SHA="$(git rev-parse --short "refs/heads/${BRANCH}")"

echo "[pr-release] Fetching latest origin refs for ${BASE_BRANCH} and ${BRANCH}..."
git fetch --prune origin "${BASE_BRANCH}" >/dev/null 2>&1 || true
git fetch --prune origin "${BRANCH}" >/dev/null 2>&1 || true

echo "[pr-release] Pushing ${BRANCH} (${HEAD_SHA}) -> origin..."
if git rev-parse --verify "refs/remotes/origin/${BRANCH}" >/dev/null 2>&1; then
  git push --force-with-lease -u origin "${BRANCH}"
else
  git push -u origin "${BRANCH}"
fi

# Build human-readable conventional PR title & structured Markdown description.
KIND="${KOBO_TICKET_KIND:-feature}"
PRIO="${KOBO_TICKET_PRIORITY:-P2}"
case "$KIND" in
  bug|incident) CONV="fix" ;;
  research) CONV="docs" ;;
  maintenance|bootstrap) CONV="chore" ;;
  *) CONV="feat" ;;
esac

RAW_TITLE="${KOBO_TICKET_TITLE:-}"
if [ -z "$RAW_TITLE" ]; then
  RAW_TITLE="$(git log -1 --pretty=%s "refs/heads/${BRANCH}" 2>/dev/null || echo "${TICKET_ID}")"
fi

# Extract optional [GH#N] issue link and clean title for human scanning.
ISSUE_NUM="$(printf '%s\n%s' "${RAW_TITLE}" "${KOBO_TICKET_BRIEF:-}" | sed -n 's/.*\[GH#\([0-9][0-9]*\)\].*/\1/p' | head -n 1)"
if [ -z "$ISSUE_NUM" ]; then
  ISSUE_NUM="$(printf '%s' "${KOBO_TICKET_BRIEF:-}" | sed -n 's/.*GitHub Issue #\([0-9][0-9]*\).*/\1/p' | head -n 1)"
fi
CLEAN_TITLE="$(printf '%s' "${RAW_TITLE}" | sed -E 's/^\[GH#[0-9]+\][[:space:]]*//; s/^kobo\([^)]*\):[[:space:]]*//')"
PR_TITLE="${CONV}(${TICKET_ID}): ${CLEAN_TITLE}"
if [ "${#PR_TITLE}" -gt 96 ]; then
  PR_TITLE="$(printf '%.93s...' "${PR_TITLE}")"
fi

COMMITS_MD="$(git log --no-merges --pretty='- `%h` %s' "origin/${BASE_BRANCH}..refs/heads/${BRANCH}" 2>/dev/null | head -n 15 || true)"
[ -n "$COMMITS_MD" ] || COMMITS_MD="- \`${SHORT_SHA}\` ${CLEAN_TITLE}"

DIFF_STAT="$(git diff --stat "origin/${BASE_BRANCH}...refs/heads/${BRANCH}" 2>/dev/null | tail -n 30 || true)"
[ -n "$DIFF_STAT" ] || DIFF_STAT="(diff stat unavailable)"

SUMMARY_TEXT="${KOBO_TICKET_BRIEF:-${CLEAN_TITLE}}"
CLOSES_LINE=""
if [ -n "$ISSUE_NUM" ]; then
  CLOSES_LINE="
Closes #${ISSUE_NUM}"
fi

BODY_FILE="$(mktemp "${TMPDIR:-/tmp}/kobo-pr-body.XXXXXX")"
trap 'rm -f "$BODY_FILE"' EXIT
cat > "$BODY_FILE" <<EOF
## Summary

${SUMMARY_TEXT}${CLOSES_LINE}

## What Changed

### Commits
${COMMITS_MD}

### Files Changed
\`\`\`text
${DIFF_STAT}
\`\`\`

## Verification
- [x] Local build, AST lint & unit/DST suite passed (\`zig build check\`)
- [x] Independent agent review approved on \`${SHORT_SHA}\`
- [x] External black-box holdout passed (\`./holdout/verify.sh\`)
- [ ] Remote GitHub Actions CI green (required before \`--match-head-commit\` auto-merge)

<details>
<summary>Kobo Release Metadata</summary>

| Field | Value |
| :--- | :--- |
| Ticket | \`${TICKET_ID}\` (\`${KIND}\`, \`${PRIO}\`) |
| Branch | \`${BRANCH}\` → \`${BASE_BRANCH}\` |
| Pinned Head SHA | \`${HEAD_SHA}\` |

</details>
EOF

PR_URL="$(gh pr view "${BRANCH}" --json url --jq .url 2>/dev/null || true)"
if [ -z "$PR_URL" ]; then
  echo "[pr-release] Opening PR ${BRANCH} -> ${BASE_BRANCH}..."
  PR_URL="$(gh pr create \
    --base "${BASE_BRANCH}" \
    --head "${BRANCH}" \
    --title "${PR_TITLE}" \
    --body-file "${BODY_FILE}")"
else
  gh pr edit "${BRANCH}" --title "${PR_TITLE}" --body-file "${BODY_FILE}" >/dev/null 2>&1 || true
fi
echo "[pr-release] PR: ${PR_URL}"

# Fail fast if GitHub reports merge conflicts (GitHub Actions will not run PR checks on DIRTY branches).
MERGEABLE="$(gh pr view "${BRANCH}" --json mergeable --jq .mergeable 2>/dev/null || true)"
if [ "$MERGEABLE" = "CONFLICTING" ]; then
  echo "[pr-release] ERROR: PR ${PR_URL} has merge conflicts with ${BASE_BRANCH}; rebase candidate onto origin/${BASE_BRANCH} before release" >&2
  exit 3
fi

echo "[pr-release] Waiting for GitHub Actions checks to register..."
i=0
while [ "$i" -lt 12 ]; do
  if gh pr checks "${BRANCH}" >/dev/null 2>&1; then
    break
  fi
  sleep 3
  i=$((i + 1))
done

# The same commit gets no new runs by itself: re-run the checks a previous try found never started.
RUNS="$(failed_runs "${BRANCH}")"
# shellcheck disable=SC2086 # one word per run id
if never_started $RUNS; then
  echo "[pr-release] Re-running checks GitHub never started..."
  for run in $RUNS; do gh run rerun "$run" || true; done
  sleep 10
fi

echo "[pr-release] Watching remote CI checks..."
if ! gh pr checks "${BRANCH}" --watch --interval 15; then
  RUNS="$(failed_runs "${BRANCH}")"
  # shellcheck disable=SC2086
  if never_started $RUNS; then
    echo "[pr-release] GitHub Actions never started the checks of ${PR_URL}; cannot verify, not merging" >&2
    exit 75
  fi
  # Surface the failing job log last: kobo feeds the tail of this output back to the implementer.
  RUN_ID="$(gh run list --branch "${BRANCH}" --limit 1 --json databaseId --jq '.[0].databaseId' 2>/dev/null || true)"
  if [ -n "$RUN_ID" ]; then
    echo "[pr-release] Remote CI failed; failing job log (run ${RUN_ID}):"
    gh run view "$RUN_ID" --log-failed 2>/dev/null | tail -n 60 || true
  fi
  echo "[pr-release] ERROR: remote CI failed for ${PR_URL}" >&2
  exit 4
fi

echo "[pr-release] Merging PR with --match-head-commit ${HEAD_SHA}..."
gh pr merge "${BRANCH}" --squash --match-head-commit "${HEAD_SHA}" --delete-branch

# Worktree-safe post-merge sync: never attempt `git checkout main` inside a sandbox worktree
# where `main` is already checked out by the parent repository.
git fetch --prune origin "${BASE_BRANCH}" >/dev/null 2>&1 || true
CURRENT_BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
if [ "$CURRENT_BRANCH" = "$BASE_BRANCH" ]; then
  git pull --ff-only origin "${BASE_BRANCH}"
fi
echo "[pr-release] SUCCESS: ${TICKET_ID} merged onto ${BASE_BRANCH}"
