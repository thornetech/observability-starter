# Deployment

## Prerequisites

- Docker Engine with the Compose plugin (`docker compose version`)
- ~2.5 GB disk (extracted images + retention headroom), ~1 GB RAM for the
  stack (typical RSS observed 2026-12-13 on the isolated demo stack hours
  after start: Prometheus ~120 MB, Grafana ~830 MB including provisioned
  dashboards and query load, exporters ~30 MB each — upper bounds, not
  pristine idle)
- Linux host (any architecture the pinned images support); no GPU required
- For demo mode only: `python3` (fixture replay/validation tooling)

## First run (both modes)

```bash
git clone <this-repo> && cd observability-starter
scripts/setup.sh          # creates .env with a RANDOM admin password (mode 600)
```

`setup.sh` is idempotent; it never overwrites an existing `.env`. It also
checks the default ports and tells you if any are busy.

## Demonstration mode (synthetic telemetry)

```bash
scripts/demo-up.sh        # isolated project `obs01-demo`, starts replay
```

- Grafana: `http://127.0.0.1:3000` (login `admin`, password in `.env`)
- Prometheus: `http://127.0.0.1:9090`
- The full scenario runs ~24 minutes (96 cycles × 15 s). At completion,
  replay RETIRES the served file (demo series go stale — gaps by design);
  re-run `demo-up.sh` (or set `OBS01_DEMO_LOOP=1`) for another pass.
- Stop everything: `scripts/demo-down.sh` (add `--volumes` to also delete
  the demo data volumes; only project-prefixed volumes are ever removed).

Port changes for testing alongside other services (env overrides beat
`.env`):

```bash
GRAFANA_PORT=13001 PROM_PORT=13090 FIXTURE_PORT=13910 OBS01_PROJECT=obs01-demo \
  scripts/demo-up.sh
```

## Real monitoring mode (your infrastructure)

1. Start the core stack: `docker compose up -d` (no demo overlay).
2. Install node_exporter on each authorized host — bare metal (recommended:
   systemd unit, no container host-mounts needed) or container; see
   `docs/optional-integrations/additional-hosts.md`.
3. Declare targets in `config/prometheus/hosts/<fleet>.yml` (copy
   `example.yml.example`; the `host` label is REQUIRED — it is the schema
   every dashboard queries).
4. Apply: file_sd targets auto-refresh within 15 s; for config/rule edits
   run `docker compose restart prometheus` (the lifecycle API is
   intentionally disabled — see ADR 005).
5. Verify with the Monitoring Health dashboard, then adapt alert thresholds
   (`config/prometheus/rules/`) to your baselines.

Optional modules (GPU, Docker workloads, service probes) are documented in
`docs/optional-integrations/` — none is required for the core stack.

## Startup / shutdown behavior

- `restart: unless-stopped` on all services; Grafana waits for Prometheus
  to be healthy (`depends_on: service_healthy`).
- Graceful stop: `docker compose stop` (SIGTERM; Prometheus flushes; no
  data loss expected for the last scrape window).
- Boot: Docker's own restart policy brings the stack back after host
  reboot. Prometheus replays its WAL on start; retention flags bound disk
  use (`PROM_RETENTION_TIME` / `PROM_RETENTION_SIZE` in `.env`).

## Verifying a deployment (do this, don't assume)

```bash
curl -sf http://127.0.0.1:9090/-/healthy                      # Prometheus up
curl -sf http://127.0.0.1:9090/api/v1/targets | python3 -m json.tool | grep -A2 health
curl -sf http://127.0.0.1:3000/api/health                     # Grafana up
curl -sf -u admin:$(grep '^GRAFANA_ADMIN_PASSWORD=' .env | cut -d= -f2-) \
     http://127.0.0.1:3000/api/search?type=dash-db            # dashboards provisioned
```

Then confirm end-to-end: a dashboard panel must show CURRENT data for a
target you know is running. A green `/api/health` proves nothing about
dashboards — see `docs/troubleshooting.md`.

## Upgrades and rollback

- Upgrade = change the pinned tag in `compose.yaml` (and the promtool
  invocations in `scripts/check` / `tests/run-negative.sh` if the Prometheus
  image moves), then `docker compose pull && docker compose up -d`.
- Rollback = revert the tag and `up -d`; Prometheus data is forward- and
  backward-compatible within TSDB v3 for the pinned version range, but take
  a backup first (`scripts/backup.sh`) for anything beyond a patch bump.
- Re-run `scripts/check` after any upgrade (config/rule compatibility is
  validated before you trust a dashboard).

## Resource requirements (observed 2026-12-13, isolated demo stack, hours after start)

| Component | Observed RSS | Notes |
|---|---|---|
| Prometheus | ~120 MB | grows with cardinality; retention caps disk |
| Grafana | ~830 MB | provisioning + four core dashboards (five in demo mode) + query load; upper bound, not idle |
| node_exporter ×2 | ~30 MB | fixture exporter + (real mode) hosts |

Disk: images ~0.45 GB compressed download (~1.9 GB extracted: prometheus
~400 MB, grafana ~1.5 GB, node_exporter ~44 MB); metrics up to
`PROM_RETENTION_SIZE` (default 2 GB); fixtures ~0.75 MB committed.