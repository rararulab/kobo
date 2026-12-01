#!/bin/sh
# Safe A/B Canary Self-Upgrade wrapper for Kobo (工房).
# Usage: ./tools/self_upgrade.sh [--state-dir .factory] [--candidate-ref factory/META-T1] [--no-api-restart]
#
# Performs canary build + holdout verification + atomic swap of `kobo.live`.
# On macOS, if launchd service `com.rararulab.kobo-api` is installed, `kobo self-upgrade --run`
# kickstarts `gui/<uid>/com.rararulab.kobo-api`, waits up to 10s for HTTP 200 on
# `http://127.0.0.1:8787/healthz`, and automatically rolls back `kobo.live` + restarts on failure.
set -eu

STATE_DIR=".factory"
CANDIDATE_REF=""
API_SERVICE="${KOBO_API_SERVICE:-com.rararulab.kobo-api}"
HEALTHZ_URL="${KOBO_API_HEALTHZ_URL:-http://127.0.0.1:8787/healthz}"
NO_API_RESTART=0

while [ $# -gt 0 ]; do
  case "$1" in
    --state-dir) STATE_DIR="$2"; shift 2 ;;
    --candidate-ref) CANDIDATE_REF="$2"; shift 2 ;;
    --api-service) API_SERVICE="$2"; shift 2 ;;
    --healthz-url) HEALTHZ_URL="$2"; shift 2 ;;
    --no-api-restart) NO_API_RESTART=1; shift 1 ;;
    *) shift ;;
  esac
done

KOBO_BIN="${KOBO_BIN:-./zig-out/bin/kobo}"
if [ ! -x "$KOBO_BIN" ]; then
  zig build
fi

if [ -n "$CANDIDATE_REF" ]; then
  echo "[self-upgrade] Verifying fast-forward merge of $CANDIDATE_REF into main"
  git merge --ff-only "$CANDIDATE_REF"
fi

echo "[self-upgrade] Running A/B dual-slot binary canary promotion (+ macOS kobo-api restart/healthcheck)..."
if [ "$NO_API_RESTART" -eq 1 ]; then
  "$KOBO_BIN" --state-dir "$STATE_DIR" self-upgrade --run --no-api-restart
else
  "$KOBO_BIN" --state-dir "$STATE_DIR" self-upgrade --run \
    --api-service "$API_SERVICE" \
    --healthz-url "$HEALTHZ_URL"
fi
