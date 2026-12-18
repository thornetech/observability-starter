#!/usr/bin/env python3
"""Validate the shipped Grafana dashboard JSON offline.

Checks:
  1. JSON parses; required top-level keys; uid uniqueness; unique panel ids
  2. gridPos within the 24-column grid (x+w <= 24, no negative coords)
  3. every panel target uses the provisioned datasource uid `obs01-prom`
  4. PromQL sanity: balanced parens/braces/brackets, non-empty expr,
     $__rate_interval used inside rate windows (Grafana macro correctness)
  5. chart panels (timeseries/stat/table) carry a description
  6. templating variables reference the provisioned datasource
  7. disclosure scan: no private-identifier patterns in dashboard JSON

Exit code 0 = all passed; 1 = at least one failure.
"""
from __future__ import annotations

import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DS_UID = "obs01-prom"
# Patterns live in ONE committed file (scripts/disclosure-patterns.json) so
# this validator and the audit tooling cannot drift — and so this file does
# not trip the audit by containing the literals itself.
FORBIDDEN = json.load(open(os.path.join(ROOT, "scripts", "disclosure-patterns.json"),
                           encoding="utf-8"))["patterns"]

failures: list[str] = []
passes: list[str] = []


def check(ok: bool, msg: str) -> None:
    (passes if ok else failures).append(("PASS " if ok else "FAIL ") + msg)


def balanced(expr: str) -> bool:
    for open_c, close_c in (("(", ")"), ("{", "}"), ("[", "]")):
        if expr.count(open_c) != expr.count(close_c):
            return False
    return True


def walk_panels(panels):
    for p in panels:
        yield p
        if p.get("type") == "row" and p.get("panels"):
            yield from walk_panels(p["panels"])


def main() -> int:
    files = sorted(glob.glob(os.path.join(ROOT, "dashboards", "*", "*.json")))
    check(len(files) >= 5, f"found {len(files)} dashboard files (expected >= 5)")
    uids = set()
    for path in files:
        rel = os.path.relpath(path, ROOT)
        try:
            doc = json.load(open(path, encoding="utf-8"))
        except json.JSONDecodeError as e:
            check(False, f"{rel}: invalid JSON ({e})")
            continue
        uid = doc.get("uid")
        check(bool(uid) and uid not in uids, f"{rel}: uid {uid!r} present and unique")
        uids.add(uid)
        check(bool(doc.get("title")), f"{rel}: title present")
        check(doc.get("schemaVersion", 0) >= 39, f"{rel}: schemaVersion >= 39")

        ids = set()
        bad_grid = bad_ds = bad_expr = no_desc = 0
        for p in walk_panels(doc.get("panels", [])):
            pid = p.get("id")
            if pid in ids:
                check(False, f"{rel}: duplicate panel id {pid}")
            ids.add(pid)
            g = p.get("gridPos", {})
            if g.get("x", 0) < 0 or g.get("y", 0) < 0 or g.get("w", 0) + g.get("x", 0) > 24:
                bad_grid += 1
            for t in p.get("targets", []) or []:
                ds = t.get("datasource") or {}
                if ds.get("uid") != DS_UID:
                    bad_ds += 1
                expr = t.get("expr", "")
                if not expr or not balanced(expr):
                    bad_expr += 1
                if "$__rate_interval" in expr and "[$__rate_interval]" not in expr:
                    bad_expr += 1
            if p.get("type") in ("timeseries", "stat", "table") and not (p.get("description") or "").strip():
                no_desc += 1
        check(bad_grid == 0, f"{rel}: all gridPos within 24-col grid ({bad_grid} bad)")
        check(bad_ds == 0, f"{rel}: all targets use datasource uid {DS_UID} ({bad_ds} bad)")
        check(bad_expr == 0, f"{rel}: all exprs non-empty, balanced, macros well-formed ({bad_expr} bad)")
        check(no_desc == 0, f"{rel}: all chart panels have descriptions ({no_desc} missing)")

        for v in doc.get("templating", {}).get("list", []):
            ds = v.get("datasource") or {}
            check(ds.get("uid") == DS_UID, f"{rel}: variable {v.get('name')} uses {DS_UID}")

        text = open(path, encoding="utf-8").read()
        hits = [pat for pat in FORBIDDEN if re.search(pat, text, re.IGNORECASE)]
        check(not hits, f"{rel}: disclosure scan clean" + (f" hits={hits}" if hits else ""))

    for line in passes:
        print(line)
    for line in failures:
        print(line)
    print(f"\nvalidate-dashboards: {len(passes)} passed, {len(failures)} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())