#!/usr/bin/env python3
"""Build the shipped Grafana dashboard JSON files (dashboard-as-code).

One design system for all dashboards (documented in docs/dashboards.md):
  - single provisioned datasource uid `obs01-prom`
  - consistent palette per metric family, warning/critical threshold colors
  - percent / bytes / bps / seconds units with explicit decimals where needed
  - missing data renders as gaps / "No data" — never as zero
  - 24-column grid, row-grouped panels, every chart panel has a description

Run:  python3 scripts/build-dashboards.py
Output is deterministic (same inputs -> identical bytes). The generated JSON
files are committed artifacts; regenerate only intentionally.
"""
from __future__ import annotations

import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

DS = {"type": "prometheus", "uid": "obs01-prom"}

# --- palette (consistent across dashboards) --------------------------------
C_CPU = "#5794F4"    # blue
C_MEM = "#B877D9"    # purple
C_DISK = "#FA6436"   # orange
C_NET = "#73BF69"    # green
C_GPU = "#8F3BB8"    # magenta-purple
C_LOAD = "#FADE2B"   # yellow
C_WARN = "#FA6436"
C_CRIT = "#F2495C"
C_OK = "#73BF69"

SERIES_COLORS = {
    "cpu": C_CPU, "mem": C_MEM, "disk": C_DISK, "net": C_NET,
    "gpu": C_GPU, "load": C_LOAD,
}


def steps(*pairs):
    """Threshold steps: [(value_or_None, color), ...]."""
    out = []
    for value, color in pairs:
        out.append({"color": color, "value": None if value is None else float(value)})
    return {"mode": "absolute", "steps": out}


def tgt(ref, expr, legend=None, instant=False, fmt=None):
    t = {
        "datasource": DS,
        "editorMode": "code",
        "expr": expr,
        "instant": instant,
        "range": not instant,
        "refId": ref,
    }
    if fmt:
        t["format"] = fmt
    if legend:
        t["legendFormat"] = legend
    return t


_pid = [0]


def nid():
    _pid[0] += 1
    return _pid[0]


def ts(title, x, y, w, h, targets, unit="short", desc="", steps_=None,
       family=None, decimals=None, stack=False, mappings=None, draw_style=None):
    custom = {
        "drawStyle": "line",
        "lineWidth": 1,
        "fillOpacity": 10 if stack else 0,
        "showPoints": "never",
        "spanNulls": False,          # gaps for missing data — never interpolate to zero
        "thresholdsStyle": {"mode": "line"} if steps_ else {"mode": "off"},
    }
    if draw_style:
        custom["drawStyle"] = draw_style
    defaults = {"unit": unit, "custom": custom,
                "color": {"mode": "palette-classic"}}
    if family and family in SERIES_COLORS:
        defaults["color"] = {"mode": "fixed", "fixedColor": SERIES_COLORS[family]}
    if decimals is not None:
        defaults["decimals"] = decimals
    if steps_:
        defaults["thresholds"] = steps_
    if mappings:
        defaults["mappings"] = [mappings]
    return {
        "id": nid(), "type": "timeseries", "title": title, "description": desc,
        "gridPos": {"h": h, "w": w, "x": x, "y": y},
        "fieldConfig": {"defaults": defaults, "overrides": []},
        "options": {
            "legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
            "tooltip": {"mode": "multi", "sort": "desc"},
        },
        "targets": targets,
    }


def stat(title, x, y, w, h, targets, unit="short", desc="", steps_=None,
         mappings=None, family=None, decimals=None):
    defaults = {"unit": unit, "thresholds": steps_ or steps((None, C_OK))}
    if decimals is not None:
        defaults["decimals"] = decimals
    if family and family in SERIES_COLORS:
        defaults["color"] = {"mode": "fixed", "fixedColor": SERIES_COLORS[family]}
    options = {
        "colorMode": "value",
        "graphMode": "area",
        "justifyMode": "auto",
        "orientation": "auto",
        "textMode": "auto",
        "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
    }
    # value mappings belong in fieldConfig.defaults.mappings (array form);
    # the previous options.options placement was never rendered by Grafana.
    if mappings:
        defaults["mappings"] = [mappings]
    return {
        "id": nid(), "type": "stat", "title": title, "description": desc,
        "gridPos": {"h": h, "w": w, "x": x, "y": y},
        "fieldConfig": {"defaults": defaults, "overrides": []},
        "options": options,
        "targets": targets,
    }


def table(title, x, y, w, h, targets, desc="", rename=None, transforms=None):
    if transforms is None:
        transforms = [{
            "id": "organize",
            "options": {
                "excludeByName": {"Time": True, "Value": True, "__name__": True},
                "indexByName": {},
                "renameByName": rename or {"Value": "value"},
            },
        }]
    return {
        "id": nid(), "type": "table", "title": title, "description": desc,
        "gridPos": {"h": h, "w": w, "x": x, "y": y},
        "fieldConfig": {"defaults": {"unit": "short", "custom": {"align": "auto", "cellOptions": {"type": "auto"}, "inspect": False}}, "overrides": []},
        "options": {"showHeader": True, "sortBy": [{"displayName": "alertname", "desc": False}]},
        "transformations": transforms,
        "targets": targets,
    }


def text(title, x, y, w, h, content):
    return {
        "id": nid(), "type": "text", "title": title, "description": content,
        "gridPos": {"h": h, "w": w, "x": x, "y": y},
        "options": {"code": {"language": "markdown", "showLineNumbers": False, "useDynamicEditor": False},
                    "content": content, "mode": "markdown"},
    }


def row(title, y):
    return {"id": nid(), "type": "row", "title": title, "collapsed": False,
            "gridPos": {"h": 1, "w": 24, "x": 0, "y": y}, "panels": []}


def host_var():
    return {
        "current": {"selected": False, "text": ["All"], "value": ["$__all"]},
        "datasource": DS,
        "definition": "label_values(node_boot_time_seconds, host)",
        "hide": 0,
        "includeAll": True,
        "label": "Host",
        "multi": True,
        "name": "host",
        "options": [],
        "query": {"query": "label_values(node_boot_time_seconds, host)", "refId": "grafana-var-host", "datasource": DS},
        "refresh": 1,
        "regex": "",
        "skipUrlSync": False,
        "sort": 1,
        "type": "query",
    }


