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
#                          [--allow-hot]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PROJECT=""; OUT="$ROOT/backup"; WITH_GRAFANA=0; ALLOW_HOT=0
for arg in "$@"; do
  case "$arg" in
    --with-grafana) WITH_GRAFANA=1 ;;
    --allow-hot) ALLOW_HOT=1 ;;
    --project=*) PROJECT="${arg#--project=}" ;;
    --out=*) OUT="${arg#--out=}" ;;
    obs01-*)
      if [ -z "$PROJECT" ]; then PROJECT="$arg"; else
        echo "ERROR: multiple project arguments ('$PROJECT' and '$arg')" >&2; exit 1
      fi ;;
    *)
      echo "ERROR: unrecognized argument '$arg' (expected --project=NAME, --out=DIR," >&2
      echo "       --with-grafana, --allow-hot, or an obs01-* project name)" >&2
      exit 1 ;;
  esac
done
[ -n "$PROJECT" ] || PROJECT="obs01-demo"

case "$PROJECT" in
  obs01-*) ;;
  *) echo "ERROR: refusing project '$PROJECT' — names must start with 'obs01-'" >&2; exit 1 ;;
esac

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"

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
    grafana/grafana-oss:13.0.2 -czf "/backup/${name}-${STAMP}.tar.gz" -C /data .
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

backup_volume "${PROJECT}_prometheus-data" "prometheus-data" \
  "$([ "$ALLOW_HOT" = "1" ] && echo best-effort-hot || echo cold)"
if [ "$WITH_GRAFANA" = "1" ]; then
  container_running "${PROJECT}-grafana-1" && \
    echo "NOTE: grafana archived while running (app state; best-effort)."
  backup_volume "${PROJECT}_grafana-data" "grafana-data" "cold-or-best-effort"
fi
echo "restore with: scripts/restore.sh <target-project-name=obs01-br> $OUT/prometheus-data-${STAMP}.tar.gz [demo|real]"