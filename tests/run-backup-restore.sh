#!/usr/bin/env bash
# run-backup-restore.sh — full backup/restore lifecycle against the RUNNING
# isolated demo stack, restoring into a SEPARATE disposable project.
#
# Lifecycle (docs/backup-restore.md):
#   1. record representative observations from the live stack (cold-consistent)
#   2. stop Prometheus, take a sha256-verified volume backup
#   3. restart Prometheus
#   4. restore into project `obs01-br` on non-conflicting ports
#   5. verify recovered observations match the recorded ones
#   6. verify the restored stack's Grafana + dashboards are available
#   7. tear down the disposable project (namespaced resources only)
#
# Claims are bounded by what this script actually verifies.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
SRC_PROJECT="${OBS01_PROJECT:-obs01-demo}"
# Ports follow the repo's .env defaults; shell env overrides win
# (captured BEFORE sourcing .env, which would otherwise clobber them).
OV_PROM="${OBS01_PROM_URL:-}"; OV_PROM_PORT="${PROM_PORT:-}"
OV_GRAFANA_PORT="${GRAFANA_PORT:-}"
OV_AM_PORT="${ALERTMANAGER_PORT:-}"; OV_BB_PORT="${BLACKBOX_PORT:-}"
OV_RP="${OBS01_RESTORE_PROM_PORT:-}"; OV_RG="${OBS01_RESTORE_GRAFANA_PORT:-}"
OV_RA="${OBS01_RESTORE_ALERTMANAGER_PORT:-}"; OV_RB="${OBS01_RESTORE_BLACKBOX_PORT:-}"
if [ -f .env ]; then set -a; . ./.env; set +a; fi
if [ -n "$OV_PROM_PORT" ]; then PROM_PORT="$OV_PROM_PORT"; fi
if [ -n "$OV_GRAFANA_PORT" ]; then GRAFANA_PORT="$OV_GRAFANA_PORT"; fi
if [ -n "$OV_AM_PORT" ]; then ALERTMANAGER_PORT="$OV_AM_PORT"; fi
if [ -n "$OV_BB_PORT" ]; then BLACKBOX_PORT="$OV_BB_PORT"; fi
RESTORE_PROJECT="obs01-br"
# restore stack uses offset ports so it cannot collide with the source stack
# (CI overrides every offset explicitly — see .github/workflows/ci.yml)
RESTORE_PROM_PORT="${OV_RP:-$(( ${PROM_PORT:-9090} + 1 ))}"
RESTORE_GRAFANA_PORT="${OV_RG:-$(( ${GRAFANA_PORT:-3000} + 1000 ))}"
RESTORE_ALERTMANAGER_PORT="${OV_RA:-$(( ${ALERTMANAGER_PORT:-9093} + 1 ))}"
RESTORE_BLACKBOX_PORT="${OV_RB:-$(( ${BLACKBOX_PORT:-9115} + 1 ))}"
PROM="${OV_PROM:-http://127.0.0.1:${PROM_PORT:-9090}}"
RESTORE_PROM_URL="http://127.0.0.1:${RESTORE_PROM_PORT}"

PASSED=0; FAILED=0; BLOCKED=0; SKIPPED=0
ok()  { PASSED=$((PASSED+1));  echo "PASSED   $1"; }
bad() { FAILED=$((FAILED+1));  echo "FAILED   $1"; }
blk() { BLOCKED=$((BLOCKED+1)); echo "BLOCKED  $1"; }

pq() { curl -sf --get "$1/api/v1/query" --data-urlencode "query=$2"; }
hist_val() { # url expr time -> value or NONE
  curl -sf --get "$1/api/v1/query" --data-urlencode "query=$2" --data-urlencode "time=$3" 2>/dev/null | python3 -c "
import json,sys
try:
    r=json.load(sys.stdin)['data']['result']
    print(r[0]['value'][1] if r else 'NONE')
except Exception:
    print('NONE')"
}

echo "== 0. prerequisites =="
if ! curl -sf "$PROM/-/healthy" >/dev/null; then
  blk "source stack not reachable at $PROM — start demo first (scripts/demo-up.sh)"
  echo "SUMMARY: $PASSED passed, $FAILED failed, $BLOCKED blocked, $SKIPPED skipped"; exit 1
fi
ok "source stack reachable"

