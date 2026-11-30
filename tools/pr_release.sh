#!/bin/sh
# Kobo GitOps PR Release Hook:
# Pushes candidate branch, opens/reuses PR, watches remote GitHub Actions CI,
# and squash-merges with --match-head-commit (Magpie SHA-pinning invariant).
#
# Usage:
#   ./tools/pr_release.sh <ticket_id> [base_branch]
set -eu

TICKET_ID="${1:-${KOBO_TICKET_ID:-}}"
BASE_BRANCH="${2:-main}"

if [ -z "$TICKET_ID" ]; then
  echo "[pr-release] ERROR: missing ticket_id argument or KOBO_TICKET_ID env" >&2
  exit 2
fi

BRANCH="factory/${TICKET_ID}"
HEAD_SHA="$(git rev-parse --verify "refs/heads/${BRANCH}")"

echo "[pr-release] Pushing ${BRANCH} (${HEAD_SHA}) -> origin..."
git push --force-with-lease -u origin "${BRANCH}"

PR_URL="$(gh pr view "${BRANCH}" --json url --jq .url 2>/dev/null || true)"
if [ -z "$PR_URL" ]; then
  echo "[pr-release] Opening PR ${BRANCH} -> ${BASE_BRANCH}..."
  PR_URL="$(gh pr create \
    --base "${BASE_BRANCH}" \
    --head "${BRANCH}" \
    --title "kobo(${TICKET_ID}): autonomous verified release" \
    --body "Pinned candidate SHA: \`${HEAD_SHA}\` (auto-merged only when CI is green and HEAD matches).")"
fi
echo "[pr-release] PR: ${PR_URL}"

echo "[pr-release] Waiting for GitHub Actions checks to register..."
i=0
while [ "$i" -lt 12 ]; do
  if gh pr checks "${BRANCH}" >/dev/null 2>&1; then
    break
  fi
  sleep 3
  i=$((i + 1))
done

echo "[pr-release] Watching remote CI checks..."
gh pr checks "${BRANCH}" --watch --interval 15

echo "[pr-release] Merging PR with --match-head-commit ${HEAD_SHA}..."
gh pr merge "${BRANCH}" --squash --match-head-commit "${HEAD_SHA}" --delete-branch

echo "[pr-release] Fast-forwarding local ${BASE_BRANCH}..."
git fetch origin "${BASE_BRANCH}"
git checkout "${BASE_BRANCH}"
git pull --ff-only origin "${BASE_BRANCH}"
echo "[pr-release] SUCCESS: ${TICKET_ID} merged onto ${BASE_BRANCH}"
