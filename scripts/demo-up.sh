#!/usr/bin/env bash
# demo-up.sh — start the isolated DEMONSTRATION stack with synthetic telemetry.
#
# What it does (and nothing else — see docs/decisions/005):
#   1. requires .env (run scripts/setup.sh first)
#   2. verifies the configured ports are free
#   3. writes this project's file_sd target file (generated, gitignored)
#   4. starts compose with the demo overlay under project `obs01-demo`
#   5. WAITS for Prometheus + Grafana + Alertmanager + Blackbox Exporter +
#      the demo probe target readiness and FAILS LOUDLY if any never
#      becomes healthy — no silent success
#   6. starts the paced fixture replay and verifies the process is alive
#
# Namespacing: runtime state lives under $OBS01_RUN_DIR
# (default fixtures/run for the primary project, fixtures/run-<project>
# otherwise) and the target file is <project>-fleet.yml, so isolated stacks
# never share replay state.
#
# ALL TELEMETRY IS SYNTHETIC. No real host, GPU, or network is touched.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

[ -f .env ] || { echo "ERROR: .env not found — run scripts/setup.sh first." >&2; exit 1; }
# Environment overrides take precedence over .env values (isolated testing).
OV_GRAFANA_PORT="${GRAFANA_PORT:-}"; OV_PROM_PORT="${PROM_PORT:-}"
OV_FIXTURE_PORT="${FIXTURE_PORT:-}"; OV_INTERVAL="${DEMO_REPLAY_INTERVAL:-}"
OV_PROJECT="${OBS01_PROJECT:-}"; OV_RUN_DIR="${OBS01_RUN_DIR:-}"
OV_AM_PORT="${ALERTMANAGER_PORT:-}"; OV_BB_PORT="${BLACKBOX_PORT:-}"
set -a; . ./.env; set +a
if [ -n "$OV_GRAFANA_PORT" ]; then GRAFANA_PORT="$OV_GRAFANA_PORT"; export GRAFANA_PORT; fi
if [ -n "$OV_PROM_PORT" ]; then PROM_PORT="$OV_PROM_PORT"; export PROM_PORT; fi
if [ -n "$OV_FIXTURE_PORT" ]; then FIXTURE_PORT="$OV_FIXTURE_PORT"; export FIXTURE_PORT; fi
if [ -n "$OV_INTERVAL" ]; then DEMO_REPLAY_INTERVAL="$OV_INTERVAL"; export DEMO_REPLAY_INTERVAL; fi
if [ -n "$OV_PROJECT" ]; then OBS01_PROJECT="$OV_PROJECT"; export OBS01_PROJECT; fi
if [ -n "$OV_AM_PORT" ]; then ALERTMANAGER_PORT="$OV_AM_PORT"; export ALERTMANAGER_PORT; fi
if [ -n "$OV_BB_PORT" ]; then BLACKBOX_PORT="$OV_BB_PORT"; export BLACKBOX_PORT; fi

PROM_PORT="${PROM_PORT:-9090}"
GRAFANA_PORT="${GRAFANA_PORT:-3000}"
FIXTURE_PORT="${FIXTURE_PORT:-9100}"
ALERTMANAGER_PORT="${ALERTMANAGER_PORT:-9093}"
BLACKBOX_PORT="${BLACKBOX_PORT:-9115}"
PROJECT="${OBS01_PROJECT:-obs01-demo}"

# namespaced runtime state
if [ -n "$OV_RUN_DIR" ]; then
  RUN_DIR="$OV_RUN_DIR"
elif [ "$PROJECT" = "obs01-demo" ]; then
  RUN_DIR="$ROOT/fixtures/run"
else
  RUN_DIR="$ROOT/fixtures/run-$PROJECT"
fi
export OBS01_RUN_DIR="$RUN_DIR"
LEGACY_TARGET="$ROOT/config/prometheus/hosts-demo/obs01-fleet.yml"

# 1. port availability (fail early, never fight another service for a port)
for p in "$PROM_PORT" "$GRAFANA_PORT" "$FIXTURE_PORT" "$ALERTMANAGER_PORT" "$BLACKBOX_PORT"; do
  if ss -tln "sport = :$p" 2>/dev/null | grep -q LISTEN; then
    echo "ERROR: port $p is already in use. Change it in .env or via env override." >&2
    exit 1
  fi
done

# 2. generate this project's ISOLATED demo config tree: discovery,
#    rules and the fixture target file live under $RUN_DIR/prometheus-config,
#    mounted read-only by compose.demo.yaml. The core tree is never touched,
#    concurrent projects cannot see each other's targets, and a failed
#    startup leaves nothing for the next run (gen re-creates the tree;
#    demo-down removes the run directory).
# Legacy pre-namespace target file: cleaned only for the project that owns
# the name (it predates per-project naming and is gitignored runtime state).
if [ "$PROJECT" = "obs01-demo" ] && [ -f "$LEGACY_TARGET" ]; then
  rm -f "$LEGACY_TARGET"
  echo "[demo-up] removed legacy pre-namespace target file (hosts-demo/obs01-fleet.yml)"
fi
mkdir -p "$RUN_DIR/textfile"
OBS01_DEMO_CONFIG="$(bash scripts/gen-demo-config.sh "$PROJECT" "$RUN_DIR")"
export OBS01_DEMO_CONFIG

