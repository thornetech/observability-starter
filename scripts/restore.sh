#!/usr/bin/env bash
# restore.sh — restore a backup tarball into a FRESH isolated project and start
# the stack against it. Never overwrites an existing project volume.
#
# Usage: scripts/restore.sh <target-project=obs01-br> <tarball> [demo|real]
#                            [--allow-missing-checksum] [--metrics-dir=DIR]
#                            [--backup-job=NAME]
#
# Optional telemetry stamp (OFF by default): --metrics-dir=DIR atomically
# writes DIR/obs01-restore-<job>.prom with a fresh
# obs01_backup_last_verified_restore_timestamp_seconds AFTER the full
# restore pipeline succeeded (checksum, content validation, ownership,
# stack start). A failed or aborted restore NEVER advances the timestamp —
# that is the point of the metric (docs/alert-runbooks.md has the runbook).
# --backup-job=NAME must match the job name used by backup.sh (default:
# prometheus-data; pattern [A-Za-z0-9_-]+).
#
# What this does:
#   1. refuses a target project name that already has volumes (no overwrites)
#   2. REQUIRES the .sha256 sidecar and verifies the exact requested archive
#      (missing sidecar is an error unless --allow-missing-checksum)
#   3. pre-checks archive integrity (tar listing) before touching any volume
#   4. creates <target>_prometheus-data, extracts, and VALIDATES the extracted
#      content contains Prometheus TSDB markers (lock/wal/chunks_head/db)
#   5. fixes ownership for the Prometheus image user (runs as nobody)
#   6. starts the stack (demo overlay with a GENERATED per-project config, or
#      core-only) on the restored volume
#
# Restored historical metrics are queryable immediately at their original
# timestamps. In demo mode, replay is NOT auto-started (restored data + fresh
# synthetic data would mix); start it deliberately with scripts/demo-replay.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# load .env for compose interpolation (shell environment overrides win)
OV_PW="${GRAFANA_ADMIN_PASSWORD:-}"; OV_GP="${GRAFANA_PORT:-}"; OV_PP="${PROM_PORT:-}"; OV_FP="${FIXTURE_PORT:-}"; OV_AM="${ALERTMANAGER_PORT:-}"; OV_BB="${BLACKBOX_PORT:-}"
if [ -f .env ]; then set -a; . ./.env; set +a; fi
if [ -n "$OV_PW" ]; then GRAFANA_ADMIN_PASSWORD="$OV_PW"; export GRAFANA_ADMIN_PASSWORD; fi
if [ -n "$OV_GP" ]; then GRAFANA_PORT="$OV_GP"; export GRAFANA_PORT; fi
if [ -n "$OV_PP" ]; then PROM_PORT="$OV_PP"; export PROM_PORT; fi
if [ -n "$OV_FP" ]; then FIXTURE_PORT="$OV_FP"; export FIXTURE_PORT; fi
if [ -n "$OV_AM" ]; then ALERTMANAGER_PORT="$OV_AM"; export ALERTMANAGER_PORT; fi
if [ -n "$OV_BB" ]; then BLACKBOX_PORT="$OV_BB"; export BLACKBOX_PORT; fi

PROJECT=""; TARBALL=""; MODE="demo"; ALLOW_MISSING=0; METRICS_DIR=""; BACKUP_JOB="prometheus-data"
for arg in "$@"; do
  case "$arg" in
    --allow-missing-checksum) ALLOW_MISSING=1 ;;
    --metrics-dir=*) METRICS_DIR="${arg#--metrics-dir=}" ;;
    --backup-job=*)
      BACKUP_JOB="${arg#--backup-job=}"
      [[ "$BACKUP_JOB" =~ ^[A-Za-z0-9_-]+$ ]] || {
        echo "ERROR: --backup-job must match [A-Za-z0-9_-]+ (got '$BACKUP_JOB')" >&2; exit 1; } ;;
    obs01-*|obs04-*|obs05-*) [ -z "$PROJECT" ] && PROJECT="$arg" || { echo "ERROR: multiple projects" >&2; exit 1; } ;;
    demo|real) MODE="$arg" ;;
    *) if [ -z "$TARBALL" ]; then TARBALL="$arg"; else echo "ERROR: unrecognized argument '$arg'" >&2; exit 1; fi ;;
  esac
done
PROJECT="${PROJECT:-obs01-br}"

case "$PROJECT" in
  obs01-*|obs04-*|obs05-*) ;;
  *) echo "ERROR: target project must start with 'obs01-', 'obs04-' or 'obs05-' (got '$PROJECT')" >&2; exit 1 ;;
