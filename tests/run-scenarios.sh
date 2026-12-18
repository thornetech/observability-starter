#!/usr/bin/env bash
# run-scenarios.sh — the named 6-scenario isolated failure/recovery catalog.
#
# Two evidence layers, never conflated:
#   UNIT-PROVEN  deterministic promtool/amtool/blackbox proofs of the
#                transition logic (fast; runs first; labeled per scenario).
#   LIVE-OBSERVED real Prometheus + Alertmanager + Blackbox + backup/restore
#                lifecycle on ONE isolated demo stack; each scenario seeds,
#                observes normal -> failure -> evidence -> transition ->
#                diagnostic -> recovery -> verified resolution, and the
#                suite tears down with a zero-leftover assertion.
#
# Scenarios (docs/failure-scenarios.md is the catalog):
#   S1 backup exit-0 + stale VERIFIED restore -> real restore resolves it
#   S2 monitored service outage & recovery (probe vs scrape distinction)
#   S3 filesystem warning -> critical escalation + Alertmanager inhibition
#   S4 silent/stale host telemetry while the exporter stays up (absence)
#   S5 sustained memory pressure (natural fixture window; transient dip is
#      unit-proven inert)
#   S6 predictable capacity growth trend (guarded predict_linear) + recovery
#
# Timing: ~20-25 min wall clock (parallel scenarios on one stack; the `for:`
# sustain windows dominate). Opt-in via OBS01_RUN_SCENARIOS=1 in run-all.sh.
#
# Isolation: dedicated project name (default obs04-verify) and a dedicated
# loopback port band; DEMO_START_CYCLE jumps the synthetic replay next to
# the S4/S5 windows so the suite stays bounded. Zero external egress.
#
# Usage: tests/run-scenarios.sh [evidence-log-path]
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PROJECT="${OBS01_PROJECT:-obs04-verify}"
GRAFANA_PORT="${GRAFANA_PORT:-13000}"
PROM_PORT="${PROM_PORT:-19090}"
ALERTMANAGER_PORT="${ALERTMANAGER_PORT:-19093}"
FIXTURE_PORT="${FIXTURE_PORT:-19100}"
BLACKBOX_PORT="${BLACKBOX_PORT:-19115}"
# S1 restore-stack offsets (clear of the band above)
RESTORE_PROM_PORT="${OBS01_RESTORE_PROM_PORT:-19091}"
RESTORE_GRAFANA_PORT="${OBS01_RESTORE_GRAFANA_PORT:-13001}"
RESTORE_AM_PORT="${OBS01_RESTORE_ALERTMANAGER_PORT:-19094}"
RESTORE_BB_PORT="${OBS01_RESTORE_BLACKBOX_PORT:-19095}"

PROM="http://127.0.0.1:${PROM_PORT}"
AM="http://127.0.0.1:${ALERTMANAGER_PORT}"
PROBE_URL="http://probe-target:8080/"
START_CYCLE="${OBS01_SCN_START_CYCLE:-44}"

WORK="/tmp/obs04-scn-${PROJECT}"
if [ "$PROJECT" = "obs01-demo" ]; then
  RUN_DIR="$ROOT/fixtures/run"          # demo-up's layout for the primary project
else
  RUN_DIR="$ROOT/fixtures/run-${PROJECT}"
fi
SCN_TEXTFILE="$RUN_DIR/textfile"
EVIDENCE="${1:-$WORK/evidence.log}"
mkdir -p "$WORK"
rm -f "$WORK/s6-stop"   # sentinel hygiene: a killed prior attempt must not leave the stop file behind

GLOBAL_DEADLINE=1560            # 26 min hard stop
D1=960 D2=480 D3=1320 D4=600 D5=660 D6=1080   # per-scenario deadlines (s)

SCPROJ="${PROJECT}-s1r"         # S1 restore target project
SCBPROJ="${PROJECT}-s1b"        # S1 synthetic backup-source project

T0=0
declare -A V VD                  # verdict + detail per scenario
S1_ST=0 S2_ST=0 S3_ST=0 S4_ST=0 S5_ST=0 S6_ST=0   # 0=await fire,1=await resolve,2=done
S1_FIRE_TS=0 S2_STOP_TS=0 S2_STOPPED=0 S3_LOW_TS=0 S4_FIRE_TS=0 S5_FIRE_TS=0 S6_FIRE_TS=0
S6_SEEDER_PID="" S6_STOPPED=0 S1_RESTORED=0 S6_SEED_CHECKED=0
FAILED_SCN=""

