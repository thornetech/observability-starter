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

---

## Amendment — 2026-12-17: Alertmanager joins the core stack (delivery invariant unchanged)

The original decision record above is preserved verbatim. This amendment
supersedes point 4 ("Alertmanager wiring ... not built or configured") in
part:

1. **Alertmanager is now a core service** (`prom/alertmanager:v0.35.1`,
   loopback-only port, dedicated data volume). It exists strictly for its
   LOCAL mechanics: routing, grouping (`alertname`/`host`/`service`),
   repeat-interval anti-flap, and inhibition rules (collector-down
   suppression; within-`alert_group` critical-inhibits-warning pairing).
2. **The zero-external-delivery invariant is UNCHANGED and now enforced:**
   the only receiver in the shipped config is the built-in `null`
   receiver; `scripts/check` validates the config with containerized
   `amtool` (check-config + routes test) AND asserts the single-null-
   receiver invariant textually; the Service & Backup Health dashboard
   surfaces "external notifications sent" (must stay 0). Delivery
   examples (SMTP/Slack/ntfy) live ONLY in `docs/configuration.md` as
   commented operator decisions — never active repo config.
3. **Inhibition is proven live**, not just configured: scenario S3 in
   `tests/run-scenarios.sh` queries the Alertmanager API while a
   filesystem critical tier is active and records the warning tier's
   inhibited state as evidence (`docs/failure-scenarios.md`).
4. **Unit-test scope grew** with the rule catalog: the deterministic
   layer is now 33 cases across four test files (host health, capacity,
   service probes, backup telemetry) — the "13 cases" figure in the
   original record described the 2026-12-13 catalog and is kept as
   written.
5. Rationale: an SMB starter that computes grouping/inhibition nowhere
   cannot demonstrate them; an SMB starter that phones home by default is
   unacceptable. The null-receiver Alertmanager satisfies both — the
   mechanics are real, the delivery is the operator's decision.