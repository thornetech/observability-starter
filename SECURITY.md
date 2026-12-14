# Security policy

## Scope

This repository is a reference deployment kit: compose files, Prometheus
/Grafana configuration, dashboards, fixtures, scripts, and documentation.
It ships **no credentials** and configures **no notification destinations**.

## Reporting a vulnerability

- Do **not** open a public issue for a security-sensitive report.
- Use GitHub's private vulnerability reporting for this repository
  (Security tab → "Report a vulnerability"), or contact the repository
  owner through the thornetech.co website contact form referencing
  "observability-starter security".
- Include: affected file/path, reproduction steps, impact assessment, and
  any suggested remediation.

## What counts as in scope

- Credential or secret leakage through repo content, scripts, logs, or
  release archives (the disclosure audit is a guard, not a guarantee).
- Backup/restore or restore-integrity flaws that could silently accept a
  tampered archive.
- Container escape / privilege escalation paths in the shipped compose
  configuration (the stack intentionally runs no privileged mounts).
- CI workflow supply-chain issues (unpinned actions, excessive
  permissions, secret exposure).

## Out of scope

- Vulnerabilities in upstream software (Prometheus, Grafana,
  node_exporter, Docker) — report those to their respective projects.
- Findings against deployments of this kit on someone else's hosts.

## Supported versions

The repository is a rolling release; the latest `main` is the supported
reference. There are no backported security releases.