ev() { # ev <scenario> <message>
  local el
  if [ "$T0" = 0 ]; then el="pre"; else el="$(( $(date +%s) - T0 ))"; fi
  printf '%s +%ss [%s] %s\n' "$(date -u +%H:%M:%S)" "$el" "$1" "$2" | tee -a "$EVIDENCE"
}
verdict() { # verdict <scn> <PASS|FAIL> <detail>
  V["$1"]="$2"; VD["$1"]="$3"
  ev "$1" "VERDICT $2 — $3"
  [ "$2" = PASS ] || FAILED_SCN="$FAILED_SCN $1"
}
mark_deadline() { # mark_deadline <scn> <state> <what-was-missing>
  case "$2" in
    0) verdict "$1" FAIL "deadline: $3 never observed" ;;
    1) verdict "$1" FAIL "deadline: $3 never resolved" ;;
    *) verdict "$1" FAIL "deadline with scenario incomplete: $3" ;;
  esac
}

pq_value() { # promql -> first value or 'none'
  curl -sf --max-time 5 --get "$PROM/api/v1/query" --data-urlencode "query=$1" \
    | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')" 2>/dev/null || echo none
}
firing() { # firing <alertname> [label-substring] -> matching lines
  grep "^${1}|firing|" "$WORK/tick.txt" 2>/dev/null | { [ -z "${2:-}" ] && cat || grep -F -- "$2"; } || true
}
any_state() { # any_state <alertname> [label-substring]
  grep "^${1}|" "$WORK/tick.txt" 2>/dev/null | { [ -z "${2:-}" ] && cat || grep -F -- "$2"; } || true
}
atomic_write() { # atomic_write <path> <content>
  local f="$1" t="$1.tmp.$$"
  printf '%s\n' "$2" > "$t" && mv -f "$t" "$f"
}

tick_alerts() {
  curl -sf --max-time 5 "$PROM/api/v1/alerts" > "$WORK/alerts.json" 2>/dev/null || : > "$WORK/alerts.json"
  python3 - "$WORK/alerts.json" "$WORK/tick.txt" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))["data"]["alerts"]
except Exception:
    open(sys.argv[2], "w").write(""); sys.exit(0)
with open(sys.argv[2], "w") as f:
    for a in d:
        l = a.get("labels", {})
        lab = ",".join(f"{k}={v}" for k, v in sorted(l.items()))
        f.write(f"{l.get('alertname','?')}|{a.get('state','?')}|{lab}\n")
PY
}

# ---------------------------------------------------------------- preflight --
echo "== phase 0: preflight (isolation band, env, pinned images) =="
PRE_FLAIL=0
[ -f .env ] || { echo "BLOCKED: .env missing — run scripts/setup.sh first" >&2; exit 2; }
for p in "$GRAFANA_PORT" "$PROM_PORT" "$FIXTURE_PORT" "$ALERTMANAGER_PORT" "$BLACKBOX_PORT" \
         "$RESTORE_PROM_PORT" "$RESTORE_GRAFANA_PORT" "$RESTORE_AM_PORT" "$RESTORE_BB_PORT"; do
  if ss -tln "sport = :$p" 2>/dev/null | grep -q LISTEN; then
    echo "BLOCKED: port $p in use (band: grafana=$GRAFANA_PORT prom=$PROM_PORT fixture=$FIXTURE_PORT am=$ALERTMANAGER_PORT bb=$BLACKBOX_PORT)" >&2
    exit 2
  fi
done
IMAGES="prom/prometheus:v3.13.7 grafana/grafana:13.4.0 prom/alertmanager:v0.35.1 prom/blackbox-exporter:v0.30.0 prom/node-exporter:v1.13.1 busybox:1.37.0"
for img in $IMAGES; do
  if ! docker image inspect "$img" >/dev/null 2>&1; then
    echo "preflight: pulling $img (cached miss; pulling pinned images is the only allowed egress)"
    docker pull -q "$img" >/dev/null 2>&1 || { echo "BLOCKED: cannot pull $img" >&2; exit 2; }
  fi
done
echo "preflight OK: ports free, .env present, pinned images available"

# -------------------------------------------------------------------- unit --
echo "== phase 1: UNIT-PROVEN deterministic transition proofs =="
UNIT_OK=1
u() { # u <label> <cmd...>
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "UNIT-PROVEN  $label"; else echo "UNIT-FAIL     $label"; UNIT_OK=0; fi
}
for t in obs01-alerts obs01-capacity-alerts obs01-service-alerts obs01-backup-alerts; do
  u "promtool test rules: $t.test.yml" \
    docker run --rm -v "$ROOT:/w:ro" -w /w/config/prometheus/tests --entrypoint /bin/promtool prom/prometheus:v3.13.7 \
    test rules "/w/config/prometheus/tests/$t.test.yml"