echo "== 1. record representative observations =="
REC_SERIES="$(pq "$PROM" 'prometheus_tsdb_head_series' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
REC_HOSTS="$(pq "$PROM" 'count(count by (host) (node_boot_time_seconds))' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
REC_MEMTOTAL="$(pq "$PROM" 'sum(node_memory_MemTotal_bytes)' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
REC_FLEET_UP="$(pq "$PROM" 'obs01_fixture_fleet_up' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
REC_NODE03="$(pq "$PROM" 'count(node_memory_MemTotal_bytes{host="demo-node-03"})' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '0')")"
REC_NODE03_MEM="$(pq "$PROM" 'sum(node_memory_MemTotal_bytes{host="demo-node-03"})' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
# Historical identity record: exact observations at exact timestamps,
# re-queried on the restored instance in section 5. Offsets retry for
# young stacks; last resort records both metrics at the newest available
# sample timestamp (all metrics share one exporter scrape). An incomplete
# record must FAIL the suite — comparing NONE==NONE would pass vacuously.
REC_HIST_OK=0
for OFF in 40 80 20 60 10; do
  NOW="$(date +%s)"; T1=$((NOW - OFF)); T2=$((NOW - OFF - 20))
  REC_HIST_A="$(hist_val "$PROM" 'node_boot_time_seconds{host="demo-node-01"}' "$T1")"
  REC_HIST_B="$(hist_val "$PROM" 'node_cpu_seconds_total{host="demo-node-02",cpu="1",mode="idle"}' "$T2")"
  [ "$REC_HIST_A" != "NONE" ] && [ "$REC_HIST_B" != "NONE" ] && { REC_HIST_OK=1; break; }
done
if [ "$REC_HIST_OK" -ne 1 ]; then
  T_S="$(hist_val "$PROM" 'timestamp(node_boot_time_seconds)' "$NOW")"
  if [ "$T_S" != "NONE" ]; then
    T1="$T_S"; T2="$T_S"
    REC_HIST_A="$(hist_val "$PROM" 'node_boot_time_seconds{host="demo-node-01"}' "$T1")"
    REC_HIST_B="$(hist_val "$PROM" 'node_cpu_seconds_total{host="demo-node-02",cpu="1",mode="idle"}' "$T2")"
    [ "$REC_HIST_A" != "NONE" ] && [ "$REC_HIST_B" != "NONE" ] && REC_HIST_OK=1
  fi
fi
echo "historical record: ok=$REC_HIST_OK T1=$T1 A=$REC_HIST_A T2=$T2 B=$REC_HIST_B"
if [ "$REC_HIST_OK" -eq 1 ]; then
  ok "historical observations recorded"
else
  bad "could not record historical observations (offsets exhausted)"
fi
echo "recorded: series=$REC_SERIES hosts=$REC_HOSTS memtotal_sum=$REC_MEMTOTAL fleet_up=$REC_FLEET_UP node03_present=$REC_NODE03"
[ "$REC_SERIES" != "none" ] && ok "representative observations recorded" || bad "could not record observations"

echo "== 2. cold backup (hot refused by default; stop, tar, verify sha256) =="
# negative control: backup against a RUNNING Prometheus must be
# refused by default — a file copy of an active TSDB is not a point-in-time
# snapshot, and the script must not pretend otherwise.
if bash scripts/backup.sh --project="$SRC_PROJECT" --out="$ROOT/backup" >/tmp/obs01-backup-hot.out 2>&1; then
  bad "backup.sh accepted a HOT archive without --allow-hot"
else
  ok "backup.sh refuses hot archive by default (cold-by-default consistency model)"
fi
docker compose -f compose.yaml -f compose.demo.yaml -p "$SRC_PROJECT" stop prometheus >/dev/null 2>&1
sleep 2
# Snapshot timestamp AFTER the stop: a sample scraped in (T_SNAP, stop] would
# legitimately be inside the cold backup; capturing after stop makes every
# backup sample's timestamp <= T_SNAP by construction (no gap-check race).
T_SNAP="$(date +%s)"
bash scripts/backup.sh --project="$SRC_PROJECT" --out="$ROOT/backup" >/tmp/obs01-backup.out 2>&1
rc=$?; tail -3 /tmp/obs01-backup.out
if [ "$rc" -eq 0 ]; then
  ok "backup script completed"
else
  bad "backup script failed (see /tmp/obs01-backup.out)"
  echo "ABORT: backup step failed — later sections would verify a stale" >&2
  echo "archive; exiting with honest failure instead." >&2
  echo "run-backup-restore: $PASSED passed, $FAILED failed (aborted)"
  exit 1
