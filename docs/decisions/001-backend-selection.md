# ADR 001 — Backend selection: Prometheus-based core, modular extension paths

Date: 2026-12-13 · Status: accepted

## Context

A monitoring starter must pick one primary backend. Candidates evaluated:

- **A. Grafana + InfluxDB + Telegraf** — strong in VM/enterprise and
  telegraf-plugin ecosystems; Flux queries and bucket/retention concepts add
  learning surface; alert testing is awkward.
- **B. Grafana + Prometheus + node_exporter** — the dominant Linux/homelab/
  SMB pairing; PromQL; native alert rules with `promtool test rules` for
  deterministic unit testing; tiny resource footprint.
- **C. Modular frame** — implement B as the core, document (not build)
  extension paths: GPU (dcgm-exporter), Docker workloads (cAdvisor),
  additional hosts (file_sd), Alertmanager delivery, scale-out
  (remote-write/federation), and an InfluxDB/Telegraf migration note for
  teams already on A.

## Decision

**C, with B implemented as the primary core.**

## Reasons (criteria from the project brief)

| Criterion | Outcome |
|---|---|
| Ease of install / reproducibility | 3 pinned images, one compose file; byte-deterministic fixtures |
| Maintenance / resources | Prometheus+Grafana idle footprint is small; retention is two flags |
| Documentation quality | Both projects are exceptionally documented; PromQL is widely transferable |
| Alerting testability | **Decisive:** `promtool test rules` gives deterministic, container-light verification of alert transitions — the demo's alert lifecycle is provable without wall-clock luck |
| Professional relevance | Prometheus is the most common denominator for Linux sysadmin roles and SMB/homelab monitoring |
| Accessibility | A beginner can run demo mode with zero hardware prerequisites |
| Owner experience alignment | Chose the stack with current operational depth, not merely historical exposure; the alternative (InfluxDB/Telegraf) is retained as a documented migration path, not built |

Explicitly rejected: implementing multiple complete stacks to appear
comprehensive (bloat without operational value); selecting a backend purely
because it appears somewhere in the maintainer's history.

## Consequences

- Extension paths are documentation-only until needed — no half-built
  integrations ship.
- Scale-out beyond single-node Prometheus is out of scope by design; the
  docs say so rather than pretending.
- Grafana major-version drift is contained by pinned tags + the JSON
  fidelity check in the integration test (repo JSON == provisioned JSON).