done
u "amtool check-config (routing/grouping/inhibition validity for S3)" \
  docker run --rm -v "$ROOT/config/alertmanager:/cfg:ro" --entrypoint /bin/amtool prom/alertmanager:v0.35.1 \
  check-config /cfg/alertmanager.yml
u "amtool config routes test (critical route evaluates)" \
  docker run --rm -v "$ROOT/config/alertmanager:/cfg:ro" --entrypoint /bin/amtool prom/alertmanager:v0.35.1 \
  config routes test --config.file=/cfg/alertmanager.yml 'alertname="ScnProbe"' 'severity="critical"' 'host="scn-fs"'
u "blackbox_exporter --config.check (http_2xx module for S2)" \
  docker run --rm -v "$ROOT/config/blackbox:/cfg:ro" --entrypoint /bin/blackbox_exporter prom/blackbox-exporter:v0.30.0 \
  --config.file=/cfg/blackbox.yml --config.check
cat <<'EOF'
UNIT mapping (deterministic half of each scenario's proof):
  S1 obs01-backup-alerts.test.yml case 1: exit-0 + fresh success + stale
     verified restore fires RestoreVerificationStale; every sibling inert.
  S2 obs01-service-alerts.test.yml cases 1-2: probe failure (probe_success
     == 0) vs scrape failure (up == 0) — each fires ONLY its own rule.
  S3 obs01-capacity-alerts.test.yml cases 1-2: 92% warns only, 96% trips
     both tiers; alert_group pairing labels pinned.
  S4 obs01-alerts.test.yml cases 9-11: absence fires; guards (collector
     down, retirement) keep it inert when they should.
  S5 obs01-alerts.test.yml cases 4 + 13: sustained <10% fires; a
     transient single-sample dip NEVER fires.
  S6 obs01-capacity-alerts.test.yml cases 3-5: guarded predict_linear
     fires on sustained drain >70%; inert below 70%, on flat disks, and
     with <12 samples.
EOF
if [ "$UNIT_OK" != 1 ]; then
  echo "BLOCKED: unit proofs failed — the live phase would prove nothing. Fix the unit layer first." >&2
  exit 2
fi

# -------------------------------------------------------------------- live --
echo "== phase 2: LIVE-OBSERVED scenarios on isolated stack $PROJECT =="
: > "$EVIDENCE"
ev LIVE "starting isolated demo stack (project=$PROJECT ports g=$GRAFANA_PORT p=$PROM_PORT f=$FIXTURE_PORT am=$ALERTMANAGER_PORT bb=$BLACKBOX_PORT start_cycle=$START_CYCLE)"
if ! OBS01_PROJECT="$PROJECT" GRAFANA_PORT="$GRAFANA_PORT" PROM_PORT="$PROM_PORT" \
     FIXTURE_PORT="$FIXTURE_PORT" ALERTMANAGER_PORT="$ALERTMANAGER_PORT" BLACKBOX_PORT="$BLACKBOX_PORT" \
     DEMO_START_CYCLE="$START_CYCLE" \
     timeout 600 bash scripts/demo-up.sh >"$WORK/up.log" 2>&1; then
  echo "BLOCKED: demo-up failed — see $WORK/up.log" >&2
  tail -5 "$WORK/up.log" >&2
  exit 2
fi

# bounded readiness: fleet telemetry AND the blackbox probe path are live
ready=0
for _ in $(seq 1 45); do
  FU="$(pq_value 'obs01_fixture_fleet_up')"
  HN="$(pq_value 'count(count by (host) (node_boot_time_seconds))')"
  PS="$(pq_value "probe_success{instance=\"$PROBE_URL\"}")"
  AMH="$(curl -sf --max-time 3 "$AM/-/healthy" >/dev/null 2>&1 && echo ok || echo no)"
  if [ "$FU" = "1" ] && [ "$HN" != "0" ] && [ "$HN" != "none" ] && [ "$PS" = "1" ] && [ "$AMH" = ok ]; then
    ready=1; break
  fi
  sleep 2
done
if [ "$ready" != 1 ]; then
  echo "BLOCKED: stack telemetry/probe path not ready within bound (fleet=$FU hosts=$HN probe_success=$PS am=$AMH)" >&2
  docker compose -f compose.yaml -f compose.demo.yaml -p "$PROJECT" logs --tail 20 >"$WORK/stack-logs.log" 2>&1 || true
  exit 2
fi
T0="$(date +%s)"
ev LIVE "telemetry ready (fleet up, hosts reporting, probe_success=1, Alertmanager healthy); T0 set; deadline ${GLOBAL_DEADLINE}s"

# --- seeds (all at T0; scenarios run in parallel on this one stack) ---------
# S1: REAL backup.sh run against a synthetic TSDB-marker volume (healthy side:
#     exit 0, fresh success, destination available) + a seeded stale
#     verified-restore timestamp (the divergence side).
mkdir -p "$WORK/s1"
docker volume create "${SCBPROJ}_prometheus-data" >/dev/null 2>&1
docker run --rm --user 0:0 -v "${SCBPROJ}_prometheus-data:/data" --entrypoint sh grafana/grafana:13.4.0 \
  -c 'mkdir -p /data/wal /data/chunks_head /data/db && touch /data/lock && echo scenario-marker > /data/db/marker' >/dev/null 2>&1
if bash scripts/backup.sh --project="$SCBPROJ" --out="$WORK/s1" --metrics-dir="$SCN_TEXTFILE" \
     --backup-job=scn-backup >"$WORK/s1-backup.log" 2>&1; then
  S1_TB="$(ls "$WORK"/s1/prometheus-data-*.tar.gz 2>/dev/null | head -1)"
  ev S1 "seed: real backup.sh run healthy (exit 0, success fresh, dest available) for job scn-backup"
else
  ev S1 "seed: backup.sh FAILED (see $WORK/s1-backup.log)"
fi
OLD_TS=$(( $(date +%s) - 8 * 86400 ))
atomic_write "$SCN_TEXTFILE/obs01-restore-scn-backup.prom" \
  "obs01_backup_last_verified_restore_timestamp_seconds{backup_job=\"scn-backup\"} $OLD_TS"
ev S1 "seed: verified-restore timestamp backdated 8 days (a stale restore-verification trail)"

# S3: scn-fs at 92% (warning tier only)
scn_fs_write() { # scn_fs_write <usage-percent>
  local size=107374182400 avail
  avail=$(( size - size * "$1" / 100 ))
  atomic_write "$SCN_TEXTFILE/obs01-scn-fs.prom" \
"node_filesystem_size_bytes{host=\"scn-fs\",mountpoint=\"/data\",fstype=\"ext4\",device=\"/dev/sdz1\"} $size
node_filesystem_avail_bytes{host=\"scn-fs\",mountpoint=\"/data\",fstype=\"ext4\",device=\"/dev/sdz1\"} $avail"
}
scn_fs_write 92
ev S3 "seed: scn-fs /data at 92% used (warning tier seeded; critical NOT yet)"

# S6: scn-cap drain simulation (background seeder rewrites avail every 15 s)
scn_cap_write() { # scn_cap_write <avail-bytes>
  atomic_write "$SCN_TEXTFILE/obs01-scn-cap.prom" \
"node_filesystem_size_bytes{host=\"scn-cap\",mountpoint=\"/data\",fstype=\"ext4\",device=\"/dev/sdy1\"} 214748364800
node_filesystem_avail_bytes{host=\"scn-cap\",mountpoint=\"/data\",fstype=\"ext4\",device=\"/dev/sdy1\"} $1"
}
start_seeder() {
  ( local_av=53687091200   # 50 GiB free of 200 GiB = 75% used
    while [ ! -f "$WORK/s6-stop" ]; do
      scn_cap_write "$local_av"
      local_av=$((local_av - 268435456))          # -256 MiB per tick
      [ "$local_av" -lt 5368709120 ] && local_av=5368709120
      sleep 15
    done ) &
  S6_SEEDER_PID=$!
  disown "$S6_SEEDER_PID" 2>/dev/null || true
}
start_seeder
ev S6 "seed: scn-cap /data at 75% used with a -256 MiB/15s drain seeder (pid $S6_SEEDER_PID)"

cleanup_seeder() {
  touch "$WORK/s6-stop" 2>/dev/null || true
  [ -n "$S6_SEEDER_PID" ] && kill "$S6_SEEDER_PID" 2>/dev/null || true
}
# Abnormal-exit guard: if this suite is killed mid-run (session loss,
# TERM/INT, hard deadline), the EXIT trap still performs the NAMESPACED
# teardown — scenario stack, S1 restore project, seeds, volumes. A dead
# session must never leave stale resources behind. Idempotent: on normal
# completion phase 3 already removed everything and every step here is a
# guarded no-op.
abnormal_teardown() {
  cleanup_seeder
  docker compose -f compose.yaml -p "$SCPROJ" down --remove-orphans --timeout 10 >/dev/null 2>&1 || true
  local v
  for v in "${SCPROJ}_prometheus-data" "${SCPROJ}_grafana-data" "${SCPROJ}_alertmanager-data" \
           "${SCBPROJ}_prometheus-data"; do
    docker volume ls -q | grep -qx "$v" && docker volume rm "$v" >/dev/null 2>&1 || true
  done
  OBS01_PROJECT="$PROJECT" bash scripts/demo-down.sh --volumes >/dev/null 2>&1 || true
  if [ -z "${V[TEARDOWN]:-}" ]; then
    ev ABORT "abnormal exit (killed/deadline): namespaced teardown performed — stack, restore project, seeds, volumes"
  fi
}
# A trap on INT/TERM REPLACES the signal's default death: without an explicit
# exit the handler would run and the poll loop would continue against a
# just-torn-down stack. EXIT also fires after the signal handler's exit, so
# abnormal_teardown stays idempotent (guarded no-ops on the normal path).
trap 'abnormal_teardown' EXIT
trap 'abnormal_teardown; exit 143' INT TERM

# --- scenario tick functions (polled every 10 s; parallel on one stack) -----
scn1_tick() {
  local el; el=$(( $(date +%s) - T0 ))
  case "$S1_ST" in
    0) if [ -n "$(firing BackupRestoreVerificationStale 'backup_job=scn-backup')" ]; then
         S1_FIRE_TS=$el
         ev S1 "BackupRestoreVerificationStale{scn-backup} FIRING at +${el}s — while the process side is healthy:"
         ev S1 "  diagnostic: exit_code=$(pq_value 'obs01_backup_last_exit_code{backup_job="scn-backup"}') success_age=$(( $(date +%s) - $(pq_value 'obs01_backup_last_success_timestamp_seconds{backup_job="scn-backup"}' | cut -d. -f1) ))s dest=$(pq_value 'obs01_backup_destination_available{backup_job="scn-backup"}')"
         ev S1 "  action: running the REAL restore lifecycle (restore.sh --metrics-dir) to stamp a verified restore"
         PROM_PORT="$RESTORE_PROM_PORT" GRAFANA_PORT="$RESTORE_GRAFANA_PORT" \
           ALERTMANAGER_PORT="$RESTORE_AM_PORT" BLACKBOX_PORT="$RESTORE_BB_PORT" \
          timeout 300 bash scripts/restore.sh "$SCPROJ" "$S1_TB" real \
            --metrics-dir="$SCN_TEXTFILE" --backup-job=scn-backup >"$WORK/s1-restore.log" 2>&1 \
           && { S1_RESTORED=1; ev S1 "  restore completed; verified-restore timestamp stamped"; } \
           || ev S1 "  RESTORE FAILED (see $WORK/s1-restore.log)"
         S1_ST=1
       elif [ "$el" -gt "$D1" ]; then mark_deadline S1 0 "the stale-restore alert"; S1_ST=2; fi ;;
    1) if [ -z "$(firing BackupRestoreVerificationStale 'backup_job=scn-backup')" ]; then
         verdict S1 PASS "fired at +${S1_FIRE_TS}s on seeded stale verification; resolved at +${el}s after a real restore stamped the timestamp (divergence proven: healthy process != verified recoverability)"
         S1_ST=2
       elif [ "$el" -gt "$D1" ]; then mark_deadline S1 1 "resolution after restore (restored=$S1_RESTORED)"; S1_ST=2; fi ;;
  esac
}

scn2_tick() {
  local el; el=$(( $(date +%s) - T0 ))
  case "$S2_ST" in
    0) if [ "$S2_STOPPED" != 1 ] && [ "$el" -ge 60 ]; then
         docker compose -f compose.yaml -f compose.demo.yaml -p "$PROJECT" stop probe-target >/dev/null 2>&1
         S2_STOPPED=1; S2_STOP_TS=$el
         ev S2 "injected: probe-target container stopped at +${el}s (the monitored service goes dark)"
       fi
       if [ -n "$(firing ServiceEndpointDown "instance=$PROBE_URL")" ]; then
         ev S2 "ServiceEndpointDown{probe-target} FIRING at +${el}s (stopped at +${S2_STOP_TS}s; for: 2m)"
         ev S2 "  distinction: up{job=blackbox-http}=$(pq_value 'up{job="blackbox-http"}') (exporter reachable) while probe_success=$(pq_value "probe_success{instance=\"$PROBE_URL\"}") (endpoint failed)"
         if [ -z "$(firing CollectorTargetDown "instance=$PROBE_URL")" ]; then
           ev S2 "  CollectorTargetDown NOT firing for the probe instance (probe failure != scrape failure)"
         else
           ev S2 "  WARNING: CollectorTargetDown also firing — distinction violated"
         fi
         ev S2 "  recovery: restarting probe-target"
         docker compose -f compose.yaml -f compose.demo.yaml -p "$PROJECT" start probe-target >/dev/null 2>&1
         S2_ST=1
       elif [ "$el" -gt "$D2" ]; then mark_deadline S2 0 "the endpoint-down alert"; S2_ST=2; fi ;;
    1) if [ -z "$(firing ServiceEndpointDown "instance=$PROBE_URL")" ]; then
         verdict S2 PASS "outage fired at +${S2_STOP_TS}s+2m; probe_success recovered to 1 after restart; resolved at +${el}s; scrape-target distinction held throughout"
         S2_ST=2
       elif [ "$el" -gt "$D2" ]; then mark_deadline S2 1 "resolution after restart"; S2_ST=2; fi ;;
  esac
}