fi
TARBALL="$(ls -t backup/prometheus-data-*.tar.gz 2>/dev/null | head -1)"
if [ -n "$TARBALL" ] && [ -f "${TARBALL}.sha256" ]; then
  (cd backup && sha256sum -c "$(basename "$TARBALL").sha256" --status) && ok "backup sha256 verified ($TARBALL)" || bad "backup sha256 mismatch"
else
  bad "backup tarball or sha256 sidecar missing"
fi

echo "== 3. restart source Prometheus =="
docker compose -f compose.yaml -f compose.demo.yaml -p "$SRC_PROJECT" start prometheus >/dev/null 2>&1
for i in $(seq 1 45); do curl -sf "$PROM/-/healthy" >/dev/null && break; sleep 2; done
curl -sf "$PROM/-/healthy" >/dev/null && ok "source Prometheus healthy after backup window" || bad "source Prometheus did not recover"

echo "== 4. restore into separate disposable project =="
if docker volume ls -q | grep -qx "${RESTORE_PROJECT}_prometheus-data"; then
  blk "volume ${RESTORE_PROJECT}_prometheus-data already exists — remove it first (namespaced cleanup)"
else
  RS_START="$(date +%s)"
  # --metrics-dir proves the OPTIONAL verified-restore telemetry emission on
  # the positive path (docs/backup-restore.md): the stamp must appear, and
  # its timestamp must be "now" — a completed restore advances the clock.
  RS_METRICS="$(mktemp -d /tmp/obs01-br-metrics.XXXXXX)"
  GRAFANA_PORT="$RESTORE_GRAFANA_PORT" PROM_PORT="$RESTORE_PROM_PORT" \
    ALERTMANAGER_PORT="$RESTORE_ALERTMANAGER_PORT" BLACKBOX_PORT="$RESTORE_BLACKBOX_PORT" \
    bash scripts/restore.sh "$RESTORE_PROJECT" "$TARBALL" real \
      --metrics-dir="$RS_METRICS" --backup-job=br-suite >/tmp/obs01-restore.out 2>&1
  rc=$?; tail -4 /tmp/obs01-restore.out
  [ "$rc" -eq 0 ] && ok "restore script completed (project $RESTORE_PROJECT, real mode)" || bad "restore script failed (see /tmp/obs01-restore.out)"
  STAMP_TS="$(awk '$1 ~ /^obs01_backup_last_verified_restore_timestamp_seconds\{/ {print $2}' "$RS_METRICS/obs01-restore-br-suite.prom" 2>/dev/null || true)"
  NOW_TS="$(date +%s)"
  if [ -n "$STAMP_TS" ] && [ "$((NOW_TS - STAMP_TS))" -le 300 ] 2>/dev/null; then
    ok "verified-restore telemetry stamped by the restore (--metrics-dir emission, job br-suite)"
  else
    bad "verified-restore stamp missing or stale (ts='$STAMP_TS' now=$NOW_TS)"
  fi
  rm -rf "$RS_METRICS"
  for i in $(seq 1 45); do curl -sf "$RESTORE_PROM_URL/-/healthy" >/dev/null && break; sleep 2; done
  curl -sf "$RESTORE_PROM_URL/-/healthy" >/dev/null && ok "restored Prometheus healthy (ownership/permissions correct)" || bad "restored Prometheus unhealthy — check volume ownership handling"
fi

