#!/bin/sh
# Gracefully restart the macOS launchd API daemon (com.rararulab.kobo-api)
# and verify http://127.0.0.1:8787/healthz returns HTTP 200 within 10s.
# Usage: ./tools/restart_kobo_api.sh [--service com.rararulab.kobo-api] [--healthz-url http://127.0.0.1:8787/healthz] [--timeout 10]
set -eu

SERVICE_LABEL="com.rararulab.kobo-api"
HEALTHZ_URL="http://127.0.0.1:8787/healthz"
TIMEOUT_SECS=10

while [ $# -gt 0 ]; do
  case "$1" in
    --service)
      [ $# -ge 2 ] || { echo "[kobo-api] ERROR: --service requires a value" >&2; exit 2; }
      SERVICE_LABEL="$2"; shift 2 ;;
    --healthz-url)
      [ $# -ge 2 ] || { echo "[kobo-api] ERROR: --healthz-url requires a value" >&2; exit 2; }
      HEALTHZ_URL="$2"; shift 2 ;;
    --timeout)
      [ $# -ge 2 ] || { echo "[kobo-api] ERROR: --timeout requires a value" >&2; exit 2; }
      TIMEOUT_SECS="$2"; shift 2 ;;
    *)
      echo "[kobo-api] ERROR: unknown argument '$1'" >&2
      exit 2 ;;
  esac
done

case "$TIMEOUT_SECS" in
  ''|0*|*[!0-9]*)
    echo "[kobo-api] ERROR: --timeout must be a positive integer (got '${TIMEOUT_SECS}')" >&2
    exit 2
    ;;
esac

if [ -z "$SERVICE_LABEL" ]; then
  echo "[kobo-api] ERROR: --service must be non-empty" >&2
  exit 2
fi
if [ -z "$HEALTHZ_URL" ]; then
  echo "[kobo-api] ERROR: --healthz-url must be non-empty" >&2
  exit 2
fi

if [ "$(uname -s)" != "Darwin" ]; then
  echo "[kobo-api] Non-macOS host; skipping launchd restart for ${SERVICE_LABEL}."
  exit 0
fi

UID_NUM="$(id -u)"
TARGET="gui/${UID_NUM}/${SERVICE_LABEL}"

if ! launchctl print "$TARGET" >/dev/null 2>&1; then
  echo "[kobo-api] Launchd service ${TARGET} is not installed; skipping restart."
  exit 0
fi

echo "[kobo-api] Restarting ${TARGET}..."
launchctl kickstart -k "$TARGET"

MAX_ATTEMPTS=$((TIMEOUT_SECS * 2))
DEADLINE=$(( $(date +%s) + TIMEOUT_SECS ))
ATTEMPT=0
while [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; do
  CODE="$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 -- "$HEALTHZ_URL" 2>/dev/null || true)"
  CODE="${CODE:-000}"
  if [ "$CODE" = "200" ]; then
    echo "[kobo-api] Healthcheck passed (${HEALTHZ_URL} -> HTTP 200)."
    exit 0
  fi
  ATTEMPT=$((ATTEMPT + 1))
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    break
  fi
  if [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; then
    sleep 0.5
  fi
done

echo "[kobo-api] ERROR: ${HEALTHZ_URL} did not return HTTP 200 within ${TIMEOUT_SECS}s." >&2
exit 1
