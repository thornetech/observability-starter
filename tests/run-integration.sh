#!/usr/bin/env bash
# run-integration.sh — end-to-end verification against the RUNNING isolated
# demo stack (started by scripts/demo-up.sh). Validates the full data path:
#
#   targets → ingestion → Grafana provisioning (datasource + dashboards +
#   provisioned-JSON fidelity) → every dashboard panel query → missing-data
#   semantics → Prometheus restart persistence.
#
# Honest classification: PASSED / FAILED / BLOCKED / SKIPPED are reported
# separately; nothing blocked or skipped counts as passed. A container being
# up is never treated as evidence of a working monitoring solution.
#
# Usage: tests/run-integration.sh   (env overrides: OBS01_PROJECT, PROM URL, GRAFANA URL)
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PROJECT="${OBS01_PROJECT:-obs01-demo}"
# Ports follow the repo's .env defaults; shell env overrides win
# (captured BEFORE sourcing .env, which would otherwise clobber them).
OV_PROM="${OBS01_PROM_URL:-}"; OV_GRAFANA="${OBS01_GRAFANA_URL:-}"
OV_PROM_PORT="${PROM_PORT:-}"; OV_GRAFANA_PORT="${GRAFANA_PORT:-}"
if [ -f .env ]; then set -a; . ./.env; set +a; fi
if [ -n "$OV_PROM_PORT" ]; then PROM_PORT="$OV_PROM_PORT"; fi
if [ -n "$OV_GRAFANA_PORT" ]; then GRAFANA_PORT="$OV_GRAFANA_PORT"; fi
PROM="${OV_PROM:-http://127.0.0.1:${PROM_PORT:-9090}}"
GRAFANA="${OV_GRAFANA:-http://127.0.0.1:${GRAFANA_PORT:-3000}}"
PW="${GRAFANA_ADMIN_PASSWORD:-}"
[ -z "$PW" ] && [ -f .env ] && PW="$(grep '^GRAFANA_ADMIN_PASSWORD=' .env | cut -d= -f2)"
# namespaced replay state, same convention as demo-up.sh
if [ -n "${OBS01_RUN_DIR:-}" ]; then
  RUN_DIR="$OBS01_RUN_DIR"
elif [ "$PROJECT" = "obs01-demo" ]; then
  RUN_DIR="$ROOT/fixtures/run"
else
  RUN_DIR="$ROOT/fixtures/run-$PROJECT"
fi
PIDFILE="$RUN_DIR/replay.pid"

PASSED=0; FAILED=0; BLOCKED=0; SKIPPED=0
ok()   { PASSED=$((PASSED+1));  echo "PASSED   $1"; }
bad()  { FAILED=$((FAILED+1));  echo "FAILED   $1"; }
blk()  { BLOCKED=$((BLOCKED+1)); echo "BLOCKED  $1"; }
skp()  { SKIPPED=$((SKIPPED+1)); echo "SKIPPED  $1"; }

pq() { # prometheus instant query -> python-evaluable JSON body
  curl -sf --get "$PROM/api/v1/query" --data-urlencode "query=$1"
}
pqr() { # prometheus query_range (1h, 60s step)
  local end start
  end="$(date +%s)"; start=$((end-3600))
  curl -sf --get "$PROM/api/v1/query_range" --data-urlencode "query=$1" \
    --data-urlencode "start=$start" --data-urlencode "end=$end" --data-urlencode "step=60"
}
hist_val() { # url expr time -> value at that timestamp, or NONE
  curl -sf --get "$1/api/v1/query" --data-urlencode "query=$2" --data-urlencode "time=$3" 2>/dev/null | python3 -c "
import json,sys
try:
    r=json.load(sys.stdin)['data']['result']
    print(r[0]['value'][1] if r else 'NONE')
except Exception:
    print('NONE')"
}
hist_labels() { # url expr time -> sorted label JSON, or NONE
  curl -sf --get "$1/api/v1/query" --data-urlencode "query=$2" --data-urlencode "time=$3" 2>/dev/null | python3 -c "
import json,sys
try:
    r=json.load(sys.stdin)['data']['result']
    print(json.dumps(r[0]['metric'], sort_keys=True) if r else 'NONE')
except Exception:
    print('NONE')"
}
pick_free_port() {
  for p in $(seq 13200 13299); do
    ss -tln "sport = :$p" 2>/dev/null | grep -q LISTEN || { echo "$p"; return; }
  done
  echo 13200
}

