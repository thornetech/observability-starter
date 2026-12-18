# Alert runbooks — observability-starter

One section per alert rule, 1:1, in both directions: every rule in
`config/prometheus/rules/*.yml` (and the demo-guarded rules in
`config/demo/rules-demo/`) has a section here, linked from the rule's
`runbook:` annotation; every alert-shaped section here maps to a rule.
`scripts/check-runbooks.py` enforces the mapping in the quality gate, so
the catalog cannot drift from the rules silently.

These runbooks are written for the reference SMB pattern this repository
ships: a small Linux fleet monitored with node_exporter, optional Blackbox
HTTP(S) probing of declared endpoints, and an optional backup pipeline whose
telemetry is emitted by `scripts/backup.sh` / `scripts/restore.sh` with
`--metrics-dir`. Thresholds are EXAMPLES — each section ends with the
rationale and what to tune.

## How to use this catalog

1. An alert fires → open its section (the annotation on the alert links
   here directly: `runbook: docs/alert-runbooks.md#<slug>`).
2. Run the **verify & diagnose** queries/commands first. They are all
   read-only and safe at 3 a.m.
3. **Safe remediation** lists bounded, reversible actions. Nothing in this
   catalog performs or suggests automated destructive commands (no
   `rm -rf`, no volume deletion, no firewall changes) — recovery actions
   that touch data are explicitly gated behind verification steps.
4. **Escalate when** tells you when a local fix is not enough and who/what
   comes next. **Recovery verification** tells you how to prove resolution
   beyond the alert clearing itself.
5. Inhibition context: Alertmanager suppresses warning-tier delivery while
   a paired critical tier is active for the same entity (`alert_group` +
   `host`/`mountpoint`/`instance` matching —
   `config/alertmanager/alertmanager.yml`). If you expected a warning and
   did not get one, check whether its critical sibling is active.

Severity model: `critical` = act now (service/data at risk); `warning` =
act this business day (trend or single-tier degradation). Repeat intervals
and grouping are configured in Alertmanager; with the shipped `null`
receiver nothing is delivered externally — inspect live alerts with
`amtool alert query --alertmanager.url=http://127.0.0.1:9093` or the
Alertmanager UI on its loopback port.

## HostHighCpuUtilization

- **Rule**: `config/prometheus/rules/obs01-alerts.yml` — usage > 85%
  sustained 5m. Labels: `severity=warning`, `alert_group=cpu`.
- **What happened**: average CPU utilization across the host's cores has
  exceeded 85% for five consecutive minutes.
- **Why it matters**: sustained >85% CPU means lost headroom — latency on
  co-located services rises first, and the critical tier (95%) is close.
  For an SMB this is usually "something is wrong" rather than "we need
  more capacity", unless a planned workload explains it.
- **Likely causes**: runaway/looping process; crypto-miner compromise;
  backup or index job overlapping peak traffic; a VM host overcommitted by
  its hypervisor; log-storm triggering application-level retries.
- **Verify & diagnose** (read-only):
  - `top -b -n1 | head -20` or `ps -eo pid,pcpu,pmem,etime,comm --sort=-pcpu | head` on the host — who is burning CPU and for how long (`etime`).
  - `PromQL: topk(5, node_cpu_seconds_total{host="<host>",mode!="idle"})` by name is not available (counters are per-cpu/mode); use per-process tools above. Dashboard: *Host details* → CPU panel for the trend.
  - Check correlation: did utilization step-change (process) or ramp (load)? A ramp with rising `node_load1` on the *Host details* dashboard suggests queued work, not a spin loop.
- **Safe remediation**: identify the process; if it is a legitimate batch
  job, confirm it can finish or reschedule it off-peak. If it is
  unidentified and suspicious, capture evidence (`ps`, `/proc/<pid>/cmdline`,
  network connections) before restarting anything, and follow the
  incident-response path — do not reboot a potentially compromised host
  without preserving evidence.
- **Escalate when**: utilization stays >95% (the critical sibling fires and
  inhibits this warning), services on the host start timing out, or the
  cause cannot be identified within one business day.
- **Recovery verification**: usage returns below the threshold for a full
  `for:` window (5m); the alert clears in the Alertmanager UI; the *Host
  details* CPU trend shows normalization, not a flapping edge.
- **Threshold rationale & tuning**: 85% for 5m is a headroom signal, not a
  crisis. Busy batch hosts may run at 90%+ by design — raise the threshold
  or exclude the host via `node` target labels only after you understand
  its baseline (`avg by (host)` smooths per-core spikes).

## HostHighCpuUtilizationCritical

- **Rule**: `config/prometheus/rules/obs01-alerts.yml` — usage > 95%
  sustained 2m. Labels: `severity=critical`, `alert_group=cpu`. Inhibits
  `HostHighCpuUtilization` for the same host while active.
- **What happened**: the host is saturated; co-located services are very
  likely already degrading.
- **Why it matters**: at >95% the kernel is spending most cycles on
  scheduling; SSH/console access can become slow, and latency-sensitive
  workloads queue. This is the "act now" tier.
- **Likely causes**: same as the warning tier, but the situation has
  progressed — spin loop, fork bomb, hypervisor steal time, or a workload
  that was supposed to be bounded is not.
- **Verify & diagnose**: same commands as the warning tier, plus
  `PromQL: node_load1{host="<host>"}` (queue depth) and, on VMs, hypervisor
 -side steal time. The *Host details* dashboard shows the 97%+ plateau
  shape (sustained vs spiky).
- **Safe remediation**: bound the offender (nice/cgroup/stop the specific
  process after evidence capture), move load if a second host exists, or
  scale up. Never kill database or backup processes mid-write without a
  recovery plan.
- **Escalate when**: the host is unreachable after saturation (then
  `CollectorTargetDown` for that host takes over), or saturation exceeds
  your response window — page the on-call owner per your escalation policy.
