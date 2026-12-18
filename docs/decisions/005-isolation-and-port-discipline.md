# ADR 005 — Isolation, ports, and cleanup discipline

Date: 2026-12-13 · Status: accepted

## Context

This project is developed and demonstrated on shared machines that may run
other workloads (including production-adjacent services). Every test
artifact must be provably this project's, bound as restrictively as
possible, and removable without collateral damage.

## Decision

1. **Namespacing:** every compose run uses an explicit project name
   (`obs01-demo`, `obs01-br`, clean-room runs get their own); containers,
   networks, and volumes all carry the prefix. Teardown scripts verify
   names before deleting anything (`case "$v" in obs01-*)`).
2. **Ports:** published ports bind 127.0.0.1 only. Startup scripts check
   availability and fail early with instructions instead of colliding with
   existing listeners. Test runs use non-default ports via environment
   overrides (overrides take precedence over `.env`).
3. **No privileged access patterns:** no host-root mounts, no docker
   socket, no privileged containers; the only host reads are this repo's own
   config/dashboard directories (read-only where nesting allows).
4. **No global cleanup:** `docker system prune` and friends are never used.
   Cleanup targets only resources whose names provably belong to the
   project; unexpected names are skipped with a warning.
5. **Secrets:** no usable default credentials ship. `setup.sh` generates a
   random Grafana admin password into a gitignored mode-600 `.env`;
   `.env.example` carries an empty REQUIRED field; the compose file fails
   loudly (`:?`) if it is unset. Backup/restore tooling never touches
   `.env` (documented scope boundary).
6. **Healthcheck honesty:** the Grafana image ships no HTTP client, so
   readiness is polled host-side (`/api/health`) and the compose file says
   why — an unexplained missing healthcheck reads as an oversight.
7. **No unauthenticated control endpoints:** Prometheus runs WITHOUT
   `--web.enable-lifecycle`. That API also exposes an unauthenticated
   `/-/quit` on loopback, reachable by any local process or web page the
   operator visits; config changes use `docker compose restart prometheus`
   instead.

## Consequences

- The demo can run alongside unrelated services on the same machine; the
  clean-room test proves the stack starts from a fresh copy with new
  namespaced resources.
- Slightly more script surface (name guards, port checks) — accepted cost
  for provable isolation.

---

## Amendment — 2026-12-17: scenario band + no-host-port probe target

The 6-scenario catalog (`tests/run-scenarios.sh`) runs on its own
dedicated loopback band under a dedicated project name (defaults:
`obs04-verify`, grafana 13000 / prometheus 19090 / alertmanager 19093 /
fixture 19100 / blackbox 19115, restore-side offsets 19091/13001/19094/
19095; every value overridable). The demo probe target publishes NO host
port at all (container-network only). All pre-existing disciplines in
this record apply unchanged: loopback-only bindings, fail-early port
checks, project-prefix namespacing, positive-identification teardown,
and the zero-leftover assertion (containers/volumes/networks) at the end
of every suite.