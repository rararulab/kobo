#!/bin/sh
# Safe A/B Canary Self-Upgrade wrapper for Kobo (工房).
# Automatically promotes kobo.next -> kobo.live, restarts macOS com.rararulab.kobo-api
# if installed, verifies /healthz (HTTP 200 within 10s), and rolls back on failure.
# Usage: ./tools/self_upgrade.sh [--state-dir .factory] [--candidate-ref factory/META-T1]
set -eu

STATE_DIR=".factory"
CANDIDATE_REF=""
while [ $# -gt 0 ]; do
  case "$1" in
    --state-dir) STATE_DIR="$2"; shift 2 ;;
    --candidate-ref) CANDIDATE_REF="$2"; shift 2 ;;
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

echo "[self-upgrade] Running A/B dual-slot binary canary promotion..."
"$KOBO_BIN" --state-dir "$STATE_DIR" self-upgrade --run
