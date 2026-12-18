# Changelog

All notable changes to this project are documented here. Dates are UTC.
Format inspired by Keep a Changelog; this project follows semantic-ish
milestone versioning (v1.0.0 = first public release candidate).

## [Unreleased]

### Added
- Core stack: pinned Docker Compose deployment (prom/prometheus:v3.13.7
  LTS, grafana/grafana:13.4.0, prom/alertmanager:v0.35.1,
  prom/blackbox-exporter:v0.30.0, prom/node-exporter:v1.13.1,
  busybox:1.37.0 demo probe target), loopback-only published ports, named
  volumes, healthchecks where image tooling allows.
- Prometheus configuration: self-monitoring job, file_sd-based real-host
  discovery (`node` job), demo fixture fleet job, example host target file.
- Example alert rules (warning/critical splits, sustained `for:` windows,
  no-data guards, inhibition pairing labels, runbook annotations) across
  host health, capacity planning, service probes, and backup telemetry +
  demo-guarded scenario rules + 33 deterministic `promtool test rules`
  unit tests covering transitions and false-positive guards.
- Dashboard-as-code builder (`scripts/build-dashboards.py`) generating
  five core dashboards (Infrastructure Overview, Host Details, Monitoring
  Health, GPU Monitoring-optional, Service & Backup Health) plus a
  demo-only notice dashboard; one design system (palette, units,
  thresholds, missing-data behavior).
- Deterministic synthetic fixture timeline (96 cycles @ 15 s, seeded,
  byte-reproducible), metric schema, and offline validator (108 checks:
  parseability, labels, counter monotonicity, ranges, cross-field rules,
  absence window, disclosure scan, regeneration determinism).
- Demo lifecycle scripts: `setup.sh`, `demo-up.sh`, `demo-replay.sh`,
  `demo-down.sh` (project-namespaced isolation, env-override port
  precedence, positive-identification volume cleanup).
- Backup/restore tooling: `backup.sh` (sha256-verified, scope-honest) and
  `restore.sh` (fresh isolated project, ownership fix, no overwrites).
- Test suites: unit gate (`scripts/check`), integration (full data path,
  panel-expression sweep, absence/recovery semantics, restart
  persistence), negative (14 injected defects + control), backup-restore
  lifecycle, live alert observation, 6-scenario failure/recovery catalog.
- One-command quality gate `scripts/check` with honest PASSED/FAILED
  classification; disclosure audit with committed generic patterns and a
  gitignored owner-blocklist extension point that fails loudly when
  malformed.
- Documentation: architecture, deployment, configuration, dashboards,
  operations runbook, troubleshooting, backup-restore, testing,
  engineering decision records, optional integrations (NVIDIA GPU,
  Docker workloads, additional hosts).

### Changed — external review remediation (2026-12-14)
- Release packaging: positive-inclusion manifest from tracked HEAD files +
  content validation (generated discovery targets, .env, credentials,
  runtime state, backups, private artifacts, placeholders); package
  regression test with injected artifacts. Legacy working-tree demo target
  file removed.
- Restart persistence: integration now records exact historical
  observations (names/labels/timestamps/values) pre-restart and re-queries
  them post-restart on the isolated instance, with a fresh-volume negative
  control; head-series-nonzero is no longer accepted as proof.
- First-start readiness: bounded telemetry-readiness checks replace
  unbounded waits; 10-trial cold-start series runner with per-phase
  timing and cleanup verification.
- Backup/restore: cold-by-default with an explicit consistency model,
  TSDB-marker content validation, strict checksums, pre/post-extraction
  validation, failure cleanup, and negative restore controls; restore
  verifies historical identity and distinguishes restored from fresh
  samples.
- Discovery isolation: demo configuration is generated per project under
  its run directory; the core tree holds only real-mode discovery/rules;
  simultaneous-projects isolation test added.
- Dashboards: expected-vs-reporting hosts (demo inventory; real mode shows
  No data, never a fabricated count), missing-host indication, staleness
  ("seconds since last observation"), exporter-health vs metric-health
  freshness row, per-GPU snapshot table, readable scenario-phase mappings
  and an incident-timeline panel; value mappings moved to the location
  Grafana renders.
- Demo replay: `DEMO_START_CYCLE` offset for deterministic phase
  observation; new fixture gauge `obs01_fixture_expected_hosts`.
- Documentation: README 60-second review + prerequisites + incident case
  study; dashboard-count disambiguation; internal review identifiers
  removed from public docs and comments; screenshots re-rendered against
  the live stack (firing incident, offline window, recovered state).

### Changed — publication preparation (2026-12-14)
- License: MIT shipped (Copyright (c) 2026 Austin Thorne); README license
  section + third-party attribution finalized.
- Docs: CONTRIBUTING.md and SECURITY.md added; README gains an optional
  GPU monitoring section, a backup/restore summary, and an explicit
  AI-assistance disclosure.
- CI: GitHub Actions workflow rewritten — read-only default permissions,
  job timeouts, concurrency cancellation, commit-SHA-pinned actions; fast
  gate (unit + negative + package regression) on push/PR; Docker-backed
  integration + backup/restore job on push/dispatch.
- Disclosure: empty generic pattern arrays and empty local blocklists
  now fail loudly; regression coverage added (N8/N9).
- Restore: checksum record parsing hardened for archive names containing
  spaces; trailing fields, multiple records, and foreign names rejected;
  regression coverage added (spaced-name positive control + two
  negatives).
