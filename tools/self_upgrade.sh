#!/bin/sh
# Safe A/B Canary Self-Upgrade wrapper for Kobo (工房).
# Usage: ./tools/self_upgrade.sh [--state-dir .factory] [--candidate-ref factory/META-T1] [--api-service com.rararulab.kobo-api] [--healthz-url http://127.0.0.1:8787/healthz] [--no-api-restart]
#
# Performs canary build + holdout verification + atomic swap of `kobo.live`.
# On macOS, if launchd service `com.rararulab.kobo-api` is installed, `kobo self-upgrade --run`
# kickstarts `gui/<uid>/com.rararulab.kobo-api`, waits up to 10s for HTTP 200 on
# `http://127.0.0.1:8787/healthz`, and automatically rolls back `kobo.live` + restarts on failure.
set -eu

DEFAULT_API_SERVICE="com.rararulab.kobo-api"
DEFAULT_HEALTHZ_URL="http://127.0.0.1:8787/healthz"

trim_ws() {
  # Trim only ASCII SP/HT/CR/LF under LC_ALL=C so raw non-UTF-8 bytes never trigger
  # locale errors or silent pipeline truncation, matching ArgView.cleanValue.
  LC_ALL=C _TRIM_IN="$1" awk 'BEGIN {
    s = ENVIRON["_TRIM_IN"]
    sub(/^[ \t\r\n]+/, "", s)
    sub(/[ \t\r\n]+$/, "", s)
    printf "%s", s
  }'
}

is_valid_service_label() {
  [ -n "$1" ] || return 1
  case "$(printf '%s' "$1" | LC_ALL=C tr -d 'A-Za-z0-9._-'; printf x)" in
    x) ;;
    *) return 1 ;;
  esac
  [ "${#1}" -le 128 ] || return 1
  case "$1" in
    -*) return 1 ;;
    *) return 0 ;;
  esac
}

is_valid_port() {
  [ -n "$1" ] || return 1
  case "$(printf '%s' "$1" | LC_ALL=C tr -d '0-9'; printf x)" in
    x) ;;
    *) return 1 ;;
  esac
  case "$1" in
    0*) return 1 ;;
  esac
  [ "${#1}" -le 5 ] || return 1
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

is_valid_host() {
  [ -n "$1" ] || return 1
  _host_rest="${1#?}"
  _host_first="${1%"$_host_rest"}"
  case "$(printf '%s' "$_host_first" | LC_ALL=C tr -d 'A-Za-z0-9'; printf x)" in
    x) ;;
    *) return 1 ;;
  esac
  case "$(printf '%s' "$1" | LC_ALL=C tr -d 'A-Za-z0-9.-'; printf x)" in
    x) return 0 ;;
    *) return 1 ;;
  esac
}

is_valid_ipv6_literal() {
  [ -n "$1" ] || return 1
  case "$1" in
    *:*) ;;
    *) return 1 ;;
  esac
  case "$(printf '%s' "$1" | LC_ALL=C tr -d '0-9A-Fa-f:.'; printf x)" in
    x) return 0 ;;
    *) return 1 ;;
  esac
}

is_valid_healthz_url() {
  [ -n "$1" ] || return 1
  case "$(printf '%s' "$1" | LC_ALL=C tr -d '\041-\176'; printf x)" in
    x) ;;
    *) return 1 ;;
  esac
  [ "${#1}" -le 2048 ] || return 1
  case "$1" in
    http://*) _url_rest="${1#http://}" ;;
    https://*) _url_rest="${1#https://}" ;;
    *) return 1 ;;
  esac
  _url_auth="${_url_rest%%[/?#]*}"
  [ -n "$_url_auth" ] || return 1
  case "$_url_auth" in
    \[*)
      _url_inner="${_url_auth#\[}"
      case "$_url_inner" in
        *\]*) ;;
        *) return 1 ;;
      esac
      _url_host="${_url_inner%%\]*}"
      _url_after="${_url_inner#*\]}"
      is_valid_ipv6_literal "$_url_host" || return 1
      case "$_url_after" in
        "") return 0 ;;
        :*) is_valid_port "${_url_after#:}" ;;
        *) return 1 ;;
      esac
      ;;
    *:*)
      _url_host="${_url_auth%%:*}"
      _url_port="${_url_auth#*:}"
      is_valid_host "$_url_host" && is_valid_port "$_url_port"
      ;;
    *)
      is_valid_host "$_url_auth"
      ;;
  esac
}

