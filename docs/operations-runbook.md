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
scripts/check                                  # config/rules/dashboards/fixtures
curl -sf http://127.0.0.1:9090/-/healthy
curl -sf http://127.0.0.1:3000/api/health
```
Dashboard-level: Monitoring Health → targets up, scrape duration p95 well
under the scrape interval, no unexpected `FleetTelemetryMissing`.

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
same change**, then:
```bash
scripts/check        # runs promtool check rules + test rules
docker compose restart prometheus   # lifecycle API intentionally disabled (R1)
```
Verify: Rules page (`http://127.0.0.1:9090/rules`) shows the updated
expressions; fire a deliberate test in an isolated environment if you can
(never against production data).

## Backup

```bash
scripts/backup.sh --project=<name> [--out=<dir>] [--with-grafana]
```
Cold backup is the supported default: the script REFUSES to archive a
running Prometheus (exit 1) unless --allow-hot is passed. Stop it first.
Output: tarball + sha256 sidecar. Scope: see
`docs/backup-restore.md` — what is and is not included.

## Restore

```bash
scripts/restore.sh <new-project-name> <tarball> [demo|real]
```
Refuses to overwrite existing volumes; REQUIRES the .sha256 sidecar by
default (a missing sidecar is an error unless --allow-missing-checksum);
fixes volume ownership for the Prometheus image user; starts the
stack on the restored volume. Verify: the recorded-observations comparison
(`tests/run-backup-restore.sh` automates exactly this).

## Upgrades

1. `scripts/backup.sh` first.
2. Bump the pinned tag(s) in `compose.yaml` (and any promtool image
   references in `scripts/check` / `tests/run-negative.sh`).
3. `docker compose pull && docker compose up -d`.
4. `scripts/check`; then end-to-end verification (deployment doc).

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

## Known limitations (operational)

- Single-node Prometheus: no HA, no remote write (ADR 001).
- No notification delivery configured (ADR 003) — alerts are visible in
  Prometheus/Grafana only.
- Demo replay is host-side (a background loop), not a container — it dies
  with a reboot; restart with `demo-up.sh` or `demo-replay.sh`.
- Grafana image has no HTTP client → no in-container healthcheck;
  readiness is polled host-side (documented in compose.yaml).
- Fixtures are synthetic; anything demo-sourced must never be quoted as a
  measurement (labels, README, and the DEMO NOTICE dashboard all say so).