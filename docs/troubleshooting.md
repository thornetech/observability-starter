# Troubleshooting

## The structured approach (use it in order)

1. **Confirm the intended target** — which host/job/dashboard/panel? What
   did you expect to see?
2. **Reproduce the symptom** — same browser, same time range, same panel.
3. **Check the relevant component** — walk the data path below from the
   failing side.
4. **Trace the complete data path** — every link can fail independently;
   a healthy link proves nothing about its neighbors.
5. **Apply an appropriate correction** — smallest change that fixes the
   broken link.
6. **Verify the original user-visible symptom** — the panel, not just the
   API. **Backend ingestion success ≠ dashboard success**; an `/api/health`
   green light or `up=1` target proves nothing about what you see in
   Grafana.
7. **Confirm unrelated functionality remains healthy** — re-run
   `scripts/check` (and the integration suite if you touched a running
   stack) before declaring victory.

## The data path (walk it link by link)

```
collector running → exposition valid → scrape succeeds (up=1) →
series fresh (not stale) → query/rule evaluates → datasource reachable →
provisioned dashboard loads → panel query returns → panel renders
```

Quick triage commands (demo ports shown; adjust to yours):

```bash
# link 1-3: is anything being scraped?
curl -s http://127.0.0.1:9090/api/v1/targets | python3 -m json.tool | grep -E '"health"|"scrapeUrl"|lastError'
# link 4: is a specific series fresh?
curl -s 'http://127.0.0.1:9090/api/v1/query?query=count(node_boot_time_seconds)'
# link 5: does the panel's PromQL evaluate? (copy expr from panel inspect)
curl -s 'http://127.0.0.1:9090/api/v1/query' --data-urlencode 'query=up'
# link 6: datasource + dashboards provisioned?
curl -s -u admin:$PW http://127.0.0.1:3000/api/datasources
curl -s -u admin:$PW 'http://127.0.0.1:3000/api/search?type=dash-db'
# stack components (loopback ports)
curl -s http://127.0.0.1:9093/-/healthy   # Alertmanager
curl -s http://127.0.0.1:9115/-/healthy   # Blackbox Exporter
curl -s 'http://127.0.0.1:9090/api/v1/query' --data-urlencode 'query=probe_success'
```

## Symptom → likely cause → check

### Dashboard shows no data
1. Time range wrong (dashboard set to a window before data existed) — set
   "Last 1 hour" / press Refresh.
2. Panel query returns nothing but Prometheus has the series — inspect the
   panel's expression; check label matchers (`host=` schema!), `$__all`
   handling, and the empty-label-set trap (`sum(a*b)` yields nothing, not
   zero, when a metric is absent).
3. Datasource missing/misnamed — `GET /api/datasources` must show
   `obs01-prom`; provisioned dashboards reference that uid exclusively.
4. Dashboard not provisioned — `GET /api/search?type=dash-db`; check
   provisioning files and Grafana logs (`docker compose logs grafana`).
5. Wrong folder/fleet selected in a variable-driven dashboard.

### Datasource unavailable
- Prometheus unhealthy: `docker compose ps`, `docker compose logs prometheus`,
  `curl http://127.0.0.1:9090/-/healthy`.
- Network: Grafana reaches Prometheus by compose service name
  (`http://prometheus:9090`) — if you moved Prometheus out of compose, edit
  the provisioned datasource URL.

### Collector stopped
- `up{job=...} == 0` on the Monitoring Health dashboard + a
  `CollectorTargetDown` alert after 2 m. Check the exporter process/container,
  its port, and firewall rules between Prometheus and the host.
- Remember: when a target vanishes, Prometheus marks its series **stale** —
  panels gap; they do not show zeros. A flat line at zero usually means the
  series exists but the underlying counter stopped moving.

### Probe failure vs collector failure (ServiceEndpointDown vs CollectorTargetDown)
- `ServiceEndpointDown` (`probe_success == 0`): the Blackbox probe RAN and
  the declared endpoint failed it. Check the endpoint itself (process,
  dependency, TLS handshake, firewall between the exporter container and
  the target). `docs/alert-runbooks.md#serviceendpointdown`.
- `CollectorTargetDown` (`up == 0` on the blackbox-http job): the
  EXPORTER is unreachable — the probe never ran; `probe_success` series go
  absent (gaps), not zero. Check the exporter container/port.
- The two are deliberately disjoint: a failed probe is not a down
  exporter and vice versa (unit-proven in
  `config/prometheus/tests/obs01-service-alerts.test.yml`).
- No targets declared → no probe series → every service rule stays inert
  (absence is never a probe result).

### Backup alerts fired (or "why is nothing backup-related firing?")
- The four backup facts are separate signals — read them separately:
  exit code (`BackupJobFailed`), destination availability
  (`BackupDestinationUnavailable`), success age (`BackupStale`),
  VERIFIED-restore age (`BackupRestoreVerificationStale`). A job can be
  exit-0 with a stale verified restore — that is a real finding, not a
  false positive. Runbooks: `docs/alert-runbooks.md` (backup sections).
