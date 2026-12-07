#!/bin/sh
# Roles share one volume (/work): the repo checkout and its .factory state, incl. kobo.db.
#   api          kobo serve (the console's upstream)
#   coordinator  one per deployment: GitHub/CI sync, audit, then a pool cycle
#   worker       any number: pool cycles only; leases keep them off each other's tickets
set -eu
: "${KOBO_REPO:?set KOBO_REPO, e.g. https://github.com/rararulab/kobo.git}"
REPO_DIR="${KOBO_WORK:-/work}/repo"
STATE="$REPO_DIR/.factory"
INTERVAL="${KOBO_INTERVAL:-60}"

# GH_TOKEN doubles as the git credential, so private repos clone and PRs push.
if [ -n "${GH_TOKEN:-}" ]; then gh auth setup-git >/dev/null 2>&1 || true; fi
if [ ! -d "$REPO_DIR/.git" ]; then
  # Several containers start at once: only the one that wins the mkdir clones.
  LOCK="${KOBO_WORK:-/work}/.clone.lock"
  if mkdir "$LOCK" 2>/dev/null; then
    trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT
    git clone "$KOBO_REPO" "$REPO_DIR.tmp" && mv "$REPO_DIR.tmp" "$REPO_DIR" || { rm -rf "$REPO_DIR.tmp"; echo "[kobo] clone of $KOBO_REPO failed (private repo needs GH_TOKEN)"; exit 1; }
    rmdir "$LOCK"; trap - EXIT
  else
    i=0; while [ ! -d "$REPO_DIR/.git" ] && [ $i -lt 120 ]; do sleep 5; i=$((i+1)); done
    [ -d "$REPO_DIR/.git" ] || { echo "[kobo] gave up waiting for the repo clone"; exit 1; }
  fi
fi
cd "$REPO_DIR"
# First start on a fresh volume: register the repo itself as the project the factory works on.
if kobo --state-dir "$STATE" db stats 2>/dev/null | grep -q 'projects=0'; then
  kobo --state-dir "$STATE" project register "${KOBO_PROJECT_ID:-META}" "${KOBO_PROJECT_NAME:-Kobo Control Plane}" . \
    --budget "${KOBO_PROJECT_BUDGET_CENTS:-30000}" || true # a racing container may have registered it first
fi

role="${1:-worker}"
case "$role" in
  api)
    exec kobo --state-dir "$STATE" serve --host 0.0.0.0 --port "${KOBO_PORT:-8787}"
    ;;
  coordinator)
    while :; do
      git pull --ff-only -q origin main || echo "[kobo] git pull failed; continuing on local HEAD"
      kobo --state-dir "$STATE" loop --once --ci-sync --issue-sync --audit --concurrency "${KOBO_CONCURRENCY:-2}" || true
      # In k8s the coordinator also rolls the deployment forward to newer green images.
      if [ -n "${KUBERNETES_SERVICE_HOST:-}" ]; then kobo-rollout || true; fi
      if [ -n "${KOBO_TELEMETRY_URL:-}" ]; then
        kobo --state-dir "$STATE" telemetry push --node "${KOBO_NODE_NAME:-cloud}" || true
      fi
      sleep "$INTERVAL"
    done
    ;;
  worker)
    while :; do
      kobo --state-dir "$STATE" loop --once --concurrency "${KOBO_CONCURRENCY:-2}" || true
      sleep "$INTERVAL"
    done
    ;;
  *)
    exec kobo --state-dir "$STATE" "$@"
    ;;
esac