echo "== 0. reachability =="
if curl -sf "$PROM/-/healthy" >/dev/null && curl -sf "$GRAFANA/api/health" >/dev/null; then
  ok "Prometheus and Grafana reachable (project $PROJECT)"
else
  blk "stack not reachable at $PROM / $GRAFANA — run scripts/demo-up.sh (isolated ports) first"
  echo; echo "SUMMARY: $PASSED passed, $FAILED failed, $BLOCKED blocked, $SKIPPED skipped"
  exit 1
fi
# file_sd refreshes on its own interval (15 s); after a Prometheus restart
# the target list can be empty for a few seconds — wait instead of racing it.
for _ in $(seq 1 30); do
  T="$(curl -sf "$PROM/api/v1/targets" 2>/dev/null || echo '{}')"
  NJOBS="$(printf '%s' "$T" | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin)
    print(len({t['labels'].get('job') for t in d['data']['activeTargets'] if t['health']=='up'}))
except Exception:
    print(0)")"
  [ "$NJOBS" -ge 4 ] && break
  sleep 2
done
# bounded readiness for the telemetry the suite actually needs:
# fleet liveness gauge, at least one reporting host, and the phase gauge.
# Polling with a bound; no fixed long sleeps.
telem_ok=0
for _ in $(seq 1 45); do
  FU="$(pq 'obs01_fixture_fleet_up' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '0')")"
  HN="$(pq 'count(count by (host) (node_boot_time_seconds))' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '0')")"
  PG="$(pq 'count(obs01_demo_scenario_phase)' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '0')")"
  if [ "$FU" = "1" ] && [ "$HN" != "0" ] && [ "$PG" = "1" ]; then telem_ok=1; break; fi
  sleep 2
done
[ "$telem_ok" = "1" ] && ok "bounded telemetry readiness: fleet up, hosts reporting, phase gauge present" || bad "telemetry not ready within bound (fleet=$FU hosts=$HN phase=$PG)"

echo "== 1. scrape targets =="
T="$(curl -sf "$PROM/api/v1/targets")"
for job in prometheus alertmanager fixture-fleet blackbox-http; do
  H="$(printf '%s' "$T" | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(next((t['health'] for t in d['data']['activeTargets'] if t['labels'].get('job')=='$job'), 'absent'))")"
  [ "$H" = "up" ] && ok "target job=$job is up" || bad "target job=$job health=$H"
done
# isolation + identity assertions: the demo config exposes exactly the
# synthetic fleet, the stack's own alertmanager, and the container-network
# probe target — and the real-host job must not exist in demo mode.
INST="$(printf '%s' "$T" | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(next((t['labels'].get('instance') for t in d['data']['activeTargets'] if t['labels'].get('job')=='fixture-fleet'), 'absent'))")"
[ "$INST" = "fixture-exporter:9100" ] && ok "fixture-fleet target identity is fixture-exporter:9100" || bad "fixture-fleet target instance = $INST"
AMINST="$(printf '%s' "$T" | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(next((t['labels'].get('instance') for t in d['data']['activeTargets'] if t['labels'].get('job')=='alertmanager'), 'absent'))")"
[ "$AMINST" = "alertmanager:9093" ] && ok "alertmanager self-monitoring identity is alertmanager:9093" || bad "alertmanager target instance = $AMINST"
BBINST="$(printf '%s' "$T" | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(next((t['labels'].get('instance') for t in d['data']['activeTargets'] if t['labels'].get('job')=='blackbox-http'), 'absent'))")"
[ "$BBINST" = "http://probe-target:8080/" ] && ok "blackbox-http target identity is the synthetic probe URL (relabeled instance)" || bad "blackbox-http target instance = $BBINST"
NODEUP="$(pq 'count(up{job="node"})' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '0')")"
[ "$NODEUP" = "0" ] && ok "isolation: no real-host (node) job targets in demo config" || bad "demo config exposes node job targets: $NODEUP"

