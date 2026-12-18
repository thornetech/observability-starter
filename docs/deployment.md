# Deployment

## Prerequisites

- Docker Engine with the Compose plugin (`docker compose version`)
- ~2.5 GB disk (extracted images + retention headroom), ~1.6 GB RAM ceiling
  for the full stack under the compose resource limits (typical RSS observed
  2026-12-17 on the isolated demo stack: Prometheus ~120 MB, Grafana ~830 MB
  including provisioned dashboards and query load, Alertmanager ~25 MB,
  Blackbox Exporter ~15 MB, exporters ~30 MB each — upper bounds, not
  pristine idle; see the limits table below)
- Linux host (any architecture the pinned images support); no GPU required
- For demo mode only: `python3` (fixture replay/validation tooling)

## First run (both modes)

```bash
git clone <this-repo> && cd observability-starter
scripts/setup.sh          # creates .env with a RANDOM admin password (mode 600)
```

`setup.sh` is idempotent; it never overwrites an existing `.env`. It also
checks the default ports (Grafana 3000, Prometheus 9090, fixture 9100,
Alertmanager 9093, Blackbox 9115) and tells you if any are busy.

## Demonstration mode (synthetic telemetry)

```bash
scripts/demo-up.sh        # isolated project `obs01-demo`, starts replay
```

- Grafana: `http://127.0.0.1:3000` (login `admin`, password in `.env`)
- Prometheus: `http://127.0.0.1:9090`
- Alertmanager: `http://127.0.0.1:9093` (loopback only; `null` receiver —
  routing/grouping/inhibition run locally, zero external delivery)
- Blackbox Exporter: `http://127.0.0.1:9115` (probes only declared targets;
  demo mode probes the container-network-only synthetic probe target)
- The full scenario runs ~24 minutes (96 cycles × 15 s). At completion,
  replay RETIRES the served file (demo series go stale — gaps by design);
  re-run `demo-up.sh` (or set `OBS01_DEMO_LOOP=1`) for another pass.
- Stop everything: `scripts/demo-down.sh` (add `--volumes` to also delete
  the demo data volumes; only project-prefixed volumes are ever removed).

`demo-up.sh` waits for Prometheus, Grafana, Alertmanager, Blackbox
Exporter, and the demo probe target to be healthy and FAILS LOUDLY if any
never becomes healthy — a dead component never looks like a successful
start.

Port changes for testing alongside other services (env overrides beat
`.env`):

```bash
GRAFANA_PORT=13001 PROM_PORT=13090 FIXTURE_PORT=13910 \
  ALERTMANAGER_PORT=13093 BLACKBOX_PORT=13115 OBS01_PROJECT=obs01-demo \
  scripts/demo-up.sh
```

## Real monitoring mode (your infrastructure)

1. Start the core stack: `docker compose up -d` (no demo overlay).
2. Install node_exporter on each authorized host — bare metal (recommended:
   systemd unit, no container-host-mounts needed) or container; see
   `docs/optional-integrations/additional-hosts.md`.
3. Declare host targets in `config/prometheus/hosts/<fleet>.yml` (copy
   `example.yml.example`; the `host` label is REQUIRED — it is the schema
   every dashboard queries).
4. Optionally declare service endpoints for Blackbox probing in
   `config/prometheus/targets/<set>.yml` (copy `http.yml.example`; the
   shipped example is inert — RFC 5737 documentation addresses only). Use
   `https://` URLs to also get TLS certificate-expiry metrics.
5. Apply: file_sd targets auto-refresh within 15 s; for config/rule edits
   run `docker compose restart prometheus` (the lifecycle API is
   intentionally disabled — see ADR 005).
6. Verify with the Monitoring Health and Service & Backup Health
   dashboards, then adapt alert thresholds (`config/prometheus/rules/`) to
   your baselines. Every rule links a runbook (`docs/alert-runbooks.md`).

Optional modules (GPU, Docker workloads) are documented in
`docs/optional-integrations/` — none is required for the core stack.
Service probing and Alertmanager ARE core (the null-receiver invariant
means no delivery is configured by default — see
`docs/decisions/003-alerting-scope.md`).

## Startup / shutdown behavior

- `restart: unless-stopped` on all services; Grafana waits for Prometheus
  to be healthy (`depends_on: service_healthy`).
- Graceful stop: `docker compose stop` (SIGTERM; Prometheus flushes; no
  data loss expected for the last scrape window).
- Boot: Docker's own restart policy brings the stack back after host
  reboot. Prometheus replays its WAL on start; retention flags bound disk
  use (`PROM_RETENTION_TIME` / `PROM_RETENTION_SIZE` in `.env`).

## Resource limits & least privilege (enforced, verified)