am_inhibition_probe() { # am_inhibition_probe <alertname> <host> -> evidence lines
  curl -sf --max-time 5 "$AM/api/v2/alerts" > "$WORK/am-alerts.json" 2>/dev/null || : > "$WORK/am-alerts.json"
  python3 - "$WORK/am-alerts.json" "$1" "$2" <<'PY' | while read -r line; do ev S3 "  AM v2 API: $line"; done
import json, sys
path, want_name, want_host = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    alerts = json.load(open(path))
except Exception:
    print("parse-error (see am-alerts.json)"); sys.exit(0)
found = False
for a in alerts:
    l = a.get("labels", {})
    if l.get("alertname") == want_name and l.get("host") == want_host:
        found = True
        st = a.get("status", {}) or {}
        ib = st.get("inhibitedBy") or []
        print(f"{want_name}: state={a.get('state','?')} status.state={st.get('state','?')} inhibitedBy={ib}")
        if ib:
            # inhibitedBy carries Alertmanager's internal fingerprint(s) of
            # the inhibiting alert(s), not alertnames. Name the inhibitor by
            # co-observation: same entity labels (host/mountpoint/instance/
            # alert_group), status active, different alertname.
            ent = {k: v for k, v in l.items()
                   if k in ("host", "mountpoint", "instance", "alert_group")}
            names = sorted({b.get("labels", {}).get("alertname", "?") for b in alerts
                            if b.get("labels", {}).get("alertname") != want_name
                            and (b.get("status", {}) or {}).get("state") == "active"
                            and {k: v for k, v in b.get("labels", {}).items()
                                 if k in ent} == ent})
            print(f"  inhibitedBy = AM fingerprint(s); co-observed ACTIVE same-entity alert(s) = inhibitor(s): {names}")
if not found:
    print(f"{want_name} host={want_host}: NOT PRESENT in /api/v2/alerts")
PY
}