echo "== 2. synthetic ingestion =="
N="$(pq 'count(count by (host) (node_boot_time_seconds))' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
[ "$N" != "none" ] && ok "hosts reporting: $N (demo fleet; 2 expected during node-03 offline window)" || bad "no node_boot_time_seconds series ingested"
FLEET="$(pq 'obs01_fixture_fleet_up' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
[ "$FLEET" = "1" ] && ok "fixture fleet liveness gauge == 1" || bad "obs01_fixture_fleet_up == $FLEET"
PH="$(pq 'obs01_demo_scenario_phase' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
[ "$PH" != "none" ] && ok "scenario phase gauge present (phase=$PH)" || bad "scenario phase gauge missing"

echo "== 3. Grafana provisioning =="
DS="$(curl -sf -u "admin:$PW" "$GRAFANA/api/datasources")"
printf '%s' "$DS" | python3 -c "
import json,sys
d=json.load(sys.stdin)
x=next((i for i in d if i['uid']=='obs01-prom'), None)
sys.exit(0 if x and x['type']=='prometheus' and x.get('isDefault') else 1)" \
  && ok "datasource obs01-prom provisioned (prometheus, default)" || bad "datasource obs01-prom missing/wrong"
SRCH="$(curl -sf -u "admin:$PW" "$GRAFANA/api/search?type=dash-db")"
printf '%s' "$SRCH" | python3 -c "
import json,sys
d=json.load(sys.stdin)
want={'obs01-overview':'Observability Starter','obs01-host':'Observability Starter',
      'obs01-health':'Observability Starter','obs01-gpu':'Observability Starter',
      'obs01-svcbackup':'Observability Starter',
      'obs01-demo-notice':'Observability Starter (Demo)'}
got={x.get('uid'): x.get('folderTitle') for x in d}
missing=[u for u in want if u not in got]
wrongfolder=[u for u in want if u in got and got[u]!=want[u]]
if missing or wrongfolder:
    print(f'missing={missing} wrong-folder={wrongfolder}'); sys.exit(1)
print('all 6 dashboards in correct folders')" \
  && ok "6 dashboards provisioned into correct folders (5 core + demo notice)" || bad "dashboard provisioning incomplete"

echo "== 4. provisioned-JSON fidelity (repo file == what Grafana serves) =="
python3 - "$GRAFANA" "$PW" <<'PYEOF'
import json, sys, glob, urllib.request, base64
grafana, pw = sys.argv[1], sys.argv[2]
auth = base64.b64encode(f"admin:{pw}".encode()).decode()
fails = []
for path in sorted(glob.glob("dashboards/*/*.json")):
    local = json.load(open(path))
    req = urllib.request.Request(f"{grafana}/api/dashboards/uid/{local['uid']}",
                                 headers={"Authorization": f"Basic {auth}"})
    try:
        remote = json.load(urllib.request.urlopen(req, timeout=10))["dashboard"]
    except Exception as e:
        fails.append(f"{local['uid']}: fetch failed ({e})"); continue
    if remote.get("title") != local["title"]:
        fails.append(f"{local['uid']}: title drift {remote.get('title')!r}")
    l_titles = sorted(p.get("title","") for p in local["panels"])
    r_titles = sorted(p.get("title","") for p in remote.get("panels",[]))
    if l_titles != r_titles:
        fails.append(f"{local['uid']}: panel set drift")
    l_exprs = sorted(t["expr"] for p in local["panels"] for t in p.get("targets",[]))
    r_exprs = sorted(t.get("expr","") for p in remote.get("panels",[]) for t in p.get("targets",[]))
    if l_exprs != r_exprs:
        fails.append(f"{local['uid']}: expr drift")
print("\n".join(fails) if fails else "repo JSON == provisioned JSON for all dashboards (title/panels/exprs)")
sys.exit(1 if fails else 0)
PYEOF
[ $? -eq 0 ] && ok "provisioned dashboards match repo artifacts" || bad "provisioned dashboard drift detected"

