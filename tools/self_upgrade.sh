#!/bin/sh
# Safe A/B Canary Self-Upgrade wrapper for Kobo (工房).
# Usage: ./tools/self_upgrade.sh [--state-dir .factory] [--candidate-ref factory/META-T1] [--api-service com.rararulab.kobo-api] [--healthz-url http://127.0.0.1:8787/healthz] [--no-api-restart]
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

if [ -z "$(printf '%s' "$API_SERVICE" | tr -d '[:space:]')" ]; then
  API_SERVICE="com.rararulab.kobo-api"
fi
if [ -z "$(printf '%s' "$HEALTHZ_URL" | tr -d '[:space:]')" ]; then
  HEALTHZ_URL="http://127.0.0.1:8787/healthz"
fi

require_arg() {
  if [ "$1" -lt 2 ]; then
    echo "[self-upgrade] Missing or empty value for option: $2" >&2
    exit 2
  fi
  trimmed="$(printf '%s' "${3:-}" | tr -d '[:space:]')"
  case "$trimmed" in
    ""|--*)
      echo "[self-upgrade] Missing or empty value for option: $2" >&2
      exit 2
      ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --state-dir) require_arg "$#" "$1" "${2:-}"; STATE_DIR="$2"; shift 2 ;;
    --candidate-ref) require_arg "$#" "$1" "${2:-}"; CANDIDATE_REF="$2"; shift 2 ;;
    --api-service) require_arg "$#" "$1" "${2:-}"; API_SERVICE="$2"; shift 2 ;;
    --healthz-url) require_arg "$#" "$1" "${2:-}"; HEALTHZ_URL="$2"; shift 2 ;;
    --no-api-restart) NO_API_RESTART=1; shift 1 ;;
    --*)
      echo "[self-upgrade] Unknown option: $1" >&2
      exit 2
      ;;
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
  UPGRADE_OUT="$("$KOBO_BIN" --state-dir "$STATE_DIR" self-upgrade --run --no-api-restart)"
else
  UPGRADE_OUT="$("$KOBO_BIN" --state-dir "$STATE_DIR" self-upgrade --run \
    --api-service "$API_SERVICE" \
    --healthz-url "$HEALTHZ_URL")"
fi
printf '%s\n' "$UPGRADE_OUT"
case "$UPGRADE_OUT" in
  "Self-upgrade: promoted=true "*) exit 0 ;;
  *) exit 1 ;;
esac
