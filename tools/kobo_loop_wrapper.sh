#!/bin/sh
# Kobo launchd/cron wrapper:
# 1. Restores standard Homebrew & user-local PATH (for zig, gh, agy, codex, claude).
# 2. Safely loads GH_TOKEN/GITHUB_TOKEN from ~/.zshrc or ~/.config/kobo/env without interactive shell plugins.
# 3. Preferentially executes the A/B canary-promoted kobo.live binary (falling back to zig-out/bin/kobo).
set -eu

STATE_DIR="${1:-.factory}"
FALLBACK_BIN="${2:-./zig-out/bin/kobo}"

export PATH="/opt/homebrew/bin:/usr/local/bin:${HOME}/.local/bin:${HOME}/.cargo/bin:${PATH}"

if [ -z "${GH_TOKEN:-}" ] && [ -f "${HOME}/.zshrc" ]; then
  eval "$(grep -E '^[[:space:]]*export[[:space:]]+(GH_TOKEN|GITHUB_TOKEN)=' "${HOME}/.zshrc" 2>/dev/null || true)"
fi
if [ -f "${HOME}/.config/kobo/env" ]; then
  . "${HOME}/.config/kobo/env"
fi

mkdir -p "$STATE_DIR"
LOCK_DIR="${STATE_DIR}/loop.lock"
# A lock older than 30 minutes is treated as left behind by a killed wrapper (its EXIT trap never
# ran; one stuck for hours blocked every later cycle). If a long cycle is in fact still running,
# ticket leases keep the two cycles off each other's tickets.
if [ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +30 2>/dev/null)" ]; then
  echo "[kobo-loop] Removing stale lock: $LOCK_DIR"
  rmdir "$LOCK_DIR" 2>/dev/null || true
fi
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "[kobo-loop] Another cycle is already running (lock: $LOCK_DIR); skipping."
  exit 0
fi

BIN="${STATE_DIR}/bin/kobo.live"
if [ ! -x "$BIN" ]; then
  BIN="$FALLBACK_BIN"
fi

cleanup() {
  if [ -n "${KOBO_TELEMETRY_URL:-}" ]; then
    "$BIN" --state-dir "$STATE_DIR" telemetry push --endpoint "$KOBO_TELEMETRY_URL" --node "${KOBO_NODE_NAME:-$(hostname -s)}" || true
  fi
  rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT

# Fast-forward to origin/main so self-upgrade builds merged work (it skips when HEAD is unchanged).
git pull --ff-only -q origin main >/dev/null 2>&1 || echo "[kobo-loop] git pull --ff-only failed; continuing on local HEAD"

# KOBO_LOOP_SELF_UPGRADE=0 (set when the API kicks a cycle) skips the self-upgrade build.
UPGRADE="--self-upgrade"
if [ "${KOBO_LOOP_SELF_UPGRADE:-1}" = "0" ]; then UPGRADE=""; fi
# shellcheck disable=SC2086 # UPGRADE is one flag or empty
"$BIN" --state-dir "$STATE_DIR" loop --once --ci-sync --issue-sync --audit $UPGRADE

# Restart `kobo serve` once per promoted kobo.live so the API never runs stale code. Skipped when this
# cycle was kicked by the API itself: launchd would kill this wrapper along with the API job.
LIVE="${STATE_DIR}/bin/kobo.live"
STAMP="${STATE_DIR}/api.restarted_for"
if [ -x "$LIVE" ] && [ "${XPC_SERVICE_NAME:-}" != "com.rararulab.kobo-api" ]; then
  CUR="$(stat -f %m "$LIVE" 2>/dev/null || stat -c %Y "$LIVE" 2>/dev/null || echo 0)"
  if [ "$CUR" != "$(cat "$STAMP" 2>/dev/null)" ] && launchctl print "gui/$(id -u)/com.rararulab.kobo-api" >/dev/null 2>&1; then
    launchctl kickstart -k "gui/$(id -u)/com.rararulab.kobo-api" && echo "$CUR" > "$STAMP" && echo "[kobo-loop] restarted kobo-api for new kobo.live"
  fi
fi

# Self-heal the Cloudflare Tunnel: the console's live API was down for 4h on 2026-12-07 while
# kobo serve was healthy (QUIC to the edge timed out behind a local fake-ip proxy). If the public
# health check fails but the local one passes, restart cloudflared; the next cycle re-checks.
TUNNEL_SVC="gui/$(id -u)/com.rararulab.cloudflared"
if launchctl print "$TUNNEL_SVC" >/dev/null 2>&1; then
  pub="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${KOBO_TUNNEL_HEALTH_URL:-https://api-kobo.crownni.com/healthz}" || echo 000)"
  loc="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8787/healthz || echo 000)"
  if [ "$pub" != "200" ] && [ "$loc" = "200" ]; then
    launchctl kickstart -k "$TUNNEL_SVC" && echo "[kobo-loop] tunnel unhealthy (public=$pub local=$loc); restarted cloudflared"
  fi
fi