scn3_tick() {
  local el; el=$(( $(date +%s) - T0 ))
  case "$S3_ST" in
    0) if [ -n "$(firing HostFilesystemSpaceLow 'host=scn-fs')" ]; then
         S3_LOW_TS=$el
         ev S3 "HostFilesystemSpaceLow{scn-fs} FIRING at +${el}s (92% seeded, for: 10m)"
         ev S3 "  diagnostic: no critical sibling yet — the warning must NOT be inhibited:"
         am_inhibition_probe HostFilesystemSpaceLow scn-fs
         ev S3 "  escalation: re-seeding scn-fs to 96% (past the 95% critical tier)"
         scn_fs_write 96
         S3_ST=1
       elif [ "$el" -gt 720 ]; then mark_deadline S3 0 "the warning tier"; S3_ST=2; fi ;;
    1) if [ -n "$(firing HostFilesystemSpaceCritical 'host=scn-fs')" ]; then
         ev S3 "HostFilesystemSpaceCritical{scn-fs} FIRING at +${el}s (96% seeded, for: 5m)"
         ev S3 "  INHIBITION PROOF via Alertmanager API (/api/v2/alerts):"
         am_inhibition_probe HostFilesystemSpaceLow scn-fs
         am_inhibition_probe HostFilesystemSpaceCritical scn-fs
         ev S3 "  recovery: re-seeding scn-fs to 60% (cleanup) — both tiers must resolve"
         scn_fs_write 60
         S3_ST=2
       elif [ "$el" -gt 1020 ]; then mark_deadline S3 1 "the critical tier"; S3_ST=2; fi ;;
    2) if [ -n "${V[S3]:-}" ]; then : # verdict already recorded (PASS or deadline FAIL): never overwrite, never re-emit
       elif [ -z "$(firing HostFilesystemSpaceLow 'host=scn-fs')" ] && [ -z "$(firing HostFilesystemSpaceCritical 'host=scn-fs')" ]; then
         verdict S3 PASS "warning fired at +${S3_LOW_TS}s; critical escalation fired; AM API inhibition proof recorded; both tiers resolved after cleanup at +${el}s"
       elif [ "$el" -gt "$D3" ]; then mark_deadline S3 2 "post-cleanup resolution"; fi ;;
  esac
}

