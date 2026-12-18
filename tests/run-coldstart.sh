#!/usr/bin/env bash
# run-coldstart.sh — cold-start validation series.
#
# N trials (default 10), each: fresh project on distinct free ports (5 per
# trial: grafana/prometheus/fixture/alertmanager/blackbox), timed demo-up,
# bounded telemetry-readiness wait, Grafana datasource check, resource-limit
# + hardening verification via `docker inspect` (mem_limit/cpus ACTUALLY
# applied; no-new-privileges, cap_drop ALL, read-only root FS where the
# image tolerates it), bounded smoke (trial 1 additionally runs the full
# integration suite), teardown with volume cleanup verification. Every
# trial appends one line to the log (default /tmp/obs01-coldstart.log) and
# keeps per-trial output under /tmp/obs01-cs-trial-N/.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
TRIALS="${1:-10}"
LOG="${2:-/tmp/obs01-coldstart.log}"
: > "$LOG"
echo "cold-start series: $TRIALS trials, log $LOG" | tee -a "$LOG"

q() { curl -sf --get "$1/api/v1/query" --data-urlencode "query=$2" | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')" 2>/dev/null || echo none; }

free_quintet() { # echo "g p f a b" first five consecutive free ports
  local start=${1:-13500} g p f a b
  for g in $(seq "$start" 13886); do
    p=$((g+1)); f=$((g+2)); a=$((g+3)); b=$((g+4))
    if ! ss -tln "sport = :$g" 2>/dev/null | grep -q LISTEN \
      && ! ss -tln "sport = :$p" 2>/dev/null | grep -q LISTEN \
      && ! ss -tln "sport = :$f" 2>/dev/null | grep -q LISTEN \
      && ! ss -tln "sport = :$a" 2>/dev/null | grep -q LISTEN \
      && ! ss -tln "sport = :$b" 2>/dev/null | grep -q LISTEN; then
      echo "$g $p $f $a $b"; return 0
    fi
  done
  return 1
}

wait_telemetry() { # url
  local url="$1" i fu hn
  for i in $(seq 1 45); do
    fu="$(q "$url" 'obs01_fixture_fleet_up')"; hn="$(q "$url" 'count(count by (host) (node_boot_time_seconds))')"
    [ "$fu" = "1" ] && [ "$hn" != "0" ] && [ "$hn" != "none" ] && return 0
    sleep 2
  done
  return 1
}

check_limits() { # proj -> echoes OK or FAIL:<detail>; verifies the compose
  # resource bounds are ACTUALLY applied (docker inspect, not compose text)
  # and the documented hardening posture holds on every running container.
  local proj="$1" bad="" svc mem cpus cname gm gc ro se cd
  # service:expected_mem_bytes:expected_nano_cpus (mirrors compose.yaml)
  while read -r svc mem cpus; do
    [ -z "$svc" ] && continue
    cname="${proj}-${svc}-1"
    gm="$(docker inspect -f '{{.HostConfig.Memory}}' "$cname" 2>/dev/null || echo missing)"
    gc="$(docker inspect -f '{{.HostConfig.NanoCpus}}' "$cname" 2>/dev/null || echo missing)"
    if [ "$gm" != "$mem" ] || [ "$gc" != "$cpus" ]; then
      bad="$bad ${svc}(mem=$gm want=$mem cpus=$gc want=$cpus)"
    fi
    ro="$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$cname" 2>/dev/null || echo missing)"
    se="$(docker inspect -f '{{.HostConfig.SecurityOpt}}' "$cname" 2>/dev/null || echo missing)"
    cd="$(docker inspect -f '{{.HostConfig.CapDrop}}' "$cname" 2>/dev/null || echo missing)"
    case "$se" in *"no-new-privileges:true"*) ;; *) bad="$bad ${svc}(secopt=$se)";; esac
    case "$cd" in *ALL*) ;; *) bad="$bad ${svc}(capdrop=$cd)";; esac
    # read-only root FS: expected everywhere EXCEPT the two documented
    # honest exceptions (compose.yaml inline comments + docs/deployment.md):
    # grafana (entrypoint/provisioning paths + demo-overlay nested bind) and
    # blackbox-exporter (image startup touches the root FS beyond /tmp).
    # Both still carry no-new-privileges + cap_drop ALL + tmpfs /tmp +
    # bounded mem/cpu, which ARE enforced for them above/below.
    case "$svc" in
      grafana|blackbox-exporter)
        : ;;
      *) [ "$ro" = "true" ] || bad="$bad ${svc}(ro=$ro)" ;;
    esac
  done <<EOF
prometheus 1073741824 1000000000
grafana 1610612736 1000000000
alertmanager 268435456 500000000
blackbox-exporter 134217728 250000000
fixture-exporter 134217728 250000000
probe-target 67108864 250000000
EOF
  if [ -z "$bad" ]; then echo OK; else echo "FAIL:$bad"; fi
}

