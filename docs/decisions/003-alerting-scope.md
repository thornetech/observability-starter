# ADR 003 — Alerting scope: rules + unit tests, no delivery wiring

Date: 2026-12-13 · Status: accepted

## Context

The project must demonstrate meaningful alerting (sustained thresholds,
severity layering, no-data behavior, recovery) and verify actual state
transitions — without configuring any external notification destination
(no email, chat, or webhook delivery is part of this repo).

## Decision

1. **Rules are examples, clearly labeled.** Warning/critical splits with
   sustained `for:` windows (2–10 min) to reduce alert fatigue; thresholds
   documented as configurable examples, not best-practice claims.
2. **No-data behavior is designed, not accidental:**
   - `FleetTelemetryMissing` is guarded by target existence
     (`absent(...) and on() count(up{job="node"}) > 0`) so a fresh install
     with no hosts configured never false-alarms — this is the
     empty-label-set trap handled deliberately.
   - Demo rules are guarded by the fixture fleet's own existence and
     liveness gauge, so they are inert in real mode by construction.
3. **Two verification layers:**
   - Deterministic: `promtool test rules` unit tests (13 cases) covering
     firing, non-firing guards, threshold separation (warning vs critical),
     and demo-guard suppression. No wall-clock dependency.
   - Observational: the live demo scenario produces genuine
     pending→firing→resolved transitions that
     `tests/run-alerts-live.sh` records against expectations.
4. **Delivery is an extension path.** Alertmanager wiring is documented
   (with local-only receiver examples) but not built or configured; no
   notification destination exists anywhere in this repo.

## Consequences

- Reviewers can verify alert logic in seconds (promtool) and watch a full
  lifecycle in ~25 minutes (demo), with the two kinds of evidence kept
  rigorously separate in the docs and test output.
- `ALERTS{}` is queryable like any metric, which powers the "Current
  issues" table panels — real rule state, not a mock.
- The absence of delivery is a documented limitation, not an oversight:
  a starter kit that pages nobody is honest about what it is.