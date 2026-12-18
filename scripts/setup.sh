#!/usr/bin/env bash
# setup.sh — first-run configuration. Idempotent; safe to re-run.
#   - creates .env from .env.example with a RANDOM Grafana admin password
#     (this repo deliberately ships no usable default credential)
#   - creates runtime directories
#   - reports port availability for the default ports
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [ -f .env ]; then
  echo "[setup] .env already exists — leaving it untouched."
else
  pw="$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24 || true)"
  [ -n "$pw" ] || { echo "[setup] ERROR: could not generate a password" >&2; exit 1; }
  # portable in-place substitution (no sed -i portability assumptions);
  # written under umask 077 so the secret never exists world-readable
  (umask 077; awk -v pw="$pw" '/^GRAFANA_ADMIN_PASSWORD=$/ {print "GRAFANA_ADMIN_PASSWORD=" pw; next} {print}' .env.example > .env)
  chmod 600 .env
  echo "[setup] created .env with a random GRAFANA_ADMIN_PASSWORD (mode 600)."
fi

mkdir -p fixtures/run/textfile config/prometheus/hosts-demo

echo "[setup] port check (default .env values):"
for p in 3000 9090 9100 9093 9115; do
  if ss -tln "sport = :$p" 2>/dev/null | grep -q LISTEN; then
    echo "  port $p: BUSY — change it in .env before starting the stack"
  else
    echo "  port $p: free"
  fi
done

cat <<'EOF'

[setup] done. Next steps:
  Demonstration mode (synthetic telemetry, no requirements beyond Docker):
      scripts/demo-up.sh
  Real monitoring mode:
      docs/deployment.md + docs/optional-integrations/additional-hosts.md
  Quality gate (unit-level validation, no containers started):
      scripts/check
EOF