esac
[ -n "$TARBALL" ] && [ -f "$TARBALL" ] || { echo "ERROR: tarball not found: $TARBALL" >&2; exit 1; }

VOL="${PROJECT}_prometheus-data"
if docker volume ls -q | grep -qx "$VOL"; then
  echo "ERROR: volume $VOL already exists — refusing to overwrite. Choose a new target project name." >&2
  exit 1
fi
# Port pre-check BEFORE any volume is created: a busy port would otherwise
# surface as a compose error AFTER extraction, leaving a populated volume
# behind. Demo mode also publishes FIXTURE_PORT (same collision class as
# demo-up), so it is checked too.
PORTS_TO_CHECK="$PROM_PORT $GRAFANA_PORT ${ALERTMANAGER_PORT:-9093} ${BLACKBOX_PORT:-9115}"
[ "$MODE" = "demo" ] && PORTS_TO_CHECK="$PORTS_TO_CHECK ${FIXTURE_PORT:-9100}"
for p in $PORTS_TO_CHECK; do
  if ss -tln "sport = :$p" 2>/dev/null | grep -q LISTEN; then
    echo "ERROR: port $p already in use — restore aborted BEFORE any volume" >&2
    echo "       was created. Re-run with overrides, e.g. PROM_PORT=13091" >&2
    echo "       GRAFANA_PORT=13000 FIXTURE_PORT=13910" >&2
    echo "       ALERTMANAGER_PORT=13094 BLACKBOX_PORT=13095" >&2
    exit 1
  fi
done

# checksum verification is REQUIRED by default. The record must be
# well-formed AND reference the EXACT archive being restored: the recorded
# filename must equal the archive basename and the recorded hash must
# equal the hash recomputed from that exact file. (sha256sum -c alone
# verifies whichever file the RECORD names, not necessarily the archive
# selected for restoration.)
if [ -f "${TARBALL}.sha256" ]; then
  REC="$(head -n 1 "${TARBALL}.sha256")"
  if [ -n "$(awk 'NR>1 && NF {print; exit}' "${TARBALL}.sha256")" ] \
     || ! printf '%s\n' "$REC" | grep -qE '^[0-9a-f]{64}  [^ *].+'; then
    echo "ERROR: malformed checksum record in ${TARBALL}.sha256" >&2
    echo "       expected exactly one line: <64 lowercase hex>  <archive name>" >&2
    exit 1
  fi
  # Archive names may contain SPACES: everything after the first two spaces
  # is the name (internal spaces preserved). A tab is an unexpected field
  # separator; a leading '*' (binary-mode marker) is never produced by
  # backup.sh and is rejected above. Trailing extra fields make the parsed
  # name differ from the requested archive and are rejected by the name gate.
  case "$REC" in
    *$'\t'*) echo "ERROR: checksum record contains a tab (unexpected field)" >&2; exit 1 ;;
  esac
  REC_HASH="${REC%%  *}"
  REC_NAME="${REC#*  }"
  BASE="$(basename "$TARBALL")"
  if [ "$REC_NAME" != "$BASE" ]; then
    echo "ERROR: checksum record references '$REC_NAME' but the requested" >&2
    echo "       archive is '$BASE' — refusing to verify the wrong file" >&2
    exit 1
  fi
  ACT_HASH="$(sha256sum "$TARBALL" | awk '{print $1}')"
  if [ "$ACT_HASH" != "$REC_HASH" ]; then
    echo "ERROR: sha256 mismatch for $BASE — restoring aborted" >&2
    exit 1
  fi
  echo "sha256 verified against the exact requested archive ($BASE)"
else
  if [ "$ALLOW_MISSING" != "1" ]; then
    echo "ERROR: no .sha256 sidecar next to $TARBALL — integrity cannot be verified." >&2
    echo "       Pass --allow-missing-checksum only for deliberate emergency restores." >&2
    exit 1
  fi
  echo "NOTE: --allow-missing-checksum: integrity check SKIPPED (record this decision)."
fi

# pre-check archive integrity before creating any volume
if ! tar -tzf "$TARBALL" >/dev/null 2>&1; then
  echo "ERROR: archive $TARBALL is not a readable gzip tar (incomplete/corrupt)" >&2
  exit 1
fi

docker volume create "$VOL" >/dev/null
if ! docker run --rm --user 0:0 -v "$VOL:/data" -v "$(cd "$(dirname "$TARBALL")" && pwd):/backup:ro" --entrypoint tar \
  grafana/grafana:13.4.0 -xzf "/backup/$(basename "$TARBALL")" -C /data; then
  echo "ERROR: extraction failed — aborting and removing the partial volume" >&2
  docker volume rm "$VOL" >/dev/null
  exit 1