- Differences from the approved pre-publication baseline (review archive
  sha256 2ea27d38…): exactly the two corrections above plus
  licensing/docs/CI; no behavioral changes to stack, fixtures, or
  dashboards.

### Added — platform convergence (2026-12-17)
- Alertmanager in the core stack (loopback-only, dedicated volume):
  routing, grouping (`alertname`/`host`/`service`), repeat-interval
  anti-flap, and two inhibition rules (collector-down suppression;
  within-`alert_group` critical-inhibits-warning pairing). The shipped
  config's ONLY receiver is the built-in `null` — zero external delivery;
  the single-null-receiver invariant is asserted in `scripts/check`.
  Delivery examples (SMTP/Slack/ntfy) documented commented-only in
  `docs/configuration.md`.
- Blackbox Exporter (http_2xx + tcp_connect modules, bounded timeouts,
  TLS verification on): real-mode file_sd targets with an inert shipped
  example (RFC 5737); demo-mode container-network-only synthetic probe
  target (busybox httpd, NO published host port). Service rules:
  ServiceEndpointDown / ServiceHighLatency / TlsCertificateExpiring{Soon,
  Critical} with the probe-vs-scrape distinction proven in unit tests.
- Backup & verified-restore telemetry: optional atomic `--metrics-dir`
  emission from `backup.sh`/`restore.sh` (`--backup-job` identity),
  five-gauge schema, five rules (BackupJobFailed,
  BackupDestinationUnavailable, BackupStale, BackupRestoreVerificationStale,
  BackupTelemetryMissing) with strict zero-vs-absent semantics; the demo
  timeline carries the divergence story synthetically (anchor-baked
  timestamps + serve-time age rebase in `demo-replay.sh`).
- Capacity planning: HostFilesystemSpaceCritical (>95%) + guarded
  HostFilesystemPredictedExhaustion (predict_linear with >70% usage and
  >=12-sample guards); capacity-projection panels on Infrastructure
  Overview and Host Details.
- New core dashboard: Service & Backup Health (`obs01-svcbackup`) —
  probe availability/latency/TLS runway, backup process-vs-verified-
  recoverability divergence, Alertmanager local mechanics including the
  zero-delivery invariant as a visible stat.
- Incident runbook catalog (`docs/alert-runbooks.md`): one section per
  alert rule (20), linked from every rule's `runbook:` annotation;
  `scripts/check-runbooks.py` enforces the 1:1 mapping in BOTH directions
  (gate + negative control N13).
- Failure-scenario catalog (`docs/failure-scenarios.md`) + harness
  (`tests/run-scenarios.sh`): six named scenarios (backup divergence,
  probe outage, filesystem escalation + live inhibition proof, silent
  host, memory pressure, capacity trend) on an isolated stack with
  unit-proven + live-observed evidence layers and a zero-leftover
  teardown assertion.
- Resource limits + least privilege on EVERY service (mem_limit/cpus,
  no-new-privileges, cap_drop ALL, read-only rootfs where the image
  tolerates it; two honest documented exceptions); cold-start suite now
  verifies via `docker inspect` that the bounds are actually applied.
- ADR 006 (version pins, Prometheus LTS policy, recorded digests,
  upgrade path) + amendments to ADRs 002/003/004/005.
- Unit tests grown to 33 cases across four files (host health, capacity,
  service probes, backup telemetry) incl. the transient-dip negative and
  zero-vs-absent controls; negative suite grown to 14 controls (broken
  Alertmanager YAML, undefined receiver, invalid blackbox module, missing
  runbook, unparseable rule).

### Changed — platform convergence (2026-12-17)
- Image pins: prom/prometheus v3.17.0 → v3.13.7 (supported LTS line,
  support horizon 2027-07-31 per upstream policy at pin time);
  grafana/grafana-oss:13.0.2 (frozen line) → grafana/grafana:13.4.0
  (AGPL-3.0 OSS; license-gated enterprise features not enabled/used/
  configured; analytics + update checks explicitly disabled). All pins
  carry recorded digests (ADR 006).
- Every alert rule gained `alert_group` pairing labels (where tiers
  exist) and a `runbook:` annotation; unit-test expectations updated in
  lockstep (the gate runs both).
- Fixture timeline + schema + manifest: synthetic backup-pipeline story;
  expected live firings grown to seven (backup-verification arc,
  capacity-projection arc — the latter derived by offline simulation of
  the generated curves and confirmed consistent with the SpaceLow
  manifest entry).
- `scripts/check` extended: all 5 rule files + all 4 test files, amtool
  check-config/routes + null-receiver invariant, blackbox config check,
  generated demo config validation, runbook gate.
- `demo-up.sh` waits for Alertmanager/Blackbox/probe-target health and
  fails loudly; `setup.sh` + `.env.example` + CI cover the AM/BB port
  band (incl. restore-side offsets).

### Fixed — platform convergence (2026-12-17)
- `restore.sh` ownership step ran `chown` as the Prometheus image's
  default user (nobody) and failed with EPERM on root-owned extracted
  content — the restored stack's Prometheus could not write its TSDB.
  The chown container now runs `--user 0:0` (verified end-to-end:
  restore → healthy Prometheus → telemetry emission).

### Notes
- License: MIT (shipped; Copyright (c) 2026 Austin Thorne).
- No external notification destinations are configured anywhere by design.