def gpu_var():
    return {
        "current": {"selected": False, "text": ["All"], "value": ["$__all"]},
        "datasource": DS,
        "definition": "label_values(DCGM_FI_DEV_GPU_UTIL, gpu)",
        "hide": 0,
        "includeAll": True,
        "label": "GPU",
        "multi": True,
        "name": "gpu",
        "options": [],
        "query": {"query": "label_values(DCGM_FI_DEV_GPU_UTIL, gpu)", "refId": "grafana-var-gpu", "datasource": DS},
        "refresh": 1,
        "regex": "",
        "skipUrlSync": False,
        "sort": 1,
        "type": "query",
    }


def dashboard(uid, title, tags, refresh, time_from, panels, templating=None, description=""):
    return {
        "annotations": {"list": []},
        "description": description,
        "editable": True,
        "fiscalYearStartMonth": 0,
        "graphTooltip": 1,
        "id": None,
        "links": [],
        "liveNow": False,
        "panels": panels,
        "refresh": refresh,
        "schemaVersion": 39,
        "tags": tags,
        "templating": {"list": templating or []},
        "time": {"from": time_from, "to": "now"},
        "timezone": "browser",
        "title": title,
        "uid": uid,
        "version": 1,
        "weekStart": "",
    }


# --- shared expressions (single source of truth; documented in docs/dashboards.md)
E_CPU = '100 * (1 - avg by (host) (rate(node_cpu_seconds_total{{mode="idle", host=~"{h}"}}[$__rate_interval])))'
E_MEM = '100 * (1 - node_memory_MemAvailable_bytes{{host=~"{h}"}} / node_memory_MemTotal_bytes{{host=~"{h}"}})'
E_FS = ('100 - (node_filesystem_avail_bytes{{host=~"{h}", fstype!~"tmpfs|overlay|squashfs"}} '
        '/ node_filesystem_size_bytes{{host=~"{h}", fstype!~"tmpfs|overlay|squashfs"}}) * 100')
E_NET_RX = 'rate(node_network_receive_bytes_total{{host=~"{h}", device!~"lo|veth.*|docker.*|br.*"}}[$__rate_interval]) * 8'
E_NET_TX = 'rate(node_network_transmit_bytes_total{{host=~"{h}", device!~"lo|veth.*|docker.*|br.*"}}[$__rate_interval]) * 8'
ALL = "$__all"

# ===========================================================================
# 1. Infrastructure Overview
# ===========================================================================


