# Failure & recovery scenario catalog

Six named scenarios covering the failure modes this starter's alerting is
designed to catch. Each scenario has TWO evidence layers, never conflated:

- **UNIT-PROVEN** — deterministic `promtool`/`amtool`/blackbox-config proofs
  of the transition logic (no wall-clock waiting, no containers beyond
  ephemeral validators). These run inside `tests/run-scenarios.sh` phase 1
  and in `scripts/check`.
- **LIVE-OBSERVED** — the same transitions observed on a real isolated
  stack (Prometheus + Alertmanager + Blackbox Exporter + Grafana + the
  backup/restore lifecycle) by `tests/run-scenarios.sh` phase 2.

A scenario counts as verified only when both layers pass. Nothing is ever
counted as passed because it was unavailable or skipped; blocked runs are
reported as BLOCKED with the reason.

Run the catalog:

```bash
tests/run-scenarios.sh            # ~20-25 min wall clock, own isolated stack
OBS01_RUN_SCENARIOS=1 tests/run-all.sh   # as an opt-in run-all phase
```

Isolation defaults: project `obs04-verify`, loopback band grafana=13000,
prometheus=19090, alertmanager=19093, fixture=19100, blackbox=19115,
probe target container-network-only. Every published port binds 127.0.0.1.
Teardown asserts ZERO leftover containers/volumes/networks for the project
prefix (including the scenario's restore-side projects). The synthetic
replay starts at cycle 44 (`OBS01_SCN_START_CYCLE` overrides) so the S4/S5
natural windows arrive early; counters are cumulative across cycles, so
mid-timeline starts are rate-consistent (two scrapes re-establish windows).

## Catalog at a glance

| # | Scenario | Injected failure | Alert(s) that must fire | Resolution proof |
|---|---|---|---|---|
| S1 | Backup exit-0 with stale verified restore | seeded stale restore-verification telemetry | `BackupRestoreVerificationStale` | real `restore.sh --metrics-dir` stamps the timestamp → resolves |
| S2 | Monitored service outage & recovery | `probe-target` container stopped | `ServiceEndpointDown` (NOT `CollectorTargetDown`) | container restarted → `probe_success` back to 1 → resolves |
| S3 | Filesystem warning → critical escalation | scn-fs seeded 92% → 96% | `HostFilesystemSpaceLow`, then `HostFilesystemSpaceCritical` | Alertmanager API shows the warning INHIBITED by the critical; cleanup → both resolve |
| S4 | Silent host telemetry, exporter healthy | fixture timeline's node-03 offline window (cycles 56–71) | `DemoHostTelemetryMissing` | telemetry resumes → resolves (absence, never zeros) |
| S5 | Sustained memory pressure | fixture timeline's <10% window (cycles 48–77) | `HostLowMemoryAvailable` | memory normalizes → resolves; transient dips unit-proven inert |
| S6 | Predictable capacity growth trend | scn-cap drain seeder (−256 MiB/15 s above 70% usage) | `HostFilesystemPredictedExhaustion` | drain stopped + disk flattened → projection clears → resolves |

## S1 — Backup exit-0 but verified restore stale

- **Symptom in the field**: dashboards show backups succeeding every night;
  nobody has restore-tested in months. A real incident then reveals the
  archives are unrestorable. The monitoring lied by omission: every
  process-level signal was green.
- **Why it matters**: execution success is NOT verified recoverability. An
  untested backup is a hypothesis. This scenario proves the stack separates
  the four backup facts (exit status, last success, last VERIFIED restore,
  destination availability) and alerts on the divergence.
- **Injected failure (live)**: a real `scripts/backup.sh --metrics-dir` run
  against a synthetic TSDB-marker volume declares job `scn-backup` healthy
  (exit 0, fresh success timestamp, destination available), plus seeded
  telemetry putting the last VERIFIED restore test 8 days old.
- **Expected monitoring evidence**: `BackupRestoreVerificationStale` goes
  pending within one scrape cycle (age is already past the 7d threshold)
  and fires after its 10m `for:` window. While it fires, the process side
  is provably healthy: `obs01_backup_last_exit_code == 0`, success age
  minutes, destination available == 1.
- **Diagnostic check** (harness records it): the divergence query set —
  exit code, success age, restore-verification age, destination gauge for
  the job.
- **Recovery (real lifecycle)**: `scripts/restore.sh <archive> real
  --metrics-dir=<scn textfile dir> --backup-job=scn-backup` runs the full
  restore pipeline (checksum gate, content validation, ownership fix, stack
  start on restore ports) and stamps a fresh verified-restore timestamp.
- **Verified resolution**: the alert resolves within ~1 scrape + evaluation
  cycle after the stamp lands. The restore-side stack is torn down
  namespaced; zero leftovers asserted.
- **Unit proofs**: `config/prometheus/tests/obs01-backup-alerts.test.yml`
  case 1 (exit-0 + fresh success + stale restore fires; all four siblings
  inert), cases 2–6 (signal independence, zero-vs-absent, destination
  recovery transition).

## S2 — Monitored service outage & recovery

- **Symptom in the field**: a declared service endpoint stops answering.
  Operators need to know instantly whether the SERVICE is down or the
  MONITORING PATH is down — the two look identical on naive dashboards.
- **Why it matters**: conflating the two sends responders to the wrong
  machine. The starter keeps the distinction first-class: `probe_success`
  (endpoint failed its probe) vs `up` (scrape target unreachable).
- **Injected failure (live)**: the demo probe-target container is stopped
  mid-run (`docker compose -p <project> stop probe-target`). The Blackbox
  Exporter itself stays up and keeps being scraped.
- **Expected monitoring evidence**: `probe_success{instance=<probe URL>}`
  drops to 0; `ServiceEndpointDown` fires after its 2m `for:` window.
  CRITICALLY, `up{job="blackbox-http"}` stays 1 and `CollectorTargetDown`
  does NOT fire for the probe instance — the harness records both
  distinctions as evidence.
- **Recovery**: the container is started again; the next probe succeeds.
- **Verified resolution**: `probe_success` back to 1, alert resolves within
  ~1 scrape cycle.
- **Unit proofs**: `config/prometheus/tests/obs01-service-alerts.test.yml`
  cases 1–2 (each failure mode fires ONLY its own rule; the other stays
  inert), case 3 (healthy probe never alerts).

## S3 — Filesystem warning → critical escalation & Alertmanager inhibition

- **Symptom in the field**: a filesystem crosses 90%, then keeps climbing
  past 95% while the operator is still acting on the warning.
- **Why it matters**: one incident should not produce two notification
  streams, and the escalation must be visible: the critical tier inhibits
  the warning tier FOR THE SAME ENTITY (host/mountpoint/instance) via
  Alertmanager inhibition rules — noise reduction without losing signal.
- **Injected failure (live)**: scenario host `scn-fs` seeded at 92% usage
  (warning tier only). After the warning fires, re-seeded to 96% (past the
  95% critical tier).
- **Expected monitoring evidence**: `HostFilesystemSpaceLow` fires after
  10m; while only the warning is active, the Alertmanager API shows it
  NOT inhibited. After `HostFilesystemSpaceCritical` fires (5m `for:`),
  `GET /api/v2/alerts` on the loopback Alertmanager port shows the warning
  for the same host/mountpoint inhibited by the critical (state/inhibitedBy
  as the API exposes; the harness records the raw evidence).
- **Diagnostic check**: the inhibition proof itself (API response), plus
  the pairing labels (`alert_group: filesystem`) that make the inhibit rule
  match.
- **Recovery**: re-seed to 60% (cleanup).
- **Verified resolution**: both tiers resolve; un-inhibition is implicit
  (nothing left to inhibit).
- **Unit proofs**: `config/prometheus/tests/obs01-capacity-alerts.test.yml`
  cases 1–2 (92% warns only; 96% trips both tiers; pairing labels pinned);
  `scripts/check` runs `amtool check-config` + `config routes` + the
  single-null-receiver safety invariant. Live inhibition mechanics are
  proven here (unit tests cannot exercise Alertmanager).

## S4 — Silent host telemetry while previous readings looked healthy

- **Symptom in the field**: a host stops reporting mid-incident. Its last
  known values looked fine; the panels now show… what?
- **Why it matters**: the honest answer is GAPS, never zeros. A frozen or
  zero-filled view would hide the outage. The demo fixture timeline
  includes a designed offline window (demo-node-03, cycles 56–71) whose
  counters keep advancing internally, so recovery shows no rate() artifact.
- **Injected failure (live)**: none needed — the natural fixture window.
  The fixture exporter itself stays UP throughout (`up == 1`), so the
  absence is host-level, not collector-level.
- **Expected monitoring evidence**: `DemoHostTelemetryMissing` fires after
  its 2m `for:` window while `up{job="fixture-fleet"} == 1` and the
  node-03 series count is 0 (absent). Guards proven: with the collector
  down, the DEMO collector rule fires instead; after timeline retirement
  the rule stays inert (`obs01_demo_timeline_complete` conjunct).
- **Recovery**: node-03 telemetry resumes at cycle 72.
- **Verified resolution**: the alert resolves on resume; the harness
  records the exporter-up + series-absent evidence pair.
- **Unit proofs**: `config/prometheus/tests/obs01-alerts.test.yml` cases
  9–11 (absence fires; collector-down and retirement guards hold).

## S5 — Sustained memory pressure

- **Symptom in the field**: available memory on a host drops below 10% and
  STAYS there — OOM-killer territory for an SMB workload.
- **Why it matters**: the alert must fire on SUSTAINED pressure (5m
  window) and must NOT fire on transient dips (a single spiky allocation
  is not an incident). Both halves are proven.
- **Injected failure (live)**: none needed — the natural fixture window
  (demo-node-01 available memory <10% across cycles 48–77).
- **Expected monitoring evidence**: `HostLowMemoryAvailable{host=
  "demo-node-01"}` fires after its 5m `for:` window; the harness records
  the live memory fraction as the diagnostic.
- **Recovery**: memory normalizes at the window's end (cycle 78+).
- **Verified resolution**: the alert resolves on normalization.
- **Unit proofs**: `obs01-alerts.test.yml` case 4 (sustained <10% fires)
  and case 13 (a TRANSIENT single-sample dip at 10.5%→7%→10.5% never
  fires — the 5m persistence window never completes).

## S6 — Predictable capacity growth trend

- **Symptom in the field**: a filesystem is 75% full and filling at a
  steady rate. Nothing is on fire; the question is "when WILL it be?"
- **Why it matters**: level rules (90/95%) tell you about today; the
  trend rule tells you about next week. Acting on the projection is cheap
  (rotate, archive, grow); acting at 95% is an incident.
- **Injected failure (live)**: scenario host `scn-cap` seeded at 75%
  usage with a background seeder draining 256 MiB per 15 s sample (a
  perfectly linear drain — the friendliest case for `predict_linear`).
- **Expected monitoring evidence**: the guarded projection fires only
  after ALL guards hold: >70% current usage, ≥12 samples in the 6h window
  (~3 minutes at 15s pacing), negative 7-day projection, sustained 10m.
  The harness records the diagnostic triple: projected bytes at +7d,
  slope (B/s), and runway in days.
- **Recovery (mitigation)**: the seeder is stopped and the mount is
  flattened to 25% usage — the growth trend is cleared, exactly like a
  real cleanup/resize.
- **Verified resolution**: the projection condition goes false (usage
  guard) and the alert resolves.
- **Unit proofs**: `obs01-capacity-alerts.test.yml` case 3 (fires only
  after the 12-sample floor AND the 10m sustain — the eval at 10m is
  inert with 11 samples), case 4 (inert below 70% usage despite a
  negative projection), case 5 (inert on a flat disk above 70%).

## Teardown & leftover discipline

Every live run ends with namespaced teardown: the scenario stack
(`demo-down.sh --volumes` for the project), the S1 restore-side stack and
its volumes, and the synthetic backup-source volume. The suite then
asserts ZERO leftover containers/volumes/networks matching the project
prefix and reports the evidence log path. A FAIL on any scenario, the
teardown assertion, or a preflight block exits non-zero; the aggregate in
`run-all.sh` distinguishes PASSED / FAILED / BLOCKED / SKIPPED honestly.

## Related reading

- Runbooks per alert: `docs/alert-runbooks.md` (1:1 with every rule)
- Backup/restore lifecycle & telemetry schema: `docs/backup-restore.md`
- Alertmanager design + safety invariant: `docs/decisions/003-alerting-scope.md`
- Deterministic unit layer: `docs/testing.md`, `config/prometheus/tests/`
- Fixtures & the synthetic timeline: `fixtures/README.md`
