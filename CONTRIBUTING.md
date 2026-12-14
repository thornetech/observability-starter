# Contributing

Thanks for considering a contribution. This is a small, opinionated
reference repository; changes are held to the same honesty standard as the
code itself.

## Ground rules

- **No fabricated evidence.** Documentation claims must trace to a suite,
  a fixture, or a recorded observation. If a claim cannot be verified,
  remove it or label it as an example.
- **Demo data stays synthetic.** Everything under `fixtures/` is
  deterministic and fictional. Never commit real telemetry, hostnames,
  addresses, credentials, or owner-identifying strings — the disclosure
  audit (`scripts/disclosure-audit.py`, run by `scripts/check`) fails
  loudly on generic patterns; owner-specific patterns live in a
  gitignored local blocklist that each contributor maintains privately.
- **Scope discipline.** This repository is a starter, not a platform: no
  logs/tracing/HA expansion, no vendor integrations beyond the documented
  optional ones.

## Development loop

```bash
scripts/setup.sh          # local .env (random admin password, mode 600)
bash scripts/check        # unit gate: config, rules, dashboards, fixtures,
                          # disclosure audit, link check  (~5 s, no stacks)
bash tests/run-negative.sh            # validators must catch injected defects
OBS01_RUN_ALERTS_LIVE=1 bash tests/run-all.sh   # full battery (opt-in phases)
```

Docker-backed suites (`tests/run-integration.sh`, `run-backup-restore.sh`,
`run-isolation.sh`, `run-coldstart.sh`) run against **isolated** compose
projects on loopback ports; never point them at production resources.

## Change requirements

1. `bash scripts/check` passes (it fails on dashboard/fixture drift,
   disclosure findings, and broken links).
2. Affected suites pass; new behavior ships with a regression test —
   negative controls where the failure mode is silent.
3. Documentation updated in the same change (README / docs/ / CHANGELOG).
4. Commit messages state the observable effect, not the intent alone.

## Reporting issues

Use GitHub issues. Include: what you ran, what you expected, what
happened, and the relevant log section. Security-sensitive reports belong
in SECURITY.md's channel, not in public issues.