# Changelog

All notable changes to this project are documented here. Dates are UTC.
Format inspired by Keep a Changelog; this project follows semantic-ish
milestone versioning (v1.0.0 = first public release candidate).

## [Unreleased]

### Added
- Core stack: pinned Docker Compose deployment (prom/prometheus:v3.17.0,
  grafana/grafana-oss:13.0.2, prom/node-exporter:v1.13.1), loopback-only
  published ports, named volumes, healthchecks where image tooling allows.
- Prometheus configuration: self-monitoring job, file_sd-based real-host
  discovery (`node` job), demo fixture fleet job, example host target file.
- Example alert rules (warning/critical splits, sustained `for:` windows,
  no-data guards) + demo-guarded scenario rules + 13 deterministic
  `promtool test rules` unit tests covering transitions and false-positive
  guards.
- Dashboard-as-code builder (`scripts/build-dashboards.py`) generating four
  core dashboards (Infrastructure Overview, Host Details, Monitoring Health,
  GPU Monitoring-optional) plus a demo-only notice dashboard; one design
  system (palette, units, thresholds, missing-data behavior).
- Deterministic synthetic fixture timeline (96 cycles @ 15 s, seeded,
  byte-reproducible), metric schema, and offline validator (107 checks:
  parseability, labels, counter monotonicity, ranges, cross-field rules,
  absence window, disclosure scan, regeneration determinism).
- Demo lifecycle scripts: `setup.sh`, `demo-up.sh`, `demo-replay.sh`,
  `demo-down.sh` (project-namespaced isolation, env-override port
  precedence, positive-identification volume cleanup).
- Backup/restore tooling: `backup.sh` (sha256-verified, scope-honest) and
  `restore.sh` (fresh isolated project, ownership fix, no overwrites).
- Test suites: unit gate (`scripts/check`), integration (full data path,
  71-query panel sweep, absence/recovery semantics, restart persistence),
  negative (nine injected defects + control), backup-restore lifecycle,
  live alert observation.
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

### Changed — publication preparation (OBS-03, 2026-12-14)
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
- Differences from the approved OBS-02.2 baseline (archive sha256
  2ea27d38…): exactly the two corrections above plus licensing/docs/CI;
  no behavioral changes to stack, fixtures, or dashboards.

### Notes
- License: MIT (shipped; Copyright (c) 2026 Austin Thorne).
- No external notification destinations are configured anywhere by design.