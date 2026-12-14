#!/usr/bin/env bash
# demo-down.sh — stop and remove the DEMONSTRATION stack for ONE project and
# its generated state. Never touches another project's state.
#
# Removes only resources that provably belong to this project:
#   - this project's fixture replay process (identity-checked pidfile)
#   - this project's runtime dir ($OBS01_RUN_DIR / fixtures/run[-<project>])
#   - this project's file_sd target file (hosts-demo/<project>-fleet.yml)
#   - containers/networks of compose project $OBS01_PROJECT
# Volumes are NOT removed by default. `--volumes` additionally removes only
# volumes whose names start with the project prefix (verified before rm).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PROJECT="${OBS01_PROJECT:-obs01-demo}"

if [ -n "${OBS01_RUN_DIR:-}" ]; then
  RUN_DIR="$OBS01_RUN_DIR"
elif [ "$PROJECT" = "obs01-demo" ]; then
  RUN_DIR="$ROOT/fixtures/run"
else
  RUN_DIR="$ROOT/fixtures/run-$PROJECT"
fi
LEGACY_TARGET="$ROOT/config/prometheus/hosts-demo/obs01-fleet.yml"

# replay process (identity-checked; wait for actual death)
if [ -f "$RUN_DIR/replay.pid" ]; then
  pid="$(cat "$RUN_DIR/replay.pid" 2>/dev/null || true)"
  if [ -n "$pid" ] && grep -qa demo-replay "/proc/$pid/cmdline" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
    echo "[demo-down] stopped replay (pid $pid)"
  fi
  if [ "$(cat "$RUN_DIR/replay.pid" 2>/dev/null || true)" = "$pid" ]; then
    rm -f "$RUN_DIR/replay.pid"
  fi
fi

# generated runtime state + this project's target file
rm -rf "$RUN_DIR"
# legacy pre-namespace target file (only for the project that owns the name);
# the per-project generated config tree lives under $RUN_DIR and is removed
# with the run directory above.
if [ "$PROJECT" = "obs01-demo" ]; then rm -f "$LEGACY_TARGET"; fi

# containers + networks (never volumes, unless explicitly asked)
docker compose -f compose.yaml -f compose.demo.yaml -p "$PROJECT" down --remove-orphans

if [ "${1:-}" = "--volumes" ]; then
  # positive identification: only volumes owned by THIS project's name prefix
  removed=0
  while read -r v; do
    [ -z "$v" ] && continue
    case "$v" in
      "${PROJECT}"_*) docker volume rm "$v" && removed=$((removed+1)) ;;
      *) echo "[demo-down] SKIPPING unexpected volume name: $v" >&2 ;;
    esac
  done < <(docker volume ls -q --filter "name=^${PROJECT}_")
  echo "[demo-down] removed $removed project volume(s)"
fi

echo "[demo-down] demonstration stack '$PROJECT' removed. Other projects and the real-mode stack were not touched."