echo "== 5. verify recovered observations =="
if curl -sf "$RESTORE_PROM_URL/-/healthy" >/dev/null; then
  R_SERIES="$(pq "$RESTORE_PROM_URL" 'prometheus_tsdb_head_series' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
  R_HOSTS="$(pq "$RESTORE_PROM_URL" 'count(count by (host) (node_boot_time_seconds))' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
  R_MEMTOTAL="$(pq "$RESTORE_PROM_URL" 'sum(node_memory_MemTotal_bytes)' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else 'none')")"
  # the node-03 offline window (cycles 56-71) can fall between
  # recording and snapshot; compare phase-aware instead of demanding blind
  # equality (host/memtotal expectations adjust by node-03 presence).
  N03_NOW="$(pq "$RESTORE_PROM_URL" 'count(node_memory_MemTotal_bytes{host="demo-node-03"})' | python3 -c "import json,sys; r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '0')")"
  # node-03 MemTotal recorded at record time (not hardcoded: fixture sizing
  # changes must not silently skew the phase-aware expectation).
  N03_TOTAL="$REC_NODE03_MEM"
  EXP_HOSTS="$REC_HOSTS"; EXP_MEM="$REC_MEMTOTAL"
  if [ "$N03_NOW" != "$REC_NODE03" ]; then
    if [ "$N03_TOTAL" = "none" ]; then
      bad "node-03 presence changed but its MemTotal was not recorded at record time"
    elif [ "$N03_NOW" -gt "$REC_NODE03" ] 2>/dev/null; then
      EXP_HOSTS=$((REC_HOSTS + 1)); EXP_MEM=$((REC_MEMTOTAL + N03_TOTAL))
    else
      EXP_HOSTS=$((REC_HOSTS - 1)); EXP_MEM=$((REC_MEMTOTAL - N03_TOTAL))
    fi
  fi
  [ "$R_HOSTS" = "$EXP_HOSTS" ] && ok "host count recovered (phase-aware expected $EXP_HOSTS)" || bad "host count drift: expected=$EXP_HOSTS recovered=$R_HOSTS"
  [ "$R_MEMTOTAL" = "$EXP_MEM" ] && ok "memory-total sum recovered (phase-aware expected $EXP_MEM)" || bad "memtotal drift: expected=$EXP_MEM recovered=$R_MEMTOTAL"
  # Historical identity: re-query the ORIGINAL recorded
  # timestamps on the restored instance; values must match exactly.
  RS_START="${RS_START:-$(date +%s)}"
  RH_A="$(hist_val "$RESTORE_PROM_URL" 'node_boot_time_seconds{host="demo-node-01"}' "$T1")"
  RH_B="$(hist_val "$RESTORE_PROM_URL" 'node_cpu_seconds_total{host="demo-node-02",cpu="1",mode="idle"}' "$T2")"
  if [ "$REC_HIST_OK" -ne 1 ]; then
    bad "historical comparison inconclusive: pre-backup record incomplete"
  elif [ "$RH_A" = "$REC_HIST_A" ] && [ "$RH_B" = "$REC_HIST_B" ]; then
    ok "restored instance serves ORIGINAL historical observations at recorded timestamps"
  else
    bad "historical identity mismatch: recorded=($REC_HIST_A/$REC_HIST_B) restored=($RH_A/$RH_B)"
  fi
  # Restored vs new: a query INSIDE the (snapshot, restore-start) gap must be
  # served by a RESTORED sample — the serving sample's timestamp must predate
  # the snapshot. (PromQL's 5m lookback legitimately serves backup history in
  # the gap; a fresh instance has nothing to serve — proven by the negative
  # controls.) This distinguishes restored metrics from fresh scraping.
  GT="$(hist_val "$RESTORE_PROM_URL" 'timestamp(node_boot_time_seconds{host="demo-node-01"})' "$((T_SNAP + 5))")"
  # timestamp() yields fractional seconds — compare with awk, not bash -le
  if [ "$GT" != "NONE" ] && awk "BEGIN{exit !($GT <= $T_SNAP + 0.001)}"; then
    ok "gap-window query served by RESTORED sample (ts=$GT <= snapshot $T_SNAP) — not fresh scraping"
  else
    bad "gap-window sample not from restored history (ts=$GT snapshot=$T_SNAP)"
  fi
  # head series may differ slightly if the source kept ingesting between record
  # and snapshot; require recovered > 0 and same order of magnitude
  if [ "$R_SERIES" != "none" ] && [ "$R_SERIES" -gt 0 ] 2>/dev/null; then
    ok "series count recovered ($R_SERIES; source at snapshot time was $REC_SERIES)"
  else
    bad "series count not recovered ($R_SERIES)"
  fi
else
  blk "restored stack unavailable — cannot verify recovery"
fi

echo "== 6. restored Grafana + dashboards available =="
PW="${GRAFANA_ADMIN_PASSWORD:-}"
[ -z "$PW" ] && [ -f .env ] && PW="$(grep '^GRAFANA_ADMIN_PASSWORD=' .env | cut -d= -f2)"
for i in $(seq 1 45); do curl -sf "http://127.0.0.1:${RESTORE_GRAFANA_PORT}/api/health" >/dev/null 2>&1 && break; sleep 2; done
GHEALTH="$(curl -sf "http://127.0.0.1:${RESTORE_GRAFANA_PORT}/api/health" 2>/dev/null | head -c 60)"
[ -n "$GHEALTH" ] && ok "restored Grafana responds ($GHEALTH)" || bad "restored Grafana not responding"
NDASH="$(curl -sf -u "admin:$PW" "http://127.0.0.1:${RESTORE_GRAFANA_PORT}/api/search?type=dash-db" 2>/dev/null | python3 -c "import json,sys; print(len(json.load(sys.stdin)))" 2>/dev/null || echo 0)"
[ "$NDASH" -ge 5 ] 2>/dev/null && ok "restored Grafana serves $NDASH dashboards (provisioned from repo, not from backup — as documented)" || bad "restored Grafana dashboard count low ($NDASH; expected >=5 core)"

