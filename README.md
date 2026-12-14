# observability-starter


[![ci](https://github.com/thornetech/observability-starter/actions/workflows/ci.yml/badge.svg)](https://github.com/thornetech/observability-starter/actions/workflows/ci.yml)

A self-hosted monitoring starter kit you can run, verify, and extend:
**Prometheus + Grafana + node_exporter**, provisioned dashboards and example
alert rules, plus a **deterministic synthetic demo mode** so anyone can
evaluate it without a server, a GPU, or existing infrastructure — and a
documented path to point the same stack and dashboards at **your own
authorized Linux hosts**.

![Infrastructure Overview dashboard](assets/screenshots/02-infrastructure-overview.png)

*Rendered in a real browser against the live demo stack (synthetic data — see
below). Screenshots in `assets/screenshots/` are captured renders, not mockups.*

## 60-second review

- **What it is:** a pinned Prometheus / Grafana / node_exporter stack with
  provisioned dashboards and tested alert rules — runnable as a synthetic
  demo (no hosts needed) or pointed at your own authorized Linux hosts.
- **What it proves:** a one-command quality gate (config, rules + 13
  promtool unit tests, dashboard/fixture validation, disclosure audit,
  links), plus integration / negative / backup-restore / cold-start suites
  and live observation of a full alert lifecycle over synthetic input.
- **Run it:** `scripts/setup.sh && scripts/demo-up.sh` → Grafana on
  `http://127.0.0.1:3000` (login `admin`, password in `.env`).
- **What it is not:** a hosted service, a source of real measurements, or
  a client engagement. Demo data is synthetic and labeled as such
  everywhere.

## What this is / what this is not

| It is | It is not |
|---|---|
| A reproducible reference deployment (pinned images, provisioned config, tested rules) | A hosted service or SaaS |
| An honest demonstration: synthetic data is labeled synthetic everywhere | A source of real measurements |
| A starter: generic templates + documented extension paths | A complete observability platform (no logs/tracing/HA) |
| Portfolio/engineering-evidence work with traceable tests | A client engagement or production system |

No usable default credentials ship. No notification destinations are
configured. Nothing here phones home.

## Key capabilities

- **One-command demo:** `scripts/setup.sh && scripts/demo-up.sh` → Grafana
  with the four core dashboards plus the demo-only notice dashboard (five
  in demo mode) and a synthetic scenario that walks a full incident
  lifecycle (~24 min).
- **Real-monitoring mode:** file_sd host discovery, `host`-label schema,
  optional GPU/Docker/probe integrations documented separately.
- **Dashboard-as-code:** four core + one demo-only dashboards generated
  from one design system (palette, units, thresholds, missing-data rules);
  repo JSON is verified identical to what Grafana serves.
- **Tested alerting:** example warning/critical rules with sustained
  windows, no-data guards, and 13 deterministic `promtool` rule tests —
  plus live observation of a full NORMAL → DEGRADED → ALERTING →
  RECOVERING → NORMAL lifecycle.
- **Missing data is never zero:** gaps, staleness markers, `absent()` rules,
  and liveness gauges; the empty-label-set trap is handled deliberately.
- **One-command quality gate:** `scripts/check` (config, rules+unit tests,
  dashboard/fixture validation, disclosure audit, link check) and separate
  integration / negative / backup-restore suites.
- **Isolation by construction:** namespaced compose projects, 127.0.0.1-only
  ports, no privileged mounts, positive-identification cleanup.

## Architecture

```mermaid
flowchart LR
    subgraph demo["Demo mode (synthetic)"]
        T[fixtures/timeline<br/>96 seeded cycles @15s] -->|atomic replay| FX[fixture-exporter<br/>node_exporter textfile]
    end
    subgraph real["Real mode (your hosts)"]
        H[node_exporter × N<br/>file_sd targets]
    end
    subgraph stack["pinned compose stack"]
        P[Prometheus v3.17.0<br/>scrape + rules]
        G[Grafana OSS 13.0.2<br/>provisioned]
    end
    FX -->|job: fixture-fleet| P
    H -->|job: node| P
    P -->|PromQL| G
```

Full diagram + data-path reasoning: [`docs/architecture.md`](docs/architecture.md).

## Quick start

Prerequisites: Docker Engine with the compose plugin, ~2 GB free RAM, and
loopback ports 3000/9090/9100 free (override via `.env` if taken).

```bash
scripts/setup.sh        # .env with a random admin password (mode 600)
scripts/demo-up.sh      # demo stack on 127.0.0.1:3000 / :9090 (synthetic)
```

Open `http://127.0.0.1:3000` (login `admin`, password in `.env`). The demo
folder **"Observability Starter (Demo)"** contains the DEMO NOTICE
dashboard; the core folder holds the four working dashboards (the fifth —
DEMO NOTICE — is demo-only and is not loaded in real mode).

Real monitoring: `docker compose up -d`, then add hosts per
[`docs/optional-integrations/additional-hosts.md`](docs/optional-integrations/additional-hosts.md).
Deployment, configuration, upgrades, rollback:
[`docs/deployment.md`](docs/deployment.md), [`docs/configuration.md`](docs/configuration.md).

## Demonstration mode (read this first)

All demo telemetry is **synthetic**: fictional hosts (`demo-node-01/02/03`),
fictional GPUs (`demo-gpu-01`, `synthetic-gpu-24g`), pre-generated seeded
fixtures replayed through the *real* node_exporter/Prometheus/Grafana
pipeline. The scenario (~24 min) exercises CPU saturation, memory pressure,
disk growth, a network spike, a host going offline (absence, not zeros), and
recovery — with five alerts firing as **real rule evaluations over
synthetic input**. Never quote demo numbers as measurements.
Details: [`fixtures/README.md`](fixtures/README.md).

## Optional GPU monitoring

GPU telemetry is an **optional module**, not a requirement: the core
stack never needs NVIDIA hardware. In demo mode, fictional synthetic GPUs
(`demo-gpu-01`, model `synthetic-gpu-24g`) demonstrate the panels; in real
mode, install dcgm-exporter (or a compatible source) and the GPU dashboard
populates — without it those panels show *No data*, which is the correct
state. Setup and permission requirements:
[`docs/optional-integrations/gpu-nvidia.md`](docs/optional-integrations/gpu-nvidia.md).

## Example incident (lifecycle, observed live)

**Simulated condition.** demo-node-01 ramps CPU from 55% (cycle 24) toward a
sustained ≥97.5% plateau (cycles 61–80); available memory drops below 10%;
demo-node-02 shows a ~12× network spike with IO-heavy behavior;
demo-node-03 goes offline for cycles 56–71 — its telemetry is *absent*, so
panels gap rather than showing zeros.

**Detection → alert transitions** (real `for:` windows, 15 s wall-clock
pacing): CPU warning pending ~cycle 54, firing ~74, resolving ~87; CPU
critical pending ~68, firing ~76, resolving ~82; low memory pending ~48,
firing ~68, resolving ~78; demo-host telemetry missing
(`DemoHostTelemetryMissing`) pending ~56, firing ~64, resolving ~72
(node-03 resumes at cycle 72); disk space pending ~45,
firing ~85, resolving ~90. These are real Prometheus rule evaluations over
synthetic input; the same transitions are proven deterministically by
`promtool test rules`.

**Dashboard observations.** Infrastructure Overview: the firing-alerts stat
turns amber/red and the "Current issues" table gains rows; node-01's CPU
panel crosses the 85/95% threshold lines; node-03's series gap appears in
every per-host panel. Host Details (node-03): "Reporting?" goes red and
"Seconds since last observation" stops updating — once the series goes
stale it renders *No data* (a series absent from a healthy scrape gets a
stale marker), never a current healthy measurement. Monitoring Health: the
telemetry missing alert fires while the fixture exporter itself stays up —
exporter health is distinct from metric health.

**Recovery and evidence of resolution.** Values normalize during
RECOVERING; each alert resolves after its `for:` window clears; the
telemetry-missing alert resolves when node-03 resumes at cycle 72.
Rendered evidence: `assets/screenshots/` (active incident + recovered
state). Transition logs: `tests/run-alerts-live.sh` output.

| Phase | Cycles | What you see |
|---|---|---|
| NORMAL | 0–23 | green fleet; baseline trends |
| DEGRADED | 24–47 | node-01 CPU ramps 55→92%; disk climbs; GPU demand rises |
| ALERTING | 48–80 | CPU ramps to 98% then holds a ≥97.5% plateau; memory <10%; node-02 traffic spike; node-03 telemetry offline cycles 56–71 (gap, not zeros) |
| RECOVERING | 81–89 | alerts resolve as values normalize (node-03 resumed at cycle 72) |
| NORMAL | 90–95 | steady state; at the final cycle the timeline completes and replay RETIRES the served file — demo series then go stale (timeseries panels gap by design; stat tiles hold their last value via Grafana lastNotNull — read liveness from the freshness panels, not stat tiles); re-run `demo-up.sh` or use `OBS01_DEMO_LOOP=1` |
Transition-by-transition evidence: `tests/run-alerts-live.sh` output and
`tests/run-integration.sh`; deterministic rule proofs: `promtool test rules`.
At scenario end, replay retires the served file on purpose: demo timeseries
gap rather than freezing into misleading flat lines; stat tiles holding a
last value is Grafana display behavior, and the liveness gauges tell you
when a tile is no longer live. See
[troubleshooting](docs/troubleshooting.md) § "Stale observations".

## Testing and validation


| Suite | Proves |
|---|---|
| `scripts/check` | config/rules/13 rule unit tests; dashboard JSON; fixture schema + byte-determinism; disclosure audit; links |
| `tests/run-integration.sh` | targets → ingestion → provisioning → JSON fidelity → 71-query panel sweep → absence/recovery → historical-identity restart persistence (incl. fresh-volume negative control) |
| `tests/run-negative.sh` | nine injected defects are caught by the validators (control included) |
| `tests/run-backup-restore.sh` | hot backup refused by default → cold backup → sha256 → restore into a separate project → historical identity + restored-vs-new gap check → eight invalid-archive negative restores + spaced-filename positive control |
| `tests/run-isolation.sh` | two simultaneous demo projects with distinct seeds never share targets; failed startup leaves no state; stopping one project does not affect another |
| `tests/run-coldstart.sh` | N isolated cold-start trials (default 10) with bounded telemetry readiness, cleanup verification, and per-trial logs |
| `tests/run-package-regression.sh` | release packager excludes generated runtime artifacts by construction (positive-inclusion manifest) |
| `tests/run-alerts-live.sh` | live alert transitions across the full scenario (opt-in) |

Methodology and limitations: [`docs/testing.md`](docs/testing.md).

## Operational considerations

Isolation (namespaced projects, loopback ports, no privileged mounts),
backup/restore scope and consistency model, upgrade/rollback, and the
troubleshooting data-path walk:
[`docs/operations-runbook.md`](docs/operations-runbook.md),
[`docs/backup-restore.md`](docs/backup-restore.md),
[`docs/troubleshooting.md`](docs/troubleshooting.md).

Backup/restore in one breath: stop the project's Prometheus (cold is the
supported default), then `scripts/backup.sh --project=<name>` writes a
sha256-verified tarball; `scripts/restore.sh <target-project> <tarball>`
restores into a **fresh** project and verifies historical observations
against recorded timestamps. Scope, consistency model, and negative
controls: [`docs/backup-restore.md`](docs/backup-restore.md).

## Design decisions

ADR 001 backend selection · 002 synthetic fixture replay · 003 alerting
scope · 004 dashboard design · 005 isolation & ports — in
[`docs/decisions/`](docs/decisions/).

## Known limitations

- Single-node Prometheus (no HA/remote write); no notification delivery;
  demo replay is a host-side loop; Grafana image ships no HTTP client
  (host-side readiness polling); fixtures are bounded (96 cycles);
  visual verification is screenshot review, not pixel automation.
  Full list with context: [`docs/testing.md`](docs/testing.md),
  [`docs/operations-runbook.md`](docs/operations-runbook.md).

## Provenance

Built as an independent portfolio/reference project by the repository
owner. AI-assisted tooling was used for drafting, refactoring, and
analysis under the owner's direction and review; the owner owns all
decisions, verification, and claims, and every quantitative claim traces
to the suites and fixtures in this repository. Not affiliated with, and
not endorsed by, Prometheus, Grafana, NVIDIA, or any vendor. Demo
identities and addresses are fictional (RFC 5737 documentation ranges in
examples).

## License

MIT — see [`LICENSE`](LICENSE). Copyright (c) 2026 Austin Thorne.

Runtime images are dependencies, not redistributed code:
prom/prometheus and prom/node-exporter (Apache-2.0), grafana/grafana-oss
(AGPL-3.0). Using unmodified images does not relicense this repository's
original content. No upstream software is claimed as authorship here.

## Documentation index

[architecture](docs/architecture.md) · [deployment](docs/deployment.md) ·
[configuration](docs/configuration.md) · [dashboards](docs/dashboards.md) ·
[operations runbook](docs/operations-runbook.md) ·
[troubleshooting](docs/troubleshooting.md) ·
[backup & restore](docs/backup-restore.md) ·
[testing](docs/testing.md) ·
[decisions](docs/decisions/) ·
[optional: GPU](docs/optional-integrations/gpu-nvidia.md) ·
[Docker](docs/optional-integrations/docker-workloads.md) ·
[hosts](docs/optional-integrations/additional-hosts.md)