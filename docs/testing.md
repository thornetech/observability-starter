# Testing methodology

## Principles

1. **A container being up is not evidence.** Every layer is verified
   separately: config validity → rule logic → ingestion → provisioning →
   panel queries → rendered pixels.
2. **Honest classification.** Results are reported as PASSED / FAILED /
   BLOCKED / SKIPPED / NOT IMPLEMENTED / NOT APPLICABLE — and never
   conflated. A blocked prerequisite stops the phase; it is not a pass.
3. **Negative tests prove the tests.** Defect injection into throwaway
   copies verifies each validator actually catches what it claims (a
   validator that always exits 0 is worse than none).
4. **Determinism over luck.** Alert transitions are proven by `promtool
   test rules` (no wall-clock dependency); the live demo observation is
   additional evidence, clearly labeled as real rule evaluation over
   synthetic input.
5. **Isolation.** Fault injection and restore tests run only inside
   project-namespaced temp copies / disposable projects. Nothing touches a
   running production-like service outside this project's namespace.

## The suites

| Suite | Command | What it proves | Runtime |
|---|---|---|---|
| Unit gate | `scripts/check` (or `tests/run-unit.sh`) | shell syntax; compose config (core+overlay); promtool config/rules/**13 rule unit tests**; dashboard JSON (uid uniqueness, grid, datasource refs, expr balance, descriptions); builder determinism; fixture schema+monotonicity+ranges+**byte-deterministic regeneration**; disclosure audit; markdown links | ~5 s, no stacks |
| Integration | `tests/run-integration.sh` | targets up; synthetic ingestion; datasource+dashboard provisioning; **repo JSON == provisioned JSON**; every panel expression executes against live data (1 h range); **absence semantics** (series go stale, collector stays up) and recovery; **historical-identity restart persistence** (exact observations re-queried at original timestamps + fresh-volume negative control) | ~1 min, demo stack running |
| Negative | `tests/run-negative.sh` | 9 injected defects + control: wrong datasource uid; invalid rule expr; non-monotonic counter; private identifier in docs; invalid compose port; malformed local blocklist; fixtures-tree injection (proves the audit's prefix fix); empty generic patterns array; empty local blocklist (both must fail loudly) | ~1 min, temp copies |
| Package regression | `tests/run-package-regression.sh` | release archive contains tracked content only; injected runtime artifacts (generated discovery targets, run dirs, backup tarballs, .env, placeholders) are excluded; required members present | ~1 min, temp copies |
| Isolation | `tests/run-isolation.sh` | two simultaneous demo projects with distinct seeds never share targets; demo never loads real discovery; stopping one project leaves the other ingesting; a failed startup leaves no state | ~1 min, demo stacks running |
| Backup/restore | `tests/run-backup-restore.sh` | full lifecycle: record (incl. exact historical timestamps) → hot-refusal control → cold backup → sha256 → restore into separate project → ownership fix → **historical identity + restored-vs-new gap verification** → restored Grafana serves dashboards → eight invalid-archive negative restores + spaced-filename positive control → namespaced teardown | ~2 min, demo stack running |
| Cold start | `tests/run-coldstart.sh` (opt-in, `OBS01_RUN_COLDSTART=1`) | N isolated cold-start trials on fresh projects/ports: bounded telemetry readiness, per-phase timing, cleanup verification; trial 1 runs the full integration suite | ~6 min, fresh stacks per trial |
| Alerts live | `tests/run-alerts-live.sh` (opt-in, `OBS01_RUN_ALERTS_LIVE=1`) | records every alert state transition + scenario phase across a full demo run; compares against manifest expectations | ~25 min wall clock |
| Orchestrator | `tests/run-all.sh` | runs unit+negative+package-regression+integration+isolation+backup-restore (+coldstart/alerts-live if opted in) and aggregates per-phase classifications | — |

## What each dashboard claim is verified against

For every dashboard: correct identity (uid), correct datasource
(`obs01-prom`), correct selected host (variable query), correct metric
(expressions swept against live Prometheus), plausible values (fixture
schema bounds + utilization spot checks), successful rendering (browser
screenshots in `assets/screenshots/`, inspected — never mockups), and
correct missing-telemetry behavior (absence test in the integration suite;
*No data* states documented in `docs/dashboards.md`).

## Deterministic fixtures

`validate-fixtures.py --determinism` regenerates the timeline from the
committed seed and requires byte-identical output — the demo evidence base
is reproducible, reviewable as data, and diffable in PRs.


## CI coverage vs local validation

GitHub Actions (`.github/workflows/ci.yml`) splits validation so ordinary
pull-request checks stay fast:

- **fast-gate** (every push/PR, CPU-only): `scripts/check` (config,
  promtool rules + unit tests, dashboard JSON + builder determinism,
  fixture schema + byte-determinism, disclosure audit, links),
  `tests/run-negative.sh`, `tests/run-package-regression.sh`.
- **docker-integration** (push + manual dispatch only): pinned containers
  against synthetic fixtures in isolated compose projects —
  `run-integration.sh`, `run-backup-restore.sh`, `run-isolation.sh`, then
  teardown with a leftover-resource assertion.

**Local-only** (not run in CI, by design): the cold-start series
(`run-coldstart.sh`, ~6 min, opt-in), live alert observation
(`run-alerts-live.sh`, ~25 min wall clock, opt-in), and screenshot review.
Run them locally before claiming their evidence; CI passing does not
substitute for them.

## Known testing limitations (stated, not hidden)

- The panel sweep proves queries **execute and return data**; pixel-perfect
  visual verification is the screenshot review step, which is human/agent
  inspection, not automation.
- Live alert observation depends on wall-clock `for:` windows; the unit
  tests are the deterministic proof.
- Restart persistence is verified for the Prometheus TSDB; Grafana state
  persistence is covered by the optional `--with-grafana` backup path, not
  by a dedicated test.
- Clean-room deployment (`docs/deployment.md` followed exactly from a
  fresh copy) is a documented procedure exercised during development;
  re-run it manually after any change to setup/demo scripts.