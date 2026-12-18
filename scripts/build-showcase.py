#!/usr/bin/env python3
"""Deterministic generator for the static interactive showcase.

Reads ONLY committed repo artifacts:
  - fixtures/timeline/cycle-NNN/obs01-fleet.prom  (the synthetic fleet)
  - fixtures/timeline/manifest.json               (seed, phases, expectations)
  - config/prometheus/rules/*.yml + rules-demo    (alert names/severities/for)
  - docs/alert-runbooks.md                        (guided walkthroughs)

Writes ONE self-contained file: showcase/index.html (inline CSS/JS/SVG + an
embedded data JSON). No timestamps, no randomness, no network: byte-for-byte
deterministic for identical inputs. `--check` regenerates into a temp file
and compares against the committed artifact (used by scripts/check and the
pages workflow gate).

The showcase SIMULATES a small-business infrastructure from the repo's
deterministic synthetic timeline. Overlays that the live stack injects
differently (probe outage, capacity drain, mitigation) are labeled as
showcase overlays in the UI; the honest separation is the point.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(ROOT, "showcase")
OUT_FILE = os.path.join(OUT_DIR, "index.html")
CYCLE_SECONDS = 15
ANCHOR = 1760000000  # fixtures/generate.py BACKUP_TS_ANCHOR (documented there)

HOSTS = ["demo-node-01", "demo-node-02", "demo-node-03"]


# ---------------------------------------------------------------- timeline --

def parse_timeline() -> list[dict]:
    """One dict per cycle: per-host cpu/mem/disk, backup gauges, phase."""
    dirs = sorted(glob.glob(os.path.join(ROOT, "fixtures", "timeline", "cycle-*")))
    cycles = []
    prev_cpu: dict[tuple, float] = {}
    for d in dirs:
        path = os.path.join(d, "obs01-fleet.prom")
        if not os.path.isfile(path):
            continue
        vals: dict[tuple, dict] = {}
        for line in open(path, encoding="utf-8"):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            m = re.match(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)\{([^}]*)\}\s+(-?[0-9.eE+-]+)$', line)
            if not m:
                continue
            metric = m.group(1)
            labels = dict(re.findall(r'([a-zA-Z_][a-zA-Z0-9_]*)="([^"]*)"', m.group(2)))
            vals[(metric, tuple(sorted(labels.items())))] = float(m.group(3))
        cyc: dict = {"cpu": {}, "mem": {}, "disk": {}, "backup": {}, "phase": None}
        # per-host cpu busy % from counter deltas (same math as rate-over-cycle)
        cur_cpu: dict[tuple, float] = {}
        idle_delta: dict[str, float] = {h: 0.0 for h in HOSTS}
        tot_delta: dict[str, float] = {h: 0.0 for h in HOSTS}
        for (metric, lab), v in vals.items():
            if metric != "node_cpu_seconds_total":
                continue
            lm = dict(lab)
            h = lm.get("host")
            if h not in HOSTS:
                continue
            key = (h, lm.get("cpu"), lm.get("mode"))
            cur_cpu[key] = v
            if key in prev_cpu:
                d = v - prev_cpu[key]
                tot_delta[h] += d
                if lm.get("mode") == "idle":
                    idle_delta[h] += d
        for h in HOSTS:
            if tot_delta.get(h, 0) > 0:
                cyc["cpu"][h] = round(100.0 * (1.0 - idle_delta[h] / tot_delta[h]), 2)
        prev_cpu = cur_cpu
        # memory available %
        for h in HOSTS:
            tot = vals.get(("node_memory_MemTotal_bytes", tuple(sorted({"host": h}.items()))))
            avl = vals.get(("node_memory_MemAvailable_bytes", tuple(sorted({"host": h}.items()))))
            if tot and avl:
                cyc["mem"][h] = round(100.0 * avl / tot, 2)
        # filesystem usage % per host+mount
        for (metric, lab), v in vals.items():
            if metric == "node_filesystem_size_bytes":
                lm = dict(lab)
                key = ("node_filesystem_avail_bytes", tuple(sorted(lm.items())))
                avl = vals.get(key)
                if avl is not None and v > 0:
                    mount = lm.get("mountpoint")
                    host = lm.get("host")
                    if host in HOSTS:
                        cyc["disk"][f"{host}{mount}"] = round(100.0 * (1.0 - avl / v), 2)
        # backup gauges (demo-backup job)
        bl = tuple(sorted({"backup_job": "demo-backup"}.items()))
        exp = vals.get(("obs01_backup_job_expected", bl))
        ex = vals.get(("obs01_backup_last_exit_code", bl))
        suc = vals.get(("obs01_backup_last_success_timestamp_seconds", bl))
        res = vals.get(("obs01_backup_last_verified_restore_timestamp_seconds", bl))
        dst = vals.get(("obs01_backup_destination_available", bl))
        if exp is not None:
            cyc["backup"] = {
                "expected": exp, "exit": ex,
                "success_age_s": round(ANCHOR - suc, 1) if suc else None,
                "restore_age_s": round(ANCHOR - res, 1) if res else None,
                "dest": dst,
            }
        ph = vals.get(("obs01_demo_scenario_phase", ()))
        cyc["phase"] = int(ph) if ph is not None else None
        cycles.append(cyc)
    return cycles


def parse_rules() -> dict:
    """alert name -> {severity, for_cycles} from the shipped rule files."""
    out = {}
    paths = sorted(glob.glob(os.path.join(ROOT, "config", "prometheus", "rules", "*.yml")))
    paths += sorted(glob.glob(os.path.join(ROOT, "config", "demo", "rules-demo", "*.yml")))
    for p in paths:
        text = open(p, encoding="utf-8").read()
        for block in re.split(r"(?=^\s*- alert:\s*)", text, flags=re.MULTILINE):
            m = re.search(r"^\s*- alert:\s*(\S+)", block, re.MULTILINE)
            if not m:
                continue
            name = m.group(1)
            sev = re.search(r'severity:\s*(\S+)', block)
            frm = re.search(r'^\s*for:\s*(\d+)m\s*$', block, re.MULTILINE)
            out[name] = {
                "severity": sev.group(1) if sev else "warning",
                "for_cycles": int(frm.group(1)) * 60 // CYCLE_SECONDS if frm else 0,
            }
    return out


def parse_runbooks(alerts: list[str]) -> dict:
    """Curated walkthrough sections per alert name from docs/alert-runbooks.md."""
    path = os.path.join(ROOT, "docs", "alert-runbooks.md")
    text = open(path, encoding="utf-8").read()
    sections = {}
    cur = None
    buf: list[str] = []
    for line in text.splitlines():
        m = re.match(r"^##\s+(.+?)\s*$", line)
        if m:
            if cur:
                sections[cur] = buf
            cur = m.group(1).strip()
            buf = []
            continue
        if cur:
            buf.append(line)
    if cur:
        sections[cur] = buf
    want = ("What happened", "Likely causes", "Verify & diagnose",
            "Safe remediation", "Escalate when", "Recovery verification")
    out = {}
    for name in alerts:
        body = sections.get(name)
        if not body:
            continue
        curated = {}
        field = None
        for line in body:
            hit = next((w for w in want if line.strip().startswith(f"**{w}")), None)
            if hit:
                field = hit
                curated[hit] = [line.split("**", 2)[-1].lstrip(": ").strip() or ""]
                continue
            if field and line.strip():
                curated[field].append(line.strip())
        out[name] = {k: [x for x in v if x] for k, v in curated.items()}
    return out


# ------------------------------------------------------------- scenarios ----

def simulate(cycles: list[dict], rules: dict, window: tuple[int, int],
             conds: dict) -> list[dict]:
    """pending->firing->(inhibited)->resolved segments per alert over window.

    conds: alert name -> list[bool] indexed by cycle (condition truth).
    `for:` persistence mirrors the repo rule engine at 15 s pacing; an alert
    resolves the cycle its condition goes false (no persistence needed).
    """
    a, b = window
    out = []
    for name, cond in conds.items():
        rule = rules.get(name, {"severity": "warning", "for_cycles": 0})
        need = rule["for_cycles"]
        segs = []
        state = None
        start = None
        pending_since = None
        for c in range(a, b + 1):
            t = cond[c] if c < len(cond) else False
            if t:
                if state is None:
                    state = "pending"
                    start = c
                    pending_since = c
                elif state == "pending" and (c - pending_since) >= need:
                    state = "firing"
                    segs.append({"state": "pending", "from": start, "to": c - 1})
                    start = c
            else:
                if state in ("pending", "firing"):
                    segs.append({"state": state, "from": start, "to": c - 1})
                    state = None
                    start = None
        if state is not None:
            segs.append({"state": state, "from": start, "to": b})
        out.append({"alert": name, "severity": rule["severity"],
                    "for_cycles": need, "segments": segs})
    return out


def build_data() -> dict:
    cycles = parse_timeline()
    rules = parse_rules()
    n = len(cycles)

    def series(fn):
        return [fn(c) for c in range(n)]

    def cpu(h):
        return series(lambda c: cycles[c]["cpu"].get(h))

    def mem(h):
        return series(lambda c: cycles[c]["mem"].get(h))

    def disk(key):
        return series(lambda c: cycles[c]["disk"].get(key))

    # overlay helpers ------------------------------------------------------
    def scn_fs_usage(c):
        """S3 showcase overlay: synthetic host scn-fs escalation/cleanup."""
        if 16 <= c < 44:
            return 92.0
        if 44 <= c < 76:
            return 96.0
        if 76 <= c < 90:
            return 60.0
        return None

    def s6_data_usage(c):
        """S6 showcase: timeline /data curve + mitigation overlay at 82."""
        if c >= 82:
            return 70.0
        return disk("/data")[c] if disk("/data")[c] is not None else None

    s6_series = disk("demo-node-01/data")

    def probe_success(c, outage):
        return 0.0 if outage and outage[0] <= c < outage[1] else 1.0

    def probe_latency(c):
        # deterministic synthetic latency (no randomness): slow window during
        # the S2 outage shows elevated probe_duration_seconds.
        return 0.0018 + 0.0004 * ((c * 7) % 5)

    def backup_field(field):
        return series(lambda c: (cycles[c]["backup"].get(field)))

    base = {
        "cycleSeconds": CYCLE_SECONDS,
        "cycles": n,
        "cpu": {h: cpu(h) for h in HOSTS},
        "mem": {h: mem(h) for h in HOSTS},
        "disk": {
            "demo-node-01/": disk("demo-node-01/"),
            "demo-node-01/data": s6_series,
            "demo-node-02/": disk("demo-node-02/"),
            "demo-node-03/": disk("demo-node-03/"),
        },
        "backup": {k: backup_field(k) for k in
                   ("exit", "success_age_s", "restore_age_s", "dest", "expected")},
        "phase": series(lambda c: cycles[c]["phase"]),
    }

    scenarios = []
    runbook_alerts = set()

    def add(sid, title, window, focus, impact, overlays, conds, inhibit=None,
            probe_outage=None, charts=("cpu", "mem", "storage", "probe", "backup")):
        sim = simulate(cycles, rules, window, conds)
        if inhibit:
            for seg in sim:
                if seg["alert"] == inhibit[0]:
                    seg["inhibited"] = [i for i in inhibit[1]]
        for seg in sim:
            runbook_alerts.add(seg["alert"])
        scenarios.append({
            "id": sid, "title": title, "window": list(window), "focus": focus,
            "impact": impact, "overlays": overlays, "alerts": sim,
            "probeOutage": list(probe_outage) if probe_outage else None,
            "charts": list(charts),
        })

    # Healthy Baseline: cycles 0-23, timeline only. The backup divergence is
    # visible as PENDING here (restore verification already stale) — honest.
    add("baseline", "Healthy Baseline", (0, 23), 12,
        ["All three hosts report; the service probe answers; backup exit code 0.",
         "The verified-restore clock is ALREADY stale (8 days) — the alert is "
         "pending, not firing. Proactive monitoring surfaces this before an "
         "incident needs the backups.",
         "No alert is firing in this window: green means green, gaps would mean "
         "absence."],
        [], {"BackupRestoreVerificationStale": [c < 64 for c in range(n)]})

    # S1: backup process green, restore verification stale -> fires -> real
    # restore test (cycle 64 in the timeline) resolves it.
    add("s1", "S1 — Backup Exit 0, Stale Verified Restore", (0, 75), 45,
        ["The backup process is healthy: exit 0, fresh success, destination up.",
         "But the last VERIFIED restore test is 8 days old — a backup nobody "
         "has restore-tested is an assumption, not a recovery capability.",
         "The fix is not another backup run: it is an actual restore test, "
         "which stamps the verified-restore clock and clears the alert."],
        ["Timeline data only (fixtures backup gauges)."],
        {"BackupRestoreVerificationStale": [c < 64 for c in range(n)]},
        charts=("backup",))

    # S2: probe outage overlay (live stack: stop the probe-target container).
    add("s2", "S2 — Website / Service Outage & Recovery", (16, 48), 34,
        ["The probed endpoint stops answering while the Blackbox exporter "
         "stays up: probe_success 0 with up 1 — a SERVICE failure, not a "
         "monitoring failure.",
         "ServiceEndpointDown fires after its 2-minute persistence window; "
         "CollectorTargetDown stays silent because the scrape path is fine.",
         "Recovery = the endpoint answers again; probe_success returns to 1 "
         "and the alert resolves."],
        ["Showcase overlay: probe_success forced to 0 for cycles 24-35 "
         "(live stack: docker compose stop probe-target)."],
        {"ServiceEndpointDown": [24 <= c < 36 for c in range(n)]},
        probe_outage=(24, 36), charts=("probe",))

    # S3: storage escalation + Alertmanager inhibition on the synthetic host.
    add("s3", "S3 — Storage Warning → Critical + Inhibition", (12, 90), 69,
        ["scn-fs crosses 90% (warning tier), then 95% (critical tier).",
         "Alertmanager inhibits the warning tier while the critical tier is "
         "active for the same entity: one incident, one notification stream.",
         "Cleanup (back under 90%) resolves both tiers; inhibition ends with "
         "the critical."],
        ["Showcase overlay: synthetic host scn-fs usage 92% (cycles 16-43), "
         "96% (44-75), 60% (76-89). The timeline's own demo-node-01 /data "
         "curve also crosses 90% late in the window — honest fixture behavior."],
        {"HostFilesystemSpaceLow": [True if c >= 16 else False for c in range(n)],
         "HostFilesystemSpaceCritical": [44 <= c < 76 for c in range(n)]},
        inhibit=("HostFilesystemSpaceLow", [[64, 76]]),
        charts=("storage",))

    # S4: node-03 offline window renders as an honest gap.
    add("s4", "S4 — Silent/Stale Exporter (Absence ≠ Zero)", (48, 80), 64,
        ["demo-node-03 stops reporting for cycles 56-71 while the fixture "
         "exporter stays up.",
         "Its panels render a LINE GAP — absence, never a fabricated 0%.",
         "DemoHostTelemetryMissing fires on the absence; telemetry resumes at "
         "cycle 72 and the alert resolves."],
        ["Timeline data only (node-03 absence window)."],
        {"DemoHostTelemetryMissing": [56 <= c < 72 for c in range(n)]},
        charts=("cpu", "mem"))

    # S5: sustained memory pressure (timeline window), transient dips inert.
    add("s5", "S5 — Sustained Memory Pressure", (44, 84), 60,
        ["demo-node-01 available memory drops below 10% and STAYS there "
         "(cycles 48-77).",
         "HostLowMemoryAvailable fires after its 5-minute persistence window; "
         "a single-sample dip would NOT fire (unit-proven inert).",
         "Memory normalizes at cycle 78; the alert resolves."],
        ["Timeline data only (memory curve)."],
        {"HostLowMemoryAvailable": [48 <= c < 78 for c in range(n)]},
        charts=("mem",))

    # S6: guarded capacity trend on the /data curve + mitigation overlay.
    add("s6", "S6 — Predictable Capacity Exhaustion", (24, 92), 56,
        ["demo-node-01 /data drains steadily above the 70% usage guard.",
         "The guarded predict_linear projection (>=12 samples, >70% usage, "
         "7-day horizon negative) fires HostFilesystemPredictedExhaustion — "
         "a capacity-planning signal, not an outage.",
         "Mitigation (resize/cleanup at cycle 82 in the showcase overlay) "
         "flattens usage and clears the projection; the alert resolves."],
        ["Showcase overlay: usage flattened to 70% from cycle 82 (mitigation). "
         "Projection is computed in-page over the visible window trend "
         "(showcase approximation of the repo's predict_linear[6h] rule)."],
        {"HostFilesystemPredictedExhaustion": [True] * n},  # recomputed in-page
        charts=("storage",))

    runbooks = parse_runbooks(sorted(runbook_alerts))
    return {"base": base, "scenarios": scenarios, "runbooks": runbooks,
            "rules": rules}

HTML_TEMPLATE = r"""<!doctype html>
<html lang="en" data-theme="dark">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Observability Starter — Interactive Scenario Showcase</title>
<meta name="description" content="Static, offline-capable interactive tour of the observability-starter monitoring scenarios. All data synthetic and generated from the repo's deterministic fixture timeline.">
<style>
:root, [data-theme="dark"] {
  --bg: #0a0e13; --panel: #111827; --panel2: #0d1420; --text: #e5e7eb;
  --muted: #9ca3af; --accent: #10b981; --accent-dim: #065f46;
  --warn: #f59e0b; --crit: #ef4444; --inhibit: #a78bfa; --line: #1f2937;
  --gap: rgba(148, 163, 184, 0.16);
}
[data-theme="light"] {
  --bg: #f8fafc; --panel: #ffffff; --panel2: #f1f5f9; --text: #111827;
  --muted: #4b5563; --accent: #047857; --accent-dim: #d1fae5;
  --warn: #b45309; --crit: #b91c1c; --inhibit: #6d28d9; --line: #e2e8f0;
  --gap: rgba(100, 116, 139, 0.18);
}
* { box-sizing: border-box; }
html { scroll-behavior: smooth; }
body {
  margin: 0; background: var(--bg); color: var(--text);
  font: 15px/1.55 system-ui, -apple-system, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
}
.eyebrow, .mono { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
.eyebrow { font-size: 11px; letter-spacing: 0.14em; text-transform: uppercase; color: var(--muted); }
a { color: var(--accent); }
:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
.nav {
  position: sticky; top: 0; z-index: 10; display: flex; flex-wrap: wrap;
  gap: 10px; align-items: center; padding: 10px 16px;
  background: color-mix(in srgb, var(--panel) 92%, transparent);
  border-bottom: 1px solid var(--line); backdrop-filter: blur(6px);
}
.nav .brand { font-weight: 700; letter-spacing: 0.02em; margin-right: auto; }
.nav .brand span { color: var(--accent); }
.nav a, .nav button {
  color: var(--text); text-decoration: none; font-size: 13px;
  padding: 6px 10px; border: 1px solid var(--line); border-radius: 8px;
  background: var(--panel2); cursor: pointer;
}
.nav a:hover, .nav button:hover { border-color: var(--accent); }
.hero { padding: 28px 16px 8px; max-width: 1100px; margin: 0 auto; }
.badge {
  display: inline-block; font-family: ui-monospace, Menlo, Consolas, monospace;
  font-size: 11px; letter-spacing: 0.12em; color: var(--bg);
  background: var(--warn); border-radius: 999px; padding: 3px 10px; font-weight: 700;
}
[data-theme="light"] .badge { color: #fff; }
.hero h1 { font-size: clamp(22px, 4vw, 34px); margin: 12px 0 6px; }
.hero p { color: var(--muted); max-width: 860px; }
main { max-width: 1100px; margin: 0 auto; padding: 8px 16px 40px; }
.pills { display: flex; flex-wrap: wrap; gap: 8px; margin: 14px 0; }
.pills button {
  font-size: 13px; padding: 7px 12px; border-radius: 999px; cursor: pointer;
  border: 1px solid var(--line); background: var(--panel); color: var(--text);
}
.pills button[aria-selected="true"] {
  background: var(--accent-dim); border-color: var(--accent); color: var(--text); font-weight: 600;
}
.card {
  background: var(--panel); border: 1px solid var(--line); border-radius: 12px;
  padding: 14px 16px; margin-bottom: 14px;
}
.card h2 { font-size: 18px; margin: 4px 0 2px; }
.card h3 { font-size: 14px; margin: 10px 0 6px; }
.kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); gap: 10px; }
.kpi { background: var(--panel2); border: 1px solid var(--line); border-radius: 10px; padding: 10px 12px; }
.kpi .v { font-size: 22px; font-weight: 700; font-family: ui-monospace, Menlo, Consolas, monospace; }
.kpi .v.ok { color: var(--accent); } .kpi .v.warn { color: var(--warn); } .kpi .v.crit { color: var(--crit); }
.kpi .s { font-size: 12px; color: var(--muted); }
.overlay-note { border-left: 3px solid var(--warn); background: var(--panel2); padding: 8px 12px; border-radius: 0 8px 8px 0; font-size: 13px; color: var(--muted); margin: 8px 0; }
.charts { display: grid; grid-template-columns: repeat(auto-fit, minmax(320px, 1fr)); gap: 12px; }
.chart { background: var(--panel2); border: 1px solid var(--line); border-radius: 10px; padding: 10px; }
.chart svg { width: 100%; height: auto; display: block; }
.scroll-x { overflow-x: auto; }
table { border-collapse: collapse; font-size: 12px; font-family: ui-monospace, Menlo, Consolas, monospace; }
th, td { border: 1px solid var(--line); padding: 3px 7px; text-align: left; white-space: nowrap; }
th { color: var(--muted); }
details summary { cursor: pointer; font-size: 12px; color: var(--muted); padding: 4px 0; }
.tl-row { display: grid; grid-template-columns: 220px 1fr; gap: 8px; align-items: center; margin: 6px 0; }
.tl-name { font-size: 12px; font-family: ui-monospace, Menlo, Consolas, monospace; overflow-wrap: anywhere; }
.tl-track { position: relative; height: 18px; background: var(--panel2); border: 1px solid var(--line); border-radius: 6px; }
.tl-seg { position: absolute; top: 2px; bottom: 2px; border-radius: 4px; }
.tl-seg.pending { background: var(--warn); opacity: 0.75; }
.tl-seg.firing { background: var(--crit); }
.tl-seg.inhibited { background: repeating-linear-gradient(45deg, var(--inhibit), var(--inhibit) 4px, var(--panel) 4px, var(--panel) 8px); }
.tl-legend { display: flex; flex-wrap: wrap; gap: 12px; font-size: 11px; color: var(--muted); margin-top: 6px; }
.dot { display: inline-block; width: 10px; height: 10px; border-radius: 3px; margin-right: 4px; vertical-align: -1px; }
.runbook details { border: 1px solid var(--line); border-radius: 10px; padding: 8px 12px; margin: 8px 0; background: var(--panel2); }
.runbook summary { font-weight: 600; font-size: 14px; }
.runbook h4 { margin: 10px 0 4px; font-size: 13px; color: var(--accent); }
.runbook ul { margin: 4px 0 8px; padding-left: 18px; }
.runbook li { margin: 3px 0; font-size: 13px; }
code { font-family: ui-monospace, Menlo, Consolas, monospace; font-size: 12px; background: var(--panel2); border: 1px solid var(--line); border-radius: 4px; padding: 1px 5px; overflow-wrap: anywhere; }
pre { background: var(--panel2); border: 1px solid var(--line); border-radius: 8px; padding: 10px 12px; overflow-x: auto; font-size: 13px; }
footer { border-top: 1px solid var(--line); margin-top: 20px; padding: 16px; color: var(--muted); font-size: 13px; max-width: 1100px; margin-inline: auto; }
@media (max-width: 640px) {
  .tl-row { grid-template-columns: 1fr; }
  .nav { gap: 6px; }
}
</style>
</head>
<body>
<nav class="nav" aria-label="primary">
  <span class="brand">observability<span>-starter</span> <span class="eyebrow">scenario showcase</span></span>
  <a href="https://github.com/thornetech/observability-starter">GitHub</a>
  <a href="https://thornetech.co">ThorneTech</a>
  <a href="https://github.com/thornetech/observability-starter/blob/main/docs/alert-runbooks.md">Runbooks</a>
  <a href="https://github.com/thornetech/observability-starter/blob/main/docs/deployment.md">Deploy</a>
  <button id="theme-toggle" type="button" aria-pressed="true">Light mode</button>
