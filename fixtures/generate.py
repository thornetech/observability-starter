#!/usr/bin/env python3
"""Deterministic synthetic-telemetry timeline generator for demo mode.

Generates `fixtures/timeline/cycle-NNN/obs01-fleet.prom` snapshots plus a
manifest. The output is BYTE-DETERMINISTIC for a given (seed, cycles, params):
same inputs always produce identical files, which is what makes the demo and
the schema/monotonicity tests reproducible.

ALL DATA IS SYNTHETIC. Host identities (demo-node-01/02/03, demo-gpu-01),
addresses, and hardware figures are fictional. Nothing here connects to,
reads, or imitates any real system.

Scenario (96 cycles @ 15 s pacing = 24 min wall clock; the 15 s cycle matches
the default Prometheus scrape interval so counters step once per scrape and
rate() stays accurate):
  cycles  0-23  NORMAL      healthy baseline; GPU moderate
  cycles 24-47  DEGRADED    demo-node-01 CPU ramps 55→92%, node-02 load rises,
                            GPU demand spikes, node-01 /data consumption climbs,
                            node-02 swap/IO pressure begins
  cycles 48-80  ALERTING    node-01 CPU ramps to 98% then HOLDS a >=97.5%
                            plateau (cycles 61-80) so the 5m rate-window mean
                            clears the 95% critical threshold with margin
                            (a ramp that only touches 95% at its
                            peak cannot sustain a 2m window mean); available
                            memory <10%; node-02 network spike (~12x);
                            demo-node-03 "goes offline" cycles 56-71 (its
                            exposition lines stop — absence, not zeros; its
                            counters keep advancing internally so recovery
                            shows no rate() artifact)
  cycles 81-89  RECOVERING  CPU/memory/traffic normalize; node-03 telemetry
                            resumes cycle 72 (end of the offline window)
  cycles 90-95  NORMAL      steady state; disk cleanup cycle 90;
                            obs01_demo_timeline_complete = 1 on the final cycle

Expected LIVE alert firings (real Prometheus rules, `for:` durations against
15 s wall-clock pacing; values derived by offline simulation of the rate
windows over the generated counters, ):
  HostHighCpuUtilization            pending ~54, FIRING ~74, resolves ~87
  HostHighCpuUtilizationCritical    pending ~68, FIRING ~76, resolves ~82
  HostLowMemoryAvailable            pending ~48, FIRING ~68, resolves ~78
  DemoHostTelemetryMissing          pending ~56, FIRING ~64, resolves ~72
  HostFilesystemSpaceLow            pending ~45, FIRING ~85, resolves ~90
  BackupRestoreVerificationStale    pending ~1, FIRING ~41, resolves ~64
  HostFilesystemPredictedExhaustion  pending ~25, FIRING ~65, resolves ~90
Deterministic verification of these transitions (no wall-clock waiting):
  `promtool test rules` — config/prometheus/tests/obs01-alerts.test.yml.

The backup-pipeline arc (healthy process vs. stale VERIFIED restore until a
synthetic restore test lands at cycle 64) uses timestamps baked against a
fixed anchor epoch; scripts/demo-replay.sh re-expresses them against the
wall clock at serve time so the age-based rules tell their story at ANY
replay time (see fixtures/README.md).

Usage:
  python3 fixtures/generate.py            # regenerate fixtures/timeline/
  python3 fixtures/generate.py --help     # options
"""
from __future__ import annotations

import argparse
import json
import os
import random
import sys

SEED_DEFAULT = 20261213
CYCLES_DEFAULT = 96
CYCLE_SECONDS = 15

# ---------------------------------------------------------------- scenario --

def phase_for(c: int) -> int:
    """0=NORMAL 1=DEGRADED 2=ALERTING 3=RECOVERING 4=NORMAL(recovered)."""
    if c < 24:
        return 0
    if c < 48:
        return 1
    if c < 81:
        return 2
    if c < 90:
        return 3
    return 4


def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


def clamp(x: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, x))


HOSTS = {
    # name: (cores, mem_total_GiB, swap_total_GiB, boot_epoch)
    "demo-node-01": (4, 32, 8, 1760000000),
    "demo-node-02": (4, 64, 16, 1760003600),
    "demo-node-03": (4, 16, 4, 1760007200),
}
GPU_HOST = "demo-gpu-01"
GPU_COUNT = 2
GPU_FB_TOTAL = 24 * 1024**3  # fictional 24 GiB — deliberately NOT real hardware spec

