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
  ''|0*|*[!0123456789]*|???*)
    echo "[kobo-api] ERROR: --timeout must be an integer between 1 and 60 (got '${TIMEOUT_SECS}')" >&2
    exit 2
    ;;
esac
if [ "$TIMEOUT_SECS" -lt 1 ] || [ "$TIMEOUT_SECS" -gt 60 ]; then
  echo "[kobo-api] ERROR: --timeout must be an integer between 1 and 60 (got '${TIMEOUT_SECS}')" >&2
  exit 2
fi

if ! LC_ALL=C /bin/sh -c 'case "$1" in ""|*[![:graph:]]*|*/*) exit 1 ;; *) exit 0 ;; esac' _ "$SERVICE_LABEL"; then
  echo "[kobo-api] ERROR: --service must be a valid non-empty ASCII launchd label (got '${SERVICE_LABEL}')" >&2
  exit 2
fi
if ! LC_ALL=C /bin/sh -c '
  url="$1"
  case "$url" in
    *[![:graph:]]*) exit 1 ;;
    http://*) rest="${url#http://}" ;;
    https://*) rest="${url#https://}" ;;
    *) exit 1 ;;
  esac
  auth="${rest%%[/?#]*}"
  validate_port() {
    case "$1" in ""|0*|*[!0123456789]*|??????*) exit 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ] || exit 1
  }
  validate_ipv4() {
    ip="$1"
    case "$ip" in ""|.*|*.|*..*|*[!0123456789.]*) exit 1 ;; esac
    old_ifs="$IFS"
    IFS="."
    set -f
    octets=0
    for oct in $ip; do
      case "$oct" in ""|0?*|????*) set +f; IFS="$old_ifs"; exit 1 ;; esac
      [ "$oct" -le 255 ] || { set +f; IFS="$old_ifs"; exit 1; }
      octets=$((octets + 1))
    done
    set +f
    IFS="$old_ifs"
    [ "$octets" -eq 4 ] || exit 1
  }
  count_v6_groups() {
    part="$1"
    allow_v4="$2"
    V6_GROUPS=0
    [ -n "$part" ] || return 0
    case "$part" in :*|*:) exit 1 ;; esac
    old_ifs="$IFS"
    IFS=":"
    set -f
    set -- $part
    set +f
    IFS="$old_ifs"
    while [ $# -gt 0 ]; do
      seg="$1"
      shift
      case "$seg" in
        *.*)
          [ "$allow_v4" -eq 1 ] && [ $# -eq 0 ] || exit 1
          validate_ipv4 "$seg"
          V6_GROUPS=$((V6_GROUPS + 2))
          ;;
        ""|?????*|*[!0123456789A-Fa-f]*)
          exit 1
          ;;
        *)
          V6_GROUPS=$((V6_GROUPS + 1))
          ;;
      esac
      [ "$V6_GROUPS" -le 8 ] || exit 1
    done
  }
  validate_ipv6() {
    addr="$1"
    [ "${#addr}" -ge 2 ] && [ "${#addr}" -le 45 ] || exit 1
    case "$addr" in
      *[!0123456789A-Fa-f:.]*|*:::*) exit 1 ;;
    esac
    case "$addr" in
      *::*)
        left="${addr%%::*}"
        right="${addr#*::}"
        case "$right" in *::*) exit 1 ;; esac
        count_v6_groups "$left" 0
        lg="$V6_GROUPS"
        count_v6_groups "$right" 1
        [ $((lg + V6_GROUPS)) -le 7 ] || exit 1
        ;;
      *)
        count_v6_groups "$addr" 1
        [ "$V6_GROUPS" -eq 8 ] || exit 1
        ;;
    esac
  }
  validate_host() {
    raw="$1"
    [ -n "$raw" ] && [ "${#raw}" -le 253 ] || exit 1
    has_dot=0
    h="$raw"
    if [ "${#raw}" -gt 1 ]; then
      case "$raw" in *.) has_dot=1; h="${raw%.}" ;; esac
    fi
    case "$h" in
      ""|*[!0123456789A-Za-z.-]*|.*|*.|-*|*-|*..*|*.-*|*-.*) exit 1 ;;
    esac
    old_ifs="$IFS"
    IFS="."
    set -f
    last_lbl=""
    for lbl in $h; do
      [ -n "$lbl" ] && [ "${#lbl}" -le 63 ] || { set +f; IFS="$old_ifs"; exit 1; }
      last_lbl="$lbl"
    done
    set +f
    IFS="$old_ifs"
    case "$last_lbl" in
      *[!0123456789]*) ;;
      *)
        [ "$has_dot" -eq 0 ] || exit 1
        validate_ipv4 "$h"
        ;;
    esac
  }
  case "$auth" in
    ""|*@*) exit 1 ;;
    \[*\])
      inner="${auth#\[}"
      inner="${inner%\]}"
      case "$inner" in *\]*) exit 1 ;; esac
      validate_ipv6 "$inner"
      ;;
    \[*\]:*)
      inner="${auth#\[}"
      inner="${inner%%\]:*}"
      port="${auth#*\]:}"
      case "$inner" in *\]*) exit 1 ;; esac
      validate_ipv6 "$inner"
      validate_port "$port"
      ;;
    \[*) exit 1 ;;
    *:*)
      host="${auth%%:*}"
      port="${auth#*:}"
      validate_host "$host"
      validate_port "$port"
      ;;
    *)
      validate_host "$auth"
      ;;
  esac
  exit 0
