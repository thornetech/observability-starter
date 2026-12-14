#!/usr/bin/env bash
# run-unit.sh — unit-level validation via the one-command gate (scripts/check).
# No stacks are started (promtool runs as ephemeral read-only mounts).
# Classification: every gate line is PASSED or FAILED — nothing is silently
# skipped or counted as passed at this level.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

out="$(bash scripts/check 2>&1)"
rc=$?
echo "$out"
passed=$(printf '%s\n' "$out" | grep -c '^PASS' || true)
failed=$(printf '%s\n' "$out" | grep -c '^FAIL' || true)

echo
echo "============================================"
echo " run-unit: $passed passed, $failed failed, 0 blocked, 0 skipped"
echo "============================================"
[ "$rc" -eq 0 ] || exit 1
exit 0