NODE03_MISSING = range(56, 72)  # cycles where demo-node-03 emits no telemetry

# Backup-pipeline story (synthetic): the job runs cleanly (exit 0, fresh
# success, destination reachable) while the last VERIFIED restore test is
# stale until a synthetic restore test lands at BACKUP_RESTORE_TEST_CYCLE.
# Timestamps are baked against a FIXED anchor epoch so the committed
# timeline stays deterministic; demo-replay.sh re-expresses the ages
# against the wall clock at serve time (served = now - (anchor - baked)).
BACKUP_JOB = "demo-backup"
BACKUP_TS_ANCHOR = 1760000000           # fixed reference epoch (never "now")
BACKUP_SUCCESS_AGE_S = 300              # last success 5 min old at anchor
BACKUP_RESTORE_STALE_AGE_S = 8 * 86400  # last verified restore 8 days old
BACKUP_RESTORE_TEST_CYCLE = 64          # synthetic restore test lands here


def busy_fraction(host: str, c: int, rng: random.Random) -> float:
    """CPU busy fraction 0..1 for a host at a cycle (jitter drawn by caller order).

    Called for EVERY host EVERY cycle, including nodes inside the offline
    window: node-03's counters must keep advancing internally while it emits
    nothing, so recovery produces no rate() artifact .
    """
    j = rng.uniform(-0.02, 0.02)
    if host == "demo-node-01":
        if c < 24:
            v = 0.35
        elif c < 48:
            v = lerp(0.55, 0.92, (c - 24) / 23.0)
        elif c < 61:
            v = lerp(0.90, 0.98, (c - 48) / 12.0)
        elif c < 81:
            v = 0.975          # plateau: sustains the 5m rate-window mean >95%
        elif c < 90:
            v = lerp(0.70, 0.40, (c - 81) / 8.0)
        else:
            v = 0.35
    elif host == "demo-node-02":
        if 36 <= c < 81:
            v = lerp(0.70, 0.80, (c - 36) / 44.0)
        else:
            v = 0.45
    else:  # demo-node-03
        v = 0.25
    return clamp(v + j, 0.02, 0.99)


def mem_avail_frac(host: str, c: int) -> float:
    """Available-memory fraction 0..1."""
    if host == "demo-node-01":
        if 48 <= c < 78:
            return 0.08
        if 78 <= c < 86:
            return lerp(0.08, 0.55, (c - 78) / 7.0)
        return 0.60
    if host == "demo-node-02":
        if 36 <= c < 78:
            return 0.25
        if 78 <= c < 86:
            return lerp(0.25, 0.38, (c - 78) / 7.0)
        return 0.40
    return 0.55


def swap_used_GiB(host: str, c: int) -> float:
    totals = {"demo-node-01": 8, "demo-node-02": 16, "demo-node-03": 4}
    t = totals[host]
    if host == "demo-node-01":
        u = t * 0.25 if 48 <= c < 81 else t * 0.10
    elif host == "demo-node-02":
        u = t * 0.75 if 36 <= c < 78 else t * 0.25
    else:
        u = t * 0.125
    return u


def disk_usage(host: str, mount: str, c: int) -> float:
    """Filesystem used fraction 0..1."""
    if host == "demo-node-01" and mount == "/data":
        if c < 24:
            return 0.82
        if c < 90:
            return clamp(0.82 + 0.004 * (c - 24), 0.0, 0.95)
        return 0.70  # cleanup after incident
    base = {"demo-node-01": ("/", 0.45), "demo-node-02": ("/", 0.65),
            "demo-node-03": ("/", 0.35)}
    if mount == "/":
        return base[host][1]
    return 0.50


def net_rate_MBps(host: str, c: int, direction: str, rng: random.Random) -> float:
    base = {"demo-node-01": (2.0, 1.2), "demo-node-02": (3.0, 2.5),
            "demo-node-03": (0.8, 0.5)}[host]
    v = base[0 if direction == "rx" else 1]
    if host == "demo-node-02" and 48 <= c < 81 and direction in ("rx", "tx"):
        v *= 12.0  # traffic spike during incident
    return max(0.05, v * rng.uniform(0.85, 1.15))


def io_util(host: str, c: int) -> float:
    if host == "demo-node-02" and 36 <= c < 81:
        return 0.65
    if host == "demo-node-01" and 24 <= c < 90:
        return 0.25
    return 0.08


