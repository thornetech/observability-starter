# Optional integration — NVIDIA GPU monitoring

The core stack never requires NVIDIA hardware. This module adds GPU panels
(the *GPU Monitoring (Optional)* dashboard) backed by real metrics.

## Metric contract

The dashboard queries dcgm-exporter-style names:

| Metric | Meaning | Unit |
|---|---|---|
| `DCGM_FI_DEV_GPU_UTIL` | GPU utilization | percent 0–100 |
| `DCGM_FI_DEV_FB_USED` / `DCGM_FI_DEV_FB_FREE` | framebuffer used/free | bytes |
| `DCGM_FI_DEV_GPU_TEMP` | temperature | celsius |
| `DCGM_FI_DEV_POWER_USAGE` | board power | watt |
| `DCGM_FI_DEV_FAN_SPEED` | fan | percent (absent on passive cards — *No data* expected) |

Required labels: `gpu` (device selector variable). A `host` label is
recommended when monitoring more than one machine (add it via Prometheus
relabeling or dcgm-exporter's `--include-hostname` style options; in demo
mode the synthetic fixtures embed both).

## Option 1 — dcgm-exporter container (recommended)

```yaml
# add to your compose (separate project from the demo overlay; keep names namespaced)
  dcgm-exporter:
    image: nvcr.io/nvidia/k8s/dcgm-exporter:<pinned-version>   # pin it; do not float latest
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: all        # or specific device UUIDs — prefer UUIDs for stability
              capabilities: [gpu]
    restart: unless-stopped
```

Permissions/requirements: NVIDIA driver + NVIDIA Container Toolkit on the
host; the exporter container needs GPU device access (that is the only
"privileged-ish" requirement — it is device passthrough, not host-root
mounts). Pin the image version deliberately; DCGM versions track driver
compatibility.

Then add a scrape job (or file_sd entry) for `dcgm-exporter:9400` and the
GPU dashboard works unchanged.

## Option 2 — read-only textfile collector (no container GPU access)

For hosts where a DCGM container is not wanted, a scheduled read-only
script can emit the same metric names into a node_exporter textfile
directory. Rules that keep this honest (learned the hard way in production
practice):

- **Read-only polling only** — the collector must never change GPU state.
- **Atomic writes** (tmp + rename) so the exporter never reads a partial file.
- **Explicit liveness**: emit a per-source `up`-style gauge; unreachable
  sources must be visible as `0`, never silently absent-then-zero.
- **Explicit device identity**: label every series with a stable device
  identifier (UUID or index+name) — GPU *identification* under load is a
  classic failure class; do not rely on enumeration order alone.
- Example cadence: 15 s (fast enough for incidents, cheap enough to idle).

## Demo mode note

In demo mode these metrics come from **synthetic fixtures**
(`demo-gpu-01`, fictional 24 GiB cards, model label `synthetic-gpu-24g`).
They demonstrate the dashboard contract, not real GPU behavior. See
`fixtures/README.md`.