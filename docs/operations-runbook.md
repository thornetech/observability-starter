# Operations runbook

Day-2 operations for this stack. Each procedure is verified-shaped: the
commands exist in the repo's scripts or are plain Docker/Prometheus API
calls, and each ends with a verification step (never "restart and assume").

## Initial installation

```bash
scripts/setup.sh && scripts/demo-up.sh     # or `docker compose up -d` for real mode
```
Verify: `docs/deployment.md` § "Verifying a deployment".

## Health verification (routine)

```bash
scripts/check                                  # config/rules/tests/alertmanager/blackbox/runbooks/dashboards/fixtures
curl -sf http://127.0.0.1:9090/-/healthy
curl -sf http://127.0.0.1:3000/api/health
curl -sf http://127.0.0.1:9093/-/healthy       # Alertmanager
curl -sf http://127.0.0.1:9115/-/healthy       # Blackbox Exporter
```
Dashboard-level: Monitoring Health → targets up, scrape duration p95 well
under the scrape interval, no unexpected `FleetTelemetryMissing`; Service &
Backup Health → probe results, backup/restore ages, Alertmanager state.
Every firing alert links a 1:1 incident runbook (`docs/alert-runbooks.md`).

## Adding a monitored host

1. Install node_exporter on the host (`additional-hosts.md`).
2. Add a target block with a `host` label to `config/prometheus/hosts/<fleet>.yml`.
3. Apply: `docker compose restart prometheus` (lifecycle API intentionally disabled — unauthenticated `/-/quit` exposure; file_sd targets still auto-refresh within 15 s)
4. Verify: Targets page shows the new target `up`; Host Details dashboard
   lists the new host in the variable; panels show data within ~1 minute.

## Changing retention

Edit `.env` (`PROM_RETENTION_TIME`, `PROM_RETENTION_SIZE`), then
`docker compose up -d prometheus` (recreates with new flags). Verify:
Prometheus startup log lines show the new flags; disk usage trends down
after old blocks are removed (may take a compaction cycle).

## Changing alert thresholds

Edit `config/prometheus/rules/obs01-alerts.yml` **and the unit tests in the
same change** (every rule must keep its `runbook:` annotation — the gate's
`scripts/check-runbooks.py` enforces the 1:1 mapping in both directions), then:
```bash
scripts/check        # promtool check rules + ALL test files + amtool + blackbox + runbook gate
docker compose restart prometheus   # lifecycle API intentionally disabled (R1)
```
Verify: Rules page (`http://127.0.0.1:9090/rules`) shows the updated
expressions; fire a deliberate test in an isolated environment if you can
(never against production data).

## Backup

```bash
scripts/backup.sh --project=<name> [--out=<dir>] [--with-grafana] \
  [--metrics-dir=<node_exporter textfile dir>] [--backup-job=<name>]
```
Cold backup is the supported default: the script REFUSES to archive a
running Prometheus (exit 1) unless --allow-hot is passed. Stop it first.
Output: tarball + sha256 sidecar. With `--metrics-dir`, the run also
emits `obs01_backup_*` telemetry atomically (off by default — backward
compatible). Scope: see `docs/backup-restore.md` — what is and is not
included; telemetry semantics: `docs/configuration.md` § Backup telemetry.

## Restore

```bash
scripts/restore.sh <new-project-name> <tarball> [demo|real] \
  [--metrics-dir=<node_exporter textfile dir>] [--backup-job=<name>]
```
Refuses to overwrite existing volumes; REQUIRES the .sha256 sidecar by
default (a missing sidecar is an error unless --allow-missing-checksum);
fixes volume ownership for the Prometheus image user; starts the
stack on the restored volume. With `--metrics-dir`, a completed restore
stamps the VERIFIED-restore timestamp (this is what clears
`BackupRestoreVerificationStale`). Verify: the recorded-observations
comparison (`tests/run-backup-restore.sh` automates exactly this).

## Upgrades

1. `scripts/backup.sh` first.
2. Bump the pinned tag(s) in `compose.yaml` (and the pinned-image
   references in `scripts/check` / `tests/run-negative.sh` /
   `tests/run-integration.sh` / `scripts/backup.sh` / `scripts/restore.sh`).
   Version policy + rationale: `docs/decisions/006-version-and-release-policy.md`.
3. `docker compose pull && docker compose up -d`.
4. `scripts/check`; then end-to-end verification (deployment doc).
5. After any resource-limit or hardening change, re-run the cold-start
   series (`OBS01_RUN_COLDSTART=1 tests/run-all.sh` or
   `tests/run-coldstart.sh`): it asserts via `docker inspect` that the
   limits are ACTUALLY applied, not just declared.

