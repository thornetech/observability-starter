#!/usr/bin/env bash
# run-isolation.sh — behavioral proof of discovery/mode isolation.
#
# Two SIMULTANEOUS demo projects with DISTINCT fixture seeds must never see
# each other's targets; demo mode must never load real-host discovery; a
# failed startup (port conflict) must leave no state for the next run;
# stopping one project must not affect the other.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PASSED=0; FAILED=0
ok()  { PASSED=$((PASSED+1)); echo "PASSED   $1"; }
bad() { FAILED=$((FAILED+1)); echo "FAILED   $1"; }

PA=(13010 13011 13012 13013 13014)   # project A: grafana prometheus fixture alertmanager blackbox
PB=(13020 13021 13022 13023 13024)   # project B
UA="http://127.0.0.1:${PA[1]}"
UB="http://127.0.0.1:${PB[1]}"

free_port() { for p in $(seq 13400 13499); do ss -tln "sport = :$p" 2>/dev/null | grep -q LISTEN || { echo "$p"; return; }; done; echo 13400; }

wait_ready() { # url project
  local url="$1" proj="$2" i
  for i in $(seq 1 45); do
    curl -sf "$url/-/ready" >/dev/null 2>&1 && break
    sleep 2
  done
  curl -sf "$url/-/ready" >/dev/null 2>&1
}

wait_telemetry() { # url
  local url="$1" i fu hn
  for i in $(seq 1 45); do
    fu="$(curl -sf --get "$url/api/v1/query" --data-urlencode 'query=obs01_fixture_fleet_up' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '0')" 2>/dev/null || echo 0)"
    hn="$(curl -sf --get "$url/api/v1/query" --data-urlencode 'query=count(count by (host) (node_boot_time_seconds))' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '0')" 2>/dev/null || echo 0)"
    [ "$fu" = "1" ] && [ "$hn" != "0" ] && return 0
    sleep 2
  done
  return 1
}

echo "== setup: two simultaneous demo projects, distinct fixture seeds =="
# project B gets a distinct timeline (seed 7) in its own run dir
RUNB="$ROOT/fixtures/run-obs01-isob"
mkdir -p "$RUNB"
python3 fixtures/generate.py --out "$RUNB/timeline" --seed 7 --force >/dev/null

OBS01_PROJECT=obs01-isoa GRAFANA_PORT=${PA[0]} PROM_PORT=${PA[1]} FIXTURE_PORT=${PA[2]} \
  ALERTMANAGER_PORT=${PA[3]} BLACKBOX_PORT=${PA[4]} \
  bash scripts/demo-up.sh >/tmp/obs01-isoa-up.log 2>&1
rcA=$?
OBS01_PROJECT=obs01-isob GRAFANA_PORT=${PB[0]} PROM_PORT=${PB[1]} FIXTURE_PORT=${PB[2]} \
  ALERTMANAGER_PORT=${PB[3]} BLACKBOX_PORT=${PB[4]} \
  OBS01_TIMELINE="$RUNB/timeline" \
  bash scripts/demo-up.sh >/tmp/obs01-isob-up.log 2>&1
rcB=$?
[ "$rcA" -eq 0 ] && ok "project A started" || bad "project A failed: $(tail -2 /tmp/obs01-isoa-up.log | tr '\n' ' ')"
[ "$rcB" -eq 0 ] && ok "project B started" || bad "project B failed: $(tail -2 /tmp/obs01-isob-up.log | tr '\n' ' ')"
if [ "$rcA" -ne 0 ] || [ "$rcB" -ne 0 ]; then
  echo "SETUP FAILED"; echo "run-isolation: $PASSED passed, $FAILED failed"; exit 1
fi

wait_ready "$UA" obs01-isoa && wait_telemetry "$UA" && ok "A telemetry ready" || bad "A telemetry not ready"
wait_ready "$UB" obs01-isob && wait_telemetry "$UB" && ok "B telemetry ready" || bad "B telemetry not ready"

