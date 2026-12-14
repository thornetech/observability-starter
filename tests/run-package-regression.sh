#!/usr/bin/env bash
# run-package-regression.sh — prove the release packager excludes generated
# runtime artifacts by construction .
#
# Builds an isolated clone with the current working tree overlaid and
# committed (throwaway identity, temp repo only), plants disposable runtime
# artifacts of every forbidden class (untracked/ignored), regenerates the
# archive, and asserts artifacts are absent while tracked content is present.
# Then plants a FORBIDDEN path as tracked content and asserts refusal.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d /tmp/obs01-pkgreg.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
PASSED=0; FAILED=0
ok()  { PASSED=$((PASSED+1)); echo "PASSED   $1"; }
bad() { FAILED=$((FAILED+1)); echo "FAILED   $1"; }
GITID="-c user.name=pkg-regression -c user.email=pkg-regression@invalid"

git clone -q "$ROOT" "$TMP/repo" || { bad "clone"; echo; exit 1; }
# overlay the CURRENT working tree (uncommitted new scripts included) and
# commit it in the throwaway repo so the packager sees them at HEAD
(cd "$ROOT" && tar cf - --exclude=.git .) | (cd "$TMP/repo" && tar xf -)
git -C "$TMP/repo" $GITID add -A
git -C "$TMP/repo" $GITID commit -qm "test: working tree overlay"

# --- plant disposable runtime artifacts (all untracked/ignored classes) ---
cd "$TMP/repo"
mkdir -p config/prometheus/hosts-demo fixtures/run/textfile backup \
         __pycache__ config/grafana/provisioning/dashboards
echo '- targets: ["x:9100"]' > config/prometheus/hosts-demo/obs01-fleet.yml
echo '- targets: ["y:9100"]' > config/prometheus/hosts-demo/obs01-demo-fleet.yml
echo 'SECRET=1' > .env
echo 'obs' > fixtures/run/textfile/obs01-fleet.prom
echo 'db' > backup/prometheus-data-x.tar.gz
echo 'c' > __pycache__/x.pyc
: > config/grafana/provisioning/dashboards/obs01-demo.yaml

python3 scripts/make-release-zip.py "$TMP/out.zip" > "$TMP/pkg.log" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && grep -q 'content validation: OK' "$TMP/pkg.log"; then
  ok "packager builds archive with runtime artifacts present on disk"
else
  bad "packager failed on artifact-planted copy: $(tail -2 "$TMP/pkg.log" | tr '\n' ' ')"
fi

if python3 - "$TMP/out.zip" <<'PY'
import sys, zipfile
names = zipfile.ZipFile(sys.argv[1]).namelist()
forbidden = ["obs01-fleet.yml", "obs01-demo-fleet.yml", "fixtures/run/",
             "fixtures/run-", "/backup/", "__pycache__",
             "provisioning/dashboards/obs01-demo.yaml"]
leaks = [n for n in names for k in forbidden if k in n]
leaks += [n for n in names if n.split("/")[-1] == ".env"]
missing = [n for n in ("observability-starter/README.md",
                       "observability-starter/config/demo/README.md",
                       "observability-starter/scripts/check") if n not in names]
if leaks:
    print("LEAKS:", leaks); sys.exit(1)
if missing:
    print("MISSING tracked content:", missing); sys.exit(1)
print("archive clean; tracked content present;", len(names), "members")
PY
then
  ok "planted runtime artifacts excluded; tracked content included"
else
  bad "archive content check failed"
fi

# --- negative control: a FORBIDDEN path as tracked content must be refused ---
git add -f config/prometheus/hosts-demo/obs01-fleet.yml
git $GITID commit -qm "test: forbidden tracked path"
python3 scripts/make-release-zip.py "$TMP/refuse.zip" > "$TMP/refuse.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'REFUSING' "$TMP/refuse.log"; then
  ok "packager refuses forbidden tracked content"
else
  bad "packager did not refuse forbidden tracked content (rc=$rc)"
fi

echo
echo "============================================"
echo " run-package-regression: $PASSED passed, $FAILED failed"
echo "============================================"
[ "$FAILED" -eq 0 ] || exit 1
exit 0