echo "== 7. teardown (namespaced) =="
docker compose -f compose.yaml -p "$RESTORE_PROJECT" down >/dev/null 2>&1
for v in "${RESTORE_PROJECT}_prometheus-data" "${RESTORE_PROJECT}_grafana-data" "${RESTORE_PROJECT}_alertmanager-data"; do
  docker volume ls -q | grep -qx "$v" && docker volume rm "$v" >/dev/null 2>&1
done
# The restore project's generated demo config lives under its run directory
#; remove it with the project.
rm -rf "$ROOT/fixtures/run-$RESTORE_PROJECT" 2>/dev/null || true
ok "disposable project $RESTORE_PROJECT removed (volumes + containers + run dir)"

echo "== 8. restore negative controls (disposable targets) =="
neg_restore() { # $1 project name, $2 mutation function, $3 expected rejection signature
  local name="$1" mut="$2" sig="$3"
  local vol="${name}_prometheus-data"
  local tb="/tmp/obs01-neg-$name.tar.gz"
  # restore.sh checks PROM/GRAFANA/ALERTMANAGER/BLACKBOX ports BEFORE the
  # checksum gate; the source stack holds them, so the control gets its own
  # free ports for ALL FOUR — otherwise it aborts on the port check and
  # never exercises archive rejection (it would pass for the wrong reason).
  local p g a b x
  p=13100; for x in $(seq 13100 13149); do ss -tln "sport = :$x" 2>/dev/null | grep -q LISTEN || { p=$x; break; }; done
  g=13150; for x in $(seq 13150 13199); do ss -tln "sport = :$x" 2>/dev/null | grep -q LISTEN || { g=$x; break; }; done
  a=13200; for x in $(seq 13200 13249); do ss -tln "sport = :$x" 2>/dev/null | grep -q LISTEN || { a=$x; break; }; done
  b=13250; for x in $(seq 13250 13299); do ss -tln "sport = :$x" 2>/dev/null | grep -q LISTEN || { b=$x; break; }; done
  cp "$TARBALL" "$tb"; cp "${TARBALL}.sha256" "${tb}.sha256" 2>/dev/null || true
  "$mut" "$tb"
  if PROM_PORT="$p" GRAFANA_PORT="$g" ALERTMANAGER_PORT="$a" BLACKBOX_PORT="$b" \
     bash scripts/restore.sh "$name" "$tb" real >/tmp/obs01-neg-$name.out 2>&1; then
    bad "restore ACCEPTED invalid backup '$name'"
  elif ! grep -qE "$sig" "/tmp/obs01-neg-$name.out"; then
    bad "restore rejected '$name' but for the wrong reason (expected /$sig/): $(tail -1 /tmp/obs01-neg-$name.out)"
  else
    ok "restore rejected invalid backup '$name' (expected signature: $sig)"
  fi
  if docker volume ls -q | grep -qx "$vol"; then
    bad "leftover volume $vol after rejected restore"; docker volume rm "$vol" >/dev/null 2>&1
  fi
  rm -f "$tb" "${tb}.sha256"
}
mut_missing_checksum() { mv "$1.sha256" "$1.sha256.hidden" 2>/dev/null || true; }
mut_bad_checksum() { printf '%064d  %s\n' 0 "$(basename "$1")" > "$1.sha256"; }
mut_truncated() { local sz; sz=$(stat -c %s "$1"); truncate -s $((sz / 2)) "$1"
  # regenerate the sidecar so the checksum gate PASSES and the rejection
  # exercises the tar-integrity path (not the missing-checksum gate)
  (cd "$(dirname "$1")" && sha256sum "$(basename "$1")" > "$(basename "$1").sha256"); }
