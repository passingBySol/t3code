#!/usr/bin/env python3
"""Samples memory and CPU of a fixed set of PIDs.

  measure.py <label> <pid,pid,...> <seconds> [interval]

Prints one JSON line: CPU seconds used during the window, and RSS and
phys_footprint (what Activity Monitor calls "Memory") summed over the PIDs.
"""
import json
import re
import subprocess
import sys
import time

label, pids, seconds = sys.argv[1], sys.argv[2].split(","), float(sys.argv[3])
interval = float(sys.argv[4]) if len(sys.argv) > 4 else 2.0


def cpu_seconds():
    total = 0.0
    out = subprocess.run(["ps", "-o", "cputime=", "-p", ",".join(pids)], capture_output=True, text=True).stdout
    for line in out.split():
        parts = [float(p) for p in line.replace("-", ":").split(":")]
        value = 0.0
        for part in parts:
            value = value * 60 + part
        total += value
    return total


def memory():
    rss = sum(
        int(x) for x in subprocess.run(["ps", "-o", "rss=", "-p", ",".join(pids)], capture_output=True, text=True).stdout.split()
    ) * 1024
    footprint = 0
    for pid in pids:
        out = subprocess.run(["footprint", "-p", pid], capture_output=True, text=True).stdout
        match = re.search(r"Footprint:\s*([\d.]+)\s*(KB|MB|GB)", out)
        if match:
            footprint += float(match.group(1)) * {"KB": 1 << 10, "MB": 1 << 20, "GB": 1 << 30}[match.group(2)]
    return rss, footprint


start_cpu = cpu_seconds()
start = time.time()
samples = []
while time.time() - start < seconds:
    samples.append(memory())
    time.sleep(interval)
cpu = cpu_seconds() - start_cpu
elapsed = time.time() - start
mb = lambda b: round(b / (1 << 20), 1)
print(json.dumps({
    "label": label,
    "seconds": round(elapsed, 1),
    "cpuSeconds": round(cpu, 2),
    "cpuPercent": round(100 * cpu / elapsed, 2),
    "rssMeanMB": mb(sum(s[0] for s in samples) / len(samples)),
    "rssPeakMB": mb(max(s[0] for s in samples)),
    "footprintMeanMB": mb(sum(s[1] for s in samples) / len(samples)),
    "footprintPeakMB": mb(max(s[1] for s in samples)),
    "footprintEndMB": mb(samples[-1][1]),
}))
