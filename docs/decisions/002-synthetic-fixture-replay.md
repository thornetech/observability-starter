# ADR 002 — Synthetic telemetry: deterministic textfile replay

Date: 2026-12-13 · Status: accepted

## Context

Demo mode must populate the real dashboards with meaningful data without a
server, GPU, or existing infrastructure — and without pretending the numbers
are measurements. Requirements: deterministic (byte-reproducible), cheap
(no extra images/services), honest (clearly synthetic), and capable of
exercising failure semantics (absence, recovery, saturation).

## Options considered

1. **Pushgateway + scripted pushes** — extra service, non-deterministic
   pacing, push semantics confuse the "is my telemetry fresh?" story.
2. **Runtime random generator service** — not reproducible; tests could not
   diff against a golden timeline.
3. **Pre-generated timeline replayed through node_exporter's textfile
   collector** — chosen.

## Decision

Fixtures are **pre-generated, seeded, byte-deterministic** `.prom` snapshots
(`fixtures/timeline/cycle-NNN/`). `scripts/demo-replay.sh` copies one cycle
per interval into the fixture exporter's textfile directory using atomic
tmp+mv within a single filesystem, so the exporter never reads a partial
cycle. The fixture exporter is the standard node_exporter image with default
collectors disabled and the textfile collector enabled — no new image, no
new daemon.

## Why this is the right tradeoff

- **Reproducibility:** same seed ⇒ identical bytes; the validator even
  re-generates and diffs (`validate-fixtures.py --determinism`).
- **Realism where it counts:** the demo exercises the *real* node_exporter
  exposition path, the *real* Prometheus scrape/staleness machinery, and the
  *real* rule engine. Only the numbers are synthetic — and they are labeled
  synthetic everywhere (demo notice dashboard, fixture README, per-file
  headers, metric prefixes `obs01_*` for demo-only gauges).
- **Counter semantics:** cumulative counters with per-cycle increments
  derived from scenario curves make `rate()` recover intended utilization
  exactly (verified by the schema validator's "mode shares sum to one core"
  rule and utilization spot checks).
- **Failure semantics for free:** the simulated host-offline window deletes
  that host's series — producing genuine Prometheus staleness markers, panel
  gaps, and `absent()`-based alerts instead of fake zeros.

## Consequences

- Timeline length is bounded (96 cycles @ 15 s ≈ 24 min at default pacing);
  `obs01_demo_timeline_complete` signals exhaustion; replay can loop on
  request (`--loop`).
- Counter resets across loop restarts are handled correctly by Prometheus
  `rate()` (reset detection).
- Fixtures add ~750 KB of committed text — deliberate: it is the demo's
  evidence base, reviewable as data, not hidden behind a generator.

---

## Amendment — 2026-12-17: backup-pipeline story + serve-time age rebase

The timeline now also carries a synthetic backup job (`backup_job=
"demo-backup"`): process health is constant (exit 0, fresh success,
destination available) while the last VERIFIED restore test is 8 days
stale until a synthetic restore test lands at cycle 64 — the divergence
the `BackupRestoreVerificationStale` rule exists for.

Mechanism note (determinism preserved): age-based metrics cannot be baked
"now"-relative without breaking byte-determinism, so timestamps are baked
against a fixed anchor epoch (`backup_story.ts_anchor_epoch` in the
manifest) and `demo-replay.sh` re-expresses each timestamp's AGE
(`anchor − baked`) against the wall clock at serve time. The transform
touches only the two `*_timestamp_seconds` exposition lines; committed
files stay schema-valid, deterministic, and diffable. A timeline without
an anchor passes through unchanged.