# ADR 006 — Version pins, LTS policy, and the upgrade path

Date: 2026-12-17 · Status: accepted

## Context

This is a reference starter kit for SMB infrastructure: the value is
reproducibility. A stack whose images float can change behaviour, resource
footprint, or security posture between two clones — and a monitoring
stack that silently changes underneath an operator is worse than none.
Upstream release cadences differ sharply: Prometheus 3.x ships minor
releases on a ~6-week cycle, of which only designated LTS lines carry a
long support horizon; Grafana's former `-oss` image line was frozen at
13.0.2 while the maintained image moved on.

## Decision

1. **Every image is pinned to an exact tag.** No `latest`, no major-only
   tags, anywhere — compose files, tool invocations (`scripts/check`,
   `tests/run-negative.sh`, `tests/run-integration.sh`), and the backup/
   restore helper containers all reference the same pins.
2. **Prometheus tracks the supported LTS line (3.13.x), not the newest
   minor.** v3.13.7 is pinned; the 3.13 LTS line carries upstream support
   through 2027-07-31 (per the upstream release policy at pin time).
   Rationale for an SMB reference stack:
   - An operator cloning this repo should inherit a version that receives
     security fixes for years, not one superseded in six weeks by the next
     6-week-cycle minor.
   - LTS-to-LTS upgrades are compatible jumps inside the TSDB v3 storage
     format; non-LTS churn buys features a starter kit does not need and
     forces constant re-verification.
   - The 6-week minors remain available to operators who want them: the
     upgrade path below applies to any target version.
3. **Grafana: `grafana/grafana:13.4.0`** replaces the frozen
   `grafana/grafana-oss:13.0.2` line. Licensing honesty: `grafana/grafana`
   is AGPL-3.0 open-source software; the license-gated enterprise features
   are NOT enabled, NOT configured, and NOT used anywhere in this repo (no
   license env/config exists; the provisioning tree only references OSS
   capabilities). Usage analytics and update checks are explicitly
   disabled in the compose environment (`GF_ANALYTICS_REPORTING_ENABLED`,
   `GF_ANALYTICS_CHECK_FOR_UPDATES`) — the stack makes zero external
   network calls beyond pulling the pinned images.
4. **Digests are recorded at pin time** (manifest digests from the registry,
   recorded 2026-12-17) so a future review can prove WHICH artifact a pin
   meant. Tags are mutable upstream; digests are not.

   | Image | Pin | Digest (sha256) |
   |---|---|---|
   | prom/prometheus | v3.13.7 (LTS) | 51c6c8c4b7866c76507995b1a16559e32ea8e96a75f77aba60d681ff40a973b9 |
   | grafana/grafana | 13.4.0 | 0dcf4655bb133fe9f477dadc16c89b28d3da234b4598221ea693c391ac0d68b2 |
   | prom/alertmanager | v0.35.1 | 4e3d029e69c7f61dd53a2b31a3dc427a2b81736cffca185c0854075e07969e36 |
   | prom/blackbox-exporter | v0.30.0 | a4b19cef2800d1ab47dd77f7feb9cd9295d45419b0354339f45c912358b5286e |
   | prom/node-exporter | v1.13.1 | 7296504d4ada44b7d7ab4431e27e9f9900d8488f8d55842f4b12ae2704e16dfe |
   | busybox (demo probe target only) | 1.37.0 | 5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028 |

5. **Tooling follows the same pins.** `promtool` runs from the pinned
   Prometheus image; `amtool` from the pinned Alertmanager image;
   `blackbox_exporter --config.check` from the pinned Blackbox image. One
   source of truth per component; no side-loaded binaries.

## Upgrade path (how to move a pin deliberately)

1. Take a backup first (`scripts/backup.sh`) for anything beyond a patch
   bump.
2. Change the tag in `compose.yaml` AND every pinned reference listed in
   `docs/operations-runbook.md` § Upgrades (scripts/check, test suites,
   backup/restore helpers). Keep them in lockstep — drift between the
   stack pin and the validator pin is exactly the kind of silent divergence
   this ADR exists to prevent.
3. `docker compose pull && docker compose up -d`.
4. Re-run `scripts/check`, then the behavioral suites (`run-integration`,
   `run-backup-restore`, `run-isolation`); for Prometheus major/minor
   moves also the cold-start series (limits verified via `docker inspect`).
5. Record the new digests in this table (same commit) and note the move in
   `CHANGELOG.md`.
6. Rollback = revert the tag(s), `up -d`, re-run the gate. TSDB data is
   forward/backward compatible within v3 for the pinned range; beyond it,
   restore the pre-upgrade backup into a fresh project and compare.

## Consequences

- A clone today builds the same stack a reviewer verified in 2026, and the
  digests make that claim auditable rather than aspirational.
- The LTS choice trades ~6-week feature freshness for a multi-year support
  horizon — the right trade for a reference starter, and reversible via the
  documented path for operators who disagree.
- Pin discipline costs a small amount of script surface (shared image
  variables, drift checks in tests) — accepted.
