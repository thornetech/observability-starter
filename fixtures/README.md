# fixtures/ — synthetic demo telemetry (ALL DATA IS SYNTHETIC)

Everything in this directory is **fabricated demonstration data** for MODE 1
(demonstration). It represents a fictional infrastructure: `demo-node-01`
(app server), `demo-node-02` (database server), `demo-node-03` (edge/web,
simulated offline window), and `demo-gpu-01` with two fictional 24 GiB GPUs
(`synthetic-gpu-24g`). No real host, GPU, network, or measurement is involved.
Never present these numbers as real.

## How demo data reaches dashboards

```
fixtures/timeline/cycle-NNN/obs01-fleet.prom   (pre-generated, committed)
        │  scripts/demo-replay.sh copies one cycle per interval
        ▼
fixtures/run/textfile/                          (generated, gitignored)
        │  bind-mounted read-only into the fixture-exporter container
        ▼
node_exporter (--collector.textfile, defaults disabled)
        │  scraped by Prometheus job `fixture-fleet`
        ▼
the same dashboards used for real monitoring
```

The demo reuses the **real** node_exporter image and the **real** Prometheus
rule engine — only the numbers are synthetic. Alert transitions you see in
demo mode are genuine rule evaluations over synthetic input (that
distinction is deliberate; unit tests of the rules live in
`config/prometheus/tests/`).

## Scenario timeline (96 cycles; default pacing 15 s ≈ 24 min)

| Cycles | Phase | What happens |
|---|---|---|
| 0–23 | NORMAL | healthy baseline; GPU moderate |
| 24–47 | DEGRADED | node-01 CPU ramps 55→92%; node-02 load rises; GPU demand spikes; node-01 `/data` consumption climbs |
| 48–80 | ALERTING | node-01 CPU ramps to 98% then HOLDS a ≥97.5% plateau (61–80) so the 5m rate-window mean sustains the critical threshold; available memory <10%; node-02 network spike (~12×) and IO-heavy; **demo-node-03 "goes offline" cycles 56–71** (its exposition stops — absence, not zeros; its counters keep advancing internally so recovery shows no rate() artifact) |
| 81–89 | RECOVERING | CPU/memory/traffic normalize; node-03 telemetry resumes cycle 72 (end of the offline window); disk cleanup cycle 90 |
| 90–95 | NORMAL | steady state; `obs01_demo_timeline_complete` = 1 on the final cycle |

Expected LIVE alert firings (real `for:` durations against 15 s wall-clock
pacing; values derived by offline simulation of the rate windows over the
generated counters — `scripts/validate-fixtures.py` asserts this page agrees
with the manifest so the two cannot drift): CPU warning pending ~54 →
**firing ~74** → resolves ~87; CPU critical pending ~68 → **firing ~76** →
resolves ~82; low memory pending ~48 → **firing ~68** → resolves ~78; demo
telemetry missing pending ~56 → **firing ~64** → resolves ~72; disk space
pending ~45 → **firing ~85** → resolves ~90. For deterministic verification
of these transitions without wall-clock waiting use `promtool test rules`
(see `tests/run-unit.sh`); the live demo is for observing the full lifecycle.

## Metric schema and validation

`schema.json` defines every metric, its labels, type (counter/gauge), and
plausible range. `scripts/validate-fixtures.py` enforces the schema offline:
parseability, labels, **counter monotonicity**, ranges, cross-field rules
(available ≤ total, FB used+free = total, CPU mode shares summing to one core
per step), the node-03 absence window, manifest consistency, a disclosure
scan, and (with `--determinism`) byte-identical regeneration.

## Regenerating

```bash
python3 fixtures/generate.py --force     # default seed 20261213, 96 cycles
python3 fixtures/generate.py --seed 7 --cycles 96 --force   # other variants
```

Output is **byte-deterministic** for a given (seed, cycles): the same inputs
always produce identical files, so reviews and tests can diff against the
committed timeline. `manifest.json` records seed, cycle count, phase map, and
the node-03 missing window. The committed timeline was generated with the
default seed; regenerate with `--force` only intentionally.

## Counters and rate() semantics

CPU/disk/network metrics are cumulative counters whose per-cycle increments
are precomputed from the scenario curves, so `rate()` over the replayed
series recovers the intended utilization/traffic. `demo-node-03`'s disappearance
produces genuine series absence (Prometheus stale markers → panel gaps),
which is the behavior the monitoring-health dashboard and the
`DemoHostTelemetryMissing` rule demonstrate.

## Removal

Demo runtime state lives only in `fixtures/run/` (gitignored) and the
per-project generated config tree under `fixtures/run-<project>/`.
`scripts/demo-down.sh` removes both and stops the demo stack; it never
touches anything outside this project's namespaced resources.