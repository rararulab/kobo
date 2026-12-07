#!/bin/sh
# Continuous deployment from inside the cluster (replaces the macOS self-upgrade): if GHCR has an
# image for a newer main commit whose `verify` CI job (zig build check + holdout) passed, point every Kobo deployment at it.
set -eu
REPO="${KOBO_GH_REPO:-rararulab/kobo}"
NS="${KOBO_NAMESPACE:-kobo}"
cur="${KOBO_IMAGE_SHA:-dev}"
head="$(gh api "repos/$REPO/commits/main" -q .sha 2>/dev/null || true)"
[ -n "$head" ] && [ "$head" != "$cur" ] || exit 0
# Newest main commit that has an image; web-only commits publish none, so walk back a little.
for sha in $(gh api "repos/$REPO/commits?sha=main&per_page=15" -q '.[].sha'); do
  [ "$sha" = "$cur" ] && exit 0
  tagged="$(gh api "orgs/${REPO%%/*}/packages/container/${REPO##*/}/versions?per_page=30" \
    -q "[.[] | select(.metadata.container.tags | any(. == \"$sha\"))] | length" 2>/dev/null || echo 0)"
  [ "$tagged" -gt 0 ] || continue
  ci="$(gh api "repos/$REPO/commits/$sha/check-runs?per_page=50" \
    -q '[.check_runs[] | select(.name == "verify") | .conclusion] | if length == 0 then "none" elif all(. == "success") then "success" else "pending" end' 2>/dev/null || echo pending)"
  if [ "$ci" != "success" ]; then echo "[rollout] $sha image ready but CI is $ci; waiting"; exit 0; fi
  echo "[rollout] $cur -> $sha"
  for d in kobo-api kobo-coordinator kobo-worker; do
    kubectl -n "$NS" set image "deployment/$d" "kobo=ghcr.io/$REPO:$sha" >/dev/null
  done
  exit 0
done
