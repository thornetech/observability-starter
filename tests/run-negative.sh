#!/usr/bin/env bash
# run-negative.sh — prove the validators actually CATCH defects.
#
# Each scenario copies the repo to a throwaway dir under /tmp, injects one
# defect, runs the relevant validator, and requires a non-zero exit with the
# expected failure signature. The repo itself is never mutated; every temp
# copy is removed afterwards. Fault injection against anything outside the
# temp copy is forbidden (and none of this touches running containers).
#
# Classification: PASSED (validator caught the injected defect) /
# FAILED (validator missed it — the worst outcome) / BLOCKED (prereq missing).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASSED=0; FAILED=0; BLOCKED=0

ok()  { PASSED=$((PASSED+1));  echo "PASSED   $1"; }
bad() { FAILED=$((FAILED+1));  echo "FAILED   $1"; }

command -v python3 >/dev/null || { echo "BLOCKED: python3 missing"; exit 1; }

WORK="$(mktemp -d /tmp/obs01-negative.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

fresh_copy() { # $1 = scenario name -> echoes dir
  local d="$WORK/$1"
  mkdir -p "$d"
  (cd "$ROOT" && tar cf - --exclude=.git --exclude=.env --exclude=fixtures/run --exclude=backup .) | (cd "$d" && tar xf -)
  echo "$d"
}

expect_fail() { # $1 label, $2 dir, $3 validator cmd, $4 signature regex
  local label="$1" d="$2" cmd="$3" sig="$4" out rc
  out="$(cd "$d" && eval "$cmd" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qE "$sig"; then
    ok "$label (validator exited $rc, signature matched)"
  elif [ "$rc" -eq 0 ]; then
    bad "$label — VALIDATOR MISSED THE DEFECT (exit 0)"
  else
    bad "$label — exited $rc but signature '$sig' not found; output tail: $(printf '%s' "$out" | tail -2)"
  fi
}

echo "== control: fresh copy passes the dashboards validator =="
CTL="$(fresh_copy control)"
if (cd "$CTL" && python3 scripts/validate-dashboards.py >/dev/null 2>&1); then
  ok "control copy validates clean"
else
  blk "control copy failed validation — negative-test environment broken"
fi

echo "== N1: dashboard datasource uid broken =="
D1="$(fresh_copy n1)"
python3 - "$D1" <<'PY'
import json, sys
p = f"{sys.argv[1]}/dashboards/core/host-details.json"
d = json.load(open(p))
# first panel that actually has targets (panels[0] is a row)
panel = next(pn for pn in d["panels"] if pn.get("targets"))
panel["targets"][0]["datasource"]["uid"] = "wrong-ds-uid"
json.dump(d, open(p, "w"), indent=2)
PY
expect_fail "N1 wrong datasource uid detected" "$D1" "python3 scripts/validate-dashboards.py" "datasource uid"

echo "== N2: alert rule syntax broken =="
D2="$(fresh_copy n2)"
printf '\n  - name: broken-group\n    rules:\n      - record: bad:rule\n        expr: "1 +"\n' >> "$D2/config/prometheus/rules/obs01-alerts.yml"
expect_fail "N2 invalid rule expression detected" "$D2" \
  "docker run --rm -v \"\$PWD/config/prometheus:/etc/prometheus:ro\" -w /etc/prometheus --entrypoint /bin/promtool prom/prometheus:v3.13.7 check rules /etc/prometheus/rules/obs01-alerts.yml" "error"

echo "== N3: fixture counter non-monotonic =="
D3="$(fresh_copy n3)"
python3 - "$D3" <<'PY'
import sys
# tamper: make one counter DECREASE vs the previous cycle (value * 0.001).
# rpartition on the last space avoids touching digits inside label values.
p = f"{sys.argv[1]}/fixtures/timeline/cycle-010/obs01-fleet.prom"
lines = open(p).read().splitlines()
done = False
for i, l in enumerate(lines):
    if l.startswith('node_disk_read_bytes_total{host="demo-node-01"'):
        prefix, _, val = l.rpartition(" ")
        lines[i] = f"{prefix} {float(val) * 0.001:.4f}"
        done = True
        break
assert done, "tamper target line not found"
open(p, "w").write("\n".join(lines) + "\n")
PY
expect_fail "N3 monotonicity violation detected" "$D3" "python3 scripts/validate-fixtures.py" "monotonic"

echo "== N4: private identifier injected into docs =="
D4="$(fresh_copy n4)"
# Payload assembled from fragments so THIS test file does not itself trip the
# disclosure audit (standard convention for scanner test fixtures).
frag_home="/ho""me"
printf 'scratch\n\nSee notes at %s/someone/private-host for details.\n' "$frag_home" > "$D4/README-TEST.md"
expect_fail "N4 private identifier detected" "$D4" "python3 scripts/disclosure-audit.py" "FAIL disclosure audit"

echo "== N5: compose port syntax broken =="
D5="$(fresh_copy n5)"
python3 - "$D5" <<'PY'
import sys
p = f"{sys.argv[1]}/compose.yaml"
s = open(p).read().replace('"127.0.0.1:${PROM_PORT:-9090}:9090"', '"127.0.0.1:not-a-port":9090')
open(p, "w").write(s)
PY
expect_fail "N5 invalid compose port detected" "$D5" \
  "GRAFANA_ADMIN_PASSWORD=validation-only docker compose -f compose.yaml config -q" "yaml|invalid|error|port"