- Nothing firing at all usually means telemetry was never emitted:
  `scripts/backup.sh`/`restore.sh` only write `obs01_backup_*` metrics with
  `--metrics-dir=<node_exporter textfile dir>`. Zero-vs-absent is
  deliberate: an unconfigured installation is inert, never alerted.
- `BackupTelemetryMissing` fires ONLY for a DECLARED job
  (`obs01_backup_job_expected == 1`) that went silent.

### A warning never arrived although the condition is true
- Check inhibition: Alertmanager suppresses a warning-tier alert's
  DELIVERY while its paired critical tier is active for the same entity
  (`alert_group` + host/mountpoint/instance). Inspect with:
  `docker run --rm --network host --entrypoint /bin/amtool prom/alertmanager:v0.35.1 alert query --alertmanager.url=http://127.0.0.1:9093 --inhibited`
  or the Service & Backup Health dashboard's "alerts by state" panel
  (`suppressed` = silenced OR inhibited).
- Also check the receiver: the shipped config is `null` — alerts are
  evaluated and visible in Prometheus/Alertmanager but DELIVERED nowhere
  by design (`docs/decisions/003-alerting-scope.md`).

### Incorrect metric names
- Demo/real label contract: host-level metrics need a `host` label (real
  mode: set it in file_sd `labels:`; demo: fixtures embed it). GPU panels
  expect `DCGM_FI_DEV_*` names — a different exporter's names (e.g.
  `nvidia_smi_*`) will not match without relabeling or a dashboard change.

### Missing host
- Is it in file_sd (`config/prometheus/hosts/*.yml`)? Did you reload
  (restart Prometheus, or wait for the file_sd refresh)? Is its exporter reachable from the
  Prometheus container (compose network vs LAN routing)?
- Intentional absence in demo: the scenario takes demo-node-03 offline
  cycles 56–71 — that is the fixture working, not a fault.

### Time synchronization issues
- Clock skew between host and Prometheus shows as gaps, duplicated samples,
  or "timestamp out of order" log lines. Check NTP on exporters and the
  Prometheus host; compare `node_boot_time_seconds` sanity (uptime stats
  should be plausible).

### Incorrect time range
- Panels respect the dashboard time picker; a "now-5m" range with a 15 s
  scrape and 5 m rule windows can legitimately look empty. Widen to 1 h
  before concluding breakage.

### Provisioning failures
- `docker compose logs grafana | grep -i provision` — YAML errors in
  `config/grafana/provisioning/` are logged and skipped; fix and wait for
  the 30 s provider interval (or restart Grafana).
- Dashboard JSON errors surface the same way; the offline validator catches
  most of them before they ever reach Grafana: `python3
  scripts/validate-dashboards.py`.

### Persistent volume permission problems
- After a manual restore or volume copy, Prometheus may fail with permission
  errors on `/prometheus` — the image runs as `nobody`. `scripts/restore.sh`
  fixes ownership automatically (queries the image uid; doesn't guess).
- Symptom: Prometheus container restarts with "permission denied" writing
  the TSDB; `docker compose logs prometheus`.

### Stale observations / frozen panels
- Values stop changing while `up` stays 1: the exporter is serving a stale
  file (demo: replay died — check `fixtures/run/replay.log` and the pid;
  real: the collector's source stopped updating, e.g. a failed poll loop).
- The freshness story is deliberate: absence goes stale (gaps), frozen
  sources keep serving old values — dashboards can't distinguish those two
  by themselves, which is why the health dashboard shows liveness gauges
  and the demo has `obs01_fixture_fleet_up`.
- Demo endgame: when the timeline is exhausted, replay
  RETIRES the served file — demo timeseries go stale and panels gap BY
  DESIGN. Stat panels use Grafana `lastNotNull`: a tile holds its last
  value once the series goes stale — that is display behavior, not live
  data; liveness comes from the freshness/liveness gauges (Fleet data age,
  fixture fleet up), never from a stat tile alone. Re-run
  `scripts/demo-up.sh` (or start replay with `--loop`) for another pass.

### Container restart behavior
- `restart: unless-stopped` means Docker restarts crashed containers and
  brings the stack back after host reboot (when the Docker service is
  enabled). It does NOT mean your *application* recovered correctly — verify
  with the end-to-end checks in `docs/deployment.md` after any restart.
- Prometheus replays its WAL on start; expect a short "replay" period where
  queries may lag slightly.

## When you're stuck

Re-run the suites — they encode the known-good behavior:

```bash
scripts/check                    # unit-level gate (~5 s)
bash tests/run-integration.sh    # full data path against the running demo
bash tests/run-negative.sh       # proves the validators catch defects
bash tests/run-scenarios.sh      # the 6-scenario failure/recovery catalog (~20-25 min)
```

If a test fails, the failure output names the link in the data path that
broke. Fix that link, re-run from step 1 of the structured approach.