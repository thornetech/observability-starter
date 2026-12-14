# Optional integration — Docker workload metrics

The core stack monitors hosts, not containers. To add per-container
metrics (CPU/mem/network per container), the standard path is cAdvisor.

## cAdvisor container

```yaml
  cadvisor:
    image: gcr.io/cadvisor/cadvisor:<pinned-version>   # pin deliberately
    command:
      - --docker_only=true            # keep cardinality bounded
      - --store_container_labels=false # trim label churn
      - --housekeeping_interval=30s
    volumes:
      - /:/rootfs:ro                  # rootfs for cgroup discovery (read-only)
      - /var/run:/var/run:ro
      - /sys:/sys:ro
      - /var/lib/docker/:/var/lib/docker:ro
    restart: unless-stopped
```

**Permissions note (honest disclosure):** cAdvisor's standard deployment
reads host `/`, `/sys`, and the Docker runtime directory read-only, and
typically needs the docker socket path mounted. That is materially more
host access than this repo's core stack uses. Decide deliberately whether
your environment accepts it; on multi-tenant or hardened hosts, prefer
node_exporter's own cgroup/container collectors or skip container-level
metrics. This repo does not ship a cAdvisor compose file on purpose —
the access decision belongs to the operator, not to a starter kit.

## Scrape + dashboards

Add a scrape job (or file_sd entry) for `cadvisor:8080`. Container-level
dashboards are out of scope for this repo (they are a large surface of
their own); the host dashboards here remain valid alongside. If you build
container dashboards, keep this repo's contract: explicit identity labels,
missing-data-as-gaps, documented thresholds.

## Cardinality warning

Container labels change constantly (image tags, ephemeral containers).
`--docker_only`, label trimming, and a scrape-interval review keep
`prometheus_tsdb_head_series` (Monitoring Health dashboard) from
creeping. Watch that stat after enabling this module.