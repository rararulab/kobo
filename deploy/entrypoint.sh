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
WAKE_POLL="${KOBO_WAKE_POLL:-5}" # seconds between `kobo wake check` polls while idle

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
# The home project keeps its autonomy: its planner tickets start without a plan_approval gate.
# Written only on a change; KOBO_HOME_AUTO_APPROVE_PLANS=off puts it behind the gate too.
kobo --state-dir "$STATE" project auto-approve-plans "${KOBO_PROJECT_ID:-META}" "${KOBO_HOME_AUTO_APPROVE_PLANS:-on}" || true

# KOBO_SANDBOX=k8s runs every agent/verify step in its own pod, on this container's own image.
if [ -n "${KUBERNETES_SERVICE_HOST:-}" ] && [ -n "${KOBO_IMAGE_SHA:-}" ]; then
  export KOBO_SANDBOX_IMAGE="${KOBO_SANDBOX_IMAGE:-ghcr.io/rararulab/kobo:$KOBO_IMAGE_SHA}"
fi

# This shell is PID 1 and gets the rollout's SIGTERM. Start no new cycle, and let the running kobo
# finish its step (cutting one leaves its run open and its sandbox pod behind) until the pod's
# terminationGracePeriodSeconds runs out. kobo itself never sees the signal.
stopping=0
trap 'stopping=1; echo "[kobo] stop requested: finishing the current cycle, starting no new one"' TERM INT

# Runs a command in the background and waits for it: a trapped signal interrupts `wait`, so keep
# waiting until the child is gone.
run() {
  "$@" &
  child=$!
  while kill -0 "$child" 2>/dev/null; do wait "$child" || true; done
}

# Sleeps INTERVAL seconds in 1s slices. Returns early on a stop, or when the API asked for a cycle
# (it only records a wake request in k8s; `kobo wake check` takes it, so one idle pod answers).
nap() {
  i=0
  while [ "$i" -lt "$INTERVAL" ] && [ "$stopping" -eq 0 ]; do
    sleep 1 & wait $! || true
    i=$((i + 1))
    if [ $((i % WAKE_POLL)) -eq 0 ] && [ "$(kobo --state-dir "$STATE" wake check 2>/dev/null)" = "wake" ]; then
      echo "[kobo] woken by an API request"
      return 0
    fi
  done
}

role="${1:-worker}"
case "$role" in
  api)
    exec kobo --state-dir "$STATE" serve --host 0.0.0.0 --port "${KOBO_PORT:-8787}"
    ;;
  coordinator)
    while [ "$stopping" -eq 0 ]; do
      git pull --ff-only -q origin main || echo "[kobo] git pull failed; continuing on local HEAD"
      run kobo --state-dir "$STATE" loop --once --ci-sync --issue-sync --audit --concurrency "${KOBO_CONCURRENCY:-2}"
      if [ -n "${KUBERNETES_SERVICE_HOST:-}" ]; then
        # Sandbox pods outlive their run only if a worker died mid-run (or hit activeDeadline).
        kubectl delete pod -l app.kubernetes.io/component=sandbox \
          --field-selector=status.phase!=Running,status.phase!=Pending --ignore-not-found >/dev/null 2>&1 || true
        # Still running, but no worker holds their ticket's lease any more.
        run kobo --state-dir "$STATE" sandbox gc-pods
        # Per-profile agent connection (CLI, secret keys, home login) for the console; kv agent_connect.
        kobo --state-dir "$STATE" agent status --save >/dev/null 2>&1 || true
      fi
      if [ -n "${KOBO_TELEMETRY_URL:-}" ]; then
        kobo --state-dir "$STATE" telemetry push --node "${KOBO_NODE_NAME:-cloud}" || true
      fi
      nap
    done
    ;;
  worker)
    while [ "$stopping" -eq 0 ]; do
      run kobo --state-dir "$STATE" loop --once --concurrency "${KOBO_CONCURRENCY:-2}"
      nap
    done
    ;;
  *)
    exec kobo --state-dir "$STATE" "$@"
    ;;
esac
