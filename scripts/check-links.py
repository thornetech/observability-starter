#!/usr/bin/env python3
"""Check relative links in markdown files resolve to existing paths.

Ignores absolute URLs, mailto, and pure anchors. Also checks in-repo code
spans that reference paths (docs sometimes mention `docs/x.md` in prose —
only real markdown links are validated).

Exit code 0 = all links resolve; 1 = at least one broken link.
"""
from __future__ import annotations

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LINK_RE = re.compile(r"\[[^\]]*\]\(([^)]+)\)")
SKIP_DIRS = {".git", "fixtures/run", "backup", "__pycache__"}

broken: list[str] = []
checked = 0

for dirpath, dirnames, filenames in os.walk(ROOT):
    rel_dir = os.path.relpath(dirpath, ROOT)
    dirnames[:] = [d for d in dirnames
                   if d not in {s.split("/")[0] for s in SKIP_DIRS} and not d.startswith(".")]
    for fn in filenames:
        if not fn.endswith(".md"):
            continue
        path = os.path.join(dirpath, fn)
        text = open(path, encoding="utf-8", errors="replace").read()
        # strip fenced code blocks (links inside examples are not navigational)
        text = re.sub(r"```.*?```", "", text, flags=re.S)
        for m in LINK_RE.finditer(text):
            target = m.group(1).split("#")[0].strip()
            if not target or target.startswith(("http://", "https://", "mailto:", "tel:")):
                continue
            checked += 1
            resolved = os.path.normpath(os.path.join(rel_dir, target))
            if not os.path.exists(os.path.join(ROOT, resolved)):
                broken.append(f"{os.path.relpath(path, ROOT)} -> {m.group(1)}")

if broken:
    print(f"FAIL check-links: {len(broken)} broken relative link(s) of {checked} checked:")
    for b in broken:
        print("  " + b)
    sys.exit(1)
print(f"PASS check-links: {checked} relative links checked, 0 broken")
sys.exit(0)