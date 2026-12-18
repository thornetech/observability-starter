# Backup and restoration

## What a backup includes — and what it deliberately does not

| Data | Backed up by `scripts/backup.sh`? | Source of truth |
|---|---|---|
| Persistent metrics (Prometheus TSDB) | **Yes** — `prometheus-data` volume tarball + sha256 | the backup |
| Grafana app state (users, prefs, UI state) | Optional `--with-grafana` (`grafana-data` volume) | the backup |
| Dashboards | No | repo (`dashboards/`) — provisioned, versioned |
| Provisioned config (datasource, providers) | No | repo (`config/grafana/provisioning/`) |
| Prometheus config & rules | No | repo (`config/prometheus/`) |
| Credentials (`.env`) | **Never** | your secret handling, outside this repo |
| Synthetic fixtures | No | repo — regenerable, byte-deterministic |
| Runtime replay state | No | disposable (`fixtures/run/`) |

Rationale: config and dashboards are code — git is their backup. The
backup tool covers only state that exists nowhere else.

## Consistency model

**Cold backup is the supported default.** A sequential file copy of a
*running* Prometheus volume is not a point-in-time snapshot. `backup.sh`
REFUSES to archive a running project (exit 1, with instructions) unless
`--allow-hot` is passed explicitly; `--allow-hot` archives are labeled
best-effort / crash-consistent. The supported procedure:

```bash
docker compose -p <project> stop prometheus
scripts/backup.sh --project=<name> [--out=<dir>] [--with-grafana] \
  [--metrics-dir=<node_exporter textfile dir>] [--backup-job=<name>]
docker compose -p <project> start prometheus
```

Every archive carries a sha256 sidecar and is content-validated before
acceptance: a tarball without Prometheus TSDB markers (`lock`, `wal/`,
`chunks_head/`, `db/`) is rejected and deleted.

`tests/run-backup-restore.sh` uses the cold procedure end-to-end and
asserts that a hot archive is refused by default.

## Restore procedure

```bash
scripts/restore.sh <target-project> <tarball> [demo|real] \
  [--metrics-dir=<node_exporter textfile dir>] [--backup-job=<name>]
```

What it does, in order:
1. Refuses target project names not prefixed `obs01-` or `obs04-` and
   refuses to overwrite an existing volume (no in-place restores).
2. Verifies the tarball sha256 — the sidecar is REQUIRED by default (a
   missing sidecar is an error unless `--allow-missing-checksum` is
   passed). The record must be well-formed and reference the EXACT
   archive being restored (recorded name == archive basename; recomputed
   hash of that file == recorded hash); a record naming another archive,
   or a malformed record, aborts before any volume is created.
3. Pre-extraction integrity check (`tar -tzf`): truncated or corrupt
   archives abort before any volume is created.
4. Creates `<target>_prometheus-data` and extracts into it; after
   extraction the TSDB-marker validation runs again — a failed validation
   deletes the target volume (no leftovers on any failure path).
5. Fixes ownership for the Prometheus image user (queries the uid from the
   image; does not hardcode a guess).
6. Starts the stack (demo overlay or core-only) on the restored volume.
   Demo mode generates its own isolated config tree under the target's
   run directory; it never shares discovery with the source project.
7. With `--metrics-dir`: stamps the VERIFIED-restore timestamp (see
   § Verified-restore telemetry). A failed or aborted restore NEVER
   reaches this step — the timestamp only advances on a completed
   restore, which is the whole point of the metric.

Verification (what "restored" means, concretely):
- The automated test records exact historical observations (metric names,
  complete label sets, timestamps, values) BEFORE the backup, then
  re-queries those ORIGINAL timestamps on the restored instance and
  requires exact matches; it also proves the gap window between snapshot
  and restore-start is served by RESTORED samples (never fresh scraping),
  and a fresh disposable volume must fail the same check (negative
  control).