echo "== N6: malformed local disclosure blocklist fails loudly =="
D6="$(fresh_copy n6)"
printf '{ this is not json' > "$D6/scripts/disclosure-audit.local.json"
expect_fail "N6 malformed local blocklist fails loudly" "$D6" "python3 scripts/disclosure-audit.py" "malformed local blocklist"
echo "== N7: private identifier inside fixtures/ tree (proves M2 fix) =="
D7="$(fresh_copy n7)"
python3 - "$D7" <<'PY'
import json, sys
p = f"{sys.argv[1]}/fixtures/schema.json"
d = json.load(open(p))
d["$comment"] = d["$comment"] + " touch " + "/ho" + "me/someone/private for details."
json.dump(d, open(p, "w"), indent=2)
PY
expect_fail "N7 fixtures-tree injection detected" "$D7" "python3 scripts/disclosure-audit.py" "FAIL disclosure audit"

echo "== N8: empty generic patterns array must fail loudly =="
D8="$(fresh_copy n8)"
python3 - "$D8" <<'PY'
import json, sys
p = f"{sys.argv[1]}/scripts/disclosure-patterns.json"
d = json.load(open(p))
d["patterns"] = []
json.dump(d, open(p, "w"), indent=2)
PY
expect_fail "N8 empty generic patterns rejected" "$D8" "python3 scripts/disclosure-audit.py" "generic patterns array is EMPTY"

echo "== N9: empty local blocklist must fail loudly =="
D9="$(fresh_copy n9)"
printf '{"patterns": []}\n' > "$D9/scripts/disclosure-audit.local.json"
expect_fail "N9 empty local blocklist rejected" "$D9" "python3 scripts/disclosure-audit.py" "is EMPTY"

echo "== N10: Alertmanager config YAML broken =="
D10="$(fresh_copy n10)"
python3 - "$D10" <<'PY'
import sys
p = f"{sys.argv[1]}/config/alertmanager/alertmanager.yml"
s = open(p).read()
assert "global:\n" in s, "tamper anchor not found"
open(p, "w").write(s.replace("global:\n", "global: [\n", 1))
PY
expect_fail "N10 malformed Alertmanager YAML detected" "$D10" \
  "docker run --rm -v \"\$PWD/config/alertmanager:/cfg:ro\" --entrypoint /bin/amtool prom/alertmanager:v0.35.1 check-config /cfg/alertmanager.yml" "yaml|failed to validate"

echo "== N11: route references an undefined receiver =="
D11="$(fresh_copy n11)"
python3 - "$D11" <<'PY'
import sys
p = f"{sys.argv[1]}/config/alertmanager/alertmanager.yml"
s = open(p).read()
old = 'receiver: "null"\n  # Grouping'
assert old in s, "tamper anchor not found"
open(p, "w").write(s.replace(old, 'receiver: "ghost"\n  # Grouping', 1))
PY
expect_fail "N11 undefined receiver rejected by amtool check-config" "$D11" \
  "docker run --rm -v \"\$PWD/config/alertmanager:/cfg:ro\" --entrypoint /bin/amtool prom/alertmanager:v0.35.1 check-config /cfg/alertmanager.yml" "undefined receiver"

echo "== N12: Blackbox config module broken =="
D12="$(fresh_copy n12)"
python3 - "$D12" <<'PY'
import sys
p = f"{sys.argv[1]}/config/blackbox/blackbox.yml"
s = open(p).read()
assert "prober: http\n" in s, "tamper anchor not found"
open(p, "w").write(s.replace("prober: http\n", "prober: smtp\n", 1))
PY
expect_fail "N12 invalid blackbox prober detected" "$D12" \
  "docker run --rm -v \"\$PWD/config/blackbox:/cfg:ro\" --entrypoint /bin/blackbox_exporter prom/blackbox-exporter:v0.30.0 --config.file=/cfg/blackbox.yml --config.check" "not valid|Error loading config"

echo "== N13: alert rule shipped without a runbook entry =="
D13="$(fresh_copy n13)"
printf '\n  - name: neg-runbook-group\n    rules:\n      - alert: NegNoRunbook\n        expr: up == 0\n        for: 1m\n        labels:\n          severity: critical\n        annotations:\n          summary: s\n          description: d\n' >> "$D13/config/prometheus/rules/obs01-alerts.yml"
expect_fail "N13 missing runbook entry rejected by gate" "$D13" "python3 scripts/check-runbooks.py" "missing="

echo "== N14: rule regression — unparseable expression (unknown function) =="
D14="$(fresh_copy n14)"
printf '\n  - name: neg-func-group\n    rules:\n      - alert: NegFunc\n        expr: nosuchfunc(node_load1) > 1\n' >> "$D14/config/prometheus/rules/obs01-alerts.yml"
expect_fail "N14 unknown-function rule rejected by promtool" "$D14" \
  "docker run --rm -v \"\$PWD/config/prometheus:/etc/prometheus:ro\" -w /etc/prometheus --entrypoint /bin/promtool prom/prometheus:v3.13.7 check rules /etc/prometheus/rules/obs01-alerts.yml" "unknown function|parse error"

echo "== N15: drifted showcase file must be caught by the determinism gate =="
D15="$(fresh_copy n15)"
printf '\n<!-- drifted by negative control -->\n' >> "$D15/showcase/index.html"
expect_fail "N15 drifted showcase rejected by build-showcase --check" "$D15" \
  "python3 scripts/build-showcase.py --check" "drift"

echo
echo "============================================"
echo " run-negative: $PASSED passed, $FAILED failed, $BLOCKED blocked"
echo "============================================"
[ "$FAILED" -eq 0 ] && [ "$BLOCKED" -eq 0 ] || exit 1
exit 0