echo "== 5. panel query sweep (every dashboard expr, 1h range) =="
python3 - "$PROM" <<'PYEOF'
import json, sys, glob, urllib.parse, urllib.request, re
prom = sys.argv[1]
def q(expr, rng=True):
    e = expr.replace("$__rate_interval", "2m").replace("$__all", ".+")
    e = re.sub(r'\$host\b', '.+', e); e = re.sub(r'\$gpu\b', '.+', e)
    base = f"{prom}/api/v1/query_range" if rng else f"{prom}/api/v1/query"
    qs = {"query": e}
    if rng:
        import time
        end = int(time.time()); qs.update(start=end-3600, end=end, step=60)
    url = base + "?" + urllib.parse.urlencode(qs)
    try:
        with urllib.request.urlopen(url, timeout=15) as r:
            d = json.load(r)
        res = d["data"]["result"]
        return ("error", d) if d.get("status") != "success" else ("data" if res else "empty", None)
    except urllib.error.HTTPError as he:
        return ("httperror", he.code)
    except Exception as ex:
        return ("exception", str(ex))
errors, empties, total = [], [], 0
for path in sorted(glob.glob("dashboards/*/*.json")):
    doc = json.load(open(path))
    for p in doc["panels"]:
        for t in p.get("targets", []):
            total += 1
            kind, detail = q(t["expr"], rng=not t.get("instant", False))
            label = f"{doc['uid']}/{p.get('title','?')}[{t.get('refId')}]"
            if kind in ("error", "httperror", "exception"):
                errors.append(f"{label}: {kind} {detail}")
            elif kind == "empty":
                empties.append(label)
print(f"swept {total} panel queries")
for e in errors: print("QUERY-ERROR:", e)
print("empty (legitimate when nothing is firing / no data yet):")
for e in empties: print("  EMPTY:", e)
sys.exit(1 if errors else 0)
PYEOF
[ $? -eq 0 ] && ok "all panel queries execute without error (empty results listed above are legitimate states, e.g. ALERTS before firings)" || bad "panel query errors detected"

echo "== 6. missing-data semantics (absence != zero) =="
if [ -f "$PIDFILE" ]; then
  RP="$(cat "$PIDFILE" 2>/dev/null || true)"
  if [ -n "$RP" ] && grep -qa demo-replay "/proc/$RP/cmdline" 2>/dev/null; then
    kill "$RP" 2>/dev/null && echo "replay stopped (pid $RP) — scenario will restart from cycle 0 when replay resumes"
    # wait for actual death (SIGTERM is deferred until a foreground sleep
    # returns unless the script waits on a background sleep)
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$RP" 2>/dev/null || break
      sleep 1
    done
    rm -f "$RUN_DIR/textfile/obs01-fleet.prom"
    sleep 25   # > one scrape interval: staleness markers applied
    GONE="$(pq 'count(node_boot_time_seconds)' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'empty')")"
    UPSTILL="$(pq 'up{job="fixture-fleet"}' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
    if [ "$GONE" = "empty" ] && [ "$UPSTILL" = "1" ]; then
      ok "host telemetry absence: series went stale (count empty) while collector stayed up (up=1)"
    else
      bad "absence semantics: count=$GONE up=$UPSTILL (expected empty/1)"
    fi
    OBS01_RUN_DIR="$RUN_DIR" nohup bash scripts/demo-replay.sh >> "$RUN_DIR/replay.log" 2>&1 &
    sleep 25
    BACK="$(pq 'count(node_boot_time_seconds)' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'empty')")"
    [ "$BACK" != "empty" ] && ok "telemetry recovery: series resumed after replay restart (count=$BACK)" || bad "series did not resume after replay restart"
  else
    blk "pidfile exists but its process is not a demo-replay writer — refusing to kill; stop/start the demo cleanly first"
  fi
else
  blk "replay not running (no pidfile) — cannot test absence/recovery semantics; start demo first"
fi

