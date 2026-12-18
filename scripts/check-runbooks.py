#!/usr/bin/env python3
"""Runbook coverage gate: 1:1 mapping between alert rules and docs/alert-runbooks.md.

Enforces BOTH directions so neither side can drift silently:
  1. every alert rule in config/prometheus/rules/*.yml and
     config/demo/rules-demo/*.yml carries a `runbook:` annotation whose
     slug matches a `##` heading in docs/alert-runbooks.md;
  2. every `##` heading in the runbook doc either slug-matches an alert
     rule or is an allowlisted structural section (mechanics/reference
     prose that is deliberately not an alert).

Slugify follows GitHub anchor rules: lowercase, drop characters that are
not letters/digits/spaces/hyphens/underscores, spaces -> hyphens.

Exit code 0 = all passed; 1 = at least one failure. Flat PASS/FAIL lines.
"""
from __future__ import annotations

import glob
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNBOOK_DOC = os.path.join(ROOT, "docs", "alert-runbooks.md")

RULE_GLOBS = [
    os.path.join(ROOT, "config", "prometheus", "rules", "*.yml"),
    os.path.join(ROOT, "config", "demo", "rules-demo", "*.yml"),
]

# Structural `##` sections that are deliberately not alert rules.
ALLOWED_NON_ALERT_HEADINGS = {
    "how-to-use-this-catalog",
    "cross-cutting-inhibition-and-grouping",
}

ALERT_RE = re.compile(r"^\s*- alert:\s*(\S+)\s*$", re.MULTILINE)
RUNBOOK_ANNOTATION_RE = re.compile(r"^\s*runbook:\s*(\S+)\s*$", re.MULTILINE)
HEADING_RE = re.compile(r"^##\s+(.+?)\s*$", re.MULTILINE)


def slugify(text: str) -> str:
    text = text.strip().lower()
    text = re.sub(r"[^a-z0-9 _-]", "", text)
    return text.replace(" ", "-")


def parse_rules() -> list[tuple[str, str, str]]:
    """Return [(rule_file_relpath, alert_name, runbook_annotation_or_'')]."""
    out = []
    for pattern in RULE_GLOBS:
        for path in sorted(glob.glob(pattern)):
            text = open(path, encoding="utf-8").read()
            rel = os.path.relpath(path, ROOT)
            # Split into rule blocks on `- alert:` lines; each block runs to
            # the next `- alert:` or group boundary. Annotations live inside
            # the block, so a per-block search is safe.
            blocks = re.split(r"(?=^\s*- alert:\s*)", text, flags=re.MULTILINE)
            for block in blocks:
                m = ALERT_RE.search(block)
                if not m:
                    continue
                name = m.group(1)
                rb = RUNBOOK_ANNOTATION_RE.search(block)
                out.append((rel, name, rb.group(1) if rb else ""))
    return out


def parse_headings() -> list[tuple[str, str]]:
    """Return [(raw_heading, slug)] for every `##` heading in the doc."""
    text = open(RUNBOOK_DOC, encoding="utf-8").read()
    return [(h, slugify(h)) for h in HEADING_RE.findall(text)]


def main() -> int:
    passes: list[str] = []
    failures: list[str] = []

    def check(ok: bool, msg: str) -> None:
        (passes if ok else failures).append(("PASS " if ok else "FAIL ") + msg)

    if not os.path.exists(RUNBOOK_DOC):
        print(f"FAIL {os.path.relpath(RUNBOOK_DOC, ROOT)} does not exist")
        return 1

    rules = parse_rules()
    headings = parse_headings()
    heading_slugs = {slug for _, slug in headings}
    alert_slugs: dict[str, str] = {}

    check(len(rules) > 0, f"parsed {len(rules)} alert rules from rule files")
    check(len(headings) >= len(rules),
          f"runbook doc has {len(headings)} '##' sections for {len(rules)} rules")

    # Direction 1: rules -> doc.
    missing_annot = [n for _, n, rb in rules if not rb]
    check(not missing_annot,
          "every alert rule has a runbook: annotation"
          + (f" missing={missing_annot}" if missing_annot else ""))
    bad_path = [(n, rb) for _, n, rb in rules
                if rb and not rb.startswith("docs/alert-runbooks.md#")]
    check(not bad_path,
          "every runbook annotation points at docs/alert-runbooks.md#<slug>"
          + (f" bad={bad_path}" if bad_path else ""))
    dangling = [(n, rb) for _, n, rb in rules
                if rb.startswith("docs/alert-runbooks.md#")
                and rb.split("#", 1)[1] not in heading_slugs]
    check(not dangling,
          "every runbook annotation slug matches a '##' heading"
          + (f" dangling={dangling}" if dangling else ""))

    # Direction 2: doc -> rules (no orphan alert-shaped sections).
    for _, name, _ in rules:
        alert_slugs.setdefault(slugify(name), name)
    orphans = [(h, s) for h, s in headings
               if s not in alert_slugs and s not in ALLOWED_NON_ALERT_HEADINGS]
    check(not orphans,
          "every '##' section is an alert rule or allowlisted structure"
          + (f" orphans={orphans}" if orphans else ""))
    # Duplicate detection: one section per rule, no two rules sharing a slug.
    dupes = sorted({s for s in alert_slugs
                    if sum(1 for _, n, _ in rules if slugify(n) == s) > 1})
    check(not dupes, f"no two alert rules share a runbook slug (dupes={dupes})")

    for line in passes:
        print(line)
    for line in failures:
        print(line)
    print(f"\ncheck-runbooks: {len(passes)} passed, {len(failures)} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