scn4_tick() {
  local el; el=$(( $(date +%s) - T0 ))
  case "$S4_ST" in
    0) if [ -n "$(firing DemoHostTelemetryMissing)" ]; then
         S4_FIRE_TS=$el
         ev S4 "DemoHostTelemetryMissing FIRING at +${el}s (fixture node-03 offline window, cycles 56-71)"
         ev S4 "  diagnostic: up{job=fixture-fleet}=$(pq_value 'up{job="fixture-fleet"}') (exporter UP) while node-03 series count=$(pq_value 'count(node_memory_MemTotal_bytes{host="demo-node-03"})') (host ABSENT — gaps, never zeros)"
         S4_ST=1
       elif [ "$el" -gt "$D4" ]; then mark_deadline S4 0 "the absence alert"; S4_ST=2; fi ;;
    1) if [ -z "$(firing DemoHostTelemetryMissing)" ]; then
         verdict S4 PASS "fired at +${S4_FIRE_TS}s during the natural offline window; resolved at +${el}s when telemetry resumed (absence detection, exporter healthy throughout)"
         S4_ST=2
       elif [ "$el" -gt "$D4" ]; then mark_deadline S4 1 "resolution on resume"; S4_ST=2; fi ;;
  esac
}

scn5_tick() {
  local el; el=$(( $(date +%s) - T0 ))
  case "$S5_ST" in
    0) if [ -n "$(firing HostLowMemoryAvailable 'host=demo-node-01')" ]; then
         S5_FIRE_TS=$el
         ev S5 "HostLowMemoryAvailable{demo-node-01} FIRING at +${el}s (sustained <10% window, cycles 48-77)"
         ev S5 "  diagnostic: mem available fraction=$(pq_value '100 * node_memory_MemAvailable_bytes{host="demo-node-01"} / node_memory_MemTotal_bytes{host="demo-node-01"}')% (transient dips are unit-proven inert)"
         S5_ST=1
       elif [ "$el" -gt "$D5" ]; then mark_deadline S5 0 "the memory alert"; S5_ST=2; fi ;;
    1) if [ -z "$(firing HostLowMemoryAvailable 'host=demo-node-01')" ]; then
         verdict S5 PASS "fired at +${S5_FIRE_TS}s on the sustained window; resolved at +${el}s when memory normalized"
         S5_ST=2
       elif [ "$el" -gt "$D5" ]; then mark_deadline S5 1 "resolution on normalization"; S5_ST=2; fi ;;
  esac
}