- **Recovery verification**: usage < 95% for a full 2m window; the warning
  sibling un-inhibits (delivery resumes if it is still above 85%); no
  user-facing latency reports remain.
- **Threshold rationale & tuning**: 95%/2m pages; 85%/5m informs. The pair
  is deliberate: the critical tier's shorter `for:` reacts faster, and its
  inhibition of the warning keeps one incident to one notification stream.

## HostLowMemoryAvailable

- **Rule**: `config/prometheus/rules/obs01-alerts.yml` — available memory
  < 10% of total sustained 5m. Labels: `severity=warning`.
- **What happened**: the host is running out of reclaimable memory.
- **Why it matters**: Linux will start reclaiming hard (page cache thrash)
  and, worst case, the OOM killer picks victims — for an SMB file or
  database server, an OOM kill can mean data-layer downtime.
- **Likely causes**: memory leak in an application; cache growth (page
  cache is NOT counted in `MemAvailable` — this rule is about real
  pressure); a workload added without re-sizing; swap thrash preceding
  OOM.
- **Verify & diagnose**:
  - `free -h` and `PromQL: node_memory_MemAvailable_bytes{host="<host>"} / node_memory_MemTotal_bytes{host="<host>"} * 100`.
  - `PromQL: node_memory_SwapFree_bytes{host="<host>"}` — falling swap free + low available = thrash imminent.
  - Per-process: `ps -eo pid,rss,comm --sort=-rss | head`.
  - OOM history: `dmesg | grep -i 'oom\|killed process' | tail` (read-only).
- **Safe remediation**: identify the growing process; restart it during a
  low-traffic window if it is leaking (capture evidence first); add swap or
  memory if the workload is legitimate and growing.
- **Escalate when**: available memory approaches single digits, the OOM
  killer has fired, or a database/cache service is being evicted.
- **Recovery verification**: available memory back above 10% for a full 5m
  window; no new OOM events in `dmesg`; swap free stable.
- **Threshold rationale & tuning**: 10% is aggressive-but-standard for
  small hosts (the kernel needs headroom for burst allocations and page
  cache). Hosts with large fixed caches may warrant 5–8% — measure your
  baseline before tuning. A single-sample dip does NOT fire (5m sustain).

## HostFilesystemSpaceLow

- **Rule**: `config/prometheus/rules/obs01-alerts.yml` — usage > 90%
  sustained 10m on a real filesystem (tmpfs/overlay/squashfs excluded).
  Labels: `severity=warning`, `alert_group=filesystem`. Inhibited by
  `HostFilesystemSpaceCritical` for the same host/mountpoint.
- **What happened**: a mounted filesystem crossed 90% full and stayed
  there for 10 minutes.
- **Why it matters**: at >90% most workloads start failing writes
  (databases refuse, logs truncate, package operations break). The 10m
  window filters transient cleanup cycles.
- **Likely causes**: log growth without rotation; a runaway directory
  (spools, uploads, temp); backup staging left behind; a deleted-but-open
  file holding space (`lsof +L1`).
- **Verify & diagnose**:
  - `df -h <mountpoint>` and `PromQL: node_filesystem_avail_bytes{host="<host>",mountpoint="<mp>"} / node_filesystem_size_bytes{host="<host>",mountpoint="<mp>"} * 100`.
  - Biggest consumers: `du -xh <mountpoint> 2>/dev/null | sort -rh | head -15` (read-only; `-x` stays on one filesystem).
  - Deleted-but-open: `lsof +L1 | head` — space frees only when the
    holding process restarts.
- **Safe remediation**: rotate/compress logs, archive old data to the
  backup destination, or extend the filesystem (LVM/cloud volume growth).
  Do NOT delete files you did not create without confirming they are
  regenerable — especially anything under database or spool directories.
- **Escalate when**: usage crosses 95% (critical sibling fires and
  inhibits this warning), writes are already failing, or growth rate
  implies exhaustion within days (see `HostFilesystemPredictedExhaustion`).
- **Recovery verification**: usage back below 90% for a full 10m window;
  `df -h` confirms; any service that failed writes during the incident is
  re-checked (queue drain, integrity checks).
- **Threshold rationale & tuning**: 90%/10m balances early warning against
  noise from cleanup cycles. Fleet-wide policy may set 80% for data
  filesystems — per-host tuning via recorded rules is out of scope for the
  starter; adjust the threshold in the rule file after measuring baselines.

## HostFilesystemSpaceCritical

- **Rule**: `config/prometheus/rules/obs01-capacity-alerts.yml` — usage
  > 95% sustained 5m. Labels: `severity=critical`,
  `alert_group=filesystem`. Inhibits `HostFilesystemSpaceLow` for the same
  host/mountpoint while active.
- **What happened**: the filesystem is within 5% of full — write failures
  are imminent or already happening for anything that needs contiguous
  headroom.
- **Why it matters**: databases, mail systems, and log pipelines fail hard
  at ~98–100%. For an SMB this is a same-hour fix, not a next-day one.
- **Likely causes**: the warning-tier causes progressed; a sudden dump
  (core dumps, oversized upload, backup staging explosion).
- **Verify & diagnose**: same as `HostFilesystemSpaceLow`, plus check what
  changed in the last hours: `du -xh --max-depth=2 <mountpoint> | sort -rh | head`,
  and service logs for write errors (`No space left on device`).