Every service carries explicit compose resource bounds and the same
hardening posture. The limits are verified as ACTUALLY APPLIED via
`docker inspect` (`HostConfig.Memory` / `HostConfig.NanoCpus`) by
`tests/run-coldstart.sh` — a compose file that says 1g is not a stack that
IS 1g.

| Service | mem_limit | cpus | read-only rootfs | Notes |
|---|---|---|---|---|
| prometheus | 1g | 1.0 | yes (+ `/tmp` tmpfs) | observed RSS ~120 MB at starter cardinality; headroom for retention + rule evaluation |
| grafana | 1536m | 1.0 | no (documented exception) | observed RSS ~830 MB incl. dashboards + query load; the image's startup/provisioning paths touch the root FS beyond `/tmp`; `/tmp` IS a bounded tmpfs; runs as the image's non-root uid 472 |
| alertmanager | 256m | 0.5 | yes (+ `/tmp` tmpfs) | routing/grouping process; tiny at starter scale |
| blackbox-exporter | 128m | 0.25 | no (documented exception) | image default user is root inside the namespace; binds an unprivileged port and needs no capabilities; ALL caps dropped + no-new-privileges, so it cannot escalate or reacquire privilege; `/tmp` IS a bounded tmpfs; config mount is read-only |
| fixture-exporter (demo) | 128m | 0.25 | yes (+ `/tmp` tmpfs) | default collectors disabled; thin textfile server |
| probe-target (demo) | 64m | 0.25 | yes (+ `/tmp` tmpfs) | busybox httpd serving a static synthetic page; container-network only, no published port |

Every service (including the two exceptions) runs with
`no-new-privileges:true` and `cap_drop: [ALL]`. The two read-only-rootfs
exceptions are honest and bounded: both still get a tmpfs `/tmp`, both
drop ALL capabilities, and neither can escalate. Sizing rationale: SMB
reference workload — a handful of hosts, one Prometheus, one Grafana;
raise the bounds (and re-run cold-start verification) before adding
cardinality-heavy workloads.

## Verifying a deployment (do this, don't assume)

```bash
curl -sf http://127.0.0.1:9090/-/healthy                      # Prometheus up
curl -sf http://127.0.0.1:9090/api/v1/targets | python3 -m json.tool | grep -A2 health
curl -sf http://127.0.0.1:3000/api/health                     # Grafana up
curl -sf http://127.0.0.1:9093/-/healthy                      # Alertmanager up
curl -sf http://127.0.0.1:9115/-/healthy                      # Blackbox Exporter up
curl -sf -u admin:$(grep '^GRAFANA_ADMIN_PASSWORD=' .env | cut -d= -f2-) \
     http://127.0.0.1:3000/api/search?type=dash-db            # dashboards provisioned
```

Then confirm end-to-end: a dashboard panel must show CURRENT data for a
target you know is running. A green `/api/health` proves nothing about
dashboards — see `docs/troubleshooting.md`.

## Upgrades and rollback

- Version policy: every image is pinned to an exact verified tag
  (`docs/decisions/006-version-and-release-policy.md`); Prometheus is
  pinned to the supported LTS line (3.13.x).
- Upgrade = change the pinned tag in `compose.yaml` (and the pinned-image
  references in `scripts/check` / `tests/run-negative.sh` /
  `tests/run-integration.sh` / `scripts/backup.sh` / `scripts/restore.sh`
  if those images move), then `docker compose pull && docker compose up -d`.
- Rollback = revert the tag and `up -d`; Prometheus data is forward- and
  backward-compatible within TSDB v3 for the pinned version range, but take
  a backup first (`scripts/backup.sh`) for anything beyond a patch bump.
- Re-run `scripts/check` after any upgrade (config/rule compatibility is
  validated before you trust a dashboard).

## Resource requirements (observed 2026-12-17, isolated demo stack)

| Component | Observed RSS | Limit | Notes |
|---|---|---|---|
| Prometheus | ~120 MB | 1g | grows with cardinality; retention caps disk |
| Grafana | ~830 MB | 1536m | provisioning + five core dashboards (six in demo mode) + query load; upper bound, not idle |
| Alertmanager | ~25 MB | 256m | null-receiver config; tiny |
| Blackbox Exporter | ~15 MB | 128m | event-driven prober |
| node_exporter ×2 | ~30 MB each | 128m | fixture exporter + (real mode) hosts |
| probe-target (demo) | ~5 MB | 64m | busybox httpd, static page |

Disk: images ~0.5 GB compressed download (~2.1 GB extracted: prometheus
~400 MB, grafana ~1.5 GB, node_exporter ~44 MB, alertmanager ~30 MB,
blackbox ~40 MB, busybox ~5 MB); metrics up to `PROM_RETENTION_SIZE`
(default 2 GB); fixtures ~0.8 MB committed.