fi

# content validation: extracted tree must contain Prometheus TSDB markers
MARKERS="$(docker run --rm -v "$VOL:/data" --entrypoint sh grafana/grafana:13.4.0 \
  -c 'ls /data | grep -cE "^(lock|wal|chunks_head|db)$" || true')"
if [ "${MARKERS:-0}" -lt 1 ]; then
  echo "ERROR: extracted content has no Prometheus TSDB markers — invalid backup contents." >&2
  docker volume rm "$VOL" >/dev/null
  exit 1
fi

# ownership: the official Prometheus image runs as nobody (query the uid, don't guess)
PROM_UID="$(docker run --rm --entrypoint id prom/prometheus:v3.13.7 2>/dev/null | grep -oE 'uid=[0-9]+' | cut -d= -f2 || echo 65534)"
# --user 0:0: the prom image's default user (nobody) cannot chown; the
# container only needs chown, then exits. Without this the ownership step
# fails with EPERM and the restored stack's Prometheus (uid nobody) cannot
# write /prometheus.
docker run --rm --user 0:0 -v "$VOL:/data" --entrypoint chown prom/prometheus:v3.13.7 -R "${PROM_UID}:${PROM_UID}" /data
echo "ownership fixed for uid $PROM_UID"

if [ "$MODE" = "demo" ]; then
  # demo-mode restored stack gets its OWN generated per-project config tree
  #: never shares discovery with any other project.
  export OBS01_RUN_DIR="$ROOT/fixtures/run-$PROJECT"
  mkdir -p "$OBS01_RUN_DIR/textfile"
  export OBS01_DEMO_CONFIG="$(bash scripts/gen-demo-config.sh "$PROJECT" "$OBS01_RUN_DIR")"
  if ! docker compose -f compose.yaml -f compose.demo.yaml -p "$PROJECT" up -d; then
    echo "ERROR: stack start failed — removing the restored volume (no leftovers)" >&2
    docker compose -f compose.yaml -f compose.demo.yaml -p "$PROJECT" down >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
    rm -rf "$OBS01_RUN_DIR"
    exit 1
  fi
else
  if ! docker compose -f compose.yaml -p "$PROJECT" up -d; then
    echo "ERROR: stack start failed — removing the restored volume (no leftovers)" >&2
    docker compose -f compose.yaml -p "$PROJECT" down >/dev/null 2>&1
    docker volume rm "$VOL" >/dev/null 2>&1
    exit 1
  fi
fi

# Optional verified-restore telemetry stamp (off by default). Written ONLY
# after the full restore pipeline succeeded above — never on the failure
# paths (they exit before this point). Atomic temp+mv, same directory, so
# node_exporter's textfile collector never sees a partial file.
if [ -n "$METRICS_DIR" ]; then
  if mkdir -p "$METRICS_DIR" 2>/dev/null && [ -w "$METRICS_DIR" ]; then
    RESTORE_FILE="$METRICS_DIR/obs01-restore-${BACKUP_JOB}.prom"
    RESTORE_TMP="$RESTORE_FILE.tmp.$$"
    printf 'obs01_backup_last_verified_restore_timestamp_seconds{backup_job="%s"} %s\n' \
      "$BACKUP_JOB" "$(date +%s)" > "$RESTORE_TMP"
    mv -f "$RESTORE_TMP" "$RESTORE_FILE"
    echo "emitted verified-restore telemetry: $RESTORE_FILE"
  else
    echo "WARN: --metrics-dir=$METRICS_DIR is not writable — telemetry NOT emitted" >&2
  fi
fi

echo
echo "restored into project '$PROJECT' (mode: $MODE)."
echo "  verify:  curl -s 'http://127.0.0.1:<PROM_PORT>/api/v1/query?query=count(count%20by(host)(node_boot_time_seconds))'"
echo "           then query ORIGINAL backup timestamps to confirm restored history"
echo "           (tests/run-backup-restore.sh does this automatically)."
echo "  Grafana: http://127.0.0.1:<GRAFANA_PORT> (same .env password)"
echo "  NOTE: ports come from .env — if another stack already occupies them,"
echo "        re-run with overrides, e.g. PROM_PORT=13091 GRAFANA_PORT=13000"
echo "  teardown (namespaced, does NOT touch a running primary demo stack):"
echo "        docker compose -f compose.yaml -f compose.demo.yaml -p $PROJECT down"
echo "        docker volume rm ${VOL} ${PROJECT}_grafana-data"
echo "        rm -rf \"$ROOT/fixtures/run-$PROJECT\"   (demo mode only)"