#!/usr/bin/env python3
"""Validate the synthetic fixture timeline against fixtures/schema.json.

Checks (all offline, no containers needed):
  1. every exposition line parses; metric names are schema-known
  2. required labels present; host labels match schema-allowed hosts
  3. counters are monotonically non-decreasing per series across cycles
  4. values within schema ranges
  5. cross-field rules: avail<=total, FB used+free==total, CPU mode shares
     sum to one per (host, cpu) per cycle step
  6. demo-node-03 absent exactly in the manifest's missing window
  7. manifest consistency (cycle count, phase gauge values)
  8. disclosure scan: no private identifiers/patterns in any fixture file
  9. (optional --determinism) regenerate with the manifest seed into a temp
     dir and require byte-identical output

Exit code 0 = all checks passed; 1 = at least failure. Output is a flat list
of PASS/FAIL lines suitable for the one-command quality gate.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LINE_RE = re.compile(r"^([a-zA-Z_:][a-zA-Z0-9_:]*)\{([^}]*)\}\s+(-?[0-9.eE+-]+)$")
LABEL_RE = re.compile(r'([a-zA-Z_][a-zA-Z0-9_]*)="([^"]*)"')
# Patterns live in ONE committed file (scripts/disclosure-patterns.json) so
# this validator and the audit tooling cannot drift.
FORBIDDEN = json.load(open(os.path.join(ROOT, "scripts", "disclosure-patterns.json"),
                           encoding="utf-8"))["patterns"]

failures: list[str] = []
passes: list[str] = []


def check(ok: bool, msg: str) -> None:
    (passes if ok else failures).append(("PASS " if ok else "FAIL ") + msg)


def parse_file(path: str) -> dict[tuple[str, tuple[tuple[str, str], ...]], float]:
    out = {}
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = LINE_RE.match(line)
        if not m:
            failures.append(f"FAIL unparseable line in {path}: {line[:80]}")
            continue
        metric = m.group(1)
        labels = tuple(LABEL_RE.findall(m.group(2)))
        out[(metric, labels)] = float(m.group(3))
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--timeline", default=os.path.join(ROOT, "fixtures", "timeline"))
    ap.add_argument("--determinism", action="store_true")
    args = ap.parse_args()

    schema = json.load(open(os.path.join(ROOT, "fixtures", "schema.json")))
    manifest = json.load(open(os.path.join(args.timeline, "manifest.json")))
    cycles = sorted(glob.glob(os.path.join(args.timeline, "cycle-*")))
    check(len(cycles) == manifest["cycles"],
          f"cycle count {len(cycles)} == manifest {manifest['cycles']}")

    schema_by_metric = {m["metric"]: m for m in schema["metrics"]}
    per_cycle: list[dict] = []
    for d in cycles:
        prom = os.path.join(d, "obs01-fleet.prom")
        check(os.path.exists(prom), f"{os.path.basename(d)} contains obs01-fleet.prom")
        per_cycle.append(parse_file(prom))

    # 1/2/4: names, labels, ranges
    known = set()
    for c, data in zip(cycles, per_cycle):
        for (metric, labels), value in data.items():
            known.add(metric)
            s = schema_by_metric.get(metric)
            if s is None:
                check(False, f"unknown metric {metric} in {os.path.basename(c)}")
                continue
            required = set(s.get("labels", []))
            present = {k for k, _ in labels}
            if not required <= present:
                check(False, f"{metric} missing labels {required - present}")
            if "hosts" in s:
                h = dict(labels).get("host")
                if h is not None and h not in s["hosts"]:
                    check(False, f"{metric} host {h} not in schema hosts {s['hosts']}")
            lo, hi = s["range"]
            if not (lo <= value <= hi):
                check(False, f"{metric}{dict(labels)} value {value} outside [{lo}, {hi}]")
    check(not failures, "all metrics/labels/ranges within schema")

    # 3: counter monotonicity per series
    counter_metrics = {m["metric"] for m in schema["metrics"] if m["type"] == "counter"}
    series: dict[tuple, list[float]] = {}
    for data in per_cycle:
        for key, value in data.items():
            if key[0] in counter_metrics:
                series.setdefault(key, []).append(value)
    nonmono = [k for k, vals in series.items() if any(b < a for a, b in zip(vals, vals[1:]))]
    check(not nonmono, f"counter monotonicity ({len(series)} series, {len(nonmono)} violations)"
          + (f" e.g. {nonmono[:2]}" if nonmono else ""))

    # 5: cross-field rules
    r = schema["rules"]
    viol = 0
    for a, b in r["available_must_not_exceed_total"]:
        for data in per_cycle:
            tot = {k[1]: v for k, v in data.items() if k[0] == b}
            avl = {k[1]: v for k, v in data.items() if k[0] == a}
            for k, v in avl.items():
                if k in tot and v > tot[k]:
                    viol += 1
    check(viol == 0, f"available<=total for {len(r['available_must_not_exceed_total'])} metric pairs")
    fb = r["fb_used_plus_free_equals_total"]
    bad = sum(1 for data in per_cycle
              for (m1, l1), v1 in data.items() if m1 == fb["metric_used"]
              for (m2, l2), v2 in data.items()
              if m2 == fb["metric_free"] and l1 == l2 and v1 + v2 != fb["total"])
    check(bad == 0, "FB used+free == total for every GPU series")
    cpu = r["cpu_mode_shares_sum_to_one"]
    bad2 = 0
    for i in range(1, len(per_cycle)):
        prev, cur = per_cycle[i - 1], per_cycle[i]
        acc: dict[tuple, float] = {}
        for (m, l), v in cur.items():
            if m != cpu["metric"]:
                continue
            pv = prev.get((m, l))
            if pv is None:
                continue
            key = tuple(dict(l)[p] for p in cpu["per"])
            acc[key] = acc.get(key, 0.0) + (v - pv)
        for key, delta in acc.items():
            if abs(delta - float(manifest["default_replay_interval_seconds"])) > 0.01:
                bad2 += 1
    check(bad2 == 0, f"CPU mode increments sum to one core-cycle ({manifest['default_replay_interval_seconds']}s) per step ({bad2} violations)")

    # 6: node-03 absence window
    missing = set(manifest["node03_missing_cycles"])
    idx_by_cyc = {os.path.basename(c): i for i, c in enumerate(cycles)}
    bad3 = 0
    for i, data in enumerate(per_cycle):
        hosts = {dict(l).get("host") for (m, l) in data if m == "node_boot_time_seconds"}
        should = (i not in missing)
        present = "demo-node-03" in hosts
        if present != should:
            bad3 += 1
    check(bad3 == 0, f"demo-node-03 absent exactly in cycles {sorted(missing)}")

    # 7: manifest phase consistency
    bad4 = 0
    for i, data in enumerate(per_cycle):
        for (m, l), v in data.items():
            if m == "obs01_demo_scenario_phase":
                if int(v) != manifest["phases_by_cycle"][str(i)]:
                    bad4 += 1
    check(bad4 == 0, "scenario-phase gauge matches manifest phase map")
    last_complete = [v for (m, l), v in per_cycle[-1].items() if m == "obs01_demo_timeline_complete"]
    check(last_complete == [1], "timeline_complete gauge == 1 on final cycle")

    # fixtures/README must agree with the manifest (drift guard):
    # every phase range and every expected firing cycle appears on the page.
    readme = open(os.path.join(ROOT, "fixtures", "README.md"), encoding="utf-8").read()
    missing_claims = []
    ph = manifest["phases_by_cycle"]
    ranges = []
    cur = None
    for c in sorted(ph, key=int):
        p = ph[c]
        if cur and cur[0] == p:
            cur[2] = int(c)
        else:
            if cur:
                ranges.append(cur)
            cur = [p, int(c), int(c)]
    ranges.append(cur)
    for p, a, b in ranges:
        if f"{a}–{b}" not in readme:
            missing_claims.append(f"phase {p}:{a}-{b}")
    for name, exp in manifest.get("expected_live_firings", {}).items():
        mm = re.search(r"firing ~(\d+)", exp)
        if mm and f"firing ~{mm.group(1)}" not in readme:
            missing_claims.append(f"{name} firing ~{mm.group(1)}")
    check(not missing_claims,
          "fixtures/README agrees with manifest (phase ranges + firing cycles)"
          + (f" missing={missing_claims}" if missing_claims else ""))

    # 8: disclosure scan
    hits = []
    for path in glob.glob(os.path.join(args.timeline, "**", "*"), recursive=True):
        if not os.path.isfile(path):
            continue
        text = open(path, encoding="utf-8", errors="replace").read()
        for pat in FORBIDDEN:
            if re.search(pat, text, re.IGNORECASE):
                hits.append((os.path.relpath(path, ROOT), pat))
    check(not hits, f"disclosure scan clean ({len(hits)} hits)" + (f" e.g. {hits[:2]}" if hits else ""))

    # 9: determinism (optional)
    if args.determinism and manifest.get("generator"):
        with tempfile.TemporaryDirectory() as td:
            out = os.path.join(td, "timeline")
            cmd = [sys.executable, os.path.join(ROOT, "fixtures", "generate.py"),
                   "--out", out, "--seed", str(manifest["seed"]),
                   "--cycles", str(manifest["cycles"]), "--force"]
            proc = subprocess.run(cmd, capture_output=True, text=True)
            if proc.returncode != 0:
                check(False, f"determinism: regeneration failed: {proc.stderr.strip()[:120]}")
            else:
                diff = subprocess.run(
                    ["diff", "-rq", out, args.timeline], capture_output=True, text=True).returncode
                check(diff == 0, "determinism: regenerated timeline byte-identical to committed"
                      + ("" if diff == 0 else " (diff found)"))

    for line in passes:
        print(line)
    for line in failures:
        print(line)
    print(f"\nvalidate-fixtures: {len(passes)} passed, {len(failures)} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())