- Aggregate comparisons (host count, memory-total sum) adjust phase-aware
  for the scenario's offline window; series count must be > 0.

## What was actually tested (claims are bounded by evidence)

`tests/run-backup-restore.sh` performs the full lifecycle against the
running isolated demo stack and a separate disposable project:
record observations (incl. exact historical timestamps) → hot backup
refusal control → cold backup → sha256 verify → restart source →
restore into `obs01-br` on non-conflicting ports (restore stack carries
its own Alertmanager/Blackbox port offsets) → ownership fix →
**verified-restore telemetry emission check** → historical-identity +
restored-vs-new gap verification → restored Grafana
serves provisioned dashboards → eight invalid-archive negative restores
(missing checksum, mismatched checksum, truncated archive, invalid
contents, checksum record referencing another archive, malformed record,
trailing fields, duplicate records — each rejected with no leftover
volume) plus a spaced-filename positive control → namespaced teardown.
Latest results live in the private assessment records; the repo itself
claims only what the suite verifies.

**Not tested / not claimed:** restore onto a different Prometheus major
version; cross-architecture restores; encrypted off-site storage
(the tarball is not encrypted — treat it as sensitive host telemetry and
store it accordingly); point-in-time recovery within the TSDB (block-level
tar only).

## Verified-restore telemetry (optional `--metrics-dir`)

Both scripts can emit `obs01_backup_*` textfile metrics atomically
(temp file + `mv` in the target directory) when `--metrics-dir` points at
the node_exporter textfile collector directory (e.g.
`/var/lib/node_exporter/textfile_collector`). OFF by default — running
the scripts without the flag behaves exactly as before (backward
compatible).

Schema (label: `backup_job`; `--backup-job=NAME`, default
`prometheus-data`, pattern `[A-Za-z0-9_-]+` — pass the SAME name to both
scripts):

| Metric | Emitted by | Semantics |
|---|---|---|
| `obs01_backup_job_expected` | backup.sh (every run) | 1 = the job is DECLARED in the registry |
| `obs01_backup_last_exit_code` | backup.sh (every run, success or failure) | 0 = clean exit; non-zero = the last run's process failed |
| `obs01_backup_last_success_timestamp_seconds` | backup.sh | advances ONLY on exit 0; a failed run keeps the previous value — or stays ABSENT (success is never fabricated) |
| `obs01_backup_last_verified_restore_timestamp_seconds` | restore.sh (completed restore only) | when a restore of this job's data was last PROVEN by an actual test |
| `obs01_backup_destination_available` | backup.sh | 1 = destination writable at run time (honest probe), 0 = not |

The four facts are deliberately separate, and the alert rules consume them
that way (`config/prometheus/rules/obs01-backup-alerts.yml`):
`BackupJobFailed` (exit != 0), `BackupDestinationUnavailable` (gauge 0),
`BackupStale` (success > 36h old — daily-or-better cadence assumed; raise
the horizon for weekly installs), `BackupRestoreVerificationStale`
(verified restore > 7d old — FIRES EVEN WHEN THE PROCESS IS HEALTHY:
execution success is not verified recoverability), and
`BackupTelemetryMissing` (declared job, no success in 36h).

Zero-vs-absent discipline throughout: an installation that never ran the
scripts with `--metrics-dir` emits NOTHING and every backup rule stays
inert — absence is never treated as failure, and the `BackupStale`/
`BackupTelemetryMissing` horizons assume the declared registry exists.
The demo timeline tells the divergence story synthetically
(`fixtures/README.md` § Backup-pipeline story); scenario S1 in
`docs/failure-scenarios.md` proves it live with a real restore.

## Teardown after a restore test

```bash
docker compose -f compose.yaml -p obs01-br down
docker volume rm obs01-br_prometheus-data obs01-br_grafana-data obs01-br_alertmanager-data
```
(Names are project-prefixed by construction; `demo-down.sh` applies the
same positive-identification guard to demo volumes.)