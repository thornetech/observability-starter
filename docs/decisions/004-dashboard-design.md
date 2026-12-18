# ADR 004 — Dashboard design: one design system, dashboard-as-code

Date: 2026-12-13 · Status: accepted

## Context

Dashboards are a primary deliverable. Risks: a wall of unrelated gauges;
inconsistent units/colors between panels; missing data silently rendered as
healthy zeros; hand-maintained JSON drift between the repo and what Grafana
actually serves.

## Decision

1. **Dashboard-as-code:** `scripts/build-dashboards.py` generates all five
   dashboard JSONs (four core + one demo-only) from one design system (palette per metric family, unit
   conventions, threshold colors, grid conventions, mandatory panel
   descriptions). The builder is byte-deterministic (the quality gate
   re-runs it and diffs). Generated JSON is committed — reviewers read the
   artifact, not just the generator.
2. **Three coherent dashboards + one optional + one demo-only:**
   - *Infrastructure Overview* — fleet rollup: reporting hosts, targets
     up/down, firing alerts, fleet averages, per-host trends, current
     issues table (`ALERTS` — real rule state).
   - *Host Details* — per-host drill-down with a `host` variable: CPU,
     load, memory, swap (No-data-aware), filesystems, disk I/O, network.
   - *Monitoring Health* — the pipeline itself: targets, scrape duration,
     cardinality proxy, firing-alert detail, and (demo-only) scenario state.
   - *GPU Monitoring (Optional)* — dcgm-exporter-style metrics; synthetic
     fixtures in demo mode; clearly labeled.
   - *⚠ DEMO NOTICE* — loaded only with the demo overlay; states loudly
     that everything is synthetic and shows scenario state.
3. **Missing data is a first-class state:** `spanNulls: false` everywhere
   (gaps, not interpolated zeros), stats describe what zero/empty mean, and
   the health dashboard explains stale-vs-absent-vs-zero.
4. **Provisioned fidelity is tested:** the integration suite compares repo
   JSON against what Grafana serves (title, panel set, expressions) after
   provisioning.

## Consequences

- One visual language across dashboards; thresholds are consistent and
  documented as examples.
- Design changes are one-line edits in the builder, not JSON spelunking.
- The demo/real distinction is structural (separate provisioning provider),
  not a banner someone can forget to read — though the notice dashboard and
  docs repeat it anyway.

---

## Amendment — 2026-12-17: catalog grows to six dashboards

The builder now generates SIX dashboard JSONs (five core + one demo-only):
`service-and-backup-health.json` (`obs01-svcbackup`) was added covering
Blackbox probe availability/latency/TLS runway, backup process-vs-
verified-recoverability divergence, and Alertmanager local mechanics
(including the zero-external-delivery invariant as a visible stat). The
design system, palette, description rule, and determinism guarantee are
unchanged; capacity-trend panels were added to Infrastructure Overview
and Host Details. The "five dashboard JSONs (four core + one demo-only)"
figure in the original record describes the 2026-12-13 catalog.