echo "== 7. restart persistence — historical identity =="
# Record exact historical observations BEFORE the restart: metric name,
# complete label set, timestamp, expected value. Post-restart verification
# re-queries the ORIGINAL timestamps; new ingestion is verified separately
# so fresh samples can never substitute for surviving history.
# Pick timestamps where ALL three series have samples: the fixture replay
# loops the scenario (a fixed offset can land in a host's offline window)
# and a young stack may only have a few seconds of history — try small
# offsets first so the record succeeds regardless of stack age.
VAL_A=NONE; VAL_B=NONE; VAL_C=NONE
for OFF in 15 30 45 60 90 120 150; do
  NOW="$(date +%s)"
  T_A=$((NOW - OFF)); T_B=$((NOW - OFF - 15)); T_C=$((NOW - OFF - 30))
  VAL_A="$(hist_val "$PROM" 'node_boot_time_seconds{host="demo-node-02"}' "$T_A")"
  VAL_B="$(hist_val "$PROM" 'node_cpu_seconds_total{host="demo-node-02",cpu="1",mode="idle"}' "$T_B")"
  VAL_C="$(hist_val "$PROM" 'obs01_demo_scenario_phase' "$T_C")"
  [ "$VAL_A" != "NONE" ] && [ "$VAL_B" != "NONE" ] && [ "$VAL_C" != "NONE" ] && break
done
# Young-stack last resort: a very young stack may have no sample at any
# pre-restart offset (first scrapes still landing). All three metrics share
# one exporter scrape, so recording all of them at the newest available
# sample timestamp is a valid multi-metric historical record.
if [ "$VAL_A" = "NONE" ] || [ "$VAL_B" = "NONE" ] || [ "$VAL_C" = "NONE" ]; then
  T_S="$(hist_val "$PROM" 'timestamp(node_boot_time_seconds)' "$NOW")"
  if [ "$T_S" != "NONE" ]; then
    T_A="$T_S"; T_B="$T_S"; T_C="$T_S"
    VAL_A="$(hist_val "$PROM" 'node_boot_time_seconds{host="demo-node-02"}' "$T_A")"
    VAL_B="$(hist_val "$PROM" 'node_cpu_seconds_total{host="demo-node-02",cpu="1",mode="idle"}' "$T_B")"
    VAL_C="$(hist_val "$PROM" 'obs01_demo_scenario_phase' "$T_C")"
    echo "historical record fallback: single scrape timestamp $T_S"
  fi
fi
LAB_A="$(hist_labels "$PROM" 'node_boot_time_seconds{host="demo-node-02"}' "$T_A")"
if [ "$VAL_A" != "NONE" ] && [ "$VAL_B" != "NONE" ] && [ "$VAL_C" != "NONE" ]; then
  ok "pre-restart historical observations recorded (boot=$VAL_A idle=$VAL_B phase=$VAL_C)"
else
  bad "could not record pre-restart observations (A=$VAL_A B=$VAL_B C=$VAL_C)"
fi
T_RESTART="$(date +%s)"
docker compose -f compose.yaml -f compose.demo.yaml -p "$PROJECT" restart prometheus >/dev/null 2>&1
for i in $(seq 1 60); do curl -sf "$PROM/-/ready" >/dev/null && break; sleep 2; done
curl -sf "$PROM/-/ready" >/dev/null && ok "Prometheus query-ready after restart (/-/ready)" || bad "Prometheus never became query-ready after restart"
R_A="$(hist_val "$PROM" 'node_boot_time_seconds{host="demo-node-02"}' "$T_A")"
R_B="$(hist_val "$PROM" 'node_cpu_seconds_total{host="demo-node-02",cpu="1",mode="idle"}' "$T_B")"
R_C="$(hist_val "$PROM" 'obs01_demo_scenario_phase' "$T_C")"
R_LAB="$(hist_labels "$PROM" 'node_boot_time_seconds{host="demo-node-02"}' "$T_A")"
if [ "$VAL_A" = "NONE" ] || [ "$VAL_B" = "NONE" ] || [ "$VAL_C" = "NONE" ]; then
  bad "historical comparison inconclusive: pre-restart record incomplete (fallback exhausted)"
elif [ "$R_A" = "$VAL_A" ] && [ "$R_B" = "$VAL_B" ] && [ "$R_C" = "$VAL_C" ] && [ "$R_LAB" = "$LAB_A" ]; then
  ok "historical observations survived restart at original timestamps and labels"
else
  bad "historical persistence FAILED: before=($VAL_A/$VAL_B/$VAL_C) after=($R_A/$R_B/$R_C); labels $LAB_A vs $R_LAB"
