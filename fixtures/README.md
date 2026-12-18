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
        │  scripts/demo-replay.sh serves one cycle per interval
        │  (backup-age rebase applied at serve time — see below)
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
pending ~45 → **firing ~85** → resolves ~90; backup restore-verification
staleness pending ~1 → **firing ~41** → resolves ~64; filesystem capacity
projection on demo-node-01 `/data` (sustained drain above the 70% usage
guard) pending ~25 → **firing ~65** → resolves ~90 (the cleanup cycle drops
usage to exactly 70%, which clears the guard). For deterministic
verification of these transitions without wall-clock waiting use `promtool
test rules` (see `tests/run-unit.sh`); the live demo is for observing the
full lifecycle.

## Backup-pipeline story (synthetic)

Every cycle also serves telemetry for a fictional backup job
(`backup_job="demo-backup"`) that demonstrates the four SEPARATE facts the
backup rules evaluate (docs/alert-runbooks.md#backuprestoreverificationstale):

- **Process health is constant**: `obs01_backup_last_exit_code` = 0,
  `obs01_backup_destination_available` = 1, and
  `obs01_backup_last_success_timestamp_seconds` stays 5 minutes old (fresh)
  in every cycle. The job itself never fails in the demo.
- **Verified-restore freshness is the story**: the last VERIFIED restore
  test is 8 days old for cycles 0–63, so
  `BackupRestoreVerificationStale` goes pending ~1 and **fires ~41** —
  while the backup process is perfectly healthy. At cycle 64 a synthetic
  restore test "lands": the timestamp becomes fresh and the alert resolves
  (~64). Execution success is not verified recoverability.
- **Declared-job registry**: `obs01_backup_job_expected` = 1 every cycle;
  because the success clock stays fresh, `BackupTelemetryMissing` stays
  suppressed — the registry only raises an alert when a declared job goes
  silent.

**Serve-time age rebase (why baked timestamps still work):** the committed
files are byte-deterministic, so timestamps cannot be "now"-relative — they
are baked against a fixed anchor epoch (`backup_story.ts_anchor_epoch` =
1760000000 in `manifest.json`). At serve time `scripts/demo-replay.sh`
re-expresses each timestamp's AGE (`anchor − baked`) against the wall clock
(`served = now − age`), so the age-based rules tell the same story no
matter when the demo is replayed. The transform touches only the two
`*_timestamp_seconds` exposition lines; every other byte passes through
unchanged, and the committed tree stays schema-valid and deterministic.

## Metric schema and validation

`schema.json` defines every metric, its labels, type (counter/gauge), and
plausible range. `scripts/validate-fixtures.py` enforces the schema offline:
parseability, labels, **counter monotonicity**, ranges, cross-field rules
(available ≤ total, FB used+free = total, CPU mode shares summing to one core
per step), the node-03 absence window, manifest consistency, a disclosure
scan, and (with `--determinism`) byte-identical regeneration.

The backup metrics (`obs01_backup_*`, label `backup_job`) are schema-validated
like every other series; their ranges accept the baked anchor-relative
epochs, and the node-03 absence-window check is unaffected (the backup job
is served in every cycle, including the offline window — a backup pipeline
does not depend on the edge host being up).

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