echo "== checks =="
# 1. each project discovers ONLY its own synthetic fleet: exactly 4 targets
#    with a per-job breakdown (prometheus self, alertmanager, fixture-fleet,
#    blackbox-http) — and zero real-host (node) targets.
for pair in "A:$UA" "B:$UB"; do
  n="${pair%%:*}"; url="${pair#*:}"
  T="$(curl -sf "$url/api/v1/targets")"
  CNT="$(printf '%s' "$T" | python3 -c "import json,sys; print(len(json.load(sys.stdin)['data']['activeTargets']))")"
  NODE="$(printf '%s' "$T" | python3 -c "import json,sys; print(sum(1 for t in json.load(sys.stdin)['data']['activeTargets'] if t['labels'].get('job')=='node'))")"
  JOBS="$(printf '%s' "$T" | python3 -c "
import json,sys,collections
c=collections.Counter(t['labels'].get('job') for t in json.load(sys.stdin)['data']['activeTargets'])
print(','.join(f'{k}={v}' for k,v in sorted(c.items())))")"
  [ "$CNT" = "4" ] && ok "$n: exactly 4 discovery targets (self + alertmanager + fixture + blackbox)" || bad "$n: target count $CNT (expected 4; jobs: $JOBS)"
  [ "$JOBS" = "alertmanager=1,blackbox-http=1,fixture-fleet=1,prometheus=1" ] && ok "$n: per-job target breakdown exact ($JOBS)" || bad "$n: unexpected job breakdown ($JOBS)"
  [ "$NODE" = "0" ] && ok "$n: no real-host (node) discovery targets" || bad "$n: $NODE node targets leaked into demo"
done

# 2. distinct fixtures: same-instant query differs between projects
LA="$(curl -sf --get "$UA/api/v1/query" --data-urlencode 'query=node_load1{host="demo-node-01"}' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'NONE')")"
LB="$(curl -sf --get "$UB/api/v1/query" --data-urlencode 'query=node_load1{host="demo-node-01"}' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'NONE')")"
if [ "$LA" != "$LB" ] && [ "$LA" != "NONE" ] && [ "$LB" != "NONE" ]; then
  ok "distinct fixture seeds produce distinct series (A=$LA B=$LB)"
else
  bad "projects share fixture values or miss data (A=$LA B=$LB)"
fi

# 3. stop A; B must be unaffected
OBS01_PROJECT=obs01-isoa bash scripts/demo-down.sh --volumes >/dev/null 2>&1
sleep 3
if curl -sf "$UB/-/ready" >/dev/null 2>&1 && wait_telemetry "$UB"; then
  ok "stopping A does not affect B (B still ingesting)"
else
  bad "stopping A affected B"
fi

# 4. failed startup (port conflict) leaves no state and does not affect B
OBS01_PROJECT=obs01-isoc GRAFANA_PORT=${PB[0]} PROM_PORT=${PB[1]} FIXTURE_PORT=${PB[2]} \
  ALERTMANAGER_PORT=${PB[3]} BLACKBOX_PORT=${PB[4]} \
  bash scripts/demo-up.sh >/tmp/obs01-isoc-up.log 2>&1
rcC=$?
if [ "$rcC" -ne 0 ]; then
  ok "failed startup (port conflict) exits non-zero"
else
  bad "failed startup exited 0 (should refuse busy ports)"
fi
NC="$(docker ps -a --format '{{.Names}}' | grep -c obs01-isoc || true)"
VC="$(docker volume ls -q | grep -c '^obs01-isoc' || true)"
[ "${NC:-0}" = "0" ] && [ "${VC:-0}" = "0" ] && ok "failed startup left no containers/volumes for obs01-isoc" || bad "failed startup left state (containers=$NC volumes=$VC)"
if curl -sf "$UB/-/ready" >/dev/null 2>&1; then
  ok "failed startup did not affect B"
else
  bad "failed startup affected B"
fi

# teardown B
OBS01_PROJECT=obs01-isob bash scripts/demo-down.sh --volumes >/dev/null 2>&1
rm -rf "$RUNB"
LEFT="$(docker ps -a --format '{{.Names}}' | grep -cE 'obs01-iso[ab]' || true)"
[ "${LEFT:-0}" = "0" ] && ok "teardown clean (no iso containers remain)" || bad "teardown left $LEFT containers"

echo
echo "============================================"
echo " run-isolation: $PASSED passed, $FAILED failed"
echo "============================================"
[ "$FAILED" -eq 0 ] || exit 1
exit 0