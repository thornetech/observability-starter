# config/demo/ — demonstration-mode config SOURCES

Demonstration Prometheus configuration is NOT stored as a static tree.
`scripts/gen-demo-config.sh <project> <run_dir>` generates a per-project
config tree under the project's run directory:

```
<run_dir>/prometheus-config/
├── prometheus.yml            # self job + fixture-fleet job ONLY (no real hosts)
├── rules/                    # copy of config/prometheus/rules/*.yml
├── rules-demo/               # copy of config/demo/rules-demo/*.yml
└── hosts-demo/<project>-fleet.yml   # synthetic fixture target (this project)
```

`compose.demo.yaml` mounts that tree read-only at `/etc/prometheus-demo` and
points Prometheus at it, so:

- **real mode** (compose.yaml only) never sees demo targets or demo rules;
- **demo mode** never sees `config/prometheus/hosts/` (real host discovery);
- **concurrent demo projects** each get their own generated tree — stopping
  one cannot affect another, and a failed startup leaves no discovery state
  for the next run.

Verified behaviorally by `tests/run-isolation.sh` (two simultaneous demo
projects with distinct fixture seeds, stop-one-affects-none, and a
port-conflict failed-startup check). The core tree keeps only real-mode
config; do not add demo files to it.