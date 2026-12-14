# Optional integration — additional Linux hosts

The `node` job discovers hosts via file_sd. This doc covers installing
node_exporter on a host and wiring it in. **Only monitor systems you are
authorized to monitor.**

## Install on the host (bare metal / VM — recommended)

Bare-metal avoids container host-mounts entirely:

```bash
# example: pinned release, checksum-verified download from the project's
# GitHub releases page; install as a systemd service
node_exporter --version   # verify
```

Minimal systemd unit shape:

```ini
[Unit]
Description=Prometheus node exporter
After=network-online.target

[Service]
User=node_exporter
Group=node_exporter
Type=simple
ExecStart=/usr/local/bin/node_exporter \
  --collector.textfile.directory=/var/lib/node_exporter/textfile_collector
Restart=on-failure
NoNewPrivileges=true
UMask=0077

[Install]
WantedBy=multi-user.target
```

Notes:
- Run as a dedicated unprivileged user; `NoNewPrivileges` + `UMask=0077`
  match the discipline used by this repo's own serving examples.
- The textfile directory enables local extension collectors (see below);
  writes there must be atomic (tmp + rename) and the collectors read-only.
- Enable the unit so it survives reboot (`systemctl enable --now`).

## Install as a container (alternative)

If you must containerize it, prefer `--path.rootfs=/host` with read-only
mounts of `/`, `/proc`, `/sys` — and understand this grants the container
read access to the host filesystem tree. Bare metal/systemd is the
lower-access option; choose deliberately.

## Wire into this stack

1. Ensure Prometheus can reach the host: port 9100 open on the host
   firewall **for the Prometheus host/container only** (not the LAN).
2. Add to `config/prometheus/hosts/<fleet>.yml`:

```yaml
- targets: ["<host-address>:9100"]
  labels:
    host: <stable-hostname>   # REQUIRED label — dashboards group by it
```

3. Apply: file_sd auto-refreshes within 15 s; for rule/config edits run
   `docker compose restart prometheus` (no reload endpoint ships).
4. Verify end-to-end (not just `up=1`): Targets page healthy →
   Host Details dashboard lists the host → panels show current data →
   Monitoring Health scrape duration sane.

## Local extension collectors (textfile pattern)

Anything without a native exporter can follow the repo's demo pattern in
production shape: a read-only poller writing atomic `.prom` files into the
textfile directory. Discipline that matters:

- explicit per-source liveness metric (unreachable ≠ zero)
- atomic writes (never let the exporter read a partial file)
- stable identity labels (device/host), because enumeration order is not
  an identity
- bounded scrape-friendly output (hundreds of series, not tens of thousands)

## Availability probes (service checks)

For "is service X up?" beyond host metrics, the ecosystem answer is
blackbox_exporter (probes HTTP/TCP/ICMP from a vantage point). It is not
bundled here; if you add it, keep the same label contract (`host`,
`instance`) and document probe intervals — probe failures are telemetry
too, and belong on the Monitoring Health view, not in a private corner.