## Rollback

Revert the tag, `docker compose up -d`, re-run `scripts/check`. If data
was written by a newer TSDB version and refuses to load, restore the
pre-upgrade backup into a fresh project (`restore.sh`) and compare.

## Clean shutdown

```bash
scripts/demo-down.sh          # demo (keeps volumes unless --volumes)
docker compose stop           # real mode; `down` removes containers/networks, keeps volumes
```
Prometheus handles SIGTERM by closing the TSDB cleanly; the next start
replays the WAL. Verify after restart: healthy endpoint + dashboards current.

## Removal of demonstration resources

```bash
scripts/demo-down.sh --volumes
```
Removes the replay process, generated runtime state
(`fixtures/run/`, demo target file), the `obs01-demo` compose resources,
and **only** volumes whose names start with the project prefix (each name
is checked before deletion). Nothing else on the machine is touched.

## Expected resource requirements

See `docs/deployment.md` § Resource requirements. Watch: Prometheus RSS
vs cardinality (head-series stat on the health dashboard), retention
disk cap, and scrape duration growth as hosts are added.

## Alertmanager operations (loopback, null receiver)

The stack's Alertmanager runs the `null` receiver: routing, grouping,
repeat intervals, and inhibition are evaluated LOCALLY; nothing is
delivered externally. Day-2 commands (containerized amtool, pinned image):

```bash
# current alert state as Alertmanager sees it (active / suppressed / inhibited)
docker run --rm --network host --entrypoint /bin/amtool prom/alertmanager:v0.35.1 \
  alert query --alertmanager.url=http://127.0.0.1:9093
# inhibit-only view (proves an inhibition pairing is working)
docker run --rm --network host --entrypoint /bin/amtool prom/alertmanager:v0.35.1 \
  alert query --alertmanager.url=http://127.0.0.1:9093 --inhibited
# routing tree + config validation
docker run --rm --network host --entrypoint /bin/amtool prom/alertmanager:v0.35.1 \
  config routes show --alertmanager.url=http://127.0.0.1:9093
```

Delivery is an operator decision: examples (SMTP/Slack/ntfy) live in
`docs/configuration.md` — commented, never active in repo config. The
safety invariant (single null receiver) is enforced by `scripts/check`.

## Blackbox probing operations

Declare endpoints in `config/prometheus/targets/<set>.yml` (file_sd
auto-refresh ≤15 s; no restart needed). Validate module config after edits:

```bash
docker run --rm -v "$PWD/config/blackbox:/cfg:ro" --entrypoint /bin/blackbox_exporter \
  prom/blackbox-exporter:v0.30.0 --config.file=/cfg/blackbox.yml --config.check
```

Remember the distinction under pressure: `probe_success == 0` means the
ENDPOINT failed (ServiceEndpointDown); `up == 0` on the job means the
EXPORTER is unreachable (CollectorTargetDown). Runbooks:
`docs/alert-runbooks.md`.

## Resource limits & hardening verification

Compose declares `mem_limit`/`cpus` + least privilege per service (table
in `docs/deployment.md`). Verification is behavioral, not textual:
`tests/run-coldstart.sh` inspects the RUNNING containers
(`HostConfig.Memory` / `HostConfig.NanoCpus` / read-only rootfs /
no-new-privileges / cap_drop) every trial. To check by hand:

```bash
docker inspect <project>-prometheus-1 \
  -f '{{.HostConfig.Memory}} {{.HostConfig.NanoCpus}} {{.HostConfig.ReadonlyRootfs}}'
# expected: 1073741824 1000000000 true
```

## Failure-scenario catalog

The six named failure/recovery scenarios (backup divergence, probe outage,
filesystem escalation + inhibition, silent host, memory pressure, capacity
trend) are documented in `docs/failure-scenarios.md` and runnable as one
isolated suite: `tests/run-scenarios.sh` (~20-25 min, own project + port
band, zero-leftover assertion).

## Known limitations (operational)

- Single-node Prometheus: no HA, no remote write (ADR 001).
- Notification delivery is NOT configured (ADR 003 + Amendment): Alertmanager
  runs locally with the `null` receiver — alerts are visible in
  Prometheus/Grafana/Alertmanager only. Delivery examples live in
  `docs/configuration.md` (operator decision, reviewed change).
- Demo replay is host-side (a background loop), not a container — it dies
  with a reboot; restart with `demo-up.sh` or `demo-replay.sh`.
- Grafana image has no HTTP client → no in-container healthcheck;
  readiness is polled host-side (documented in compose.yaml).
- Fixtures are synthetic; anything demo-sourced must never be quoted as a
  measurement (labels, README, and the DEMO NOTICE dashboard all say so).