' _ "$HEALTHZ_URL"; then
  echo "[kobo-api] ERROR: --healthz-url must be a valid ASCII http(s) URL (got '${HEALTHZ_URL}')" >&2
  exit 2
fi

if [ "$(uname -s)" != "Darwin" ]; then
  echo "[kobo-api] Non-macOS host; skipping launchd restart for ${SERVICE_LABEL}."
  exit 0
fi

if [ ! -x /bin/launchctl ]; then
  echo "[kobo-api] ERROR: /bin/launchctl is unavailable on macOS host." >&2
  exit 1
fi

UID_NUM="$(/usr/bin/id -u)"
case "$UID_NUM" in
  ''|*[!0123456789]*)
    echo "[kobo-api] ERROR: /usr/bin/id -u returned invalid uid '${UID_NUM}'." >&2
    exit 1
    ;;
esac
TARGET="gui/${UID_NUM}/${SERVICE_LABEL}"

PRINT_RC=0
/bin/launchctl print "$TARGET" >/dev/null 2>&1 || PRINT_RC=$?
if [ "$PRINT_RC" -eq 113 ] || [ "$PRINT_RC" -eq 112 ]; then
  echo "[kobo-api] Launchd service ${TARGET} is not installed (launchctl print exit ${PRINT_RC}); skipping restart."
  exit 0
fi
if [ "$PRINT_RC" -ne 0 ]; then
  echo "[kobo-api] ERROR: /bin/launchctl print ${TARGET} failed with exit ${PRINT_RC}." >&2
  exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "[kobo-api] ERROR: curl is unavailable; cannot verify ${HEALTHZ_URL}." >&2
  exit 1
fi

echo "[kobo-api] Restarting ${TARGET}..."
/bin/launchctl kickstart -k "$TARGET"

MAX_ATTEMPTS=$((TIMEOUT_SECS * 2 + 1))
DEADLINE=$(( $(date +%s) + TIMEOUT_SECS ))
ATTEMPT=0
while [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; do
  CURL_RC=0
  CODE="$(curl -s -g --noproxy '*' -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 -- "$HEALTHZ_URL" 2>/dev/null)" || CURL_RC=$?
  CODE="${CODE:-000}"
  if [ "$CURL_RC" -eq 0 ] && [ "$CODE" = "200" ]; then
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
