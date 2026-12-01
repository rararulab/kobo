#!/bin/sh
# Kobo launchd/cron wrapper:
# 1. Restores standard Homebrew & user-local PATH (for zig, gh, agy, codex, claude, bun).
# 2. Safely loads GH_TOKEN/GITHUB_TOKEN from ~/.zshrc or ~/.config/kobo/env without interactive shell plugins.
# 3. Fast-forwards origin/main before starting a cycle when the working tree is clean.
# 4. Preferentially executes the A/B canary-promoted kobo.live binary (falling back to zig-out/bin/kobo).
set -eu

STATE_DIR="${1:-.factory}"
FALLBACK_BIN="${2:-./zig-out/bin/kobo}"

export PATH="/opt/homebrew/bin:/usr/local/bin:${HOME}/.local/bin:${HOME}/.cargo/bin:${HOME}/.bun/bin:${PATH}"

if [ -z "${GH_TOKEN:-}" ] && [ -f "${HOME}/.zshrc" ]; then
  eval "$(grep -E '^[[:space:]]*export[[:space:]]+(GH_TOKEN|GITHUB_TOKEN)=' "${HOME}/.zshrc" 2>/dev/null || true)"
fi
if [ -f "${HOME}/.config/kobo/env" ]; then
  . "${HOME}/.config/kobo/env"
fi

# Never leak the HTTP control-plane Bearer token into loop worker sandboxes or holdout/canary checks.
unset FACTORY_API_TOKEN

mkdir -p "$STATE_DIR"
LOCK_DIR="${STATE_DIR}/loop.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "[kobo-loop] Another cycle is already running (lock: $LOCK_DIR); skipping."
  exit 0
fi

BIN="${STATE_DIR}/bin/kobo.live"
if [ ! -f "$BIN" ] || [ ! -s "$BIN" ] || [ ! -x "$BIN" ]; then
  BIN="$FALLBACK_BIN"
fi

cleanup() {
  if [ -n "${KOBO_TELEMETRY_URL:-}" ]; then
    "$BIN" --state-dir "$STATE_DIR" telemetry push --endpoint "$KOBO_TELEMETRY_URL" --node "${KOBO_NODE_NAME:-$(hostname -s)}" || true
  fi
  rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT

if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" = "true" ]; then
  CURRENT_BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
  if [ "$CURRENT_BRANCH" = "main" ]; then
    if GIT_STATUS="$(git status --porcelain 2>/dev/null)" && [ -z "$GIT_STATUS" ]; then
      (git fetch origin main && git pull --ff-only origin main) || true
    fi
  fi
fi

"$BIN" --state-dir "$STATE_DIR" loop --once --ci-sync --issue-sync --audit --self-upgrade