OVERALL=0; TRIAL_OK=0
for ((i=1; i<=TRIALS; i++)); do
  TD="/tmp/obs01-cs-trial-$i"; mkdir -p "$TD"
  if ! read -r G P F A B <<<"$(free_quintet $((13500 + i * 10)))"; then
    echo "trial $i: no free ports" | tee -a "$LOG"; OVERALL=$((OVERALL+1)); continue
  fi
  PROJ="obs01-cs$i"
  echo "trial $i: project $PROJ ports $G/$P/$F/$A/$B" | tee -a "$LOG"
  t0="$(date +%s)"
  OBS01_PROJECT="$PROJ" GRAFANA_PORT="$G" PROM_PORT="$P" FIXTURE_PORT="$F" \
    ALERTMANAGER_PORT="$A" BLACKBOX_PORT="$B" \
    bash scripts/demo-up.sh >"$TD/up.log" 2>&1; rc=$?
  t1="$(date +%s)"
  tel=FAIL
  if [ "$rc" -eq 0 ]; then
    wait_telemetry "http://127.0.0.1:$P" && tel=OK || tel=FAIL
  fi
  t2="$(date +%s)"
  gra=FAIL
  if [ "$rc" -eq 0 ] && [ "$tel" = "OK" ]; then
    PW="${GRAFANA_ADMIN_PASSWORD:-}"; [ -z "$PW" ] && [ -f .env ] && PW="$(grep '^GRAFANA_ADMIN_PASSWORD=' .env | cut -d= -f2)"
    curl -sf -u "admin:${PW}" "http://127.0.0.1:$G/api/datasources" >/dev/null 2>&1 && gra=OK || gra=FAIL
  fi
  t3="$(date +%s)"
  # resource limits + hardening: verified via docker inspect on the RUNNING
  # containers (a compose file that says 1g is not a stack that IS 1g).
  lim="skipped"
  if [ "$rc" -eq 0 ]; then
    lim="$(check_limits "$PROJ")"
    [ "$lim" != OK ] && echo "trial $i: limits detail $lim" >> "$LOG"
  fi
  # smoke: targets up + hosts + phase on the trial stack — BEFORE the
  # integration suite, which restarts Prometheus mid-run (transient target
  # states would otherwise pollute the smoke signal). NU gets a bounded
  # retry: the first scrape may land a few seconds after telemetry starts.
  # The demo config discovers 4 targets (prometheus self, alertmanager,
  # fixture-fleet, blackbox-http); >=2 keeps the smoke robust while the
  # integration/isolation suites assert the exact per-job breakdown.
  smoke="skipped"; NU=""; HN=""; PH=""
  if [ "$rc" -eq 0 ] && [ "$tel" = "OK" ]; then
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      NU="$(curl -sf "http://127.0.0.1:$P/api/v1/targets" | python3 -c "import json,sys; print(sum(1 for t in json.load(sys.stdin)['data']['activeTargets'] if t['health']=='up'))" 2>/dev/null || echo 0)"
      [ "$NU" -ge 2 ] 2>/dev/null && break
      sleep 2
    done
    HN="$(q "http://127.0.0.1:$P" 'count(count by (host) (node_boot_time_seconds))')"
    PH="$(q "http://127.0.0.1:$P" 'obs01_demo_scenario_phase')"
    if [ "$NU" -ge 2 ] 2>/dev/null && [ "$HN" != "0" ] && [ "$HN" != "none" ] && [ "$PH" != "none" ]; then
      smoke=OK
    else
      smoke=FAIL
      echo "trial $i: smoke detail nu=$NU hn=$HN ph=$PH" >> "$LOG"
    fi
  fi
  integ="skipped"
  if [ "$i" -eq 1 ]; then
    if OBS01_PROJECT="$PROJ" PROM_PORT="$P" GRAFANA_PORT="$G" FIXTURE_PORT="$F" \
       ALERTMANAGER_PORT="$A" BLACKBOX_PORT="$B" \
       bash tests/run-integration.sh >"$TD/integration.log" 2>&1; then
      integ="PASS"; grep -c '^PASSED' "$TD/integration.log" | xargs -I{} echo "trial $i: integration {} PASSED checks" >> "$LOG"
    else
      integ="FAIL"; tail -3 "$TD/integration.log" >> "$LOG"
    fi
  fi
  # teardown + cleanup verification
  OBS01_PROJECT="$PROJ" GRAFANA_PORT="$G" PROM_PORT="$P" FIXTURE_PORT="$F" \
    ALERTMANAGER_PORT="$A" BLACKBOX_PORT="$B" \
    bash scripts/demo-down.sh --volumes >"$TD/down.log" 2>&1
  LEFTC="$(docker ps -a --format '{{.Names}}' | grep -c "$PROJ" || true)"
  LEFTV="$(docker volume ls -q | grep -c "^${PROJ}_" || true)"
  cleanup=OK; { [ "${LEFTC:-0}" != "0" ] || [ "${LEFTV:-0}" != "0" ]; } && cleanup=FAIL
  res=PASS
  { [ "$rc" -ne 0 ] || [ "$tel" = FAIL ] || [ "$gra" = FAIL ] || [ "$smoke" = FAIL ] || [ "$cleanup" = FAIL ] || [ "$integ" = FAIL ]; } && res=FAIL
  case "$lim" in FAIL*) res=FAIL ;; esac   # lim carries a FAIL: detail suffix
  echo "trial $i: up=$((t1-t0))s telemetry=$((t2-t1))s grafana=$((t3-t2))s rc=$rc tel=$tel gra=$gra lim=$lim smoke=$smoke integ=$integ cleanup=$cleanup => $res" | tee -a "$LOG"
  [ "$res" = PASS ] && TRIAL_OK=$((TRIAL_OK+1)) || OVERALL=$((OVERALL+1))
done

echo "============================================" | tee -a "$LOG"
echo " cold-start series: $TRIAL_OK/$TRIALS trials passed ($OVERALL failed/skipped)" | tee -a "$LOG"
echo " per-trial logs: /tmp/obs01-cs-trial-N/" | tee -a "$LOG"
[ "$OVERALL" -eq 0 ] || exit 1
exit 0
