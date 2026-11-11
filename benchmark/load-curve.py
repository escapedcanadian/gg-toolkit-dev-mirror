#!/usr/bin/env python3
"""Turn a sweep log into a load/latency curve anyone can read.

The sweep's own points are named `c2`, `c4`, ... after the `concurrency` set in the generator
scenario. That number is per generator PROCESS, so the load it produces depends on how many
processes a run happened to use — which makes it meaningless outside this harness and misleading
inside it. Nobody sizing a cluster cares how we drove the load.

This reports what they do care about:

  * **achieved throughput**, in ops/s — client operations, which is what an application sees
  * **utilisation**, as a percentage of the peak this topology reached
  * **latency at each level**, p50 through p99.9
  * **the cost of the last step**: how many ops/s the extra load bought, and how much p99 it cost

The last column is the one that finds the knee. While a cluster has headroom, more load buys
throughput and barely moves the tail. Past the knee it buys little or nothing and the tail climbs
— and the exact crossover is the number a latency ceiling has to be set against.

⚠️ Reports the MEDIAN run of each point, matching how the sweep reports throughput. The spread
across runs is carried through so a reader can see when a point is noisy enough to distrust.

Usage:  load-curve.py <sweep.log> [label]
"""
import re
import sys


def parse(path):
    """Each point's median throughput, its spread, and the percentiles of its median run."""
    points, current = [], None
    runs, pcts = [], []

    for line in open(path):
        m = re.search(r'^### \S*?-(c\d+(?:-REPEAT)?|WARMUP-DISCARDED)\s', line)
        if m:
            current = m.group(1)
            runs, pcts = [], []
            continue
        if current is None:
            continue

        m = re.search(r'^\s+run \d+:\s+(\d+) ops/s \| flight\s+(\d+).*?\| srv ([\d./]+)', line)
        if m:
            runs.append((int(m.group(1)), int(m.group(2)), m.group(3)))
            continue

        m = re.search(r'p50=\s*([\d.]+)\s+p90=\s*([\d.]+)\s+p99=\s*([\d.]+)\s+p99\.9=\s*([\d.]+)', line)
        if m:
            pcts.append(tuple(float(x) for x in m.groups()))
            continue

        m = re.search(r'=> MEDIAN ([\d,]+) ops/s\s+from (\d+) valid run\(s\), spread (\d+)%', line)
        if m and current not in ("WARMUP-DISCARDED",):
            median = int(m.group(1).replace(",", ""))
            spread = int(m.group(3))
            # The median run's percentiles, so throughput and latency describe the same run.
            mid = sorted(pcts)[len(pcts) // 2] if pcts else None
            flight = sorted(r[1] for r in runs)[len(runs) // 2] if runs else 0
            srv = runs[len(runs) // 2][2] if runs else ""
            points.append(dict(name=current, ops=median, spread=spread,
                               flight=flight, srv=srv, pct=mid))
            current = None
    return points


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    points = [p for p in parse(sys.argv[1]) if not p["name"].endswith("-REPEAT")]
    if not points:
        sys.exit("no completed points found in that log")
    label = sys.argv[2] if len(sys.argv) > 2 else ""

    peak = max(p["ops"] for p in points)
    print(f"\n{label}  — peak {peak:,} ops/s\n")
    print(f"{'load':>6}  {'throughput':>13}  {'util':>5}  {'spread':>6}  "
          f"{'p50':>6}  {'p90':>6}  {'p99':>7}  {'p99.9':>7}")
    print("-" * 80)

    prev = None
    for p in points:
        pc = p["pct"] or (0, 0, 0, 0)
        util = 100.0 * p["ops"] / peak
        if prev is None:
            cost = "(baseline)"
        else:
            d_ops = p["ops"] - prev["ops"]
            d_p99 = pc[2] - (prev["pct"] or (0, 0, 0, 0))[2]
            if d_p99 <= 0:
                cost = f"+{d_ops:,} ops/s, tail no worse"
            elif d_ops <= 0:
                cost = f"NO gain, +{d_p99:.1f} ms p99"
            else:
                cost = f"+{d_ops:,} ops/s for +{d_p99:.1f} ms p99"
        print(f"{p['flight']:>6}  {p['ops']:>13,}  {util:>4.0f}%  {p['spread']:>5}%  "
              f"{pc[0]:>6.3f}  {pc[1]:>6.3f}  {pc[2]:>7.3f}  {pc[3]:>7.2f}")
        print(f"{'':>6}  {'':>13}  {'':>5}  {'':>6}  {cost}")
        prev = p

    # Where the trade begins. Each step has an efficiency — ops/s bought per millisecond of p99
    # paid. While a cluster has headroom that number is huge; the knee is where it collapses, and
    # the collapse is far sharper than the latency column alone suggests.
    steps = []
    for a, b in zip(points, points[1:]):
        d_ops = b["ops"] - a["ops"]
        d_p99 = (b["pct"] or (0,) * 4)[2] - (a["pct"] or (0,) * 4)[2]
        eff = (d_ops / d_p99) if d_p99 > 0 else None     # None = tail did not worsen
        steps.append((a, b, d_ops, d_p99, eff))

    print("  cost per millisecond of p99 bought:")
    for a, b, d_ops, d_p99, eff in steps:
        rate = "tail no worse" if eff is None else f"{eff:>10,.0f} ops/s per ms"
        print(f"    {a['flight']:>3} → {b['flight']:<3} in flight   {rate}")

    priced = [x for x in steps if x[4] is not None]
    if len(priced) >= 2:
        first = priced[0]
        knee = min(priced[1:], key=lambda x: x[4]) if len(priced) > 1 else None
        # The first step whose efficiency falls by more than 5x against the step before it.
        onset = None
        for prev, cur in zip(priced, priced[1:]):
            if prev[4] > 0 and cur[4] < prev[4] / 5:
                onset = cur
                break
        print()
        if onset:
            a, b, d_ops, d_p99, _ = onset
            ua = 100.0 * a["ops"] / peak
            ub = 100.0 * b["ops"] / peak
            print(f"  THE TRADE STARTS between {a['flight']} and {b['flight']} operations in flight")
            print(f"    — that is {ua:.0f}% to {ub:.0f}% of peak throughput.")
            print(f"    Below it, latency is effectively free: p99 stays at "
                  f"{(first[0]['pct'] or (0,)*4)[2]:.2f}–{(a['pct'] or (0,)*4)[2]:.2f} ms.")
            print(f"    Across it, p99 goes {(a['pct'] or (0,)*4)[2]:.2f} → "
                  f"{(b['pct'] or (0,)*4)[2]:.2f} ms for {d_ops:,} more ops/s.")
        last = steps[-1]
        if last[2] <= 0 or (last[4] is not None and last[4] < 100):
            print(f"\n  IT STOPS PAYING at {last[1]['flight']} in flight: "
                  f"{last[2]:+,} ops/s for {last[3]:+.1f} ms of p99 — pure queueing.")
        print()


main()
