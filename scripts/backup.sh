#!/usr/bin/env bash
# backup.sh — back up this project's Prometheus metrics volume (and optionally
# Grafana app state) into ./backup/ as a sha256-verified tarball.
#
# Consistency model:
#   DEFAULT = COLD. If the project's prometheus container is RUNNING, this
#   script REFUSES unless --allow-hot is passed. A sequential file copy of an
#   actively modified TSDB is NOT a guaranteed point-in-time snapshot; the
#   only simple reliable backup for this starter project is a stopped
#   Prometheus. With --allow-hot the script proceeds but labels the archive
#   best-effort (crash-consistent at best) in its log line.
#   Every archive gets a .sha256 sidecar by default; restore verifies it.
#   Archives are content-validated: a tarball without Prometheus TSDB markers
#   (lock / wal/ / chunks_head/ / db/) is rejected and deleted.
#
# Scope honesty (docs/backup-restore.md):
#   INCLUDED:   persistent metrics (prometheus-data volume); optionally Grafana
#               app state (grafana-data volume: users, prefs — NOT dashboards,
#               which are provisioned from the repo).
#   NOT INCLUDED: repo/provisioned config (git is the source of truth), .env
#               credentials (separate secret handling), fixtures (regenerable),
#               runtime replay state (disposable).
#
# Usage: scripts/backup.sh [--project=NAME] [--out=DIR] [--with-grafana]
#                          [--allow-hot] [--metrics-dir=DIR] [--backup-job=NAME]
#
# Optional telemetry emission (OFF by default; backward compatible):
#   --metrics-dir=DIR  atomically write DIR/obs01-backup-<job>.prom with
#                      obs01_backup_* metrics (node_exporter textfile
#                      collector dir — docs/backup-restore.md). The job is
#                      DECLARED (obs01_backup_job_expected=1) on every run;
#                      last_success advances ONLY on exit 0 (a failed run
#                      keeps the previous success timestamp, or stays absent
#                      — zero-vs-absent: success is never fabricated).
#   --backup-job=NAME  job identity (default: prometheus-data; must match
#                      [A-Za-z0-9_-]+). Pass the SAME name to restore.sh so
#                      verified-restore timestamps land on the same job.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PROJECT=""; OUT="$ROOT/backup"; WITH_GRAFANA=0; ALLOW_HOT=0; METRICS_DIR=""; BACKUP_JOB="prometheus-data"
for arg in "$@"; do
  case "$arg" in
    --with-grafana) WITH_GRAFANA=1 ;;
    --allow-hot) ALLOW_HOT=1 ;;
    --metrics-dir=*) METRICS_DIR="${arg#--metrics-dir=}" ;;
    --backup-job=*)
      BACKUP_JOB="${arg#--backup-job=}"
      [[ "$BACKUP_JOB" =~ ^[A-Za-z0-9_-]+$ ]] || {
        echo "ERROR: --backup-job must match [A-Za-z0-9_-]+ (got '$BACKUP_JOB')" >&2; exit 1; } ;;
    --project=*) PROJECT="${arg#--project=}" ;;
    --out=*) OUT="${arg#--out=}" ;;
    obs01-*|obs04-*|obs05-*)
      if [ -z "$PROJECT" ]; then PROJECT="$arg"; else
        echo "ERROR: multiple project arguments ('$PROJECT' and '$arg')" >&2; exit 1
      fi ;;
    *)
      echo "ERROR: unrecognized argument '$arg' (expected --project=NAME, --out=DIR," >&2
      echo "       --with-grafana, --allow-hot, --metrics-dir=DIR, --backup-job=NAME," >&2
      echo "       or an obs01-*/obs04-* project name)" >&2
      exit 1 ;;
  esac
done
[ -n "$PROJECT" ] || PROJECT="obs01-demo"

case "$PROJECT" in
  obs01-*|obs04-*|obs05-*) ;;
  *) echo "ERROR: refusing project '$PROJECT' — names must start with 'obs01-', 'obs04-' or 'obs05-'" >&2; exit 1 ;;
esac

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
# Destination-availability probe (honest signal: can the output destination
# actually be written RIGHT NOW? feeds obs01_backup_destination_available).
DEST_AVAIL=1
if ! (touch "$OUT/.obs01-dest-probe.$$" 2>/dev/null && rm -f "$OUT/.obs01-dest-probe.$$"); then
  DEST_AVAIL=0
  echo "WARN: backup destination $OUT is NOT writable — the run will likely fail" >&2
fi

container_running() { # $1 = container name
  [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo missing)" = "true" ]
}