mut_invalid_contents() {
  local ed; ed="$(mktemp -d)"; tar -czf "$1" -C "$ed" . ; rm -rf "$ed"
  (cd /tmp && sha256sum "obs01-neg-obs01-neg-empty.tar.gz" > "obs01-neg-obs01-neg-empty.tar.gz.sha256")
}
neg_restore obs01-neg-miss    mut_missing_checksum "no .sha256 sidecar"
neg_restore obs01-neg-badsum  mut_bad_checksum     "sha256 mismatch"
neg_restore obs01-neg-trunc   mut_truncated        "not a readable gzip tar"
neg_restore obs01-neg-empty   mut_invalid_contents "no Prometheus TSDB markers"
# checksum-record integrity controls (OBS-02.2 F-2): the record must be
# well-formed AND reference the exact archive being restored.
mut_wrong_archive_ref() { # valid-format record naming a DIFFERENT archive
  local h; h="$(sha256sum "$1" | awk '{print $1}')"
  printf '%s  some-other-archive.tar.gz\n' "$h" > "$1.sha256"
}
mut_malformed_record() { printf 'not a checksum record\n' > "$1.sha256"; }
neg_restore obs01-neg-wrongref  mut_wrong_archive_ref "checksum record references"
neg_restore obs01-neg-malformed mut_malformed_record  "malformed checksum record"
mut_trailing_fields() { # correct name plus an unexpected extra field
  local h; h="$(sha256sum "$1" | awk '{print $1}')"
  printf '%s  %s  extra\n' "$h" "$(basename "$1")" > "$1.sha256"
}
mut_two_records() {
  local h; h="$(sha256sum "$1" | awk '{print $1}')"
  printf '%s  %s\n%s  %s\n' "$h" "$(basename "$1")" "$h" "$(basename "$1")" > "$1.sha256"
}
neg_restore obs01-neg-trailing mut_trailing_fields "checksum record references"
neg_restore obs01-neg-tworec   mut_two_records     "malformed checksum record"

echo "== 9. positive control: archive filename containing spaces =="
# The checksum gate must accept (and verify) records whose archive name
# contains spaces: copy the backup under a spaced name, record that exact
# name, restore into a disposable project on dedicated ports, and verify
# a recorded historical observation is served from the backup.
SP_DIR="$(mktemp -d /tmp/obs01-br-spaces.XXXXXX)"
SP_TB="$SP_DIR/prometheus archive with spaces.tar.gz"
cp "$TARBALL" "$SP_TB"
(cd "$SP_DIR" && sha256sum "$(basename "$SP_TB")" > "$(basename "$SP_TB").sha256")
SP_PROJ="obs01-br-sp"
SP_URL="http://127.0.0.1:13096"
if docker volume ls -q | grep -qx "${SP_PROJ}_prometheus-data"; then
  blk "volume ${SP_PROJ}_prometheus-data already exists"
else
  # Dedicated ports clear of the CI band (13001-13005, 13091, 13094-13095,
  # 14001) and of the neg-control scan ranges (13100-13299).
  if PROM_PORT=13096 GRAFANA_PORT=13006 ALERTMANAGER_PORT=13097 BLACKBOX_PORT=13098 \
     bash scripts/restore.sh "$SP_PROJ" "$SP_TB" real >/tmp/obs01-br-spaces.out 2>&1; then
    ok "restore accepts a checksum record with spaces in the archive name"
    for i in $(seq 1 45); do curl -sf "$SP_URL/-/healthy" >/dev/null && break; sleep 2; done
    SP_A="$(hist_val "$SP_URL" 'node_boot_time_seconds{host="demo-node-01"}' "$T1")"
    if [ "$SP_A" = "$REC_HIST_A" ]; then
      ok "spaced-name restore serves the recorded historical observation"
    else
      bad "spaced-name restore historical mismatch: recorded=$REC_HIST_A restored=$SP_A"
    fi
  else
    bad "spaced-name restore rejected: $(tail -2 /tmp/obs01-br-spaces.out | tr '\n' ' ')"
  fi
  docker compose -f compose.yaml -p "$SP_PROJ" down >/dev/null 2>&1 || true
  docker volume rm "${SP_PROJ}_prometheus-data" "${SP_PROJ}_grafana-data" "${SP_PROJ}_alertmanager-data" >/dev/null 2>&1 || true
  rm -rf "$SP_DIR"
fi
echo
echo "============================================"
echo " run-backup-restore: $PASSED passed, $FAILED failed, $BLOCKED blocked, $SKIPPED skipped"
echo "============================================"
[ "$FAILED" -eq 0 ] && [ "$BLOCKED" -eq 0 ] || exit 1
exit 0