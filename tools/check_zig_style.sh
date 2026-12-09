#!/bin/sh
# Mechanical matklad / TigerStyle Zig gate for Meta-Factory.
# Structural AST rules (max function/file lines, layer DAG, else-if depth,
# no flat file sprawl, bounded loops, no usize in model.zig, no std.debug.assert)
# are enforced by the Zig AST compiler linter (`src/tools/lint.zig`).
set -eu

echo "[style] 1. Check canonical Zig formatting (zig fmt --check)"
zig fmt --check build.zig src/

echo "[style] 2. Check required governance documents, community skills & layered layout"
test -f AGENTS.md
test -f SPEC.md
test -f INVARIANTS.md
test -f LESSONS.md
test -f docs/subsystems/README.md
test -f docs/ZIG_STANDARDS.md
test -f .agents/skills/zig-0-16/SKILL.md
test -f .agents/skills/zig-tiger-style/SKILL.md
test -f src/core/limits.zig
test -f src/core/ledger.zig
test -f src/engine/blueprint.zig
test -f src/runtime/store.zig
test -f src/runtime/driver.zig
test -f src/runtime/sandbox.zig
test -f src/runtime/gateway.zig
test -f src/interface/cli.zig
test -f src/tools/lint.zig
test -f src/sim_test.zig

echo "[style] 3. Verify always-on assertion density across core & engine"
grep -q 'limits.assert' src/core/ledger.zig
grep -q 'limits.assert' src/engine/blueprint.zig
grep -q 'limits.assert' src/engine/ops.zig
grep -q 'limits.assert' src/engine/self_upgrade.zig

echo "[style] 3b. Store SQL goes through the typed db layer (tuple binds, struct rows)"
if grep -rnE '\.(bindText|bindInt|columnText|columnInt)\(' src --include='*.zig' | grep -vE '^src/runtime/store/(db|pg_db)\.zig:'; then
  echo "raw bind/column calls outside db.zig: use db.run / db.query(Row, ...) / Stmt.run" >&2
  exit 1
fi

echo "[style] 4. Cross-compile check for zero-libc Linux target (x86_64-linux)"
zig build -Dtarget=x86_64-linux --prefix .zig-cache/linux-check

echo "[style] ALL MATKLAD / TIGERSTYLE DOC, CROSS-OS & ASSERTION CHECKS PASSED!"