# cold-by-default guard
if container_running "${PROJECT}-prometheus-1"; then
  if [ "$ALLOW_HOT" != "1" ]; then
    echo "ERROR: ${PROJECT}-prometheus-1 is RUNNING. A file copy of an active" >&2
    echo "       TSDB is not a guaranteed point-in-time snapshot. Stop it first:" >&2
    echo "         docker compose -p $PROJECT stop prometheus && $0 --project=$PROJECT ..." >&2
    echo "       Or pass --allow-hot for a best-effort (crash-consistent) archive." >&2
    exit 1
  fi
  echo "NOTE: --allow-hot: archiving a RUNNING Prometheus (best-effort, crash-consistent at best)."
fi

backup_volume() { # $1 volume, $2 tarball base name, $3 consistency label
  local vol="$1" name="$2" label="$3"
  # split: ${name} must not expand during the same local statement that
  # defines it (set -u: word expansion precedes the assignments)
  local archive="$OUT/${name}-${STAMP}.tar.gz"
  docker volume inspect "$vol" >/dev/null 2>&1 || { echo "ERROR: volume $vol not found" >&2; return 1; }
  # tar via the already-pinned grafana image (has GNU tar; no extra image pull)
  # --user 0:0: the grafana image's default user cannot write host bind mounts
  docker run --rm --user 0:0 -v "$vol:/data:ro" -v "$OUT:/backup" --entrypoint tar \
    grafana/grafana:13.4.0 -czf "/backup/${name}-${STAMP}.tar.gz" -C /data .
  # content validation: must look like Prometheus TSDB data, not an empty dir
  local markers
  markers="$(tar -tzf "$archive" 2>/dev/null | grep -cE '(^|/)(lock|wal/|chunks_head/|db/)' || true)"
  if [ "${markers:-0}" -lt 1 ]; then
    echo "ERROR: archive $archive has no Prometheus TSDB markers — rejecting and deleting" >&2
    rm -f "$archive"
    return 1
  fi
  (cd "$OUT" && sha256sum "${name}-${STAMP}.tar.gz" > "${name}-${STAMP}.tar.gz.sha256")
  echo "wrote $archive ($(du -h "$archive" | cut -f1)) + sha256 [consistency: $label]"
}

emit_metrics() { # $1 = backup attempt exit code, $2 = destination availability
  [ -n "$METRICS_DIR" ] || return 0
  if ! mkdir -p "$METRICS_DIR" 2>/dev/null || [ ! -w "$METRICS_DIR" ]; then
    echo "WARN: --metrics-dir=$METRICS_DIR is not writable — telemetry NOT emitted" >&2
    return 0
  fi
  local f="$METRICS_DIR/obs01-backup-${BACKUP_JOB}.prom"
  # read-modify-write: the success timestamp advances ONLY on exit 0; a
  # failed run preserves the previous success (or stays ABSENT — success is
  # never fabricated, zero-vs-absent discipline of the backup rules).
  local prev=""
  if [ -f "$f" ]; then
    prev="$(awk '$1 ~ /^obs01_backup_last_success_timestamp_seconds\{/ {print $2}' "$f" | tail -n1)"
  fi
  local now; now="$(date +%s)"
  local tmp="$METRICS_DIR/.obs01-backup-${BACKUP_JOB}.prom.tmp.$$"
  {
    printf 'obs01_backup_job_expected{backup_job="%s"} 1\n' "$BACKUP_JOB"
    printf 'obs01_backup_last_exit_code{backup_job="%s"} %s\n' "$BACKUP_JOB" "$1"
    if [ "$1" -eq 0 ]; then
      printf 'obs01_backup_last_success_timestamp_seconds{backup_job="%s"} %s\n' "$BACKUP_JOB" "$now"
    elif [ -n "$prev" ]; then
      printf 'obs01_backup_last_success_timestamp_seconds{backup_job="%s"} %s\n' "$BACKUP_JOB" "$prev"
    fi
    printf 'obs01_backup_destination_available{backup_job="%s"} %s\n' "$BACKUP_JOB" "$2"
  } > "$tmp"
  mv -f "$tmp" "$f"
  echo "emitted backup telemetry: $f (exit_code=$1 dest_available=$2)"
}

rc=0
backup_volume "${PROJECT}_prometheus-data" "prometheus-data" \
  "$([ "$ALLOW_HOT" = "1" ] && echo best-effort-hot || echo cold)" || rc=1
if [ "$WITH_GRAFANA" = "1" ]; then
  container_running "${PROJECT}-grafana-1" && \
    echo "NOTE: grafana archived while running (app state; best-effort)."
  backup_volume "${PROJECT}_grafana-data" "grafana-data" "cold-or-best-effort" || rc=1
fi
emit_metrics "$rc" "$DEST_AVAIL"
[ "$rc" -eq 0 ] || exit 1
echo "restore with: scripts/restore.sh <target-project-name=obs01-br> $OUT/prometheus-data-${STAMP}.tar.gz [demo|real]"