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

# Idempotency guard: if this ticket's branch was already squash-merged, succeed immediately.
MERGED_URL="$(gh pr list --head "${BRANCH}" --state merged --limit 1 --json url --jq '.[0].url // empty' 2>/dev/null || true)"
if [ -n "$MERGED_URL" ]; then
  echo "[pr-release] Already merged: ${MERGED_URL}"
  git fetch --prune origin "${BASE_BRANCH}" >/dev/null 2>&1 || true
  exit 0
fi

HEAD_SHA="$(git rev-parse --verify "refs/heads/${BRANCH}")"

echo "[pr-release] Fetching latest origin refs for ${BASE_BRANCH} and ${BRANCH}..."
git fetch --prune origin "${BASE_BRANCH}" >/dev/null 2>&1 || true
git fetch --prune origin "${BRANCH}" >/dev/null 2>&1 || true

echo "[pr-release] Pushing ${BRANCH} (${HEAD_SHA}) -> origin..."
if git rev-parse --verify "refs/remotes/origin/${BRANCH}" >/dev/null 2>&1; then
  git push --force-with-lease -u origin "${BRANCH}"
else
  git push -u origin "${BRANCH}"
fi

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

echo "[pr-release] Watching remote CI checks..."
gh pr checks "${BRANCH}" --watch --interval 15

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
