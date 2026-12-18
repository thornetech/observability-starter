#!/usr/bin/env bash
# demo-replay.sh — paced replay of the synthetic fixture timeline into the
# fixture exporter's textfile directory. Started by scripts/demo-up.sh.
#
# One cycle per DEMO_REPLAY_INTERVAL seconds (default 15, matching the
# Prometheus scrape interval so counters step once per scrape). Files are
# swapped atomically (tmp + mv within one filesystem) so node_exporter never
# reads a partial cycle.
#
# Pacing guard : timeline counter increments are baked at
# the manifest's interval; replaying at any other pacing silently corrupts
# rate() semantics. Mismatches are refused unless OBS01_REPLAY_FORCE_PACING=1.
#
# Endgame : when the timeline is exhausted the served files
# are RETIRED (deleted) so demo series go stale — gaps, never frozen values
# that rate() would misread as a 100% CPU crisis minutes after the documented
# "NORMAL steady state" ending. The demo absence rule is guarded by
# obs01_demo_timeline_complete so retirement cannot trip a false demo alert.
#
# Heartbeat : each cycle also writes obs01_replay_heartbeat_total
# so a dead replay becomes a first-class alert (DemoReplayStalled) instead of
# a frozen textfile discovered via logs.
#
# Backup-age rebase : committed fixture timestamps are baked against the
# manifest's fixed anchor epoch (deterministic files); at serve time their
# AGES (anchor - baked) are re-expressed against the wall clock so the
# age-based backup rules (BackupStale, BackupRestoreVerificationStale,
# BackupTelemetryMissing) tell their story at ANY replay time. A timeline
# without an anchor passes through unchanged.
#
# Process hygiene :
#   - sleep runs in the background and is `wait`ed on, so SIGTERM/SIGINT are
#     handled immediately instead of after the foreground sleep returns;
#   - the pidfile is only removed if it still belongs to THIS process.
#
# Namespacing : state lives under $OBS01_RUN_DIR (default
# fixtures/run for the primary project, fixtures/run-<project> otherwise) so
# concurrent isolated stacks never share a pidfile or textfile directory.
#
# Usage: scripts/demo-replay.sh [--loop]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TIMELINE="${OBS01_TIMELINE:-$ROOT/fixtures/timeline}"
RUN_DIR="${OBS01_RUN_DIR:-$ROOT/fixtures/run}"
TEXTFILE="$RUN_DIR/textfile"
PIDFILE="$RUN_DIR/replay.pid"
TMPFILE="$RUN_DIR/.obs01-fleet.prom.tmp"
INTERVAL="${DEMO_REPLAY_INTERVAL:-15}"

# pacing guard 
MANIFEST="$TIMELINE/manifest.json"
if [ -f "$MANIFEST" ]; then
  EXPECTED_INTERVAL="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['default_replay_interval_seconds'])" "$MANIFEST" 2>/dev/null || echo "")"
  if [ -n "$EXPECTED_INTERVAL" ] && [ "$INTERVAL" != "$EXPECTED_INTERVAL" ] && [ "${OBS01_REPLAY_FORCE_PACING:-0}" != "1" ]; then
    echo "ERROR: DEMO_REPLAY_INTERVAL=$INTERVAL but timeline increments assume ${EXPECTED_INTERVAL}s (rate() semantics)." >&2
    echo "       Use OBS01_REPLAY_FORCE_PACING=1 only for deliberate experiments." >&2
    exit 1
  fi
fi

# Backup-age rebase source: the manifest's fixed anchor epoch (empty for
# timelines generated before the backup story existed -> passthrough).
BACKUP_ANCHOR=""
if [ -f "$MANIFEST" ]; then
  BACKUP_ANCHOR="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('backup_story',{}).get('ts_anchor_epoch',''))" "$MANIFEST" 2>/dev/null || echo "")"
fi

LOOP=0
[ "${1:-}" = "--loop" ] && LOOP=1

mkdir -p "$TEXTFILE"
echo "$$" > "$PIDFILE"

cleanup() {
  rm -f "$TMPFILE"
  # identity guard: never delete a pidfile that belongs to another replay
  if [ "$(cat "$PIDFILE" 2>/dev/null || true)" = "$$" ]; then
    rm -f "$PIDFILE"
  fi
}
# TERM/INT: bash defers traps until a foreground command returns; the
# background-sleep + wait pattern below makes them immediate.
trap 'cleanup; exit 143' TERM INT
trap cleanup EXIT

echo "[demo-replay] pid=$$ interval=${INTERVAL}s timeline=$TIMELINE loop=$LOOP run_dir=$RUN_DIR start_cycle=${DEMO_START_CYCLE:-0}"
echo "[demo-replay] SYNTHETIC DATA ONLY — see fixtures/README.md"

# DEMO_START_CYCLE jumps into the timeline (counters are cumulative across
# cycles, so mid-timeline starts are consistent; two scrapes re-establish
# rate windows). Useful for observing a specific scenario phase.
cycle=${DEMO_START_CYCLE:-0}
while :; do
  src="$TIMELINE/$(printf 'cycle-%03d' "$cycle")/obs01-fleet.prom"
  if [ ! -f "$src" ]; then
    if [ "$LOOP" -eq 1 ]; then
      cycle=0
      continue
    fi
    echo "[demo-replay] timeline complete after $cycle cycles — retiring served files (series go stale by design)"
    rm -f "$TEXTFILE/obs01-fleet.prom" "$TEXTFILE/obs01-heartbeat.prom"
    exit 0
  fi
  if [ -n "$BACKUP_ANCHOR" ]; then
    NOW="$(date +%s)"
    # awk rewrites ONLY the two *_timestamp_seconds exposition lines;
    # sprintf %d keeps epoch integers exact (awk's default CONVFMT would
    # print 1.76e+09). Everything else passes through byte-identical.
    awk -v now="$NOW" -v anchor="$BACKUP_ANCHOR" '
      $1 ~ /^obs01_backup_last_(success|verified_restore)_timestamp_seconds\{/ {
        $2 = sprintf("%d", now - (anchor - $2)); print; next
      }
      { print }
    ' "$src" > "$TMPFILE"
  else
    cp "$src" "$TMPFILE"
  fi
  mv -f "$TMPFILE" "$TEXTFILE/obs01-fleet.prom"
  # per-cycle heartbeat 
  echo "obs01_replay_heartbeat_total $cycle" > "$TEXTFILE/obs01-heartbeat.prom"
  cycle=$((cycle + 1))
  sleep "$INTERVAL" &
  wait "$!" || true
done