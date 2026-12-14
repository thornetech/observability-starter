# Architecture

## What this is

A self-hosted monitoring starter kit: a small, pinned, reproducible
Prometheus + Grafana stack with provisioned dashboards and example alert
rules, designed for two operating modes on the same codebase:

- **DEMONSTRATION** — a deterministic, fully synthetic telemetry fleet
  (fictional hosts) so anyone can evaluate the project without a server,
  GPU, or existing infrastructure.
- **REAL MONITORING** — the same stack and dashboards pointed at your own
  authorized Linux hosts via file-based service discovery, with documented
  optional modules (GPU, Docker workloads, more hosts).

## Component diagram (logical)

```mermaid
flowchart LR
    subgraph demo["Demo mode (synthetic)"]
        T[fixtures/timeline<br/>96 seeded cycles @15s] -->|atomic replay| FX[fixture-exporter<br/>node_exporter textfile]
    end
    subgraph hosts["Real mode (your infrastructure)"]
        H1[node_exporter<br/>host 1]
        H2[node_exporter<br/>host N]
    end
    subgraph stack["compose project (pinned images)"]
        P[Prometheus v3.17.0<br/>scrape 15s · retention flags<br/>rule evaluation]
        G[Grafana OSS 13.0.2<br/>provisioned datasource+dashboards]
    end
    FX -->|job: fixture-fleet<br/>file_sd hosts-demo/| P
    H1 -->|job: node<br/>file_sd hosts/| P
    H2 --> P
    P -->|PromQL| G
    P -->|rules: ALERTS series| P
    G -->|browser| U((you))
```

## Data path (the one that matters)

Every dashboard pixel depends on this chain, and every link can fail
independently — a healthy link above another proves nothing about the ones
below or above it:

```
collector running → exposition valid → scrape succeeds (up=1) →
series fresh (not stale) → rule/query evaluates → datasource reachable →
provisioned dashboard loads → panel query returns → panel renders
```

`docs/troubleshooting.md` walks this path link by link. The historical
lesson this project is built around: **backend ingestion success ≠
end-to-end monitoring success** — a stack can ingest perfectly while every
dashboard shows nothing (wrong datasource uid, unprovisioned folder, label
schema drift, empty-label-set PromQL traps). This repo's integration test
verifies the full chain, including per-panel query sweeps against live data.

## Label schema (the contract dashboards depend on)

Every host-level metric carries an explicit `host` label in BOTH modes:

- real mode: set per-target `labels:` in your file_sd files
  (`config/prometheus/hosts/example.yml.example` shows the shape)
- demo mode: the synthetic fixtures embed `host="demo-node-01|02|03"`
  (and `host="demo-gpu-01"`, `gpu="0|1"` for the GPU module)

One dashboard set therefore serves both modes unchanged. GPU metrics use
dcgm-exporter-style names (`DCGM_FI_DEV_*`) so the optional GPU dashboard
also works unchanged against a real dcgm-exporter.

## Demo data generation

Fixtures are pre-generated (seeded, byte-deterministic) `.prom` snapshots;
`scripts/demo-replay.sh` copies one cycle per interval into the fixture
exporter's textfile directory (atomic tmp+mv within one filesystem).
Counters are cumulative with per-cycle increments derived from the scenario
curves, so `rate()` recovers intended utilization/traffic exactly. Simulated
host-offline windows delete that host's series entirely — producing genuine
Prometheus staleness (panel gaps, `absent()` rules), never fake zeros.
See `fixtures/README.md` and decision record 002.

## Isolation model

- Compose project names are namespaced (`obs01-demo`, `obs01-br`, …); all
  containers/volumes/networks carry that prefix.
- Published ports bind 127.0.0.1 only; `demo-up.sh` fails early on a busy
  port instead of fighting whatever owns it.
- No host-root mounts, no docker socket, no privileged containers, no
  production anything. Demo teardown removes only project-prefixed
  resources (`demo-down.sh` verifies names before deletion).
- No usable default credentials: `setup.sh` generates a random Grafana
  admin password into a gitignored, mode-600 `.env`.

## Scope boundaries

In scope: metrics pipeline, dashboards, example alerting, demo fixtures,
operational docs, tests. Out of scope (documented as extension paths, not
built): log aggregation, tracing, distributed tracing correlation,
Alertmanager delivery wiring, HA/federation, remote-write to third parties,
Windows/macOS agents. See `docs/decisions/001-backend-selection.md`.