- **Safe remediation**: immediate, bounded: rotate the largest log, move
  (don't delete) the largest growable directory to the backup destination,
  or grow the filesystem. Preserve evidence of what filled the disk —
  deleting the cause blind loses the diagnosis.
- **Escalate when**: the filesystem is a data layer (database, mail) and
  writes are failing, or free space cannot be reclaimed fast enough —
  treat as an availability incident.
- **Recovery verification**: usage below 95% (and ideally below the 90%
  warning tier) for a full 5m window; dependent services verified
  healthy; the inhibited warning un-inhibits if still >90%.
- **Threshold rationale & tuning**: 95%/5m is the page tier; the 10-minute
  gap between tiers (`for:` 5m vs 10m) gives the critical tier priority.
  Filesystems with guaranteed burst headroom may tune later; measure first.

## HostFilesystemPredictedExhaustion

- **Rule**: `config/prometheus/rules/obs01-capacity-alerts.yml` —
  `predict_linear(avail[6h], 7d) < 0` AND current usage > 70% AND ≥ 12
  samples in the window, sustained 10m. Labels: `severity=warning`,
  `alert_group=filesystem`.
- **What happened**: linear projection of available space over the last 6
  hours reaches zero within 7 days — on a disk that is already >70% full.
- **Why it matters**: this is the capacity-planning signal that turns
  "disk filling up" into "disk fills on approximately <date>". Acting now
  is cheap (rotate, archive, grow); acting at 95% is an incident.
- **Likely causes**: sustained growth without a cliff: log accumulation,
  user data growth, backup staging creep, metrics/TSDB growth.
- **Verify & diagnose**:
  - Diagnostic projection (the runbook query the rule's description points
    at): `predict_linear(node_filesystem_avail_bytes{host="<host>",mountpoint="<mp>"}[6h], 7*86400) / 86400` → seconds-of-runway per day scale; or in days:
    `predict_linear(...[6h], 7*86400) / node_filesystem_size_bytes{...} * 100` as percent-of-size remaining in 7 days.
  - Growth rate: `deriv(node_filesystem_avail_bytes{host="<host>",mountpoint="<mp>"}[6h])` (bytes/second, negative = filling).
  - Sanity-check the trend on the *Infrastructure overview* → capacity
    panel before acting on a single window.
- **Safe remediation**: find the growing directory (`du -xh` deltas over
  days, or `find <mp> -xdev -type f -mmin -1440 -size +100M` for recent
  large files); rotate/archive/grow as per the warning tier. A one-time
  cleanup flattens the slope and the rule clears on its own.
- **Escalate when**: projected runway is under 48 hours (treat as
  emergency — the level rules will take over), or growth is unexplained
  (possible ransomware staging / rogue process — involve the
  incident-response path).
- **Recovery verification**: the projection turns positive (cleanup or
  growth stopped); usage trend flat on the dashboard; schedule a
  follow-up review in a week to confirm the slope stayed flat.
- **Threshold rationale & tuning**: the 70% usage guard exists because a
  nearly-empty disk growing fast is not a crisis, and `predict_linear` on
  short/noisy windows produces meaningless slopes — the ≥12-sample floor
  (~3 minutes at 15s scrape) keeps it inert until a slope is real. The 6h
  lookback reflects the LAST 6 HOURS; on young stacks or after exporter
  restarts the window is shorter and projections less reliable. Tune the
  lookback and sample floor to your scrape interval before relying on this
  rule.

## CollectorTargetDown

- **Rule**: `config/prometheus/rules/obs01-alerts.yml` — `up == 0`
  sustained 2m. Labels: `severity=critical`. Inhibits host-bearing
  warning-tier alerts for the same `host` while active (Alertmanager
  rule (a)).
- **What happened**: a scrape target (node_exporter, the fixture exporter,
  Alertmanager, blackbox-exporter, or Prometheus itself) stopped
  responding. Its metrics are STALE, not zero — dashboards show gaps.
- **Why it matters**: you are blind on that target until it returns. For
  host targets, every host-level rule for that host is now meaningless
  (absent series, not healthy zeros) — this alert is why the inhibition
  rule exists: downstream warnings about a dead collector are noise.
- **Likely causes**: exporter process dead/crashed; host rebooted or
  network-partitioned; firewall change; port conflict; certificate/TLS
  mismatch on the scrape path (rare at SMB scale).
- **Verify & diagnose**:
  - `PromQL: up{job="<job>",instance="<instance>"}` history — when did it
    flip? Correlate with `node_boot_time_seconds` absence (host rebooted?)
    on the *Monitoring health* dashboard (target-up panel).
  - On the target host: `systemctl status node_exporter` (or `docker ps`
    for containerized exporters), `curl -s localhost:9100/metrics | head`.
  - From the Prometheus host: `curl -s http://<target>:9100/metrics | head`
    — distinguishes "exporter down" from "network path down".
- **Safe remediation**: restart the exporter service (`systemctl restart
  node_exporter`) or container; fix the network/firewall rule that changed.
  Do not "fix" by disabling the alert.
- **Escalate when**: the target is a whole host that is unreachable
  (availability incident), or the exporter cannot be brought back within
  your response window.
- **Recovery verification**: `up == 1` for a full scrape cycle; the target
  reappears in `PromQL: up` queries; stale gaps on dashboards fill in;
  inhibited warnings un-inhibit (and re-evaluate on their own merits).
- **Threshold rationale & tuning**: 2m covers ~8 missed scrapes at 15s —
  survives brief GC pauses/host hiccups without masking real downtime.
  Slower scrape intervals warrant a longer window (multiple missed
  scrapes, not a fixed 2m).

## FleetTelemetryMissing

- **Rule**: `config/prometheus/rules/obs01-alerts.yml` —
  `absent(node_boot_time_seconds{job="node"}) and on() count(up{job="node"}) > 0`,
  sustained 2m. Labels: `severity=critical`. Inert while no node targets
  are configured (fresh-clone guard).
- **What happened**: node targets EXIST in file_sd discovery, the scrape
  job is configured, but not a single host metric (`node_boot_time_seconds`)
  is being scraped.
- **Why it matters**: this is the "monitoring is silently dead" alert —
  every host dashboard and rule depends on that one series family. A
  misconfigured discovery glob or a firewall change between Prometheus and
  the whole fleet produces exactly this shape.
- **Likely causes**: file_sd glob broken (targets moved/renamed);
  Prometheus can't reach the exporter subnet; exporters all changed port;
  a bad relabel dropping the series.
- **Verify & diagnose**:
  - `PromQL: up{job="node"}` — if targets show `up==1` but no
    `node_boot_time_seconds`, the scrape path works and the exporter is
    broken/misconfigured; if `up` is empty too, discovery is broken.
  - Prometheus UI → Status → Targets: what does the job actually list?
  - Check the file_sd files exist and parse: the node job reads
    `config/prometheus/hosts/*.yml` (container path `/etc/prometheus/hosts/`).
- **Safe remediation**: fix discovery (restore/move target files into the
  glob), fix reachability (firewall/route), or fix the exporters. Never
  silence this rule to "stop the noise" — it is the canary for the whole
  fleet.
- **Escalate when**: fleet-wide telemetry cannot be restored within the
  response window (blind period grows — treat as a monitoring outage with
  its own timeline).
- **Recovery verification**: `node_boot_time_seconds` present for every
  expected host; the *Monitoring health* dashboard fleet panels fill in;
  this alert clears.
- **Threshold rationale & tuning**: 2m avoids flap during file_sd refresh
  (15s) and brief Prometheus restarts. The `on()` empty-match shape is
  deliberate: it fires on fleet-level absence regardless of per-host
  labels, and stays inert on a fresh clone with zero node targets.

## ServiceEndpointDown

- **Rule**: `config/prometheus/rules/obs01-service-alerts.yml` —
  `probe_success == 0` sustained 2m. Labels: `severity=critical`.
- **What happened**: Blackbox Exporter successfully ran the probe against
  a declared endpoint, and the endpoint FAILED it (connection refused,
  timeout, non-2xx). This is a probe failure — the exporter itself is
  reachable (`up == 1`); if the exporter were down, `up == 0` and
  `CollectorTargetDown` fires instead. The two are deliberately distinct.
- **Why it matters**: for a declared service (customer-facing URL, API,
  internal app) this is user-visible downtime. The distinction from
  CollectorTargetDown tells you immediately whether to look at the
  service or at the monitoring path.
- **Likely causes**: service process down/crashed; dependency outage the
  service depends on; TLS handshake failure (expired cert → probe fails);
  firewall now blocking the prober; the endpoint moved/renamed.
- **Verify & diagnose**:
  - Probe detail: `PromQL: probe_success{instance="<url>"}` plus
    `probe_http_status_code`, `probe_ssl_earliest_cert_expiry` for the
    same instance — the status code distinguishes 5xx (service up, broken)
    from connection failure.
  - Manual: `curl -sv -o /dev/null <url>` from any host on the probe path
    (the probe runs FROM the blackbox-exporter container — network
    namespace matters).
  - Service-side: process status and logs on the endpoint host.
- **Safe remediation**: restart the service; fix the failing dependency;
  renew an expired certificate (see the TLS runbooks); restore the firewall
  rule. If the endpoint was intentionally decommissioned, remove it from
  the target file (`config/prometheus/targets/*.yml`) — do not leave a
  dead target alerting forever.
- **Escalate when**: the endpoint is customer-facing and cannot be
  restored within the response window, or the cause is a dependency you
  don't own (contact that owner with the probe evidence).
- **Recovery verification**: `probe_success == 1` for a full 2m window;
  `curl` confirms from outside; any queued work at the service drains.
- **Threshold rationale & tuning**: 2m tolerates ~8 probe failures at the
  default 15s scrape — enough to survive brief restarts, fast enough for
  user-visible downtime. Endpoints with slow maintenance windows may need
  per-target `for:` overrides via separate rule files — measure first.

## ServiceHighLatency

- **Rule**: `config/prometheus/rules/obs01-service-alerts.yml` —
  `probe_duration_seconds > 2` sustained 5m. Labels: `severity=warning`.
- **What happened**: the probed endpoint answers, but slowly — full probe
  round-trip (DNS+connect+TLS+first byte) exceeds 2 seconds for 5 minutes.
- **Why it matters**: latency is the leading indicator of saturation
  (database load, GC storms, network degradation). Users experience it
  before they experience downtime; fixing it now is cheaper than the
  outage it predicts.
- **Likely causes**: backend dependency slow (DB queries, upstream APIs);
  resource saturation on the endpoint host (CPU/memory/IO); network
  path degradation; TLS handshake cost after config change; DNS slowness.
- **Verify & diagnose**:
  - `PromQL: probe_duration_seconds{instance="<url>"}` — trend and shape
    (step vs ramp vs flapping). Also `probe_http_duration_seconds` phases
    if the exporter config records them (connect vs TLS vs processing
    split localizes the delay).
  - Compare against a second probe of the same host from another vantage
    point (curl timing: `curl -w '%{time_namelookup} %{time_connect}
    %{time_appconnect} %{time_starttransfer}\n' -o /dev/null -s <url>`).
  - Endpoint host: the standard CPU/memory/IO runbooks.
- **Safe remediation**: address the slow dependency (index, cache warm,
  connection pool); shed load; move the endpoint or its dependency.
  Bounded and reversible — raising the probe timeout is NOT a fix (it
  hides the signal).
- **Escalate when**: latency grows toward probe timeouts (the endpoint
  will flip to `ServiceEndpointDown`), or users report slowness matching
  the probe trend.
- **Recovery verification**: `probe_duration_seconds` back under 2s for a
  full 5m window; user-perceived latency confirms.
- **Threshold rationale & tuning**: 2s is an EXAMPLE contract for a
  typical SMB web endpoint. Measure your real baseline
  (`quantile_over_time` on the probe series) and set the threshold at
  p95 × 1.5–2 — a threshold below normal variance pages on noise.

## TlsCertificateExpiringSoon

- **Rule**: `config/prometheus/rules/obs01-service-alerts.yml` —
  `(probe_ssl_earliest_cert_expiry - time()) < 14d and > 0`, sustained
  10m. Labels: `severity=warning`, `alert_group=tls-cert`. Inhibited by
  `TlsCertificateExpiringCritical` for the same target.
- **What happened**: the earliest-expiring certificate in the chain served
  by a probed HTTPS endpoint has under 14 days of validity left (and is
  not already expired — the `> 0` guard keeps "expired" in the critical
  tier only).
- **Why it matters**: expired certificates are user-visible outages
  (browser warnings, API clients failing hard) and often indicate a
  renewal process that doesn't exist or doesn't work. 14 days is the
  standard "fix this before it hurts" window.
- **Likely causes**: renewal automation missing/broken (certbot timer
  dead, ACME account issue); manually-managed cert with a forgotten
  expiry; a chain certificate (intermediate/CA) expiring before the
  leaf — the "earliest" metric catches chain certs too, by design.
- **Verify & diagnose**:
  - Which cert: `echo -n | openssl s_client -connect <host>:443 -servername <host> 2>/dev/null | openssl x509 -noout -dates -subject -issuer`
    — compare leaf vs chain expiry dates.
  - `PromQL: probe_ssl_earliest_cert_expiry{instance="<url>"}` — exact
    remaining seconds; the *Service & Backup health* dashboard shows days
    remaining per target.
  - Renewal automation: `systemctl status certbot.timer` or the ACME
    client's logs; check why the last renewal didn't run/succeed.
- **Safe remediation**: run the renewal path (certbot/ACME client) and
  verify the new cert is served; fix the automation that failed. If the
  endpoint uses a self-signed lab cert, this rule firing is expected
  noise — exclude that target from probing or document the exception
  (see `docs/configuration.md` for the TLS verification caveat).
- **Escalate when**: under 7 days (the critical tier takes over and
  inhibits this warning), or renewal automation is broken with no manual
  path.
- **Recovery verification**: `probe_ssl_earliest_cert_expiry` jumps to the
  new expiry (days-remaining panel resets); `openssl s_client` confirms
  the served cert; the alert clears without manual silence.
- **Threshold rationale & tuning**: 14d/10m warning + 7d/5m critical is
  the conventional SMB pair. Certificates with validity under 14 days
  (short-lived ACME profiles) need the warning threshold lowered below
  their lifetime — otherwise the warning tier is dead on arrival.

## TlsCertificateExpiringCritical

- **Rule**: `config/prometheus/rules/obs01-service-alerts.yml` —
  `(probe_ssl_earliest_cert_expiry - time()) < 7d` (no `> 0` guard:
  ALREADY-EXPIRED also lands here), sustained 5m. Labels:
  `severity=critical`, `alert_group=tls-cert`. Inhibits
  `TlsCertificateExpiringSoon` for the same target.
- **What happened**: the served certificate expires within 7 days — or
  has already expired (the expired case is critical, not "soon").
- **Why it matters**: this is hours-to-days before user-visible failure
  for the probed endpoint (or it is already failing for clients that
  enforce validation). Same-hour/next-morning fix depending on runway.
- **Likely causes**: the soon-tier causes progressed; renewal automation
  failed silently over two weeks; an intermediate CA cert expired (check
  the issuer, not just the leaf).
- **Verify & diagnose**: same as the soon tier, plus confirm client-side
  impact: `curl -v https://<host>` from an enforcing client — expired
  chains fail hard here even when browsers would soft-warn.
- **Safe remediation**: renew NOW (automation run + verify served cert);
  if renewal is impossible short-term, consider a temporary
  re-issue path (CA rollback is NOT an option — never suggest reverting
  to an expired cert). For already-expired certs: treat as an active
  incident for every client of that endpoint.
- **Escalate when**: runway < 24h, or the endpoint is customer-facing and
  renewal is blocked (page per escalation policy — this was supposed to be
  caught at the 14d tier; find out why it wasn't actioned).
- **Recovery verification**: served cert expiry > 7d out (panel resets);
  `curl` validates cleanly; the inhibited warning tier un-inhibits and
  stays quiet (its condition is now false).
- **Threshold rationale & tuning**: 7d/5m critical. The missing `> 0`
  guard is deliberate: expired certs MUST page (the soon tier's guard
  would drop them into silence). Short-lived-cert fleets tune both TLS
  thresholds together.

## BackupJobFailed

- **Rule**: `config/prometheus/rules/obs01-backup-alerts.yml` —
  `obs01_backup_last_exit_code != 0` sustained 5m. Labels:
  `severity=critical`.
- **What happened**: the last run of the declared backup job exited with a
  non-zero status (the job's telemetry is emitted by
  `scripts/backup.sh --metrics-dir=<textfile dir>`).
- **Why it matters**: your most recent archive is suspect. For an SMB,
  "the backup failed" plus "we never tested a restore" is how a
  ransomware event becomes a business-ending event. This alert is the
  process-level half of that story; `BackupStale` covers "no success in
  36h" and `BackupRestoreVerificationStale` covers "restore never proven".
- **Likely causes**: destination unavailable (mount dropped, share
  credentials rotated, disk full on the NAS); source consistency error
  (database lock timeout during the dump); insufficient space in the
  staging area; the job's own bug/config drift after an update.
- **Verify & diagnose**:
  - `PromQL: obs01_backup_last_exit_code{backup_job="<job>"}` — the exit
    code itself; and the job's own log (wherever the operator redirects
    it — the starter's `scripts/backup.sh` writes to stdout/stderr).
  - Re-run the job manually in verbose mode and read the failure:
    `scripts/backup.sh --project=<p> --out=<stage>` (read-only until it
    writes the archive; inspect before replacing anything).
  - Cross-check `obs01_backup_destination_available{backup_job="<job>"}`
    — if 0, the destination runbook applies first.
- **Safe remediation**: fix the destination/permissions/space, then
  re-run the job. Do NOT delete the previous good archive to "make room"
  — the last successful archive is your fallback until a new one is
  verified.
- **Escalate when**: two consecutive runs fail, the cause is the backup
  infrastructure itself (NAS/array), or the last successful backup is
  aging past your RPO (watch `BackupStale` fire alongside).
- **Recovery verification**: a run exits 0 (telemetry: exit code back to
  0); the produced archive passes the job's own integrity check; ideally
  schedule/perform a restore test — that also clears
  `BackupRestoreVerificationStale`.
- **Threshold rationale & tuning**: 5m sustain avoids paging on a
  transient telemetry blip (the gauge persists between runs, so a
  failed run stays "visible" until the next success — the `for:` window
  only filters flapping collectors). Non-zero exit codes are never
  treated as absent/zero: the zero-vs-absent discipline means a missing
  series is a DIFFERENT problem (`BackupTelemetryMissing`), not a pass.

## BackupDestinationUnavailable

- **Rule**: `config/prometheus/rules/obs01-backup-alerts.yml` —
  `obs01_backup_destination_available == 0` sustained 5m. Labels:
  `severity=critical`.
- **What happened**: the backup job's last run (or health probe) reported
  the destination unreachable or unwritable.
- **Why it matters**: backups go to a destination — NAS mount, SMB share,
  object-storage bucket, or attached disk. When that destination is down,
  every backup run will fail until it returns, and any archive already
  staged there is unconfirmable. Destination loss + source loss in the
  same window is the worst-case SMB scenario.
- **Likely causes**: NAS/SMB share down or rebooted; mount dropped
  (stale NFS/SMB handle); credentials/permissions rotated; destination
  disk full; network path/firewall change; the destination host itself
  is down.
- **Verify & diagnose**:
  - Destination health: `showmount`/`smbclient -L`/vendor CLI as
    applicable; `df -h <mountpoint>` on the job host; `dmesg | tail` for
    stale-mount errors (read-only).
  - `PromQL: obs01_backup_destination_available{backup_job="<job>"}` —
    when it flipped to 0.
  - Reachability from the job host: `ping`/`nc -zv <dest> 445` (TCP
    reachability only — no credential testing needed for the first pass).
- **Safe remediation**: restore the destination (bring the NAS up,
  re-mount, fix credentials, free space on it). Verify writability with a
  bounded test write BEFORE re-running the backup job. Never force-unmount
  a stale mount while processes hold it — that can corrupt in-flight
  writes.
- **Escalate when**: the destination is the offsite/secondary copy and
  cannot be restored quickly (your RPO clock is running), or the
  destination hardware failed (vendor support ticket with the failure
  window).
- **Recovery verification**: the gauge returns to 1 on the next run (the
  alert resolves without waiting for timers); a manual test write
  succeeds; re-run the backup job and confirm exit 0.
- **Threshold rationale & tuning**: 5m matches `BackupJobFailed` —
  destination loss and job failure are one incident with two signals.
  The gauge is emitted per run by the job scripts; a job that runs
  hourly cannot report faster than hourly — for minute-level destination
  monitoring, add a scheduled reachability probe emitting the same gauge
  (out of scope for the starter).

## BackupStale

- **Rule**: `config/prometheus/rules/obs01-backup-alerts.yml` —
  `(time() - obs01_backup_last_success_timestamp_seconds) > 36h`
  sustained 10m. Labels: `severity=warning`.
- **What happened**: the last SUCCESSFUL backup for the job is more than
  36 hours old. The clock only advances on success — a job that keeps
  failing still lets this age grow, which is exactly the point: "last run
  failed" and "last success is old" are different facts.
- **Why it matters**: 36h without a successful backup means up to a day
  and a half of change is unrecoverable (your RPO is being silently
  violated). For daily-cadence SMB backups this is the "you missed your
  window" alarm.
- **Likely causes**: `BackupJobFailed` unresolved for >1 day; the job's
  schedule stopped (cron dead, timer masked); the job runs but never
  succeeds (destination problem — check the sibling alert); the job was
  removed from the schedule without updating the registry.
- **Verify & diagnose**:
  - `PromQL: obs01_backup_last_success_timestamp_seconds{backup_job="<job>"}`
    — exact age; compare with the schedule (when SHOULD a success have
    landed?).
  - Job history: the scheduler's log (`journalctl -u <backup timer>`,
    cron mail, or the job's own log) for runs after the last success.
  - `PromQL: obs01_backup_last_exit_code{backup_job="<job>"}` — is the
    last known run failed (JobFailed fires too) or absent (telemetry
    gone — check `BackupTelemetryMissing`)?
- **Safe remediation**: fix whatever blocked the last success (see the
  failed/destination runbooks), then run the job manually to re-establish
  the success clock. If the cadence intentionally changed (weekly
  backups), update the rule's horizon to cadence + grace — do NOT leave a
  daily-oriented threshold alerting on a healthy weekly job.
- **Escalate when**: age exceeds your RPO plus response window, or the
  cause is the backup infrastructure (escalate with `BackupJobFailed` /
  `BackupDestinationUnavailable` context).
- **Recovery verification**: a successful run lands (gauge advances to
  ~now); age drops under 36h; the alert clears. For weekly-cadence
  installs, confirm the tuned horizon matches the new schedule.
- **Threshold rationale & tuning**: 36h = daily cadence + 12h grace. The
  starter assumes daily-or-better backups (the reference SMB pattern);
  weekly installs MUST raise both this horizon and the
  `BackupTelemetryMissing` freshness window (both documented in the rule
  file header) — a mismatched threshold is noise, and noise gets silenced,
  and silenced alerts miss real incidents.

## BackupRestoreVerificationStale

- **Rule**: `config/prometheus/rules/obs01-backup-alerts.yml` —
  `(time() - obs01_backup_last_verified_restore_timestamp_seconds) > 7d`
  sustained 10m. Labels: `severity=warning`.
- **What happened**: no restore of this job's backups has been VERIFIED
  in over 7 days. This fires even when the backup process is perfectly
  healthy — exit 0, fresh success, destination up. That is the point:
  execution success is not verified recoverability.
- **Why it matters**: an untested backup is a hypothesis. Restores fail
  for boring reasons (corrupt archive, missing files in the dump,
  permissions, restore procedure drift, encryption keys not backed up).
  The only proof a backup works is a completed restore test. For an SMB,
  this weekly-or-better cadence is the difference between "we have
  backups" and "we have recoverability".
- **Likely causes**: nobody scheduled the test (most common — it's the
  work no alert forces until this one fires); the test procedure broke
  (restore host gone, tooling updated); the team does test but doesn't
  stamp the telemetry (`scripts/restore.sh --metrics-dir=<dir>
  --backup-job=<job>` writes the timestamp after a verified restore).
- **Verify & diagnose**:
  - `PromQL: obs01_backup_last_verified_restore_timestamp_seconds{backup_job="<job>"}`
    — exact age; cross-check with `obs01_backup_last_success_timestamp_seconds`
    (backups running while verification is stale = the divergence this
    rule exists for).
  - Ask the question the metric encodes: when did a human last complete
    a full restore of this job and verify the data? If "never", start
    now — don't tune the threshold.
- **Safe remediation**: perform a restore test into an isolated target
  (never over production data): `scripts/restore.sh` into a scratch
  project, verify the data (row counts, checksums, application starts),
  then run it with `--metrics-dir` pointed at the node_exporter textfile
  directory so the timestamp lands. Tear the scratch stack down after.
  The demo mode shows this arc synthetically (fixture story: stale until
  cycle 64, then a synthetic restore test lands).
- **Escalate when**: the age exceeds your organization's verification
  policy (many SMBs: 30 days), or a restore test FAILS (that is a
  BackupJobFailed-class incident — your backups may be unrestorable and
  you would not know without the test).
- **Recovery verification**: the gauge advances to ~now after the test;
  the alert clears; the test's evidence (what was restored, verified
  how) is recorded per your operations policy.
- **Threshold rationale & tuning**: 7d/10m is a strict-but-fair default
  for a weekly test cadence. Teams with documented monthly test policy
  raise it to 30d+grace — the rule is honest about the assumption in its
  description; the tuning decision belongs to the operator, recorded
  somewhere.

## BackupTelemetryMissing

- **Rule**: `config/prometheus/rules/obs01-backup-alerts.yml` —
  `obs01_backup_job_expected == 1 unless on(backup_job)
  (obs01_backup_last_success_timestamp_seconds > time() - 36h)`,
  sustained 10m. Labels: `severity=critical`.
- **What happened**: a backup job is DECLARED in the registry
  (`obs01_backup_job_expected`, emitted by `scripts/backup.sh
  --metrics-dir`) but has reported no success within 36 hours — or its
  telemetry vanished entirely (textfile removed, exporter dead).
  Installations that never declared a job emit no registry series and
  stay inert: absence is never treated as failure.
- **Why it matters**: this is the "the backup pipeline stopped existing"
  alert — sharper than `BackupStale` because it distinguishes
  declared-but-silent from never-configured. A job that was removed from
  the schedule "temporarily", a textfile collector directory that stopped
  being scraped, or a job whose first run never succeeded all land here.
- **Likely causes**: job decommissioned without updating the registry
  file; the textfile directory was cleaned/rotated away (registry file
  deleted); node_exporter textfile collector disabled or broken; the job
  never completed its first successful run after declaration.
- **Verify & diagnose**:
  - `PromQL: obs01_backup_job_expected` — which jobs are declared?
    Compare with the textfile directory contents on the exporter host
    (`ls <textfile dir>/*.prom`).
  - `PromQL: obs01_backup_last_success_timestamp_seconds{backup_job="<job>"}`
    — absent (telemetry gone) vs old (job silent but file present)?
  - Is the exporter serving at all: `PromQL: up{job="node"}` on the host
    running node_exporter's textfile collector.
- **Safe remediation**: restore the telemetry path (re-create the
  registry file by running the job once with `--metrics-dir`, fix the
  collector), or — if the job is intentionally gone — remove its
  registry entry so the declaration matches reality. Both are deliberate
  operator actions; neither should be done by silencing the alert.
- **Escalate when**: the declared job is business-critical and cannot be
  restored within the response window (treat as backup outage — your RPO
  clock runs), or the telemetry path (exporter) is broken fleet-wide.
- **Recovery verification**: the registry and success series are both
  served again; the `unless` condition matches; the alert clears. If the
  job was intentionally removed, confirm the registry no longer declares
  it.
- **Threshold rationale & tuning**: 10m sustain + 36h freshness window
  (aligned with `BackupStale`'s cadence assumption — daily or better).
  The registry design is what keeps a fresh clone inert: no declaration,
  no alert, no false positive on unconfigured installations.

## DemoHostTelemetryMissing

- **Rule**: `config/demo/rules-demo/obs01-demo-alerts.yml` — demo-guarded;
  loaded ONLY in demo mode. Labels: `severity=warning`, `mode=demo`.
- **What happened**: SYNTHETIC scenario — the fixture timeline stopped
  serving `demo-node-03`'s exposition (cycles 56–71 of the committed
  timeline) while the fixture exporter stayed up (`up == 1`) and the
  scenario was still running (`obs01_demo_timeline_complete == 0`).
  Demonstrates absence detection: the panel gap, not a fake zero.
- **Why it matters**: in demo mode this is the teaching moment for
  staleness semantics — a host that stops reporting is ABSENT (series go
  stale after the lookback delta), and the honest dashboard shows a gap.
  It also demonstrates the guards: the rule is inert when the exporter
  itself is down (`DemoCollectorDown` instead) and inert after the
  timeline retires (`timeline_complete == 1`).
- **Likely causes (in demo)**: the fixture timeline's designed offline
  window. In real mode this rule does not exist — the real-mode analogue
  is per-host absence detection via `absent()` patterns or recording
  rules (out of scope for the starter).
- **Verify & diagnose**: `fixtures/README.md` scenario table (cycles
  56–71); `PromQL: up{job="fixture-fleet"}` (exporter up); the
  *Monitoring health* dashboard's fleet panels show the node-03 gap.
- **Safe remediation**: none needed — the timeline resumes node-03 at
  cycle 72 and the alert resolves on its own. This is a demonstration,
  not a fault — it is the designed demonstration.
- **Escalate when**: never — demo-mode rule. If you see this alert
  outside demo mode, the rules-demo file was loaded into a real stack
  (isolation broken — investigate how; see
  `tests/run-isolation.sh`).
- **Recovery verification**: the alert resolves when node-03's exposition
  resumes (~cycle 72) or the timeline retires (guard). Deterministic
  proof without wall-clock waiting: `promtool test rules`
  (`config/prometheus/tests/obs01-alerts.test.yml`, cases 9–11).
- **Threshold rationale & tuning**: n/a — synthetic scenario rule. The
  `for: 2m` mirrors real-mode absence detection so the demo demonstrates
  realistic persistence semantics.

## DemoCollectorDown

- **Rule**: `config/demo/rules-demo/obs01-demo-alerts.yml` — demo-guarded.
  Labels: `severity=critical`, `mode=demo`.
- **What happened**: SYNTHETIC scenario — the fixture exporter itself
  became unreachable (`up{job="fixture-fleet"} == 0` for 1m). In the
  demo, this happens only if you deliberately stop the container
  (e.g., scenario testing); the timeline never does it on its own.
- **Why it matters**: it demonstrates collector-health alerting
  (`up == 0`) and the guard interaction: when the collector is down,
  `DemoHostTelemetryMissing` stays inert (absence of evidence is not
  evidence of absence — the exporter might be the problem, not the
  hosts).
- **Likely causes (in demo)**: deliberate container stop; resource
  exhaustion on the demo host; port conflict on the fixture exporter.
- **Verify & diagnose**: `docker ps` for the fixture-exporter container;
  `docker logs <container>`; `PromQL: up{job="fixture-fleet"}` history.
- **Safe remediation**: `scripts/demo-up.sh` restarts the demo stack
  cleanly (idempotent); or `docker compose -p <project> up -d
  fixture-exporter` for a targeted restart.
- **Escalate when**: never — demo-mode rule.
- **Recovery verification**: `up == 1` again; the demo dashboards refill.
  Deterministic proof: `promtool test rules` case 10.
- **Threshold rationale & tuning**: n/a — synthetic scenario rule; the
  1m window is deliberately tighter than real mode to keep demo
  observation quick.

## DemoReplayStalled

- **Rule**: `config/demo/rules-demo/obs01-demo-alerts.yml` — demo-guarded.
  Labels: `severity=warning`, `mode=demo`.
- **What happened**: the fixture replay's heartbeat
  (`obs01_replay_heartbeat_total`) has not advanced for 5 minutes while
  the fixture exporter is still serving (`obs01_fixture_fleet_up == 1`).
  A frozen textfile makes `rate()` read flat counters as ~100%
  utilization — replay death would otherwise masquerade as a CPU crisis.
- **Why it matters**: it demonstrates turning "the demo's own machinery
  broke" into a first-class signal instead of a mystery dashboard. The
  endgame is covered too: after normal timeline retirement the heartbeat
  is retired with it, and the fleet_up guard keeps this rule inert.
- **Likely causes (in demo)**: the replay process died (check
  `scripts/demo-replay.sh` logs / pidfile under `fixtures/run*/`); the
  host suspended the demo; the run directory became unwritable.
- **Verify & diagnose**: `ps aux | grep demo-replay`; the replay pidfile
  and log under the project's run directory; heartbeat series:
  `PromQL: obs01_replay_heartbeat_total` (flat = stalled).
- **Safe remediation**: restart the replay (`scripts/demo-up.sh` is
  idempotent and re-starts it), or restart the whole demo stack.
- **Escalate when**: never — demo-mode rule.
- **Recovery verification**: heartbeat advances again (series steps up
  each cycle); the demo timeline continues. Deterministic proof:
  `promtool test rules` case 12 (flat heartbeat fires; live heartbeat
  does not).
- **Threshold rationale & tuning**: n/a — synthetic scenario rule; the 5m
  window matches the real-mode staleness conventions the demo teaches.

## Cross-cutting: inhibition and grouping

Not an alert section — the mechanics that pair the rules above (the
`scripts/check-runbooks.py` gate allowlists this heading):

- **Pairing**: `alert_group` labels (`cpu`, `filesystem`, `tls-cert`) mark
  warning/critical tiers of the same entity. Alertmanager inhibit rule (b)
  suppresses warning-tier DELIVERY while a critical sibling is active for
  the same `alert_group` + `host`/`mountpoint`/`instance`. Rules without a
  paired tier carry no `alert_group` — deliberately.
- **Collector-down suppression**: inhibit rule (a) suppresses
  host-bearing warnings for a host whose collector is down
  (`CollectorTargetDown`) — warnings derived from stale data are noise.
  The `host != ""` guards on both sides prevent the empty-label-set trap.
- **Grouping**: `group_by: ['alertname', 'host', 'service']` — one
  notification stream per rule per host per declared service. Probe
  targets carry a `service` label (target files); host rules group per
  host.
- **Zero external delivery**: the shipped Alertmanager config's only
  receiver is `null`. Everything above shapes LOCAL alert state;
  notification delivery is an operator decision (examples in
  `docs/configuration.md`, decision record in
  `docs/decisions/003-alerting-scope.md`).
