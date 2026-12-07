#!/bin/sh
# External Holdout Black-Box Verification Suite for Meta-Factory.
# Coding agents are prohibited from relaxing these black-box assertions.
set -eu

BIN="${KOBO_BIN:-${FACTORY_BIN:-./zig-out/bin/kobo}}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kobo-holdout.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "[holdout] 1. Verify required living docs, AST architectural lint & binary"
test -x "$BIN"
test -x ./zig-out/bin/factory
test -f SPEC.md
test -f INVARIANTS.md
test -f LESSONS.md
test -f src/tools/lint.zig
sh tools/check_zig_style.sh
if [ -x ./zig-out/bin/arch-lint ]; then
  ./zig-out/bin/arch-lint
fi

echo "[holdout] 2. Run live self-bootstrap against isolated ledger"
"$BIN" --state-dir "$WORK_DIR/state" bootstrap > "$WORK_DIR/bootstrap.log"
grep -q "Self-Bootstrap COMPLETE" "$WORK_DIR/bootstrap.log"
test -f "$WORK_DIR/state/kobo.db"
"$BIN" --state-dir "$WORK_DIR/state" db stats > "$WORK_DIR/db-stats.txt"
grep -Eq 'tickets=[1-9]' "$WORK_DIR/db-stats.txt"
grep -Eq 'events=[1-9]' "$WORK_DIR/db-stats.txt"
"$BIN" --state-dir "$WORK_DIR/state" db backup "$WORK_DIR/backup.db" > /dev/null
test -s "$WORK_DIR/backup.db"

echo "[holdout] 3. Verify CLI status & Human Gate resolution"
"$BIN" --state-dir "$WORK_DIR/state" status --json > "$WORK_DIR/status.json"
grep -q '"active_sha": "meta-sha-v3"' "$WORK_DIR/status.json"
grep -q '"active_sha": "v1-sha-1"' "$WORK_DIR/status.json"
grep -q '"status": "pending"' "$WORK_DIR/status.json"

"$BIN" --state-dir "$WORK_DIR/state" gate resolve GATE-1 approve "Approved by holdout founder" --budget 500 > /dev/null
"$BIN" --state-dir "$WORK_DIR/state" status --json > "$WORK_DIR/status_after_gate.json"
grep -q '"status": "approved"' "$WORK_DIR/status_after_gate.json"

echo "[holdout] 4. Verify MCP JSON-RPC 2.0 stdio server"
printf '%s\n%s\n%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"factory_status","arguments":{}}}' \
  | "$BIN" --state-dir "$WORK_DIR/state" mcp > "$WORK_DIR/mcp.out"

grep -q '"protocolVersion"' "$WORK_DIR/mcp.out"
grep -q '"factory_ingest_alert"' "$WORK_DIR/mcp.out"
grep -q 'meta-sha-v3' "$WORK_DIR/mcp.out"

echo "[holdout] 5. Verify HTTP Control Plane (/healthz, /metrics, /api/v1/state, /api/v1/ops/alerts)"
PORT=18787
"$BIN" --state-dir "$WORK_DIR/state" serve --host 127.0.0.1 --port "$PORT" > "$WORK_DIR/http.log" 2>&1 &
SRV_PID=$!
trap 'kill "$SRV_PID" 2>/dev/null || true; rm -rf "$WORK_DIR"' EXIT

# Wait up to 3s for HTTP server
i=0
while [ "$i" -lt 30 ]; do
  if curl -sf "http://127.0.0.1:$PORT/healthz" > /dev/null 2>&1; then
    break
  fi
  sleep 0.1
  i=$((i + 1))
done

curl -sf "http://127.0.0.1:$PORT/healthz" | grep -q '"status":"ok"'
curl -sf "http://127.0.0.1:$PORT/metrics" | grep -q 'factory_projects_total'
curl -sf "http://127.0.0.1:$PORT/api/v1/state" | grep -q '"META"'
curl -sf "http://127.0.0.1:$PORT/api/v1/gateway" | grep -q '"agy-impl"'
curl -sf "http://127.0.0.1:$PORT/api/v1/gateway" | grep -q '"gemini-impl"'
"$BIN" --state-dir "$WORK_DIR/state" gateway status --json | grep -q '"implement"'
curl -sf -X POST "http://127.0.0.1:$PORT/api/v1/ops/alerts" \
  -H 'Content-Type: application/json' \
  -d '{"project_id":"META","fingerprint":"holdout_probe_p1","release_sha":"meta-sha-v3","severity":"p1","summary":"Synthetic latency alert"}' \
  | grep -q '"incident_id"'

echo "[holdout] 6. Verify Paved-Road Quality Pack spawn & external isolated holdout CLI"
"$BIN" --state-dir "$WORK_DIR/state" spawn CHILD child-api "$WORK_DIR/child-api" --stack zig > "$WORK_DIR/spawn.log"
grep -q "zig build check" "$WORK_DIR/spawn.log"
test -f "$WORK_DIR/child-api/src/tools/lint.zig"
test -f "$WORK_DIR/child-api/.agents/skills/zig-tiger-style/SKILL.md"
"$BIN" --state-dir "$WORK_DIR/state" holdout list CHILD | grep -q "suite.sh"
"$BIN" --state-dir "$WORK_DIR/state" holdout list META | grep -q "reg-INC-1.sh"
"$BIN" --state-dir "$WORK_DIR/state" audit | grep -q "Nightly Audit complete"
"$BIN" --state-dir "$WORK_DIR/state" self-upgrade | grep -q "Kobo Self-Upgrade Status"
"$BIN" --state-dir "$WORK_DIR/state" loop --once --audit --project NONE | grep -q "Kobo Autonomous Loop"
"$BIN" --state-dir "$WORK_DIR/state" daemon | grep -q "com.rararulab.kobo"

echo "[holdout] ALL BLACK-BOX HOLDOUT CHECKS PASSED!"
