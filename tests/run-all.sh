#!/usr/bin/env bash
# run-all.sh — orchestrate every test phase and aggregate honest
# classifications (PASSED / FAILED / BLOCKED / SKIPPED — never conflated).
#
# Phases:
#   unit                scripts/check (no stacks started)
#   negative            defect-injection proof (temp copies only)
#   package-regression  release-archive containment (temp copies, no stacks)
#   integration         full data path against the RUNNING demo stack
#   isolation           simultaneous-projects discovery/mode isolation
#   backup-restore      lifecycle against the running stack + disposable project
#   coldstart           OPTIONAL (slow): 10-trial cold-start series.
#                       Enable with OBS01_RUN_COLDSTART=1.
#   alerts-live         OPTIONAL (slow, wall-clock): live scenario observation.
#                       Enable with OBS01_RUN_ALERTS_LIVE=1.
#   scenarios           OPTIONAL (slow, wall-clock ~20-25 min): the named
#                       6-scenario failure/recovery catalog on its own
#                       isolated stack. Enable with OBS01_RUN_SCENARIOS=1.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

declare -A RESULT
run_phase() { # $1 name, $2 script
  echo
  echo "################ phase: $1 ################"
  bash "$2"
  local rc=$?
  if [ "$rc" -eq 0 ]; then RESULT["$1"]=PASSED; else RESULT["$1"]=FAILED; fi
}

run_phase unit tests/run-unit.sh
run_phase negative tests/run-negative.sh
run_phase package-regression tests/run-package-regression.sh
run_phase integration tests/run-integration.sh
run_phase isolation tests/run-isolation.sh
run_phase backup-restore tests/run-backup-restore.sh
if [ "${OBS01_RUN_COLDSTART:-0}" = "1" ]; then
  run_phase coldstart tests/run-coldstart.sh
else
  RESULT[coldstart]=SKIPPED
  echo
  echo "SKIPPED  coldstart (set OBS01_RUN_COLDSTART=1 to run; ~6 min)"
fi
if [ "${OBS01_RUN_ALERTS_LIVE:-0}" = "1" ]; then
  run_phase alerts-live tests/run-alerts-live.sh
else
  RESULT[alerts-live]=SKIPPED
  echo
  echo "SKIPPED  alerts-live (set OBS01_RUN_ALERTS_LIVE=1 to run; ~25 min wall clock)"
fi
if [ "${OBS01_RUN_SCENARIOS:-0}" = "1" ]; then
  run_phase scenarios tests/run-scenarios.sh
else
  RESULT[scenarios]=SKIPPED
  echo
  echo "SKIPPED  scenarios (set OBS01_RUN_SCENARIOS=1 to run; ~20-25 min wall clock)"
fi

echo
echo "============================================"
echo " run-all aggregate:"
for k in unit negative package-regression integration isolation backup-restore coldstart alerts-live scenarios; do
  echo "   $k: ${RESULT[$k]}"
done
echo "============================================"
for v in "${RESULT[@]}"; do
  [ "$v" = "PASSED" ] || { [ "$v" = "SKIPPED" ] && continue; exit 1; }
done
exit 0