resolve_service_env() {
  trimmed="$(trim_ws "$1")"
  if [ -z "$trimmed" ]; then
    printf '%s' "$2"
    return 0
  fi
  if is_valid_service_label "$trimmed"; then
    printf '%s' "$trimmed"
    return 0
  fi
  echo "[self-upgrade] Invalid KOBO_API_SERVICE environment variable" >&2
  return 2
}

resolve_url_env() {
  trimmed="$(trim_ws "$1")"
  if [ -z "$trimmed" ]; then
    printf '%s' "$2"
    return 0
  fi
  if is_valid_healthz_url "$trimmed"; then
    printf '%s' "$trimmed"
    return 0
  fi
  echo "[self-upgrade] Invalid KOBO_API_HEALTHZ_URL environment variable" >&2
  return 2
}

STATE_DIR=".factory"
CANDIDATE_REF=""
API_SERVICE="$DEFAULT_API_SERVICE"
HEALTHZ_URL="$DEFAULT_HEALTHZ_URL"
API_SERVICE_SET=0
HEALTHZ_URL_SET=0
NO_API_RESTART=0

require_arg() {
  if [ "$1" -lt 2 ]; then
    echo "[self-upgrade] Missing or empty value for option: $2" >&2
    exit 2
  fi
  trimmed="$(trim_ws "${3:-}")"
  case "$trimmed" in
    ""|-*)
      echo "[self-upgrade] Missing or empty value for option: $2" >&2
      exit 2
      ;;
  esac
  case "$2" in
    --candidate-ref)
      case "$(printf '%s' "$trimmed" | LC_ALL=C tr -cd '\001-\040\177'; printf x)" in
        x) ;;
        *)
          echo "[self-upgrade] Invalid value for option: $2" >&2
          exit 2
          ;;
      esac
      ;;
    --api-service)
      if ! is_valid_service_label "$trimmed"; then
        echo "[self-upgrade] Invalid service label for option: $2" >&2
        exit 2
      fi
      ;;
    --healthz-url)
      if ! is_valid_healthz_url "$trimmed"; then
        echo "[self-upgrade] Invalid healthz URL for option: $2" >&2
        exit 2
      fi
      ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --state-dir) require_arg "$#" "$1" "${2:-}"; STATE_DIR="$(trim_ws "$2")"; shift 2 ;;
    --candidate-ref) require_arg "$#" "$1" "${2:-}"; CANDIDATE_REF="$(trim_ws "$2")"; shift 2 ;;
    --api-service) require_arg "$#" "$1" "${2:-}"; API_SERVICE="$(trim_ws "$2")"; API_SERVICE_SET=1; shift 2 ;;
    --healthz-url) require_arg "$#" "$1" "${2:-}"; HEALTHZ_URL="$(trim_ws "$2")"; HEALTHZ_URL_SET=1; shift 2 ;;
    --no-api-restart) NO_API_RESTART=1; shift 1 ;;
    *)
      echo "[self-upgrade] Unknown option or argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ "$NO_API_RESTART" -eq 0 ]; then
  if [ "$API_SERVICE_SET" -eq 0 ]; then
    API_SERVICE="$(resolve_service_env "${KOBO_API_SERVICE:-}" "$DEFAULT_API_SERVICE")" || exit 2
  fi
  if [ "$HEALTHZ_URL_SET" -eq 0 ]; then
    HEALTHZ_URL="$(resolve_url_env "${KOBO_API_HEALTHZ_URL:-}" "$DEFAULT_HEALTHZ_URL")" || exit 2
  fi
fi

KOBO_BIN="${KOBO_BIN:-./zig-out/bin/kobo}"
if [ ! -x "$KOBO_BIN" ]; then
  zig build
fi

if [ -n "$CANDIDATE_REF" ]; then
  echo "[self-upgrade] Verifying fast-forward merge of $CANDIDATE_REF into main"
  git merge --ff-only -- "$CANDIDATE_REF"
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