def build_overview():
    _pid[0] = 0
    p = []
    y = 0
    p.append(row("Fleet status", y)); y += 1
    p.append(stat("Hosts reporting", 0, y, 6, 4,
                  [tgt("A", "count(count by (host) (node_boot_time_seconds)) or on() vector(0)")],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Distinct hosts reporting node telemetry right now. Zero means no telemetry — not 'healthy idle'; zero renders red."))
    p.append(stat("Expected hosts — demo inventory", 6, y, 6, 4,
                  [tgt("A", "max(obs01_fixture_expected_hosts)")],
                  mappings={"type": "value", "options": {
                      "3": {"text": "SYNTHETIC DEMO", "color": C_WARN}}},
                  desc="Demo-mode inventory declared by the synthetic fleet (fixtures/): 3 fictional hosts. "
                       "Value mapping labels the demo inventory; an unexpected count still renders as its number. "
                       "In REAL mode this gauge does not exist and the panel shows No data — real inventories are "
                       "not available to this starter and none is fabricated."))
    p.append(stat("Missing hosts", 12, y, 6, 4,
                  [tgt("A", "clamp_min(max(obs01_fixture_expected_hosts) - count(count by (host) (node_boot_time_seconds)), 0)")],
                  steps_=steps((None, C_OK), (1, C_WARN)),
                  desc="Demo-mode only: hosts declared in the synthetic inventory but not currently reporting. "
                       "Missing hosts are absent from telemetry (gaps), never shown as zero. No data in real mode."))
    p.append(stat("Targets up", 18, y, 6, 4,
                  [tgt("A", "sum(up)")],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Scrape targets currently reachable (all jobs). Zero renders red: no targets is not healthy."))
    y += 4
    p.append(stat("Targets down", 0, y, 6, 4,
                  [tgt("A", "count(up == 0) or on() vector(0)")],
                  steps_=steps((None, C_OK), (1, C_CRIT)),
                  desc="Scrape targets unreachable. Their metrics are STALE, not zero."))
    p.append(stat("Firing alerts", 6, y, 6, 4,
                  [tgt("A", 'count(ALERTS{alertstate="firing"}) or on() vector(0)')],
                  steps_=steps((None, C_OK), (1, C_WARN), (3, C_CRIT)),
                  desc="Alerts currently firing (real Prometheus rule evaluation). 1-2 = warning colour, 3+ = critical. Details in 'Current issues' below."))
    p.append(stat("Fleet avg CPU", 12, y, 6, 4,
                  [tgt("A", 'avg(100 * (1 - avg by (host) (rate(node_cpu_seconds_total{mode="idle"}[$__rate_interval]))))')],
                  unit="percent", decimals=1, family="cpu",
                  steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                  desc="Average across reporting hosts of per-host CPU utilization. Example thresholds: warning 85%, critical 95%."))
    p.append(stat("Fleet avg memory", 18, y, 6, 4,
                  [tgt("A", 'avg(100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes))')],
                  unit="percent", decimals=1, family="mem",
                  steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                  desc="Average across reporting hosts of memory utilization (100 - available%)."))
    y += 4
    p.append(ts("CPU utilization by host", 0, y, 12, 8,
                [tgt("A", E_CPU.format(h="$host"), "{{host}}")],
                unit="percent", family="cpu", decimals=1,
                steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                desc="Per-host CPU utilization from node_cpu_seconds_total. Gaps = host not reporting (never zero-filled)."))
    p.append(ts("Memory utilization by host", 12, y, 12, 8,
                [tgt("A", E_MEM.format(h="$host"), "{{host}}")],
                unit="percent", family="mem", decimals=1,
                steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                desc="Per-host memory utilization (100 - available/total)."))
    y += 8
    p.append(ts("Storage utilization by host (worst mount)", 0, y, 12, 8,
                [tgt("A", 'max by (host) (100 - (node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs"}) * 100)', "{{host}}")],
                unit="percent", family="disk", decimals=1,
                steps_=steps((None, C_OK), (80, C_WARN), (90, C_CRIT)),
                desc="Per-host maximum filesystem usage across mounts (tmpfs/overlay excluded). Example thresholds: 80/90%."))
    p.append(ts("Network throughput by host (rx+tx)", 12, y, 12, 8,
                [tgt("A", E_NET_RX.format(h="$host"), "rx {{host}}"),
                 tgt("B", E_NET_TX.format(h="$host"), "tx {{host}}")],
                unit="bps", family="net",
                desc="Per-host receive/transmit throughput in bits/sec from node_network_*_bytes_total rates."))
    y += 8
    p.append(ts("Capacity outlook — 7-day free-space projection", 0, y, 24, 8,
                [tgt("A", 'predict_linear(node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs"}[6h], 7 * 86400)', "{{host}} {{mountpoint}}")],
                unit="bytes", family="disk",
                steps_=steps((None, C_CRIT), (0, C_OK)),
                desc="Linear projection of available bytes 7 days out (predict_linear over the last 6h, per mount). Negative/red = projected exhaustion — the trend signal behind HostFilesystemPredictedExhaustion (same guards: >70% current usage, >=12 samples). Young stacks show No data until the window holds samples — the rule stays inert rather than projecting noise."))
    y += 8
    tbl_issues = table("Current issues (firing alerts)", 0, y, 24, 8,
                       [tgt("A", 'ALERTS{alertstate="firing"}', instant=True, fmt="table")],
                       desc="Live view of firing Prometheus alerts. Empty means nothing is firing right now — that is a real state, not missing data.")
    # Full-row width so auto column sizing never clips rule names
    # mid-word; the width override is belt-and-braces for narrower embeds.
    tbl_issues["overrides"] = [
        {"matcher": {"id": "byName", "options": "alertname"},
         "properties": [{"id": "custom.width", "value": 460}]}
    ]
    p.append(tbl_issues)
    y += 8
    p.append(text("About this dashboard", 0, y, 24, 6,
                  "### Infrastructure Overview\n\n"
                  "- Fleet-level rollup of CPU, memory, storage, network, capacity projection and alert state.\n"
                  "- **DEMO deployments:** all data is synthetic (`fixtures/`). See the *DEMO NOTICE* dashboard in the "
                  "*Observability Starter (Demo)* folder before interpreting any number.\n"
                  "- Thresholds are configurable examples: alert rules in `config/prometheus/rules/`, "
                  "panel thresholds here (see `docs/dashboards.md`).\n"
                  "- Capacity outlook: 7-day free-space projection per mount — the trend companion to "
                  "HostFilesystemPredictedExhaustion.\n"
                  "- Missing telemetry shows as **gaps / No data** — never as a healthy zero.\n"
                  "- Drill down on the *Host Details* dashboard; check pipeline health on *Monitoring Health*."))
    return dashboard("obs01-overview", "Infrastructure Overview",
                     ["obs01", "fleet"], "30s", "now-1h", p, [host_var()],
                     description="Fleet-level health rollup: hosts reporting, targets up/down, firing alerts, CPU/memory/storage/network trends, current issues.")


# ===========================================================================
# 2. Host Details
# ===========================================================================


def build_host_details():
    _pid[0] = 0
    p = []
    y = 0
    p.append(row("Host details", y)); y += 1
    p.append(stat("Reporting?", 0, y, 3, 4,
                  [tgt("A", 'count(count by (host) (node_boot_time_seconds{host=~"$host"})) or on() vector(0)')],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="1 = the selection is reporting telemetry; 0 = NO telemetry for the selected host(s) — investigate before trusting anything else on this page."))
    p.append(stat("Seconds since last observation", 3, y, 5, 4,
                  [tgt("A", 'time() - timestamp(node_boot_time_seconds{host=~"$host"})', "{{host}}")],
                  unit="s", decimals=0,
                  steps_=steps((None, C_OK), (60, C_WARN), (300, C_CRIT)),
                  desc="Age of the newest observation per selected host. A stale measurement shows here as growing age — it is never presented as a current healthy value. Warning 60 s, critical 300 s."))
    p.append(stat("Uptime", 8, y, 4, 4,
                  [tgt("A", 'time() - node_boot_time_seconds{host=~"$host"}', "{{host}}")],
                  unit="s", desc="Seconds since boot per selected host (node_boot_time_seconds)."))
    p.append(stat("Load 1m", 12, y, 6, 4,
                  [tgt("A", 'node_load1{host=~"$host"}', "{{host}}")],
                  unit="short", decimals=2, family="load",
                  desc="1-minute load average per selected host. Compare against core count before calling it high."))
    p.append(stat("Memory utilization", 18, y, 6, 4,
                  [tgt("A", E_MEM.format(h="$host"), "{{host}}")],
                  unit="percent", decimals=1, family="mem",
                  steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                  desc="Memory utilization per selected host (100 - available%)."))
    y += 4
    p.append(ts("CPU utilization", 0, y, 12, 8,
                [tgt("A", E_CPU.format(h="$host"), "{{host}}")],
                unit="percent", family="cpu", decimals=1,
                steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                desc="Per-host CPU utilization for the selection."))
    p.append(ts("Load averages", 12, y, 12, 8,
                [tgt("A", 'node_load1{host=~"$host"}', "load1 {{host}}"),
                 tgt("B", 'node_load5{host=~"$host"}', "load5 {{host}}"),
                 tgt("C", 'node_load15{host=~"$host"}', "load15 {{host}}")],
                unit="short", family="load", decimals=2,
                desc="Load averages 1/5/15 minutes. Sustained load1 above core count indicates saturation."))
    y += 8
    p.append(ts("Memory utilization", 0, y, 8, 8,
                [tgt("A", E_MEM.format(h="$host"), "{{host}}")],
                unit="percent", family="mem", decimals=1,
                steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                desc="Memory utilization per selected host."))
    p.append(ts("Memory available", 8, y, 8, 8,
                [tgt("A", 'node_memory_MemAvailable_bytes{host=~"$host"}', "{{host}}")],
                unit="bytes", family="mem",
                desc="Available memory in bytes. The alert rule uses this ratio; watch for sustained decline."))
    p.append(ts("Swap utilization", 16, y, 8, 8,
                [tgt("A", '100 * (node_memory_SwapTotal_bytes{host=~"$host"} - node_memory_SwapFree_bytes{host=~"$host"}) / node_memory_SwapTotal_bytes{host=~"$host"}', "{{host}}")],
                unit="percent", decimals=1,
                desc="Swap usage where swap is configured (hosts with SwapTotal=0 show No data — that is 'not applicable', not broken)."))
    y += 8
    p.append(table("Filesystem usage", 0, y, 8, 8,
                   [tgt("A", E_FS.format(h="$host"), instant=True, fmt="table")],
                   rename={"host": "host", "mountpoint": "mountpoint", "Value": "used %"},
                   desc="Per-mountpoint filesystem usage for the selection (instant vector)."))
    p.append(ts("Filesystem usage trend", 8, y, 8, 8,
                [tgt("A", E_FS.format(h="$host"), "{{host}} {{mountpoint}}")],
                unit="percent", family="disk", decimals=1,
                steps_=steps((None, C_OK), (80, C_WARN), (90, C_CRIT)),
                desc="Filesystem usage trend — early warning for capacity incidents."))
    p.append(ts("Disk I/O throughput", 16, y, 8, 8,
                [tgt("A", 'rate(node_disk_read_bytes_total{host=~"$host"}[5m])', "read {{host}}"),
                 tgt("B", 'rate(node_disk_written_bytes_total{host=~"$host"}[5m])', "write {{host}}")],
                unit="Bps", family="disk",
                desc="Read/write throughput per device in bytes/sec."))
    y += 8
    p.append(ts("7-day free-space projection", 0, y, 12, 8,
                [tgt("A", 'predict_linear(node_filesystem_avail_bytes{host=~"$host", fstype!~"tmpfs|overlay|squashfs"}[6h], 7 * 86400)', "{{host}} {{mountpoint}}")],
                unit="bytes", family="disk",
                steps_=steps((None, C_CRIT), (0, C_OK)),
                desc="Per-mount projection of available bytes 7 days out (6h trend). Negative = projected exhaustion; matches HostFilesystemPredictedExhaustion's guard set (>70% usage, >=12 samples). No data on young stacks or short windows — inert rather than noisy."))
    p.append(ts("Available bytes by mount", 12, y, 12, 8,
                [tgt("A", 'node_filesystem_avail_bytes{host=~"$host", fstype!~"tmpfs|overlay|squashfs"}', "{{host}} {{mountpoint}}")],
                unit="bytes", family="disk",
                desc="Raw available bytes per mount for the selection — the series the projection panel and the capacity alert rules consume."))
    y += 8
    p.append(ts("Network throughput", 0, y, 12, 8,
                [tgt("A", E_NET_RX.format(h="$host"), "rx {{host}}"),
                 tgt("B", E_NET_TX.format(h="$host"), "tx {{host}}")],
                unit="bps", family="net",
                desc="Network receive/transmit bits per second for the selection."))
    p.append(ts("Disk I/O time utilization", 12, y, 12, 8,
                [tgt("A", 'rate(node_disk_io_time_seconds_total{host=~"$host"}[5m]) * 100', "{{host}} {{device}}")],
                unit="percent", family="disk", decimals=1,
                desc="Share of wall time the device spent doing I/O. Sustained >80% suggests a storage bottleneck."))
    y += 8
    p.append(text("Reading this dashboard", 0, y, 24, 4,
                  "**Missing data is meaningful here.** If a host stops reporting, its panels show gaps or "
                  "*No data* and the 'Reporting?' stat goes red — absence is never rendered as zero utilization. "
                  "Trace the data path with `docs/troubleshooting.md` before concluding a host is idle. "
                  "In DEMO mode all values are synthetic (`fixtures/README.md`)."))
    return dashboard("obs01-host", "Host Details",
                     ["obs01", "host"], "30s", "now-1h", p, [host_var()],
                     description="Per-host drill-down: CPU, load, memory, swap, filesystems, disk and network. Host variable from node_boot_time_seconds labels.")


# ===========================================================================
# 3. Monitoring Health
# ===========================================================================

PHASE_MAP = {"0": ("NORMAL", C_OK), "1": ("DEGRADED", C_WARN), "2": ("ALERTING", C_CRIT),
             "3": ("RECOVERING", C_LOAD), "4": ("NORMAL (recovered)", C_OK)}


def phase_mappings():
    return {"type": "value", "options": {
        k: {"text": v[0], "color": v[1]} for k, v in PHASE_MAP.items()}}


def build_health():
    _pid[0] = 0
    p = []
    y = 0
    p.append(row("Pipeline status", y)); y += 1
    p.append(stat("Targets up", 0, y, 4, 4, [tgt("A", "sum(up)")],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Reachable scrape targets across all jobs. Zero renders red: no targets is not healthy."))
    p.append(stat("Targets down", 4, y, 4, 4,
                  [tgt("A", "count(up == 0) or on() vector(0)")],
                  steps_=steps((None, C_OK), (1, C_CRIT)),
                  desc="Unreachable targets. Their series go stale — dashboards gap, they do not zero."))
    p.append(stat("Scrape duration (p95)", 8, y, 4, 4,
                  [tgt("A", "quantile(0.95, scrape_duration_seconds)")],
                  unit="s", decimals=2,
                  steps_=steps((None, C_OK), (5, C_WARN), (10, C_CRIT)),
                  desc="95th-percentile scrape duration. Rising values mean collectors are struggling."))
    p.append(stat("TSDB head series", 12, y, 4, 4,
                  [tgt("A", "prometheus_tsdb_head_series")],
                  unit="short",
                  desc="Series in the Prometheus head block — a rough cardinality proxy. Unexpected growth can signal label churn."))
    p.append(stat("Firing alerts", 16, y, 8, 4,
                  [tgt("A", 'count(ALERTS{alertstate="firing"}) or on() vector(0)')],
                  steps_=steps((None, C_OK), (1, C_WARN)),
                  desc="Currently firing alerts (real rule evaluation). Configuration values like scrape_interval live in prometheus.yml — deliberately NOT faked as metrics here."))
    y += 4
    p.append(row("Data freshness (exporter health vs metric health)", y)); y += 1
    p.append(stat("Fleet data age (s)", 0, y, 6, 4,
                  [tgt("A", "time() - max(timestamp(node_boot_time_seconds))")],
                  unit="s", decimals=0,
                  steps_=steps((None, C_OK), (60, C_WARN), (300, C_CRIT)),
                  desc="Seconds since the newest observation fleet-wide. Growing value = telemetry is stale. Warning 60 s, critical 300 s."))
    p.append(stat("Last scrape age (s)", 6, y, 6, 4,
                  [tgt("A", "time() - max(timestamp(scrape_duration_seconds))")],
                  unit="s", decimals=0,
                  steps_=steps((None, C_OK), (60, C_WARN), (180, C_CRIT)),
                  desc="Age of the most recent scrape sample from ANY job — distinguishes 'exporter reachable' from 'metrics actually ingested'."))
    p.append(stat("Exporter jobs up", 12, y, 6, 4,
                  [tgt("A", "count(up == 1)")],
                  desc="Scrape targets reachable (exporter health). Reachable does NOT imply metrics are flowing."))
    p.append(stat("Jobs serving metrics", 18, y, 6, 4,
                  [tgt("A", "count(count by (job) (node_boot_time_seconds)) or on() vector(0)")],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Jobs whose metric series are ACTUALLY ingested (metric health). Compare against 'Exporter jobs up': a reachable exporter with no ingested series is a collector misconfiguration, not health."))
    y += 4
    p.append(row("Demo scenario (synthetic mode only — No data in real mode)", y)); y += 1
    p.append(stat("Scenario phase", 0, y, 6, 4,
                  [tgt("A", "obs01_demo_scenario_phase")],
                  mappings=phase_mappings(),
                  desc="Synthetic scenario state machine (fixtures/timeline): NORMAL → DEGRADED → ALERTING → RECOVERING → NORMAL. Populated ONLY in demo mode."))
    p.append(stat("Timeline complete", 6, y, 6, 4,
                  [tgt("A", "obs01_demo_timeline_complete")],
                  mappings={"type": "value", "options": {
                      "0": {"text": "in progress", "color": C_CPU},
                      "1": {"text": "complete", "color": C_OK}}},
                  desc="1 when the synthetic timeline has finished replaying."))
    p.append(stat("Fixture fleet up", 12, y, 6, 4,
                  [tgt("A", "obs01_fixture_fleet_up")],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Synthetic fleet liveness gauge (demo mode only)."))
    p.append(stat("Demo hosts reporting", 18, y, 6, 4,
                  [tgt("A", 'count(count by (host) (node_boot_time_seconds{host=~"demo-.*"})) or on() vector(0)')],
                  desc="Synthetic demo hosts currently reporting. During the scenario's 'host offline' window this drops (expected)."))
    y += 4
    p.append(ts("Targets up by job", 0, y, 12, 8,
                [tgt("A", "up", "{{job}}")],
                steps_=steps((None, C_CRIT), (1, C_OK)),
                desc="up == 1 per job target. A flat 0 means the collector/job is down — stale data, not healthy zeros."))
    p.append(ts("Scrape duration by job", 12, y, 12, 8,
                [tgt("A", "scrape_duration_seconds", "{{job}}")],
                unit="s", decimals=2,
                desc="Per-target scrape duration. Compare against scrape_interval: duration approaching interval means missed samples."))
    y += 8
    tbl_firing = table("Firing alerts (detail)", 0, y, 12, 8,
                       [tgt("A", 'ALERTS{alertstate="firing"}', instant=True, fmt="table")],
                       desc="Firing alerts with labels. RESOLVED alerts disappear from this table when they clear — observe transitions on the Alerts page of Prometheus.")
    # Full rule names render without truncation (same override as the
    # overview's Current issues table).
    tbl_firing["overrides"] = [
        {"matcher": {"id": "byName", "options": "alertname"},
         "properties": [{"id": "custom.width", "value": 460}]}
    ]
    p.append(tbl_firing)
    p.append(ts("Demo scenario phase over time", 12, y, 12, 8,
                [tgt("A", "obs01_demo_scenario_phase", "phase")],
                mappings=phase_mappings(), draw_style="steps",
                desc="Synthetic scenario phase timeline with readable state mappings (demo mode only). Correlate dashboard changes with phase."))
    y += 8
    p.append(text("How to read this dashboard", 0, y, 24, 6,
                  "1. **Pipeline first:** targets up/down and scrape duration tell you whether telemetry is flowing at all.\n"
                  "2. **Absence ≠ zero:** a job with `up == 0` or a vanishing host produces GAPS on other dashboards. "
                  "Never read a gap as 0% utilization.\n"
                  "3. **Stale vs missing:** Prometheus marks series stale when a target disappears; `absent()`-based rules "
                  "(FleetTelemetryMissing, DemoHostTelemetryMissing) catch total absence.\n"
                  "4. **Recovery:** when a target returns, series resume; the alert resolves after its `for:` window clears.\n"
                  "5. **Demo rows:** scenario gauges exist only with the demo overlay; *No data* there in real mode is correct.\n"
                  "Full data-path walkthrough: `docs/troubleshooting.md` (backend-ingestion-OK ≠ dashboard-OK)."))
    return dashboard("obs01-health", "Monitoring Health",
                     ["obs01", "health"], "15s", "now-3h", p,
                     description="Observability pipeline health: targets, scrape durations, cardinality proxy, firing alerts, and (demo mode only) synthetic scenario state.")


# ===========================================================================
# 4. GPU Monitoring (optional module)
# ===========================================================================


def build_gpu():
    _pid[0] = 0
    p = []
    y = 0
    p.append(row("GPU monitoring — optional module", y)); y += 1
    fb_pct = ('100 * DCGM_FI_DEV_FB_USED{gpu=~"$gpu"} '
              '/ (DCGM_FI_DEV_FB_USED{gpu=~"$gpu"} + DCGM_FI_DEV_FB_FREE{gpu=~"$gpu"})')
    p.append(stat("GPU util", 0, y, 5, 4,
                  [tgt("A", 'DCGM_FI_DEV_GPU_UTIL{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                  unit="percent", family="gpu", decimals=1,
                  steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                  desc="GPU utilization percent per device."))
    p.append(stat("FB memory used", 5, y, 5, 4,
                  [tgt("A", fb_pct, "{{host}} gpu{{gpu}}")],
                  unit="percent", family="gpu", decimals=1,
                  desc="Framebuffer used as % of total per device."))
    p.append(stat("Temperature", 10, y, 5, 4,
                  [tgt("A", 'DCGM_FI_DEV_GPU_TEMP{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                  unit="celsius", family="gpu", decimals=1,
                  steps_=steps((None, C_OK), (75, C_WARN), (85, C_CRIT)),
                  desc="GPU temperature. Example thresholds: warning 75°C, critical 85°C."))
    p.append(stat("Power draw", 15, y, 5, 4,
                  [tgt("A", 'DCGM_FI_DEV_POWER_USAGE{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                  unit="watt", family="gpu", decimals=0,
                  steps_=steps((None, C_OK), (400, C_WARN), (500, C_CRIT)),
                  desc="Board power draw in watts (example thresholds 400/500 W)."))
    p.append(stat("Fan speed", 20, y, 4, 4,
                  [tgt("A", 'DCGM_FI_DEV_FAN_SPEED{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                  unit="percent", family="gpu", decimals=0,
                  desc="Fan speed percent where the device reports it (absent on passive/fanless devices — No data is expected there)."))
    y += 4
    p.append(table("Per-GPU snapshot (instant)", 0, y, 12, 6,
                   [tgt("A", 'max by (host, gpu) (DCGM_FI_DEV_GPU_UTIL{gpu=~"$gpu"})', instant=True, fmt="table"),
                    tgt("B", 'max by (host, gpu) (' + fb_pct + ')', instant=True, fmt="table"),
                    tgt("C", 'max by (host, gpu) (DCGM_FI_DEV_GPU_TEMP{gpu=~"$gpu"})', instant=True, fmt="table"),
                    tgt("D", 'max by (host, gpu) (DCGM_FI_DEV_POWER_USAGE{gpu=~"$gpu"})', instant=True, fmt="table")],
                   transforms=[
                       {"id": "joinByField", "options": {"byField": "gpu", "mode": "outer"}},
                       {"id": "organize", "options": {
                           "excludeByName": {"Time": True, "__name__": True, "host": True, "model": True},
                           "indexByName": {},
                           "renameByName": {"Value #A": "util %", "Value #B": "fb used %",
                                            "Value #C": "temp °C", "Value #D": "power W"}}},
                   ],
                   desc="One row per GPU with current utilization, framebuffer, temperature and power — readable at narrow viewports without legend overlap."))
    p.append(text("Optional integration status", 12, y, 12, 6,
                  "**Demo mode:** synthetic GPUs (see below). **Real mode:** requires dcgm-exporter — "
                  "`docs/optional-integrations/gpu-nvidia.md`. Without it these panels show *No data* (correct, not broken)."))
    y += 6
    p.append(ts("GPU utilization", 0, y, 12, 8,
                [tgt("A", 'DCGM_FI_DEV_GPU_UTIL{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                unit="percent", family="gpu", decimals=1,
                steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                desc="Utilization trend per GPU."))
    p.append(ts("GPU temperature", 12, y, 12, 8,
                [tgt("A", 'DCGM_FI_DEV_GPU_TEMP{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                unit="celsius", family="gpu", decimals=1,
                steps_=steps((None, C_OK), (75, C_WARN), (85, C_CRIT)),
                desc="Temperature trend per GPU."))
    y += 8
    p.append(ts("GPU power draw", 0, y, 8, 8,
                [tgt("A", 'DCGM_FI_DEV_POWER_USAGE{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                unit="watt", family="gpu",
                desc="Power trend per GPU."))
    p.append(ts("GPU fan speed", 8, y, 8, 8,
                [tgt("A", 'DCGM_FI_DEV_FAN_SPEED{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                unit="percent", family="gpu",
                desc="Fan trend per GPU where reported."))
    p.append(ts("GPU framebuffer used", 16, y, 8, 8,
                [tgt("A", 'DCGM_FI_DEV_FB_USED{gpu=~"$gpu"}', "{{host}} gpu{{gpu}}")],
                unit="bytes", family="gpu",
                desc="Framebuffer used bytes per GPU."))
    y += 8
    p.append(text("About GPU monitoring (optional module)", 0, y, 24, 6,
                  "**DEMO mode:** the GPUs shown (`demo-gpu-01`, gpu 0/1, model `synthetic-gpu-24g`, 24 GiB framebuffer) are "
                  "**fictional synthetic fixtures** — see `fixtures/README.md`. They imitate dcgm-exporter metric names for "
                  "demonstration only and are not real measurements.\n\n"
                  "**Real mode:** this dashboard expects dcgm-exporter-style metrics (`DCGM_FI_DEV_*`). Setup guide with "
                  "permission requirements: `docs/optional-integrations/gpu-nvidia.md`. The core stack never requires NVIDIA "
                  "hardware; without a GPU exporter these panels simply show *No data*."))
    return dashboard("obs01-gpu", "GPU Monitoring (Optional)",
                     ["obs01", "gpu", "optional"], "30s", "now-1h", p, [gpu_var()],
                     description="Optional GPU module: utilization, framebuffer, temperature, power, fan. Demo data is synthetic; real mode needs dcgm-exporter (see docs/optional-integrations/gpu-nvidia.md).")


# ===========================================================================
# 5. Service & Backup Health
# ===========================================================================


def build_service_backup():
    _pid[0] = 0
    p = []
    y = 0
    p.append(row("Service probes (Blackbox Exporter)", y)); y += 1
    p.append(stat("Endpoints failing probe", 0, y, 6, 4,
                  [tgt("A", 'count(probe_success{job="blackbox-http"} == 0) or on() vector(0)')],
                  steps_=steps((None, C_OK), (1, C_CRIT)),
                  desc="Probed endpoints whose latest probe failed (probe_success == 0). A probe failure is NOT a scrape failure: if blackbox-exporter itself is down, up == 0 and CollectorTargetDown fires instead (see Monitoring Health)."))
    p.append(stat("Exporter scrape health", 6, y, 6, 4,
                  [tgt("A", 'sum(up{job="blackbox-http"})')],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Scrape targets reachable for the blackbox-http job (the exporter itself). Zero renders red: no probing is happening."))
    p.append(stat("Probed endpoints", 12, y, 6, 4,
                  [tgt("A", 'count(probe_success{job="blackbox-http"}) or on() vector(0)')],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Declared probe targets currently reporting. Inert with no targets configured — real mode ships an example target file that is intentionally not loaded."))
    p.append(stat("Targets with TLS metrics", 18, y, 6, 4,
                  [tgt("A", 'count(probe_ssl_earliest_cert_expiry{job="blackbox-http"}) or on() vector(0)')],
                  steps_=steps((None, C_CPU)),
                  desc="Probed https:// targets producing certificate metrics. Plain-http targets never produce them — the TLS panel below stays No data for them by construction (absence, not health)."))
    y += 4
    p.append(ts("Probe success by target", 0, y, 12, 8,
                [tgt("A", 'probe_success{job="blackbox-http"}', "{{instance}}")],
                steps_=steps((None, C_CRIT), (1, C_OK)),
                desc="Latest probe result per declared target: 1 = endpoint answered within the module contract, 0 = failed. Gaps = target not declared or not scraped."))
    p.append(ts("Probe latency by target", 12, y, 12, 8,
                [tgt("A", 'probe_duration_seconds{job="blackbox-http"}', "{{instance}}")],
                unit="s", decimals=2,
                steps_=steps((None, C_OK), (2, C_WARN)),
                desc="Full probe round-trip (DNS+connect+TLS+first byte) per target. Warning line at 2 s — the ServiceHighLatency rule threshold; tune to your endpoint's latency contract."))
    y += 8
    p.append(ts("TLS certificate days remaining", 0, y, 24, 8,
                [tgt("A", '(probe_ssl_earliest_cert_expiry{job="blackbox-http"} - time()) / 86400', "{{instance}}")],
                unit="d", decimals=1,
                steps_=steps((None, C_CRIT), (7, C_WARN), (14, C_OK)),
                desc="Earliest-expiring certificate per https target, in days. Critical <7d, warning <14d — matching the TlsCertificateExpiring* rules. Plain-http targets: No data by construction."))
    y += 8
    p.append(row("Backup & restore health (process vs VERIFIED recoverability)", y)); y += 1
    p.append(table("Backup job status", 0, y, 8, 8,
                   [tgt("A", "obs01_backup_last_exit_code", instant=True, fmt="table")],
                   desc="Last process exit code per declared backup job (emitted by scripts/backup.sh --metrics-dir). 0 = clean exit; non-zero = process failure (BackupJobFailed). No data = job never declared/emitted — absence is never treated as failure. Scrape-label noise (instance/job/obs01_mode/__name__) is omitted by the organize transform so the table shows job + exit code only.",
                   transforms=[{"id": "organize", "options": {
                       "excludeByName": {"Time": True, "__name__": True, "instance": True,
                                         "job": True, "obs01_mode": True},
                       "indexByName": {},
                       "renameByName": {"backup_job": "backup job", "Value": "exit code"}}}]))
    p.append(ts("Last success age by job", 8, y, 8, 8,
                [tgt("A", "time() - obs01_backup_last_success_timestamp_seconds", "{{backup_job}}")],
                unit="s",
                steps_=steps((None, C_OK), (129600, C_WARN)),
                desc="Age of the last SUCCESSFUL backup per job. The clock only advances on success — a failing run lets this grow. BackupStale warns above 36h (daily-or-better cadence assumed; tune per your schedule)."))
    p.append(ts("Verified restore age by job", 16, y, 8, 8,
                [tgt("A", "time() - obs01_backup_last_verified_restore_timestamp_seconds", "{{backup_job}}")],
                unit="s",
                steps_=steps((None, C_OK), (604800, C_WARN)),
                desc="Age of the last VERIFIED restore test per job (stamped by scripts/restore.sh --metrics-dir). This panel intentionally diverges from the success-age panel: execution success is not verified recoverability (BackupRestoreVerificationStale above 7d)."))
    y += 8
    p.append(stat("Destinations unavailable", 0, y, 6, 4,
                  [tgt("A", 'count(obs01_backup_destination_available == 0) or on() vector(0)')],
                  steps_=steps((None, C_OK), (1, C_CRIT)),
                  desc="Backup destinations currently reported unreachable/unwritable (BackupDestinationUnavailable)."))
    p.append(stat("Declared backup jobs", 6, y, 6, 4,
                  [tgt("A", 'count(obs01_backup_job_expected == 1) or on() vector(0)')],
                  steps_=steps((None, C_CPU)),
                  desc="Jobs declared in the registry (obs01_backup_job_expected, emitted by backup.sh runs). Zero = nothing declared: every backup rule stays inert by design."))
    p.append(text("Zero-vs-absent", 12, y, 12, 6,
                  "**No data is a real state here.** Backup telemetry is emitted only when `scripts/backup.sh` / "
                  "`scripts/restore.sh` run with `--metrics-dir=<node_exporter textfile dir>`. An installation that "
                  "never ran them emits nothing and every backup panel shows *No data* — absence is never rendered "
                  "as healthy, and never alerted as failure. A DECLARED job that goes silent is the deliberate "
                  "exception: `BackupTelemetryMissing` fires for it."))
    y += 6
    p.append(row("Alertmanager (routing, grouping, inhibition — zero external delivery)", y)); y += 1
    p.append(stat("Alertmanager up", 0, y, 6, 4,
                  [tgt("A", 'sum(up{job="alertmanager"})')],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Alertmanager scrape health. Zero renders red: alert routing/grouping/inhibition are not being evaluated."))
    p.append(stat("Config reload OK", 6, y, 6, 4,
                  [tgt("A", 'alertmanager_config_last_reload_successful{job="alertmanager"}')],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Last config reload succeeded (1) or failed (0). The shipped config's only receiver is `null` — validated by scripts/check with the pinned image."))
    p.append(stat("Inhibition rules", 12, y, 6, 4,
                  [tgt("A", 'alertmanager_inhibition_rules{job="alertmanager"}')],
                  steps_=steps((None, C_WARN), (1, C_OK)),
                  desc="Inhibition rules loaded (the shipped config defines 2). Zero = config lost or reloaded empty — warning colour."))
    p.append(stat("External notifications sent", 18, y, 6, 4,
                  [tgt("A", 'sum(alertmanager_notifications_total{job="alertmanager"})')],
                  steps_=steps((None, C_OK), (1, C_CRIT)),
                  desc="Sum of every integration's notification counter. With the shipped null-receiver config this MUST stay 0 — non-zero means an external delivery destination was configured outside review (safety invariant; docs/decisions/003-alerting-scope.md)."))
    y += 4
    p.append(ts("Alertmanager alerts by state", 0, y, 24, 8,
                [tgt("A", 'alertmanager_alerts{job="alertmanager"}', "{{state}}")],
                desc="alertmanager_alerts by state: active = firing and routed; suppressed = silenced OR inhibited (delivery held back — local noise reduction, visible even with a null receiver); unprocessed = awaiting the initial group_wait. This is the dashboard view of active-vs-inhibited without querying the AM API."))
    y += 8
    p.append(text("About this dashboard", 0, y, 24, 7,
                  "### Service & Backup Health\n\n"
                  "- **Service probes**: Blackbox Exporter results for declared targets (real mode: `config/prometheus/targets/*.yml`; demo mode: the container-network-only synthetic target).\n"
                  "- **Backup & restore**: the four separate facts — process exit, last success, last VERIFIED restore, destination availability. Divergence between them is the point.\n"
                  "- **Alertmanager**: local mechanics only (routing/grouping/repeat/inhibition); zero external delivery ships by default.\n"
                  "- *No data* means the corresponding telemetry was never emitted (zero-vs-absent) — not that everything is fine.\n"
                  "- Runbooks: `docs/alert-runbooks.md`; design record: `docs/decisions/003-alerting-scope.md`."))
    return dashboard("obs01-svcbackup", "Service & Backup Health",
                     ["obs01", "service", "backup", "blackbox", "alertmanager"], "30s", "now-1h", p,
                     description="Blackbox probe availability/latency/TLS runway, backup process-vs-verified-recoverability divergence, and Alertmanager local mechanics (zero external delivery).")


# ===========================================================================
# 6. Demo notice (demo overlay only)
# ===========================================================================


def build_demo_notice():
    _pid[0] = 0
    p = []
    p.append(text("DEMO NOTICE", 0, 0, 24, 12,
                  "# ⚠ DEMONSTRATION MODE — ALL TELEMETRY IS SYNTHETIC\n\n"
                  "Every number on every dashboard in this deployment comes from `fixtures/timeline/` — a "
                  "**pre-generated, deterministic, fictional** scenario (`demo-node-01/02/03`, `demo-gpu-01` with fictional "
                  "24 GiB GPUs). **No real host, GPU, container, or network is being monitored.** Do not interpret any "
                  "value as a measurement.\n\n"
                  "The scenario runs NORMAL → DEGRADED → ALERTING → RECOVERING → NORMAL over ~24 minutes "
                  "(96 cycles × 15 s), including a simulated host going offline (demo-node-03, cycles 56–71). "
                  "Alerts you see firing are **real Prometheus rule evaluations over synthetic input**.\n\n"
                  "The synthetic backup pipeline runs a parallel arc: the job stays healthy (exit 0, fresh success, "
                  "destination available) while the last VERIFIED restore test is 8 days stale — "
                  "BackupRestoreVerificationStale fires ~cycle 41 and resolves at cycle 64 when the synthetic "
                  "restore test lands. The demo-node-01 `/data` drain also trips the capacity-projection rule "
                  "(~cycle 65; resolves at the cycle-90 cleanup). Watch the *Service & Backup Health* dashboard.\n\n"
                  "- Scenario + expectations: `fixtures/README.md`\n"
                  "- Stop everything: `scripts/demo-down.sh`\n"
                  "- Real monitoring mode: `docs/deployment.md` (this notice dashboard is not loaded in real mode)"))
    p.append(stat("Scenario phase", 0, 12, 6, 4,
                  [tgt("A", "obs01_demo_scenario_phase")], mappings=phase_mappings(),
                  desc="Current synthetic scenario phase."))
    p.append(stat("Timeline complete", 6, 12, 6, 4,
                  [tgt("A", "obs01_demo_timeline_complete")],
                  mappings={"type": "value", "options": {
                      "0": {"text": "in progress", "color": C_CPU},
                      "1": {"text": "complete", "color": C_OK}}},
                  desc="1 = synthetic timeline finished."))
    p.append(stat("Fixture fleet up", 12, 12, 6, 4,
                  [tgt("A", "obs01_fixture_fleet_up")],
                  steps_=steps((None, C_CRIT), (1, C_OK)),
                  desc="Synthetic fleet liveness."))
    p.append(stat("Synthetic hosts reporting", 18, 12, 6, 4,
                  [tgt("A", 'count(count by (host) (node_boot_time_seconds{host=~"demo-.*"})) or on() vector(0)')],
                  desc="Demo hosts currently serving synthetic telemetry (drops during the offline window — expected)."))
    p.append(ts("Synthetic network rx by host", 0, 16, 12, 8,
                [tgt("A", E_NET_RX.format(h='demo-.*'), "{{host}}")],
                unit="bps", family="net",
                desc="Synthetic receive throughput — watch the demo-node-02 spike during the ALERTING phase."))
    p.append(ts("Synthetic CPU utilization by host", 12, 16, 12, 8,
                [tgt("A", E_CPU.format(h="demo-.*"), "{{host}}")],
                unit="percent", family="cpu", decimals=1,
                steps_=steps((None, C_OK), (85, C_WARN), (95, C_CRIT)),
                desc="Synthetic CPU utilization — demo-node-01 ramps through DEGRADED into ALERTING, then recovers."))
    p.append(ts("Scenario phase timeline", 0, 24, 12, 8,
                [tgt("A", "obs01_demo_scenario_phase", "phase")],
                mappings=phase_mappings(), draw_style="steps",
                desc="Readable scenario state over time — stepped line + value mappings (NORMAL / DEGRADED / ALERTING / RECOVERING / NORMAL-recovered)."))
    p.append(text("Incident timeline — what to observe in each phase", 12, 24, 12, 8,
                  "| Phase | Cycles | What users should observe |\n|---|---|---|\n"
                  "| **NORMAL** | 0–23 | all three hosts reporting; moderate CPU/GPU; no alerts firing |\n"
                  "| **DEGRADED** | 24–47 | demo-node-01 CPU ramps 55→92%; node-02 load rises; GPU demand spikes; node-01 /data consumption climbs; warnings begin |\n"
                  "| **ALERTING** | 48–80 | node-01 CPU plateau ≥97.5% (critical CPU fires); available memory <10%; node-02 network spike (~12×) + IO-heavy; **demo-node-03 offline cycles 56–71** — its panels GAP (absence, never zeros) |\n"
                  "| **RECOVERING** | 81–89 | CPU/memory/traffic normalize; node-03 telemetry resumes cycle 72; alerts resolve after their `for:` windows |\n"
                  "| **NORMAL (complete)** | 90–95 | steady state; `obs01_demo_timeline_complete` = 1 on the final cycle |\n\n"
                  "All values synthetic; alerts are real rule evaluations over synthetic input. Parallel backup arc: "
                  "restore-verification staleness fires ~41, resolves ~64; /data capacity projection fires ~65, "
                  "resolves ~90. Rendered evidence: `assets/screenshots/`."))
    return dashboard("obs01-demo-notice", "⚠ DEMO NOTICE — synthetic data",
                     ["obs01", "demo", "synthetic"], "15s", "now-1h", p,
                     description="Demo-mode only. States clearly that all telemetry is synthetic and shows scenario state. Not loaded in real monitoring mode.")


# ===========================================================================

def main() -> int:
    core = {
        "infrastructure-overview.json": build_overview(),
        "host-details.json": build_host_details(),
        "monitoring-health.json": build_health(),
        "gpu-monitoring.json": build_gpu(),
        "service-and-backup-health.json": build_service_backup(),
    }
    demo = {"demo-notice.json": build_demo_notice()}
    for sub, files in (("core", core), ("demo", demo)):
        outdir = os.path.join(ROOT, "dashboards", sub)
        os.makedirs(outdir, exist_ok=True)
        for name, doc in files.items():
            path = os.path.join(outdir, name)
            with open(path, "w", encoding="utf-8") as f:
                json.dump(doc, f, indent=2, ensure_ascii=False, sort_keys=True)
                f.write("\n")
            print(f"wrote {os.path.relpath(path, ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())