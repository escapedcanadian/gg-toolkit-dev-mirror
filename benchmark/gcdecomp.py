#!/usr/bin/env python3
"""Decompose OpenJ9 scavenge pauses into a fixed term and a volume term.

The question: does pause duration scale with how much the collector copies
(volume-bound), or is it dominated by a per-pause constant (fixed-cost)?

Reads the gc.log files this campaign captured, one directory per arm. Uses the
<exclusive-end durationms> window as the pause, because that is the interval
during which application threads are actually stopped -- <gc-end durationms>
excludes the exclusive-access ramp either side of it.

Skips the warm-up by dropping every record before the first SKIP seconds of the
log, matching the benchmark's own discarded warm-up.
"""

import os
import re
import sys
from datetime import datetime

ARMS = ["C1", "S", "L", "T16", "B", "C2"]
NODES = ["gc-node-0.log", "gc-node-1.log", "gc-node-2.log", "gc-node-3.log"]
SKIP_SECONDS = 300.0

TS = re.compile(r'timestamp="([0-9T:.\-]+)"')
EXCL_END = re.compile(r'<exclusive-end id="(\d+)" timestamp="([^"]+)" durationms="([\d.]+)"')
GC_END = re.compile(
    r'<gc-end id="(\d+)" type="([^"]+)"[^>]*?durationms="([\d.]+)"'
    r' usertimems="([\d.]+)" systemtimems="([\d.]+)" stalltimems="([\d.]+)"'
    r'[^>]*?activeThreads="(\d+)"'
)
COPIED = re.compile(r'<memory-copied type="nursery" objects="(\d+)" bytes="(\d+)"')
RESPONSE = re.compile(r'<response-info timems="([\d.]+)"')


def parse_ts(text):
    return datetime.strptime(text[:23], "%Y-%m-%dT%H:%M:%S.%f")


def pct(values, q):
    if not values:
        return float("nan")
    ordered = sorted(values)
    idx = min(len(ordered) - 1, int(q * len(ordered)))
    return ordered[idx]


def mean(values):
    return sum(values) / len(values) if values else float("nan")


def read_node(path):
    """Return per-pause records after the warm-up, for one node."""
    with open(path, "r", errors="replace") as handle:
        text = handle.read()

    first = TS.search(text)
    if not first:
        return []
    start = parse_ts(first.group(1))

    # Walk the file once, carrying the most recent gc-end / copied / response
    # fields onto the exclusive-end that closes the window.
    records = []
    pending = {}
    for line in text.splitlines():
        if "<gc-end" in line:
            m = GC_END.search(line)
            if m:
                pending["type"] = m.group(2)
                pending["gc_ms"] = float(m.group(3))
                pending["user_ms"] = float(m.group(4))
                pending["sys_ms"] = float(m.group(5))
                pending["stall_ms"] = float(m.group(6))
                pending["threads"] = int(m.group(7))
        elif "<memory-copied" in line:
            m = COPIED.search(line)
            if m:
                pending["copied_kib"] = int(m.group(2)) / 1024.0
                pending["objects"] = int(m.group(1))
        elif "<response-info" in line:
            m = RESPONSE.search(line)
            if m:
                pending["safepoint_ms"] = float(m.group(1))
        elif "<exclusive-end" in line:
            m = EXCL_END.search(line)
            if m and "gc_ms" in pending:
                when = (parse_ts(m.group(2)) - start).total_seconds()
                if when >= SKIP_SECONDS:
                    rec = dict(pending)
                    rec["pause_ms"] = float(m.group(3))
                    rec["at"] = when
                    records.append(rec)
                pending = {}
    return records


def load(root, arm):
    out = []
    for node in NODES:
        path = os.path.join(root, arm, node)
        if os.path.exists(path):
            out.extend(read_node(path))
    return out


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "gcdiag-out"

    print("=" * 108)
    print("PAUSE DECOMPOSITION -- is the pause a constant, or does it track the volume copied?")
    print("=" * 108)
    print(f"{'arm':<6}{'n':>6}{'copied KiB':>12}{'pause p50':>11}{'pause p99':>11}"
          f"{'safept':>9}{'stall':>8}{'user/thr':>10}{'thr':>5}{'ms/MiB':>9}")

    table = {}
    for arm in ARMS:
        recs = [r for r in load(root, arm) if "copied_kib" in r]
        if not recs:
            print(f"{arm:<6}{'no records':>18}")
            continue
        copied = mean([r["copied_kib"] for r in recs])
        pause = pct([r["pause_ms"] for r in recs], 0.50)
        pause99 = pct([r["pause_ms"] for r in recs], 0.99)
        safept = pct([r.get("safepoint_ms", float("nan")) for r in recs], 0.50)
        stall = mean([r["stall_ms"] for r in recs])
        threads = recs[0]["threads"]
        user = mean([r["user_ms"] for r in recs]) / threads
        table[arm] = {"copied": copied, "pause": pause, "n": len(recs)}
        print(f"{arm:<6}{len(recs):>6}{copied:>12.1f}{pause:>11.2f}{pause99:>11.2f}"
              f"{safept:>9.2f}{stall:>8.2f}{user:>10.2f}{threads:>5}"
              f"{pause / (copied / 1024.0):>9.2f}")

    # Fit pause = fixed + slope * copied across the three nursery sizes, using
    # the two controls averaged as the mid point.
    print()
    print("=" * 108)
    print("THE FIT -- pause = fixed + slope x copied, over the nursery ladder")
    print("=" * 108)
    if all(a in table for a in ("S", "C1", "C2", "L")):
        mid_copied = (table["C1"]["copied"] + table["C2"]["copied"]) / 2
        mid_pause = (table["C1"]["pause"] + table["C2"]["pause"]) / 2
        points = [("256m", table["S"]["copied"], table["S"]["pause"]),
                  ("512m", mid_copied, mid_pause),
                  ("1g", table["L"]["copied"], table["L"]["pause"])]

        # Least squares over the three points.
        n = len(points)
        sx = sum(p[1] for p in points)
        sy = sum(p[2] for p in points)
        sxx = sum(p[1] * p[1] for p in points)
        sxy = sum(p[1] * p[2] for p in points)
        slope = (n * sxy - sx * sy) / (n * sxx - sx * sx)
        fixed = (sy - slope * sx) / n

        print(f"  fixed term  {fixed:8.2f} ms   -- paid once per pause, whatever is copied")
        print(f"  slope       {slope * 1024:8.2f} ms per MiB copied")
        print()
        print(f"  {'nursery':<9}{'copied KiB':>12}{'actual ms':>11}{'predicted':>11}{'residual':>11}")
        for name, cop, obs in points:
            pred = fixed + slope * cop
            print(f"  {name:<9}{cop:>12.1f}{obs:>11.2f}{pred:>11.2f}{obs - pred:>+11.2f}")
        print()
        share = fixed / mid_pause * 100
        print(f"  At the shipped 512m nursery the fixed term is {share:.0f}% of the pause.")
    print()


if __name__ == "__main__":
    main()
