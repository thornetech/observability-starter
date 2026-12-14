#!/usr/bin/env python3
"""Disclosure audit — generic patterns committed in-repo (agent-guards pattern).

Scans every text file that would be committed (git-tracked + untracked, minus
ignored paths) for private-identifier patterns. An owner-specific blocklist MAY
live in `scripts/disclosure-audit.local.json` (gitignored); if that file
exists but is malformed, the audit FAILS LOUDLY instead of silently shrinking
coverage. A fresh public clone audits against the generic patterns only —
that limitation is stated, not hidden.

Exit code 0 = clean; 1 = findings or malformed local blocklist.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Generic patterns load from ONE committed file so pattern literals are not
# duplicated across sources (and do not self-match during audits).
_PATTERNS_FILE = os.path.join(ROOT, "scripts", "disclosure-patterns.json")
try:
    GENERIC_PATTERNS = json.load(open(_PATTERNS_FILE, encoding="utf-8"))["patterns"]
except Exception as e:
    print(f"FAIL disclosure-audit: cannot load generic patterns: {e}")
    sys.exit(1)  # fail loudly: a missing pattern set must never pass silently

TEXT_EXT = {".md", ".yml", ".yaml", ".json", ".sh", ".py", ".prom", ".txt",
            ".example", ".ini", ".conf", ".service", ".timer", ""}
SKIP_DIRS = {".git", "fixtures/run", "backup", "__pycache__", "node_modules"}
# ".env" and the pattern file itself — the audit's single documented
# self-exclusion: that file DEFINES what is checked; git diffs make every
# change to it visible.
SKIP_FILES = {".env", "scripts/disclosure-patterns.json"}

# RFC 5737 documentation ranges are SAFE by design (used in examples)
SAFE_ALLOW = re.compile(r"192\.0\.2\.|203\.0\.113\.|198\.51\.100\.")


def list_files() -> list[str]:
    try:
        out = subprocess.run(["git", "ls-files", "--cached", "--others", "--exclude-standard"],
                             cwd=ROOT, capture_output=True, text=True)
        if out.returncode == 0:
            return [os.path.join(ROOT, f) for f in out.stdout.splitlines()]
    except Exception:
        pass
    # fallback: walk without git
    files = []
    for dirpath, dirnames, filenames in os.walk(ROOT):
        rel = os.path.relpath(dirpath, ROOT)
        if rel in SKIP_DIRS or any(rel.startswith(s) for s in SKIP_DIRS):
            dirnames[:] = []
            continue
        dirnames[:] = [d for d in dirnames if d not in (".git", "__pycache__")]
        for fn in filenames:
            files.append(os.path.join(dirpath, fn))
    return files


def main() -> int:
    # local owner blocklist (gitignored): fail loudly if malformed OR empty
    # (an empty blocklist would silently shrink owner-specific coverage)
    extra: list[str] = []
    local = os.path.join(ROOT, "scripts", "disclosure-audit.local.json")
    if os.path.exists(local):
        try:
            data = json.load(open(local, encoding="utf-8"))
        except Exception as e:
            print(f"FAIL disclosure-audit: malformed local blocklist {local}: {e}")
            print("     A malformed blocklist must NOT silently shrink coverage.")
            return 1
        extra = data.get("patterns") if isinstance(data, dict) else None
        if not isinstance(extra, list) or not all(isinstance(p, str) and p for p in extra):
            print(f"FAIL disclosure-audit: malformed local blocklist {local}: "
                  "'patterns' must be a list of non-empty strings")
            return 1
        if not extra:
            print(f"FAIL disclosure-audit: local blocklist {local} is EMPTY — "
                  "owner-specific coverage would silently vanish")
            return 1
    if not isinstance(GENERIC_PATTERNS, list) or not all(isinstance(p, str) and p for p in GENERIC_PATTERNS):
        print("FAIL disclosure-audit: generic patterns file must define a list of non-empty strings")
        return 1
    if not GENERIC_PATTERNS:
        print("FAIL disclosure-audit: generic patterns array is EMPTY — "
              "zero generic coverage must never pass silently")
        return 1
    patterns = [(p, "generic") for p in GENERIC_PATTERNS] + [(p, "local") for p in extra]
    compiled = [(re.compile(p, re.IGNORECASE), src) for p, src in patterns]

    findings = []
    scanned = 0
    for path in list_files():
        rel = os.path.relpath(path, ROOT)
        if rel in SKIP_FILES or any(rel == s or rel.startswith(s + os.sep) for s in SKIP_DIRS):
            continue
        ext = os.path.splitext(rel)[1]
        if ext not in TEXT_EXT and not rel.endswith(".env.example"):
            continue
        try:
            if os.path.getsize(path) > 2_000_000:
                continue
            text = open(path, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        scanned += 1
        for line_no, line in enumerate(text.splitlines(), 1):
            # documentation addresses (TEST-NET) are allowed
            if SAFE_ALLOW.search(line):
                line_clean = SAFE_ALLOW.sub("", line)
            else:
                line_clean = line
            for rx, src in compiled:
                m = rx.search(line_clean)
                if m:
                    findings.append(f"{rel}:{line_no}: [{src}] matched {m.group(0)!r}")
    if findings:
        print(f"FAIL disclosure audit: {len(findings)} finding(s) in {scanned} scanned files:")
        for f in findings[:40]:
            print("  " + f)
        if len(findings) > 40:
            print(f"  ... and {len(findings)-40} more")
        return 1
    print(f"PASS disclosure audit: {scanned} files scanned, 0 findings "
          f"(generic patterns{'; + local blocklist' if extra else '; no local blocklist present'})")
    return 0


if __name__ == "__main__":
    sys.exit(main())