# 3. stop a previous replay of THIS project — with an identity check, and
#    waiting for it to actually die (a bare kill leaves the old
#    writer alive until its foreground sleep returns)
if [ -f "$RUN_DIR/replay.pid" ]; then
  oldpid="$(cat "$RUN_DIR/replay.pid" 2>/dev/null || true)"
  if [ -n "$oldpid" ] && grep -qa demo-replay "/proc/$oldpid/cmdline" 2>/dev/null; then
    kill "$oldpid" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$oldpid" 2>/dev/null || break
      sleep 1
    done
  fi
  if [ "$(cat "$RUN_DIR/replay.pid" 2>/dev/null || true)" = "$oldpid" ]; then
    rm -f "$RUN_DIR/replay.pid"
  fi
fi

# 4. start the stack (demo overlay; isolated project name)
docker compose -f compose.yaml -f compose.demo.yaml -p "$PROJECT" up -d

# 5. readiness polling (host-side; the grafana image ships no HTTP client).
#    Fail loudly: a dead stack must never look like a successful start.
prom_ok=0
echo -n "waiting for Prometheus"
for _ in $(seq 1 60); do
  if curl -sf "http://127.0.0.1:$PROM_PORT/-/healthy" >/dev/null; then prom_ok=1; break; fi
  sleep 2; echo -n "."
done
echo
if [ "$prom_ok" != "1" ]; then
  echo "ERROR: Prometheus never became healthy. Investigate:" >&2
  echo "  docker compose -f compose.yaml -f compose.demo.yaml -p $PROJECT logs prometheus" >&2
  exit 1
fi
echo " ok"
graf_ok=0
echo -n "waiting for Grafana"
for _ in $(seq 1 60); do
  if curl -sf "http://127.0.0.1:$GRAFANA_PORT/api/health" >/dev/null; then graf_ok=1; break; fi
  sleep 2; echo -n "."
done
echo
if [ "$graf_ok" != "1" ]; then
  echo "ERROR: Grafana never became healthy. Investigate:" >&2
  echo "  docker compose -f compose.yaml -f compose.demo.yaml -p $PROJECT logs grafana" >&2
  exit 1
fi
echo " ok"
am_ok=0
echo -n "waiting for Alertmanager"
for _ in $(seq 1 30); do
  if curl -sf "http://127.0.0.1:$ALERTMANAGER_PORT/-/healthy" >/dev/null; then am_ok=1; break; fi
  sleep 2; echo -n "."
done
echo
if [ "$am_ok" != "1" ]; then
  echo "ERROR: Alertmanager never became healthy. Investigate:" >&2
  echo "  docker compose -f compose.yaml -f compose.demo.yaml -p $PROJECT logs alertmanager" >&2
  exit 1
fi
echo " ok"
bb_ok=0
echo -n "waiting for Blackbox Exporter"
for _ in $(seq 1 30); do
  if curl -sf "http://127.0.0.1:$BLACKBOX_PORT/-/healthy" >/dev/null; then bb_ok=1; break; fi
  sleep 2; echo -n "."
done
echo
if [ "$bb_ok" != "1" ]; then
  echo "ERROR: Blackbox Exporter never became healthy. Investigate:" >&2
  echo "  docker compose -f compose.yaml -f compose.demo.yaml -p $PROJECT logs blackbox-exporter" >&2
  exit 1
fi
echo " ok"
# The demo probe target publishes NO host port (container-network only), so
# readiness is checked via the container health status instead of a curl.
pt_ok=0
echo -n "waiting for demo probe target"
for _ in $(seq 1 30); do
  st="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${PROJECT}-probe-target-1" 2>/dev/null || echo missing)"
  if [ "$st" = "healthy" ] || [ "$st" = "running" ]; then pt_ok=1; break; fi
  sleep 2; echo -n "."
done
echo
if [ "$pt_ok" != "1" ]; then
  echo "ERROR: demo probe target never became healthy. Investigate:" >&2
  echo "  docker compose -f compose.yaml -f compose.demo.yaml -p $PROJECT logs probe-target" >&2
  exit 1
fi
echo " ok"

# 6. start the paced fixture replay in the background; verify it is alive
LOOP_FLAG=""
[ "${OBS01_DEMO_LOOP:-0}" = "1" ] && LOOP_FLAG="--loop"
nohup bash scripts/demo-replay.sh $LOOP_FLAG >> "$RUN_DIR/replay.log" 2>&1 &
replay_pid=$!
sleep 1
if ! kill -0 "$replay_pid" 2>/dev/null; then
  echo "ERROR: fixture replay died at start. See $RUN_DIR/replay.log" >&2
  exit 1
fi

cat <<EOF

============================================================
 DEMONSTRATION MODE — all telemetry on these dashboards is
 SYNTHETIC (fixtures/timeline). Nothing real is monitored.
============================================================
 Grafana:    http://127.0.0.1:$GRAFANA_PORT   (login: admin, password in .env)
 Prometheus: http://127.0.0.1:$PROM_PORT
 Demo folder: "Observability Starter (Demo)" — read the DEMO NOTICE dashboard
 Scenario:   ~24 min full lifecycle (NORMAL→DEGRADED→ALERTING→RECOVERING→NORMAL);
             at completion telemetry is RETIRED (series go stale — gaps by
             design, never frozen values). Re-run demo-up.sh for another pass.
 Stop:       scripts/demo-down.sh   (add --volumes to also delete demo data)
============================================================
EOF