def gpu_metrics(gpu: int, c: int, rng: random.Random):
    """(util%, fb_used_bytes, temp_C, power_W, fan%)."""
    peak = 24 <= c < 81
    util = rng.uniform(85, 97) if peak and gpu == 1 else (
        rng.uniform(78, 92) if peak else rng.uniform(30, 62))
    fb_used = (rng.uniform(18, 21) if peak and gpu == 1 else
               rng.uniform(15, 19) if peak else rng.uniform(5, 11)) * 1024**3
    temp = 42 + util * 0.38 + rng.uniform(-2, 2)
    power = 90 + util * 3.1 + rng.uniform(-10, 10)
    fan = 35 + temp * 0.55 + rng.uniform(-2, 2)
    return util, fb_used, temp, power, fan


# ------------------------------------------------------------------ output --

def fmt_labels(pairs: list[tuple[str, str]]) -> str:
    return "{" + ",".join(f'{k}="{v}"' for k, v in pairs) + "}"


def gen_cycle(c: int, cycles: int, rng: random.Random) -> list[str]:
    lines: list[str] = []
    phase = phase_for(c)

    def emit(metric: str, labels: list[tuple[str, str]], value, kind: str = "g"):
        if kind == "c":
            value = f"{value:.4f}"
        elif isinstance(value, float):
            value = f"{value:.2f}"
        else:
            value = str(value)
        lines.append(f"{metric}{fmt_labels(labels)} {value}")

    # global demo gauges (always served while replay runs)
    emit("obs01_fixture_fleet_up", [], 1)
    emit("obs01_fixture_expected_hosts", [], len(HOSTS))
    emit("obs01_demo_scenario_phase", [], phase)
    emit("obs01_demo_timeline_complete", [], 1 if c == cycles - 1 else 0)

    for host, (cores, mem_GiB, swap_GiB, boot) in HOSTS.items():
        # counters and smoothing advance for EVERY host EVERY
        # cycle (identical rng draw order), even while a host emits nothing;
        # only the exposition lines are skipped during the offline window.
        missing = (host == "demo-node-03" and c in NODE03_MISSING)
        mem_total = int(mem_GiB * 1024**3)
        swap_total = int(swap_GiB * 1024**3)
        swap_used = int(swap_used_GiB(host, c) * 1024**3)
        mem_avail = int(mem_avail_frac(host, c) * mem_total)
        busy = busy_fraction(host, c, rng)
        load_target = busy * cores
        # CPU: `cores` x 4 modes, cumulative seconds (counter). Per-core
        # increments are share*CYCLE_SECONDS so avg-by-host rate(idle)
        # recovers the intended idle fraction exactly.
        idle_share = 1.0 - busy
        iowait_share = min(0.35, busy * (0.5 if host == "demo-node-02" and 36 <= c < 81 else 0.15))
        system_share = busy * 0.20
        user_share = max(0.0, busy - system_share - iowait_share)
        inc = {
            "idle": idle_share * CYCLE_SECONDS,
            "user": user_share * CYCLE_SECONDS,
            "system": system_share * CYCLE_SECONDS,
            "iowait": iowait_share * CYCLE_SECONDS,
        }
        for mode in ("idle", "user", "system", "iowait"):
            for cpu in range(cores):
                key = (host, mode, cpu)
                prev = gen_cycle._counters.get(key, 0.0)  # type: ignore[attr-defined]
                cur = prev + inc[mode]
                gen_cycle._counters[key] = cur  # type: ignore[attr-defined]
                if missing:
                    continue
                emit("node_cpu_seconds_total",
                     [("host", host), ("cpu", str(cpu)), ("mode", mode)],
                     cur, "c")
        # load averages (smoothed gauges; smoothing state always advances)
        for lname in ("node_load1", "node_load5", "node_load15"):
            key = (host, lname)
            prev = gen_cycle._smooth.get(key, load_target)  # type: ignore[attr-defined]
            cur = load_target if lname == "node_load1" else prev + (load_target - prev) * 0.25
            gen_cycle._smooth[key] = cur  # type: ignore[attr-defined]
            jitter = rng.uniform(0.97, 1.03) if lname == "node_load1" else 1.0
            if not missing:
                emit(lname, [("host", host)], cur * jitter)
        if not missing:
            lines.append(f"# {host} cycle {c:03d} (phase {phase})")
            emit("node_boot_time_seconds", [("host", host)], boot)
        # memory / filesystems / disk io / network: counter updates and rng
        # draws advance for EVERY host EVERY cycle (freezing
        # them during the offline window reproduces the recovery artifact);
        # only exposition is gated on `missing`.
        if not missing:
            emit("node_memory_MemTotal_bytes", [("host", host)], mem_total)
            emit("node_memory_MemAvailable_bytes", [("host", host)], mem_avail)
            emit("node_memory_SwapTotal_bytes", [("host", host)], swap_total)
            emit("node_memory_SwapFree_bytes", [("host", host)], swap_total - swap_used)
            mounts = [("/", disk_usage(host, "/", c))]
            if host == "demo-node-01":
                mounts.append(("/data", disk_usage(host, "/data", c)))
            for mount, usage in mounts:
                size = int((200 if mount == "/" else 800) * 1024**3)
                avail = int(size * (1.0 - usage))
                lbl = [("host", host), ("mountpoint", mount), ("fstype", "ext4"),
                       ("device", f"/dev/sda{1 if mount == '/' else 2}")]
                emit("node_filesystem_size_bytes", lbl, size)
                emit("node_filesystem_avail_bytes", lbl, avail)
        io_u = io_util(host, c)
        rd_rate = rng.uniform(1e6, 8e6)
        wr_rate = rng.uniform(0.5e6, 4e6)
        for name, rate in (("node_disk_read_bytes_total", rd_rate),
                           ("node_disk_written_bytes_total", wr_rate)):
            key = (host, name)
            prev = gen_cycle._counters.get(key, 0.0)  # type: ignore[attr-defined]
            cur = prev + rate * CYCLE_SECONDS
            gen_cycle._counters[key] = cur  # type: ignore[attr-defined]
            if not missing:
                emit(name, [("host", host), ("device", "sda")], cur, "c")
        key = (host, "node_disk_io_time_seconds_total")
        prev = gen_cycle._counters.get(key, 0.0)  # type: ignore[attr-defined]
        cur = prev + io_u * CYCLE_SECONDS
        gen_cycle._counters[key] = cur  # type: ignore[attr-defined]
        if not missing:
            emit("node_disk_io_time_seconds_total", [("host", host), ("device", "sda")], cur, "c")
        for name, direction in (("node_network_receive_bytes_total", "rx"),
                                ("node_network_transmit_bytes_total", "tx")):
            rate = net_rate_MBps(host, c, direction, rng) * 1024**2
            key = (host, name)
            prev = gen_cycle._counters.get(key, 0.0)  # type: ignore[attr-defined]
            cur = prev + rate * CYCLE_SECONDS
            gen_cycle._counters[key] = cur  # type: ignore[attr-defined]
            if not missing:
                emit(name, [("host", host), ("device", "eth0")], cur, "c")

    # synthetic GPU fleet (dcgm-exporter-style names; fictional 24 GiB cards)
    lines.append(f"# {GPU_HOST} cycle {c:03d} (phase {phase}) — synthetic GPUs")
    for gpu in range(GPU_COUNT):
        util, fb_used, temp, power, fan = gpu_metrics(gpu, c, rng)
        gl = [("host", GPU_HOST), ("gpu", str(gpu)), ("model", "synthetic-gpu-24g")]
        emit("DCGM_FI_DEV_GPU_UTIL", gl, util)
        fb_used_int = int(fb_used)
        emit("DCGM_FI_DEV_FB_USED", gl, fb_used_int)
        emit("DCGM_FI_DEV_FB_FREE", gl, GPU_FB_TOTAL - fb_used_int)
        emit("DCGM_FI_DEV_GPU_TEMP", gl, round(temp, 1))
        emit("DCGM_FI_DEV_POWER_USAGE", gl, round(power, 1))
        emit("DCGM_FI_DEV_FAN_SPEED", gl, round(fan, 1))

    # synthetic backup-pipeline telemetry — process health vs. VERIFIED
    # restore freshness (see BACKUP_* constants; no rng draws here, so the
    # deterministic byte-output of every other series is unaffected).
    bl = [("backup_job", BACKUP_JOB)]
    lines.append(f"# {BACKUP_JOB} cycle {c:03d} (phase {phase}) — process health vs verified-restore freshness")
    emit("obs01_backup_job_expected", bl, 1)
    emit("obs01_backup_last_exit_code", bl, 0)
    emit("obs01_backup_destination_available", bl, 1)
    emit("obs01_backup_last_success_timestamp_seconds", bl,
         BACKUP_TS_ANCHOR - BACKUP_SUCCESS_AGE_S)
    restore_age = (BACKUP_SUCCESS_AGE_S if c >= BACKUP_RESTORE_TEST_CYCLE
                   else BACKUP_RESTORE_STALE_AGE_S)
    emit("obs01_backup_last_verified_restore_timestamp_seconds", bl,
         BACKUP_TS_ANCHOR - restore_age)
    return lines


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "timeline"))
    ap.add_argument("--seed", type=int, default=SEED_DEFAULT)
    ap.add_argument("--cycles", type=int, default=CYCLES_DEFAULT)
    ap.add_argument("--force", action="store_true", help="overwrite existing timeline")
    args = ap.parse_args()

    if os.path.exists(args.out) and not args.force:
        print(f"refusing to overwrite {args.out} (use --force)", file=sys.stderr)
        return 1

    gen_cycle._counters = {}   # type: ignore[attr-defined]
    gen_cycle._smooth = {}     # type: ignore[attr-defined]
    rng = random.Random(args.seed)

    if os.path.exists(args.out):
        import shutil
        for entry in os.listdir(args.out):
            p = os.path.join(args.out, entry)
            if entry.startswith("cycle-"):
                shutil.rmtree(p)
            elif entry == "manifest.json":
                os.remove(p)

    for c in range(args.cycles):
        cyc_dir = os.path.join(args.out, f"cycle-{c:03d}")
        os.makedirs(cyc_dir, exist_ok=True)
        lines = gen_cycle(c, args.cycles, rng)
        header = [
            "# observability-starter SYNTHETIC demo telemetry (fixtures/generate.py).",
            "# NOT real measurements. Fictional hosts: demo-node-01/02/03, demo-gpu-01.",
            f"# cycle {c:03d}/{args.cycles}  phase={phase_for(c)}  seed={args.seed}",
        ]
        with open(os.path.join(cyc_dir, "obs01-fleet.prom"), "w") as f:
            f.write("\n".join(header + lines) + "\n")

    manifest = {
        "generator": "fixtures/generate.py",
        "seed": args.seed,
        "cycles": args.cycles,
        "default_replay_interval_seconds": CYCLE_SECONDS,
        "synthetic": True,
        "hosts": sorted(HOSTS.keys()) + [GPU_HOST],
        "node03_missing_cycles": [c for c in NODE03_MISSING],
        "backup_story": {
            "job": BACKUP_JOB,
            "ts_anchor_epoch": BACKUP_TS_ANCHOR,
            "success_age_seconds_at_anchor": BACKUP_SUCCESS_AGE_S,
            "restore_stale_age_seconds": BACKUP_RESTORE_STALE_AGE_S,
            "restore_test_cycle": BACKUP_RESTORE_TEST_CYCLE,
        },
        "phase_map": {
            "0": "NORMAL", "1": "DEGRADED", "2": "ALERTING",
            "3": "RECOVERING", "4": "NORMAL (recovered)",
        },
        "phases_by_cycle": {str(c): phase_for(c) for c in range(args.cycles)},
        # Derived by offline simulation of rate windows over the generated
        # counters at 15 s pacing (); verify with
        # `promtool test rules` (deterministic) and tests/run-alerts-live.sh.
        "expected_live_firings": {
            "HostHighCpuUtilization": "pending ~54, firing ~74, resolves ~87",
            "HostHighCpuUtilizationCritical": "pending ~68, firing ~76, resolves ~82",
            "HostLowMemoryAvailable": "pending ~48, firing ~68, resolves ~78",
            "DemoHostTelemetryMissing": "pending ~56, firing ~64, resolves ~72",
            "HostFilesystemSpaceLow": "pending ~45, firing ~85, resolves ~90",
            "BackupRestoreVerificationStale": "pending ~1, firing ~41, resolves ~64",
            "HostFilesystemPredictedExhaustion": "pending ~25, firing ~65, resolves ~90",
        },
    }
    with open(os.path.join(args.out, "manifest.json"), "w") as f:
        json.dump(manifest, f, indent=2, sort_keys=True)
        f.write("\n")
    print(f"wrote {args.cycles} cycles to {args.out} (seed={args.seed}, synthetic)")
    return 0


if __name__ == "__main__":
    sys.exit(main())