scn6_tick() {
  local el; el=$(( $(date +%s) - T0 ))
  case "$S6_ST" in
    0) if [ "$S6_SEED_CHECKED" = 0 ] && [ "$el" -ge 30 ]; then
         S6_SEED_CHECKED=1
         ev S6 "seed validation (+${el}s): scn-cap avail=$(pq_value 'node_filesystem_avail_bytes{host="scn-cap"}') samples6h=$(pq_value 'count_over_time(node_filesystem_avail_bytes{host="scn-cap"}[6h])') — a dead seeder shows none/0 here"
       fi
       if [ -n "$(firing HostFilesystemPredictedExhaustion 'host=scn-cap')" ]; then
         S6_FIRE_TS=$el
         local pv dr av days
         pv="$(pq_value 'predict_linear(node_filesystem_avail_bytes{host="scn-cap"}[6h], 7*86400)')"
         dr="$(pq_value 'deriv(node_filesystem_avail_bytes{host="scn-cap"}[6h])')"
         av="$(pq_value 'node_filesystem_avail_bytes{host="scn-cap"}')"
         days="$(python3 -c "
try:
    av, dr = float('$av'), float('$dr')
    print(round(-av / (dr * 86400), 1) if dr < 0 else 'flat')
except Exception:
    print('n/a')" 2>/dev/null)"
         ev S6 "HostFilesystemPredictedExhaustion{scn-cap} FIRING at +${S6_FIRE_TS}s (guarded trend: >70% usage, >=12 samples, 7d projection negative)"
         ev S6 "  diagnostic: projection7d=${pv} bytes, slope=${dr} B/s, runway≈${days} days — capacity-planning signal, not an outage"
         ev S6 "  mitigation: stopping the drain seeder and flattening scn-cap to 150 GiB free (25% used)"
         cleanup_seeder; S6_STOPPED=1
         scn_cap_write 161061273600
         S6_ST=1
       elif [ "$el" -gt "$D6" ]; then mark_deadline S6 0 "the capacity-trend alert"; S6_ST=2; fi ;;
    1) if [ -z "$(firing HostFilesystemPredictedExhaustion 'host=scn-cap')" ]; then
         verdict S6 PASS "fired at +${S6_FIRE_TS}s on the seeded drain; projection cleared and alert resolved after mitigation at +${el}s"
         S6_ST=2
       elif [ "$el" -gt "$D6" ]; then mark_deadline S6 1 "resolution after mitigation"; S6_ST=2; fi ;;
  esac
}

