#!/usr/bin/env python3
"""Build the sanitized release archive with POSITIVE inclusion.

Root cause: the previous packager walked the filesystem with an
incomplete exclusion list and ignored .gitignore, so an untracked generated
runtime file (config/prometheus/hosts-demo/obs01-fleet.yml, legacy naming
era) entered the archive even though the Git tree was clean.

This packager includes EXACTLY the files tracked at the requested ref
(`git ls-tree -r --name-only <ref>`), which is the repository's own content
definition: untracked, ignored, generated, root-owned placeholder, and
runtime artifacts cannot enter by construction. After writing, it validates
the archive content against an explicit forbidden list and prints the member
count + sha256.

Usage:
  scripts/make-release-zip.py <output.zip> [--ref HEAD]
"""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import subprocess
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Forbidden content patterns for a sanitized public archive (defense in depth;
# positive inclusion already prevents most of these classes).
FORBIDDEN_NAME_PATTERNS = [
    r"(^|/)\.env$",                                   # secrets
    r"(^|/)\.git/",                                   # git metadata
    r"hosts-demo/.*\.yml$",                           # generated discovery targets
    r"(^|/)fixtures/run(-[^/]*)?/",                    # replay runtime state (default + per-project run dirs)
    r"(^|/)backup/",                                  # backup volumes/archives
    r"(^|/)__pycache__/",                             # python caches
    r"\.pyc$",
    r"provisioning/dashboards/obs01-demo\.yaml$",     # Docker nested-bind placeholder
    r"(^|/)OBS0[12]-",                                # private assessment artifacts
    r"(^|/)obs01-assessment/",
]
FORBIDDEN_NAME_RE = [re.compile(p) for p in FORBIDDEN_NAME_PATTERNS]


def tracked_files(ref: str) -> list[str]:
    # NOTE: `git ls-files <ref>` treats <ref> as a pathspec (returns nothing);
    # ls-tree is the ref-based enumeration.
    out = subprocess.run(["git", "-C", ROOT, "ls-tree", "-r", "--name-only", "-z", ref],
                         capture_output=True, check=True).stdout
    return [f.decode() for f in out.split(b"\0") if f]


def validate(names: list[str]) -> list[str]:
    problems = []
    for n in names:
        for rx in FORBIDDEN_NAME_RE:
            if rx.search(n):
                problems.append(f"forbidden member: {n} (matched {rx.pattern})")
    return problems


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--ref", default="HEAD")
    args = ap.parse_args()

    files = tracked_files(args.ref)
    problems = validate(files)
    if problems:
        print("REFUSING to package; forbidden tracked paths:", file=sys.stderr)
        for p in problems:
            print("  " + p, file=sys.stderr)
        return 1

    with zipfile.ZipFile(args.out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for f in sorted(files):
            z.write(os.path.join(ROOT, f), arcname=os.path.join("observability-starter", f))

    with zipfile.ZipFile(args.out) as z:
        bad = z.testzip()
        members = z.namelist()
    zip_problems = validate([n.split("observability-starter/", 1)[-1] for n in members])
    sha = hashlib.sha256(open(args.out, "rb").read()).hexdigest()
    size = os.path.getsize(args.out)
    print(f"members: {len(members)}")
    print(f"integrity: {'OK' if bad is None else 'CORRUPT ' + str(bad)}")
    print(f"content validation: {'OK' if not zip_problems else zip_problems}")
    print(f"sha256: {sha}")
    print(f"size: {size}")
    if bad is not None or zip_problems:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())