fi
# New ingestion: the sample serving "now" must have been WRITTEN at or after
# the restart (lookback cannot fabricate future timestamps) — this proves
# ingestion resumed, not merely that history survived.
NEW_TS=NONE
for i in 1 2 3 4 5 6 7 8; do
  # bounded wait: the first post-restart scrape can be up to one scrape
  # interval after query-readiness; polling until a post-restart sample
  # serves "now" keeps the check honest without a fixed long sleep.
  NEW_TS="$(hist_val "$PROM" 'timestamp(obs01_demo_scenario_phase)' "$(date +%s)")"
  if [ "$NEW_TS" != "NONE" ] && awk "BEGIN{exit !($NEW_TS >= $T_RESTART)}"; then break; fi
  sleep 5
done
if [ "$NEW_TS" != "NONE" ] && awk "BEGIN{exit !($NEW_TS >= $T_RESTART)}"; then
  ok "new ingestion resumes post-restart (served sample ts=$NEW_TS >= restart $T_RESTART)"
else
  bad "no new ingestion after restart (served ts=$NEW_TS restart=$T_RESTART)"
fi
# negative control: a fresh disposable volume must FAIL the same verification
NEGPORT="$(pick_free_port)"
if [ ! -d "$RUN_DIR/prometheus-config" ]; then
  blk "negative control skipped: demo config tree missing at $RUN_DIR/prometheus-config (run demo-up first)"
else
  # idempotent pre-clean: an interrupted earlier run must never block this
  # control (leftover container/volume names are suite-owned).
  docker rm -f obs01-negprom >/dev/null 2>&1 || true
  docker volume rm obs01-negvol >/dev/null 2>&1 || true
  docker volume create obs01-negvol >/dev/null
  docker run -d --rm --name obs01-negprom -p "127.0.0.1:${NEGPORT}:9090" \
    -v obs01-negvol:/prometheus \
    -v "$RUN_DIR/prometheus-config:/etc/prometheus-demo:ro" \
    prom/prometheus:v3.13.7 \
    --config.file=/etc/prometheus-demo/prometheus.yml \
    --storage.tsdb.path=/prometheus >/dev/null
  for i in $(seq 1 30); do curl -sf "http://127.0.0.1:${NEGPORT}/-/ready" >/dev/null && break; sleep 1; done
  if ! curl -sf "http://127.0.0.1:${NEGPORT}/-/ready" >/dev/null; then
    bad "negative control inconclusive: disposable prometheus never became ready (config mount problem)"
  else
    N_A="$(hist_val "http://127.0.0.1:${NEGPORT}" 'node_boot_time_seconds{host="demo-node-01"}' "$T_A")"
    if [ "$N_A" = "NONE" ]; then
      ok "negative control: fresh empty volume correctly reports NO historical observations"
    else
      bad "negative control vacuous: fresh volume returned $N_A for a historical timestamp"
    fi
  fi
  docker stop obs01-negprom >/dev/null 2>&1
  # --rm container teardown is async: wait for the container to disappear
  # before removing the volume, retry once if the mount is still held, and
  # assert the volume is gone (a leftover would poison the next run's
  # "fresh volume" premise).
  for i in 1 2 3 4 5 6 7 8 9 10; do
    docker ps -a --format '{{.Names}}' | grep -qx obs01-negprom || break
    sleep 1
  done
  docker volume rm obs01-negvol >/dev/null 2>&1 \
    || { sleep 2; docker volume rm obs01-negvol >/dev/null 2>&1 || true; }
  if docker volume ls -q | grep -qx obs01-negvol; then
    bad "negative control left volume obs01-negvol behind"
  fi
fi
ERRLOG="$(docker logs "${PROJECT}-prometheus-1" --since 2m 2>&1 | grep -ciE 'error|fail' || true)"
[ "${ERRLOG:-0}" -le 2 ] && ok "prometheus logs clean after restart (matched-lines=$ERRLOG)" || bad "prometheus error log lines after restart: $ERRLOG"

echo
echo "============================================"
echo " run-integration: $PASSED passed, $FAILED failed, $BLOCKED blocked, $SKIPPED skipped"
echo "============================================"
[ "$FAILED" -eq 0 ] && [ "$BLOCKED" -eq 0 ] || exit 1
exit 0