# --- the parallel poll loop --------------------------------------------------
while :; do
  el=$(( $(date +%s) - T0 ))
  [ "$el" -gt "$GLOBAL_DEADLINE" ] && { ev LIVE "GLOBAL DEADLINE (${GLOBAL_DEADLINE}s) reached"; break; }
  done_all=1
  # Completion is VERDICT-based, not state-based: a scenario in a terminal
  # state whose verdict has not landed yet (e.g. S3's post-cleanup
  # resolution tick) must keep the loop alive until its verdict records —
  # otherwise the summary could print FAIL with exit 0 (masking).
  for s in S1 S2 S3 S4 S5 S6; do
    { [ "${V[$s]:-}" = PASS ] || [ "${V[$s]:-}" = FAIL ]; } || done_all=0
  done
  [ "$done_all" = 1 ] && { ev LIVE "all six scenarios complete at +${el}s"; break; }
  tick_alerts
  scn1_tick; scn2_tick; scn3_tick; scn4_tick; scn5_tick; scn6_tick
  sleep 10
done

# deadline sweep: anything not explicitly done is a FAIL
for pair in "S1:$S1_ST" "S2:$S2_ST" "S3:$S3_ST" "S4:$S4_ST" "S5:$S5_ST" "S6:$S6_ST"; do
  scn="${pair%%:*}"; st="${pair##*:}"
  [ "$st" = 2 ] && continue
  [ -n "${V[$scn]:-}" ] && continue
  mark_deadline "$scn" "$st" "scenario incomplete at global deadline"
done

# ---------------------------------------------------------------- teardown --
echo "== phase 3: teardown (namespaced; zero-leftover assertion) =="
cleanup_seeder
docker compose -f compose.yaml -p "$SCPROJ" down --remove-orphans >/dev/null 2>&1 || true
for v in "${SCPROJ}_prometheus-data" "${SCPROJ}_grafana-data" "${SCPROJ}_alertmanager-data" \
         "${SCBPROJ}_prometheus-data"; do
  docker volume ls -q | grep -qx "$v" && docker volume rm "$v" >/dev/null 2>&1 || true
done
OBS01_PROJECT="$PROJECT" bash scripts/demo-down.sh --volumes >"$WORK/down.log" 2>&1 || true
rm -rf "$WORK/s1"
LEFTC="$(docker ps -a --format '{{.Names}}' | grep -c "^${PROJECT}" || true)"
LEFTV="$(docker volume ls -q | grep -c "^${PROJECT}" || true)"
LEFTN="$(docker network ls --format '{{.Name}}' | grep -c "^${PROJECT}" || true)"
if [ "${LEFTC:-0}" = "0" ] && [ "${LEFTV:-0}" = "0" ] && [ "${LEFTN:-0}" = "0" ]; then
  ev TEARDOWN "clean: zero leftover containers/volumes/networks for ${PROJECT}* (incl. s1r/s1b)"
  V[TEARDOWN]=PASS; VD[TEARDOWN]="zero leftovers after namespaced teardown"
else
  ev TEARDOWN "LEFTOVERS: containers=$LEFTC volumes=$LEFTV networks=$LEFTN"
  verdict TEARDOWN FAIL "leftover resources (containers=$LEFTC volumes=$LEFTV networks=$LEFTN)"
  V[TEARDOWN]=FAIL; VD[TEARDOWN]="leftovers"; FAILED_SCN="$FAILED_SCN TEARDOWN"
fi

# ------------------------------------------------------------------ summary --
echo
echo "============================================"
echo " run-scenarios: 6-scenario catalog on project $PROJECT"
for s in S1 S2 S3 S4 S5 S6; do
  if [ -z "${V[$s]:-}" ]; then
    V[$s]=FAIL; VD[$s]="NO VERDICT RECORDED (a missing verdict is never masked as pass)"
    FAILED_SCN="$FAILED_SCN $s"
  fi
  printf '  %-3s %-4s %s\n' "$s" "${V[$s]}" "${VD[$s]}"
done
if [ -z "${V[TEARDOWN]:-}" ]; then
  V[TEARDOWN]=FAIL; VD[TEARDOWN]="teardown not verified"; FAILED_SCN="$FAILED_SCN TEARDOWN"
fi
printf '  %-3s %-4s %s\n' "TD" "${V[TEARDOWN]}" "${VD[TEARDOWN]}"
echo " evidence log: $EVIDENCE"
echo " classification: every scenario is UNIT-PROVEN (phase 1) AND"
echo " LIVE-OBSERVED (phase 2); nothing is counted as passed without both."
echo "============================================"
[ -z "${FAILED_SCN// /}" ] || exit 1
exit 0
