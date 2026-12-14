#!/usr/bin/env bash
# run-alerts-live.sh — observe the FULL demo scenario live and record every
# alert state transition (pending → firing → resolved) plus the scenario phase,
# then compare observations against the manifest's expected firings.
#
# This is observation of REAL Prometheus rule evaluation over SYNTHETIC input —
# the distinction the project docs insist on. Deterministic unit-level proof of
# the same transitions lives in `promtool test rules` (tests/run-unit.sh).
#
# Usage: tests/run-alerts-live.sh [output-log]
#   (default output log: /tmp; pass a private path as $1 for evidence collection)
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# Ports follow the repo's .env defaults; shell env overrides win
# (captured BEFORE sourcing .env, which would otherwise clobber them).
OV_PROM="${OBS01_PROM_URL:-}"; OV_PROM_PORT="${PROM_PORT:-}"
if [ -f .env ]; then set -a; . ./.env; set +a; fi
if [ -n "$OV_PROM_PORT" ]; then PROM_PORT="$OV_PROM_PORT"; fi
PROM="${OV_PROM:-http://127.0.0.1:${PROM_PORT:-9090}}"
PROJECT="${OBS01_PROJECT:-obs01-demo}"
if [ -n "${OBS01_RUN_DIR:-}" ]; then RUN_DIR="$OBS01_RUN_DIR"
elif [ "$PROJECT" = "obs01-demo" ]; then RUN_DIR="$ROOT/fixtures/run"
else RUN_DIR="$ROOT/fixtures/run-$PROJECT"; fi
PIDFILE="$RUN_DIR/replay.pid"
last_phase="na"
# Output log: pass a private path as $1 when collecting evidence; the default
# stays in /tmp so no private location is referenced from the repo itself.
OUT="${1:-/tmp/obs01-alerts-live.log}"
DEADLINE_EPOCH=$(( $(date +%s) + 2700 ))   # 45 min hard stop

: > "$OUT"
echo "live alert observation started $(date -u +%H:%M:%S)Z -> $OUT" | tee -a "$OUT"

prev=""
while [ "$(date +%s)" -lt "$DEADLINE_EPOCH" ]; do
  ts="$(date -u +%H:%M:%S)"
  body="$(curl -sf "$PROM/api/v1/alerts" 2>/dev/null)" || { sleep 15; continue; }
  state="$(printf '%s' "$body" | python3 -c "
import json,sys
d=json.load(sys.stdin)['data']['alerts']
print(';'.join(sorted(f\"{a['labels'].get('alertname','?')}={a['state']}\" for a in d)) or 'none')")"
  phase="$(curl -sf "$PROM/api/v1/query?query=obs01_demo_scenario_phase" 2>/dev/null | python3 -c "
import json,sys
r=json.load(sys.stdin)['data']['result']
print(r[0]['value'][1] if r else 'na')" 2>/dev/null || echo na)"
  complete="$(curl -sf "$PROM/api/v1/query?query=obs01_demo_timeline_complete" 2>/dev/null | python3 -c "
import json,sys
r=json.load(sys.stdin)['data']['result']
print(r[0]['value'][1] if r else 'na')" 2>/dev/null || echo na)"
last_phase="$phase"
  line="$ts phase=$phase complete=$complete alerts=[$state]"
  echo "$line" >> "$OUT"
  if [ "$state" != "$prev" ]; then
    echo "TRANSITION $line"
    prev="$state"
  fi
  if [ "$complete" = "1" ] && [ "$state" = "none" ] && [ "$phase" = "4" ]; then
    echo "scenario complete and all alerts resolved at $ts" | tee -a "$OUT"
    break
  elif [ ! -f "$PIDFILE" ] && [ "$last_phase" = "4" ] && [ "$state" = "none" ]; then
    # the complete gauge is served for exactly one cycle; if
    # the poll misses it, replay exit after phase 4 is equivalent evidence.
    echo "scenario complete (post-retirement evidence: replay exited after phase 4) at $ts" | tee -a "$OUT"
    break
  fi
  sleep 15
done

echo
echo "== expected (manifest) vs observed — ASSERTED =="
python3 - "$OUT" <<'PY'
import json, re, sys
log = open(sys.argv[1]).read()
first, last = {}, {}
for line in log.splitlines():
    m = re.match(r"^(\d\d:\d\d:\d\d) .*alerts=\[(.*)\]$", line)
    if not m:
        continue
    ts, alerts = m.group(1), m.group(2)
    if alerts == "none":
        continue
    for a in alerts.split(";"):
        if "=" in a:
            first.setdefault(a, ts); last[a] = ts
print("  transition summary:")
for a in sorted(first):
    print(f"    {a}: first {first[a]} last {last[a]}")
man = json.load(open("fixtures/timeline/manifest.json"))
expected = sorted(man.get("expected_live_firings", {}))
problems = []
if "scenario complete" not in log:
    problems.append("scenario never reached completion within the deadline")
if not first:
    problems.append("no alert states observed at all")
for name in expected:
    if not any(a == f"{name}=firing" for a in first):
        problems.append(f"expected alert never reached firing: {name}")
for p in problems:
    print("  ASSERT-FAIL:", p)
print("  expected firings (manifest):")
for name in expected:
    print(f"    {name}: {man['expected_live_firings'][name]}")
sys.exit(1 if problems else 0)
PY
assert_rc=$?
echo "full observation log: $OUT"
[ "$assert_rc" -eq 0 ] || exit 1
exit 0