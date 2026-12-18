# observability-starter

[![ci](https://github.com/thornetech/observability-starter/actions/workflows/ci.yml/badge.svg)](https://github.com/thornetech/observability-starter/actions/workflows/ci.yml)

A self-hosted monitoring starter kit you can run, verify, and extend:
**Prometheus + Grafana + Alertmanager + Blackbox Exporter + node_exporter**,
provisioned dashboards, example alert rules (each linked 1:1 to an incident
runbook), optional backup/restore telemetry, a named failure-scenario
catalog, plus a **deterministic synthetic demo mode** so anyone can
evaluate it without a server, a GPU, or existing infrastructure — and a
documented path to point the same stack and dashboards at **your own
authorized Linux hosts**.

**See it work in 30 seconds, no Docker:** the interactive scenario showcase at
<https://thornetech.github.io/observability-starter/> — or offline from a
clone at `showcase/index.html` (single self-contained file; zero external
runtime requests; all data synthetic and generated deterministically from
`fixtures/timeline/`).

![Infrastructure Overview dashboard](assets/screenshots/02-infrastructure-overview.png)

*Rendered in a real browser against the live demo stack (synthetic data — see
below). Screenshots in `assets/screenshots/` are captured renders, not mockups.*

## 60-second review

- **What it is:** a pinned Prometheus / Grafana / Alertmanager / Blackbox /
  node_exporter stack with provisioned dashboards and tested alert rules —
  runnable as a synthetic demo (no hosts needed) or pointed at your own
  authorized Linux hosts.
- **What it proves:** a one-command quality gate (config, rules + 33
  promtool unit tests, amtool/blackbox config validation, runbook 1:1
  coverage, dashboard/fixture validation, disclosure audit, links), plus
  integration / negative / backup-restore / isolation / cold-start suites,
  a 6-scenario failure/recovery catalog, and live observation of a full
  alert lifecycle over synthetic input.
- **Experience it:** the interactive 7-scenario showcase (healthy baseline +
  S1–S6) — hosted at `https://thornetech.github.io/observability-starter/`,
  offline at `showcase/index.html`. Synthetic scenario data, clearly badged;
  the deployable stack is the repo itself.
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
configured (Alertmanager runs with the built-in `null` receiver — routing,
grouping, and inhibition work locally; delivery is your decision). Nothing
here phones home.

## Key capabilities

- **One-command demo:** `scripts/setup.sh && scripts/demo-up.sh` → Grafana
  with the five core dashboards plus the demo-only notice dashboard (six
  in demo mode) and a synthetic scenario that walks a full incident
  lifecycle (~24 min) — including a synthetic backup pipeline and a
  container-network-only probe target.
- **Real-monitoring mode:** file_sd host discovery, `host`-label schema,
  declared service endpoints for Blackbox HTTP(S) probing, optional
  GPU/Docker integrations documented separately.
- **Dashboard-as-code:** five core + one demo-only dashboards generated
  from one design system (palette, units, thresholds, missing-data rules);
  repo JSON is verified identical to what Grafana serves.
- **Tested alerting:** 20 example warning/critical rules (host health,
  capacity planning, service probes, backup telemetry, demo guards) with
  sustained windows, no-data guards, inhibition pairing, runbook links, and
  33 deterministic `promtool` tests — plus live observation of a full
  NORMAL → DEGRADED → ALERTING → RECOVERING → NORMAL lifecycle.
- **Alertmanager, zero delivery by default:** routing/grouping/repeat
  intervals/inhibition run locally against the `null` receiver; the
  single-null-receiver invariant is enforced by the quality gate. Delivery
  examples (SMTP/Slack/ntfy) are documented as commented operator
  decisions — never active repo config.
- **Service probing without egress:** Blackbox Exporter probes only
  targets YOU declare (shipped example is inert, RFC 5737 addresses);
  demo mode probes a container-network-only synthetic target — no host
  port, no internet.
- **Backup & verified-restore telemetry:** optional atomic `--metrics-dir`
  emission from the backup/restore scripts separates process exit status,
  last success, last VERIFIED restore, and destination availability —
  with strict zero-vs-absent semantics (unconfigured installs stay inert).
- **Capacity planning:** filesystem severity escalation plus a guarded
  `predict_linear` trend rule, with projection panels on the overview and
  host dashboards.
- **Missing data is never zero:** gaps, staleness markers, `absent()` rules,
  and liveness gauges; the empty-label-set trap is handled deliberately.
- **One-command quality gate:** `scripts/check` (config, rules+unit tests,
  amtool/blackbox validation, runbook coverage, dashboard/fixture
  validation, disclosure audit, link check) and separate integration /
  negative / backup-restore / isolation / cold-start suites.
- **Isolation by construction:** namespaced compose projects, 127.0.0.1-only
  ports, no privileged mounts, bounded per-service memory/CPU limits with
  `no-new-privileges` + dropped capabilities (verified via `docker inspect`
  in the cold-start suite), positive-identification cleanup.

## Architecture

```mermaid
flowchart LR
    subgraph demo["Demo mode (synthetic)"]
        T[fixtures/timeline<br/>96 seeded cycles @15s] -->|atomic replay<br/>+ backup-age rebase| FX[fixture-exporter<br/>node_exporter textfile]
        PT[probe-target<br/>busybox httpd<br/>container-network only]
    end
    subgraph real["Real mode (your hosts)"]
        H[node_exporter × N<br/>file_sd targets]
    end
    subgraph stack["pinned compose stack (loopback-only)"]
        P[Prometheus v3.13.7 LTS<br/>scrape + rules]
        G[Grafana 13.4.0<br/>provisioned]
        AM[Alertmanager v0.35.1<br/>null receiver]
        BB[Blackbox Exporter v0.30.0]
    end
    FX -->|job: fixture-fleet| P
    H -->|job: node| P
    PT -->|http probes| BB
    BB -->|probe metrics| P
    P -->|PromQL| G
    P -->|firing alerts| AM
```

Full diagram + data-path reasoning: [`docs/architecture.md`](docs/architecture.md).

## Quick start

Prerequisites: Docker Engine with the compose plugin, ~2 GB free RAM, and
loopback ports 3000/9090/9100/9093/9115 free (override via `.env` if taken).

```bash
scripts/setup.sh        # .env with a random admin password (mode 600)
scripts/demo-up.sh      # demo stack on 127.0.0.1:3000 / :9090 (synthetic)
```

Open `http://127.0.0.1:3000` (login `admin`, password in `.env`). The demo
folder **"Observability Starter (Demo)"** contains the DEMO NOTICE
dashboard; the core folder holds the five working dashboards (the sixth —
DEMO NOTICE — is demo-only and is not loaded in real mode).

Real monitoring: `docker compose up -d`, then add hosts per
[`docs/optional-integrations/additional-hosts.md`](docs/optional-integrations/additional-hosts.md)
and probe targets per [`docs/configuration.md`](docs/configuration.md).
Deployment, configuration, upgrades, rollback:
[`docs/deployment.md`](docs/deployment.md), [`docs/configuration.md`](docs/configuration.md).

## Demonstration mode (read this first)

All demo telemetry is **synthetic**: fictional hosts (`demo-node-01/02/03`),
fictional GPUs (`demo-gpu-01`, `synthetic-gpu-24g`), a fictional backup
pipeline, a container-network-only probe target, and pre-generated seeded
fixtures replayed through the *real* node_exporter/Prometheus/Grafana
pipeline. The scenario (~24 min) exercises CPU saturation, memory pressure,
disk growth, a network spike, a host going offline (absence, not zeros), a
backup-vs-restore-verification divergence, a capacity-projection trend, and
recovery — with seven expected alert firings as **real rule evaluations
over synthetic input**. Never quote demo numbers as measurements.
Details: [`fixtures/README.md`](fixtures/README.md).

## Example incident (lifecycle, observed live)

**Simulated condition.** demo-node-01 ramps CPU from 55% (cycle 24) toward a
sustained ≥97.5% plateau (cycles 61–80); available memory drops below 10%;
demo-node-02 shows a ~12× network spike with IO-heavy behavior;
demo-node-03 goes offline for cycles 56–71 — its telemetry is *absent*, so
panels gap rather than showing zeros. In parallel, the synthetic backup
job stays healthy (exit 0) while its last VERIFIED restore test is 8 days
stale, and the demo-node-01 `/data` drain crosses the capacity-projection
guards.

**Detection → alert transitions** (real `for:` windows, 15 s wall-clock
pacing): CPU warning pending ~cycle 54, firing ~74, resolving ~87; CPU
critical pending ~68, firing ~76, resolving ~82; low memory pending ~48,
firing ~68, resolving ~78; demo-host telemetry missing
(`DemoHostTelemetryMissing`) pending ~56, firing ~64, resolving ~72
(node-03 resumes at cycle 72); disk space pending ~45, firing ~85,
resolving ~90; backup restore-verification staleness pending ~1, firing
~41, resolving ~64 (synthetic restore test lands); filesystem capacity
projection pending ~25, firing ~65, resolving ~90 (cleanup cycle clears
the usage guard). These are real Prometheus rule evaluations over
synthetic input; the same transitions are proven deterministically by
`promtool test rules`.

**Dashboard observations.** Infrastructure Overview: the firing-alerts stat
turns amber/red and the "Current issues" table gains rows; node-01's CPU
panel crosses the 85/95% threshold lines; the Capacity outlook row shows
the `/data` projection going negative; node-03's series gap appears in
every per-host panel. Host Details (node-03): "Reporting?" goes red and
"Seconds since last observation" stops updating — once the series goes
stale it renders *No data* (a series absent from a healthy scrape gets a
stale marker), never a current healthy measurement. Monitoring Health: the
telemetry missing alert fires while the fixture exporter itself stays up —
exporter health is distinct from metric health. Service & Backup Health:
the verified-restore age panel diverges from the (healthy) success-age
panel — execution success is not verified recoverability.

**Recovery and evidence of resolution.** Values normalize during
RECOVERING; each alert resolves after its `for:` window clears; the
telemetry-missing alert resolves when node-03 resumes at cycle 72; the
backup-verification alert resolves when the synthetic restore test lands
at cycle 64.
Rendered evidence: `assets/screenshots/` (active incident + recovered
state). Transition logs: `tests/run-alerts-live.sh` output; the named
failure catalog: [`docs/failure-scenarios.md`](docs/failure-scenarios.md).

| Phase | Cycles | What you see |
|---|---|---|
| NORMAL | 0–23 | green fleet; baseline trends; backup process healthy but restore verification already stale |
| DEGRADED | 24–47 | node-01 CPU ramps 55→92%; disk climbs; GPU demand rises; capacity projection turns negative |
| ALERTING | 48–80 | CPU ramps to 98% then holds a ≥97.5% plateau; memory <10%; node-02 traffic spike; node-03 telemetry offline cycles 56–71 (gap, not zeros); backup verification alert fires ~41, resolves ~64; capacity projection fires ~65 |
| RECOVERING | 81–89 | alerts resolve as values normalize (node-03 resumed at cycle 72; cleanup clears the capacity guard) |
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
| `scripts/check` | config/rules/all 5 rule files + 33 unit-test cases across 4 test files; amtool check-config + routes + null-receiver invariant; blackbox config check; generated demo config; runbook 1:1 coverage; dashboard JSON; fixture schema + byte-determinism; disclosure audit; links |
| `tests/run-integration.sh` | 4 jobs up with exact identities → ingestion → provisioning (6 dashboards) → JSON fidelity → panel-expression sweep → absence/recovery → historical-identity restart persistence (incl. fresh-volume negative control) |
| `tests/run-negative.sh` | 14 injected defects are caught by the validators (control included): incl. broken Alertmanager YAML, undefined receiver, invalid blackbox module, missing runbook entry, unparseable rule |
| `tests/run-backup-restore.sh` | hot backup refused by default → cold backup → sha256 → restore into a separate project → verified-restore telemetry emission → historical identity + restored-vs-new gap check → eight invalid-archive negative restores + spaced-filename positive control |
| `tests/run-isolation.sh` | two simultaneous demo projects with distinct seeds never share targets (exact 4-target per-job breakdown); failed startup leaves no state; stopping one project does not affect another |
| `tests/run-coldstart.sh` | N isolated cold-start trials (default 10) with bounded telemetry readiness, resource-limit/hardening verification via `docker inspect`, cleanup verification, per-trial logs |
| `tests/run-package-regression.sh` | release packager excludes generated runtime artifacts by construction (positive-inclusion manifest) |
| `tests/run-alerts-live.sh` | live alert transitions across the full scenario incl. the backup + capacity arcs (opt-in) |
| `tests/run-scenarios.sh` | the named 6-scenario failure/recovery catalog: unit-proven transitions + live-observed recovery on an isolated stack, zero-leftover teardown (opt-in) |

Methodology and limitations: [`docs/testing.md`](docs/testing.md).
Scenario catalog: [`docs/failure-scenarios.md`](docs/failure-scenarios.md).
Alert runbooks (1:1 with every rule):
[`docs/alert-runbooks.md`](docs/alert-runbooks.md).

## Operational considerations

Isolation (namespaced projects, loopback ports, no privileged mounts,
bounded resource limits), Alertmanager/Blackbox day-2 operations,
backup/restore scope and consistency model (incl. the optional
`--metrics-dir` telemetry emission), upgrade/rollback under the version
policy, and the troubleshooting data-path walk:
[`docs/operations-runbook.md`](docs/operations-runbook.md),
[`docs/backup-restore.md`](docs/backup-restore.md),
[`docs/troubleshooting.md`](docs/troubleshooting.md),
[`docs/decisions/006-version-and-release-policy.md`](docs/decisions/006-version-and-release-policy.md).

Backup/restore in one breath: stop the project's Prometheus (cold is the
supported default), then `scripts/backup.sh --project=<name>` writes a
sha256-verified tarball (optionally emitting `obs01_backup_*` telemetry
with `--metrics-dir`); `scripts/restore.sh <target-project> <tarball>`
restores into a **fresh** project, verifies historical observations against
recorded timestamps, and stamps the verified-restore clock when run with
`--metrics-dir`. Scope, consistency model, telemetry semantics, and
negative controls: [`docs/backup-restore.md`](docs/backup-restore.md).

## Design decisions

ADR 001 backend selection · 002 synthetic fixture replay · 003 alerting
scope (amended: Alertmanager core, null receiver) · 004 dashboard design ·
005 isolation & ports · 006 version pins & LTS policy — in
[`docs/decisions/`](docs/decisions/).

## Known limitations

- Single-node Prometheus (no HA/remote write); notification delivery is
  not configured by design (Alertmanager runs the `null` receiver —
  delivery examples are operator decisions); demo replay is a host-side
  loop; Grafana image ships no HTTP client (host-side readiness polling);
  fixtures are bounded (96 cycles); visual verification is screenshot
  review, not pixel automation.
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
prom/prometheus, prom/node-exporter, prom/alertmanager, and
prom/blackbox-exporter (Apache-2.0), grafana/grafana (AGPL-3.0 open-source
software — the license-gated enterprise features are not enabled, not
configured, and not used by this project), busybox (demo probe target
only; GPL-2.0). Using unmodified images does not relicense this
repository's original content. No upstream software is claimed as
authorship here. Exact pins and digests:
[`docs/decisions/006-version-and-release-policy.md`](docs/decisions/006-version-and-release-policy.md).

## Documentation index

[architecture](docs/architecture.md) · [deployment](docs/deployment.md) ·
[configuration](docs/configuration.md) · [dashboards](docs/dashboards.md) ·
[alert runbooks](docs/alert-runbooks.md) ·
[failure scenarios](docs/failure-scenarios.md) ·
[operations runbook](docs/operations-runbook.md) ·
[troubleshooting](docs/troubleshooting.md) ·
[backup & restore](docs/backup-restore.md) ·
[testing](docs/testing.md) ·
[decisions](docs/decisions/) ·
[optional: GPU](docs/optional-integrations/gpu-nvidia.md) ·
[Docker](docs/optional-integrations/docker-workloads.md) ·
[hosts](docs/optional-integrations/additional-hosts.md)