</nav>
<header class="hero">
  <span class="badge">SYNTHETIC SCENARIO DATA</span>
  <h1>Experience a small-business monitoring incident in 30 seconds</h1>
  <p>This interactive tour <strong>simulates</strong> a small-business infrastructure using this
  repository's deterministic synthetic timeline (fictional hosts, seeded cycles — never real
  measurements). The <strong>actual deployable stack</strong> — Prometheus + Grafana +
  Alertmanager + Blackbox Exporter with the shipped rules, dashboards and runbooks — runs locally
  with <code>scripts/setup.sh &amp;&amp; scripts/demo-up.sh</code> (Docker required; no cloud, no
  external delivery). Everything below is generated byte-deterministically from the repo's
  committed fixtures, alert rules and runbooks: this page works offline (<code>file://</code>) and
  makes zero external runtime requests.</p>
</header>
<main>
  <section id="tour" aria-label="scenario tour">
    <div class="pills" role="tablist" aria-label="scenarios" id="pills"></div>
    <article class="card" id="scenario" aria-live="polite"></article>
  </section>
  <section class="card" id="deploy">
    <span class="eyebrow">run the real thing</span>
    <h2>From showcase to deployed stack</h2>
    <pre>scripts/setup.sh &amp;&amp; scripts/demo-up.sh   # isolated demo stack, synthetic telemetry
scripts/check                            # one-command quality gate
tests/run-scenarios.sh                   # the same 6 scenarios, live-observed</pre>
    <p class="s" style="color:var(--muted);font-size:13px">Deployment, configuration, backup/restore and
    the runbook catalog: <a href="https://github.com/thornetech/observability-starter/blob/main/docs/deployment.md">docs/deployment.md</a>,
    <a href="https://github.com/thornetech/observability-starter/blob/main/docs/alert-runbooks.md">docs/alert-runbooks.md</a>.</p>
  </section>
</main>
<footer>
  Synthetic showcase — generated deterministically by <code>scripts/build-showcase.py</code> from
  <code>fixtures/timeline/</code>, the shipped alert rules and <code>docs/alert-runbooks.md</code>.
  Not affiliated with, and not endorsed by, Prometheus, Grafana, NVIDIA, or any vendor.
  <a href="https://github.com/thornetech/observability-starter">thornetech/observability-starter</a>.
</footer>
<script id="showcase-data" type="application/json">__SHOWCASE_DATA__</script>
<script>
(function () {
  "use strict";
  var DATA = JSON.parse(document.getElementById("showcase-data").textContent);
  var B = DATA.base;
  var CY = B.cycleSeconds;
  var state = { scenario: DATA.scenarios[0].id };

  // ---- theme ------------------------------------------------------------
  var root = document.documentElement;
  var btn = document.getElementById("theme-toggle");
  function applyTheme(t) {
    root.setAttribute("data-theme", t);
    btn.textContent = t === "dark" ? "Light mode" : "Dark mode";
    btn.setAttribute("aria-pressed", t === "light" ? "true" : "false");
    try { localStorage.setItem("obs05-showcase-theme", t); } catch (e) {}
  }
  var saved = null;
  try { saved = localStorage.getItem("obs05-showcase-theme"); } catch (e) {}
  applyTheme(saved === "light" ? "light" : (saved === "dark" ? "dark" : "dark"));
  btn.addEventListener("click", function () {
    applyTheme(root.getAttribute("data-theme") === "dark" ? "light" : "dark");
  });

  // ---- helpers ----------------------------------------------------------
  function el(tag, attrs, children) {
    var n = document.createElement(tag);
    for (var k in attrs || {}) {
      if (k === "class") n.className = attrs[k];
      else if (k === "text") n.textContent = attrs[k];
      else n.setAttribute(k, attrs[k]);
    }
    (children || []).forEach(function (c) { n.appendChild(c); });
    return n;
  }
  function fmt(v, d) { return v == null ? "—" : Number(v).toFixed(d == null ? 1 : d); }

  // ---- SVG chart ---------------------------------------------------------
  function chart(svgHost, title, seriesList, opts) {
    opts = opts || {};
    var W = 720, H = 240, L = 46, R = 10, T = 14, Bo = 26;
    var a = opts.from, b = opts.to;
    var lo = opts.yMin, hi = opts.yMax;
    if (lo == null) {
      lo = Infinity; hi = -Infinity;
      seriesList.forEach(function (s) { s.data.forEach(function (v, i) {
        if (v != null) { if (v < lo) lo = v; if (v > hi) hi = v; } }); });
      if (lo === Infinity) { lo = 0; hi = 1; }
      var pad = (hi - lo) * 0.12 || 1; lo -= pad; hi += pad;
    }
    function X(i) { return L + (i - a) / Math.max(1, b - a) * (W - L - R); }
    function Y(v) { return T + (1 - (v - lo) / (hi - lo)) * (H - T - Bo); }
    var svg = '<svg viewBox="0 0 ' + W + " " + H + '" role="img" aria-label="' + title + '">';
    // gap bands (absence windows)
    (opts.gaps || []).forEach(function (g) {
      svg += '<rect x="' + X(g[0]) + '" y="' + T + '" width="' + Math.max(0, X(g[1]) - X(g[0])) +
             '" height="' + (H - T - Bo) + '" fill="var(--gap)"/>';
      svg += '<text x="' + ((X(g[0]) + X(g[1])) / 2) + '" y="' + (T + 12) +
             '" font-size="10" fill="var(--muted)" text-anchor="middle">absence (gap)</text>';
    });
    // gridlines + y labels
    for (var g = 0; g <= 4; g++) {
      var v = lo + (hi - lo) * g / 4;
      svg += '<line x1="' + L + '" y1="' + Y(v) + '" x2="' + (W - R) + '" y2="' + Y(v) +
             '" stroke="var(--line)" stroke-width="1"/>';
      svg += '<text x="' + (L - 6) + '" y="' + (Y(v) + 3) +
             '" font-size="10" fill="var(--muted)" text-anchor="end">' + fmt(v, opts.yDec == null ? 0 : opts.yDec) + "</text>";
    }
    // thresholds
    (opts.thresholds || []).forEach(function (t) {
      if (t.value < lo || t.value > hi) return;
      svg += '<line x1="' + L + '" y1="' + Y(t.value) + '" x2="' + (W - R) + '" y2="' + Y(t.value) +
             '" stroke="' + t.color + '" stroke-width="1" stroke-dasharray="4 3"/>';
      svg += '<text x="' + (W - R) + '" y="' + (Y(t.value) - 3) +
             '" font-size="9" fill="' + t.color + '" text-anchor="end">' + t.label + "</text>";
    });
    // series (split at nulls = honest gaps)
    seriesList.forEach(function (s) {
      var seg = [];
      var flush = function () {
        if (seg.length > 1) {
          svg += '<polyline fill="none" stroke="' + s.color +
                 '" stroke-width="1.6" points="' + seg.join(" ") + '"/>';
        }
        seg = [];
      };
      for (var i = a; i <= b; i++) {
        var v = s.data[i];
        if (v == null) { flush(); continue; }
        seg.push(X(i).toFixed(1) + "," + Y(v).toFixed(1));
        svg += '<circle cx="' + X(i).toFixed(1) + '" cy="' + Y(v).toFixed(1) +
               '" r="2.4" fill="' + s.color + '"><title>' + s.name + " cycle " + i +
               " (" + (i * CY / 60).toFixed(1) + " min): " + fmt(v, 2) + (opts.unit || "") + "</title></circle>";
      }
      flush();
    });
    // x ticks
    for (var t2 = a; t2 <= b; t2 += Math.max(1, Math.round((b - a) / 6))) {
      svg += '<text x="' + X(t2) + '" y="' + (H - 8) +
             '" font-size="10" fill="var(--muted)" text-anchor="middle">c' + t2 + "</text>";
    }
    svg += "</svg>";
    svgHost.innerHTML = svg;
  }

  function dataTable(seriesList, a, b) {
    var d = el("details");
    d.appendChild(el("summary", { text: "Underlying data — cycles " + a + "–" + b }));
    var wrap = el("div", { class: "scroll-x" });
    var tbl = el("table");
    var head = el("tr");
    head.appendChild(el("th", { text: "cycle" }));
    head.appendChild(el("th", { text: "min" }));
    seriesList.forEach(function (s) { head.appendChild(el("th", { text: s.name })); });
    tbl.appendChild(head);
    for (var i = a; i <= b; i++) {
      var tr = el("tr");
      tr.appendChild(el("td", { text: String(i) }));
      tr.appendChild(el("td", { text: (i * CY / 60).toFixed(1) }));
      seriesList.forEach(function (s) {
        tr.appendChild(el("td", { text: s.data[i] == null ? "(absent)" : fmt(s.data[i], 2) }));
      });
      tbl.appendChild(tr);
    }
    wrap.appendChild(tbl);
    d.appendChild(wrap);
    return d;
  }

  // ---- projection (S6 showcase approximation of predict_linear) ----------
  function projection(usage, a, b) {
    var pts = [];
    for (var i = a; i <= b; i++) if (usage[i] != null) pts.push([i, usage[i]]);
    if (pts.length < 12) return null;
    var n = pts.length, sx = 0, sy = 0, sxx = 0, sxy = 0;
    pts.forEach(function (p) { sx += p[0]; sy += p[1]; sxx += p[0] * p[0]; sxy += p[0] * p[1]; });
    var slope = (n * sxy - sx * sy) / (n * sxx - sx * sx);
    var intercept = (sy - slope * sx) / n;
    var horizon = 7 * 86400 / CY;  // cycles in 7 days at 15 s pacing
    var out = [];
    for (var i2 = a; i2 <= b; i2++) {
      var pr = intercept + slope * (i2 + horizon);
      out.push(Math.max(0, Math.min(110, pr)));
    }
    return { values: out, slope: slope, crosses100: slope > 0 ? null : intercept + slope * (a + horizon) };
  }

  // ---- scenario render ---------------------------------------------------
  function seriesFor(sc) {
    var list = [];
    var wants = sc.charts;
    if (wants.indexOf("cpu") >= 0 || wants.indexOf("mem") >= 0) {
      if (wants.indexOf("cpu") >= 0) {
        B.cpu && Object.keys(B.cpu).forEach(function (h) {
          list.push({ key: "cpu:" + h, name: h + " cpu", data: B.cpu[h], kind: "cpu" });
        });
      }
      if (wants.indexOf("mem") >= 0) {
        Object.keys(B.mem).forEach(function (h) {
          list.push({ key: "mem:" + h, name: h + " mem avail", data: B.mem[h], kind: "mem" });
        });
      }
    }
    if (wants.indexOf("storage") >= 0) {
      list.push({ key: "disk:data", name: "demo-node-01 /data", data: B.disk["demo-node-01/data"], kind: "disk" });
      if (sc.id === "s3") {
        list.push({ key: "disk:scnfs", name: "scn-fs /data (overlay)", data: scnFs(), kind: "disk" });
      }
    }
    if (wants.indexOf("probe") >= 0) {
      list.push({ key: "probe", name: "probe_success", data: probeSeries(sc), kind: "probe" });
      list.push({ key: "probe-lat", name: "probe latency (s)", data: probeLat(), kind: "lat" });
    }
    if (wants.indexOf("backup") >= 0) {
      list.push({ key: "bk-suc", name: "success age (d)", data: ageDays(B.backup.success_age_s), kind: "age" });
      list.push({ key: "bk-res", name: "verified-restore age (d)", data: ageDays(B.backup.restore_age_s), kind: "age" });
    }
    return list;
  }
  function scnFs() {
    var out = [];
    for (var c = 0; c < B.cycles; c++) {
      if (16 <= c && c < 44) out.push(92);
      else if (44 <= c && c < 76) out.push(96);
      else if (76 <= c && c < 90) out.push(60);
      else out.push(null);
    }
    return out;
  }
  function probeSeries(sc) {
    var out = [];
    for (var c = 0; c < B.cycles; c++) {
      out.push(sc.probeOutage && c >= sc.probeOutage[0] && c < sc.probeOutage[1] ? 0 : 1);
    }
    return out;
  }
  function probeLat() {
    var out = [];
    for (var c = 0; c < B.cycles; c++) out.push(0.0018 + 0.0004 * ((c * 7) % 5));
    return out;
  }
  function ageDays(arr) { return arr.map(function (v) { return v == null ? null : v / 86400; }); }

  function render(sc) {
    var art = document.getElementById("scenario");
    art.innerHTML = "";
    var a = sc.window[0], b = sc.window[1];
    var head = el("div");
    head.appendChild(el("span", { class: "badge", text: "SYNTHETIC SCENARIO DATA" }));
    head.appendChild(el("h2", { text: sc.title }));
    head.appendChild(el("div", { class: "eyebrow", text: "cycles " + a + "–" + b +
      " (" + (a * CY / 60).toFixed(1) + "–" + ((b + 1) * CY / 60).toFixed(1) + " min at 15 s pacing) · focus cycle " + sc.focus }));
    art.appendChild(head);
    (sc.overlays || []).forEach(function (o) {
      art.appendChild(el("div", { class: "overlay-note", text: o }));
    });
    // impact
    var imp = el("section");
    imp.appendChild(el("span", { class: "eyebrow", text: "business impact (plain english)" }));
    var ul = el("ul");
    sc.impact.forEach(function (p) { ul.appendChild(el("li", { text: p })); });
    imp.appendChild(ul);
    art.appendChild(imp);
    // KPI strip at focus cycle
    var f = sc.focus;
    var hosts = 0;
    Object.keys(B.cpu).forEach(function (h) { if (B.cpu[h][f] != null) hosts++; });
    var probeOk = !(sc.probeOutage && f >= sc.probeOutage[0] && f < sc.probeOutage[1]);
    var bk = B.backup;
    var restoreDays = bk.restore_age_s[f] == null ? null : bk.restore_age_s[f] / 86400;
    var active = 0, inhibited = 0;
    sc.alerts.forEach(function (al) {
      al.segments.forEach(function (sg) {
        if (f >= sg.from && f <= sg.to) {
          if (sg.state === "firing") active++;
          var inh = (al.inhibited || []).some(function (r) { return f >= r[0] && f <= r[1]; });
          if (inh) inhibited++;
        }
      });
    });
    var kpis = el("section", { class: "kpis" });
    function kpi(label, value, cls, sub) {
      var k = el("div", { class: "kpi" });
      k.appendChild(el("div", { class: "eyebrow", text: label }));
      k.appendChild(el("div", { class: "v " + (cls || ""), text: value }));
      k.appendChild(el("div", { class: "s", text: sub }));
      kpis.appendChild(k);
    }
    kpi("hosts reporting", hosts + " / 3", hosts === 3 ? "ok" : "warn",
        hosts === 3 ? "all synthetic hosts serve telemetry" : "absence renders as a gap, never a zero");
    kpi("service probe", probeOk ? "UP" : "DOWN", probeOk ? "ok" : "crit",
        probeOk ? "probe_success = 1 (declared target answers)" : "probe_success = 0 while exporter up = 1");
    kpi("backup exit / restore age", fmt(bk.exit[f], 0) + " / " + fmt(restoreDays, 1) + "d",
        restoreDays != null && restoreDays > 7 ? "warn" : "ok",
        "exit 0 ≠ verified recoverability; verified-restore clock > 7d is an alert");
    kpi("active / inhibited alerts", active + " / " + inhibited, active ? "crit" : "ok",
        "inhibited = Alertmanager holding a warning tier while a critical sibling fires");
    art.appendChild(kpis);
    // charts
    var chWrap = el("section", { class: "charts" });
    var list = seriesFor(sc);
    var groups = [];
    if (sc.charts.indexOf("cpu") >= 0 && sc.charts.indexOf("mem") >= 0) groups.push(["cpu", "mem"]);
    else if (sc.charts.indexOf("cpu") >= 0) groups.push(["cpu"]);
    else if (sc.charts.indexOf("mem") >= 0) groups.push(["mem"]);
    if (sc.charts.indexOf("storage") >= 0) groups.push(["storage"]);
    if (sc.charts.indexOf("probe") >= 0) groups.push(["probe"]);
    if (sc.charts.indexOf("backup") >= 0) groups.push(["backup"]);
    groups.forEach(function (grp) {
      var g0 = grp[0];
      var kindSet = grp.length === 2 ? ["cpu", "mem"]
        : ({ cpu: ["cpu"], mem: ["mem"], storage: ["disk"],
             probe: ["probe", "lat"], backup: ["age"] }[g0] || [g0]);
      var sel = list.filter(function (s) { return kindSet.indexOf(s.kind) >= 0; });
      if (!sel.length) return;
      var card = el("div", { class: "chart" });
      var title, opts = { from: a, to: b };
      if (g0 === "cpu" || g0 === "mem") {
        title = "CPU utilization / memory available by host";
        opts.yMin = 0; opts.yMax = 100; opts.unit = "%";
        opts.thresholds = [{ value: 10, color: "var(--crit)", label: "mem 10%" }];
        // honest absence band: node-03 offline window (S4)
        if (sc.id === "s4") opts.gaps = [[56, 71]];
      } else if (g0 === "storage") {
        title = sc.id === "s6" ? "Storage usage + 7-day projection (showcase approx.)" : "Storage usage by mount";
        opts.yMin = 40; opts.yMax = 110; opts.unit = "%";
        opts.thresholds = [{ value: 90, color: "var(--warn)", label: "90%" },
                           { value: 95, color: "var(--crit)", label: "95%" }];
      } else if (g0 === "probe") {
        title = "Probe availability & latency";
        opts.yMin = -0.1; opts.yMax = 1.2; opts.unit = "";
        opts.thresholds = [{ value: 0, color: "var(--crit)", label: "probe down" }];
      } else {
        title = "Backup success vs VERIFIED-restore age (days)";
        opts.yMin = 0; opts.yMax = 10; opts.unit = "d";
        opts.thresholds = [{ value: 7, color: "var(--warn)", label: "7d verified-restore" }];
      }
      if (sc.id === "s6" && g0 === "storage") {
        var proj = projection(B.disk["demo-node-01/data"], a, b);
        if (proj) {
          sel = sel.concat([{ key: "proj", name: "projected 7d (approx.)", data: proj.values, kind: "disk", color: "var(--warn)" }]);
        }
      }
      var svgHost = el("div");
      var colors = ["#38bdf8", "#a78bfa", "#f472b6", "#facc15", "#4ade80", "#fb923c"];
      sel.forEach(function (s, i) { s.color = s.color || colors[i % colors.length]; });
      chart(svgHost, title, sel, opts);
      card.appendChild(el("span", { class: "eyebrow", text: title }));
      card.appendChild(svgHost);
      var legend = el("div", { class: "tl-legend" });
      sel.forEach(function (s) {
        var sp = el("span");
        sp.appendChild(el("span", { class: "dot" }));
        sp.lastChild.style.background = s.color;
        sp.appendChild(document.createTextNode(s.name));
        legend.appendChild(sp);
      });
      card.appendChild(legend);
      card.appendChild(dataTable(sel, a, b));
      chWrap.appendChild(card);
    });
    art.appendChild(chWrap);
    // alert & inhibition timeline
    var tl = el("section");
    tl.appendChild(el("span", { class: "eyebrow", text: "alert & inhibition timeline (real rule names, real for: windows)" }));
    sc.alerts.forEach(function (al) {
      var row = el("div", { class: "tl-row" });
      row.appendChild(el("div", { class: "tl-name", text: al.alert + " · " + al.severity +
        " · for " + (al.for_cycles * CY / 60) + "m" }));
      var track = el("div", { class: "tl-track" });
      al.segments.forEach(function (sg) {
        var seg = el("div", { class: "tl-seg " + sg.state });
        seg.style.left = ((sg.from - a) / (b - a) * 100) + "%";
        seg.style.width = (Math.max(0, sg.to - sg.from + 1) / (b - a) * 100) + "%";
        seg.title = sg.state + " cycles " + sg.from + "–" + sg.to;
        track.appendChild(seg);
      });
      (al.inhibited || []).forEach(function (r) {
        var seg = el("div", { class: "tl-seg inhibited" });
        seg.style.left = ((r[0] - a) / (b - a) * 100) + "%";
        seg.style.width = ((r[1] - r[0] + 1) / (b - a) * 100) + "%";
        seg.title = "delivery inhibited by critical sibling, cycles " + r[0] + "–" + r[1];
        track.appendChild(seg);
      });
      row.appendChild(track);
      tl.appendChild(row);
    });
    tl.appendChild(el("div", { class: "tl-legend" }));
    var leg = tl.lastChild;
    [["pending", "var(--warn)"], ["firing", "var(--crit)"], ["inhibited", "var(--inhibit)"]].forEach(function (p) {
      var s = el("span");
      s.appendChild(el("span", { class: "dot" }));
      s.lastChild.style.background = p[1];
      s.appendChild(document.createTextNode(p[0]));
      leg.appendChild(s);
    });
    art.appendChild(tl);
    // runbook walkthrough
    var rb = el("section", { class: "runbook" });
    rb.appendChild(el("span", { class: "eyebrow", text: "guided runbook walkthrough (from docs/alert-runbooks.md)" }));
    sc.alerts.forEach(function (al, i) {
      var sec = DATA.runbooks[al.alert];
      var d = el("details", i === 0 ? { open: "open" } : {});
      d.appendChild(el("summary", { text: al.alert + " (" + al.severity + ")" }));
      if (!sec) { d.appendChild(el("div", { text: "(runbook section not embedded for this alert)" })); rb.appendChild(d); return; }
      Object.keys(sec).forEach(function (field) {
        d.appendChild(el("h4", { text: field }));
        var ul2 = el("ul");
        sec[field].forEach(function (line) {
          var li = el("li");
          li.textContent = line;
          ul2.appendChild(li);
        });
        d.appendChild(ul2);
      });
      rb.appendChild(d);
    });
    art.appendChild(rb);
  }

  // ---- pills + boot ------------------------------------------------------
  var pills = document.getElementById("pills");
  DATA.scenarios.forEach(function (sc) {
    var btn2 = el("button", { type: "button", role: "tab", text: sc.title,
      "aria-selected": sc.id === state.scenario ? "true" : "false" });
    btn2.addEventListener("click", function () {
      state.scenario = sc.id;
      Array.prototype.forEach.call(pills.children, function (b) {
        b.setAttribute("aria-selected", b === btn2 ? "true" : "false");
      });
      render(sc);
    });
    pills.appendChild(btn2);
  });
  render(DATA.scenarios[0]);
})();
</script>
</body>
</html>
"""


# ------------------------------------------------------------------ html ----

def render_html(data: dict) -> str:
    payload = json.dumps(data, sort_keys=True, separators=(",", ":"))
    # HTML-safe: escape "<" and "&" inside the embedded JSON script payload.
    payload = payload.replace("<", "\\u003c").replace("&", "\\u0026")
    tpl = HTML_TEMPLATE
    return tpl.replace("__SHOWCASE_DATA__", payload)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--check", action="store_true",
                    help="verify committed showcase matches fresh regeneration")
    args = ap.parse_args()
    data = build_data()
    html = render_html(data)
    if args.check:
        if not os.path.exists(OUT_FILE):
            print(f"FAIL showcase missing: {os.path.relpath(OUT_FILE, ROOT)}")
            return 1
        committed = open(OUT_FILE, encoding="utf-8").read()
        if committed == html:
            print("PASS showcase determinism: committed == fresh regeneration")
            return 0
        print("FAIL showcase drift: committed showcase/index.html differs from "
              "fresh regeneration (run scripts/build-showcase.py)")
        return 1
    os.makedirs(OUT_DIR, exist_ok=True)
    with open(OUT_FILE, "w", encoding="utf-8") as f:
        f.write(html)
    print(f"wrote {os.path.relpath(OUT_FILE, ROOT)} ({len(html)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
