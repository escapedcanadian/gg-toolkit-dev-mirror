#!/usr/bin/env python3
"""Long-run GC trend: does tenure fill, and does the pause distribution drift with uptime?

The gcdiag/gcdecomp pair answered 'what does one pause cost'. This answers the
question those could not, because every arm there ran 24 minutes: over ~100
minutes of accumulated uptime, (a) does a global collection ever happen, (b)
does tenure occupancy actually march toward exhaustion, and (c) does the pause
distribution itself drift run-over-run the way the measured p99.99 does.

Buckets every pause into the 15-minute run it fell in, so the GC-side view lines
up one-to-one with bench.sh's per-run percentiles.
"""

import os
import re
import sys
from datetime import datetime

ARMS = ["CL", "LL", "HL", "CL2"]
NODES = ["gc-node-0.log", "gc-node-1.log", "gc-node-2.log", "gc-node-3.log"]

# The arm's five measured runs start after a 300 s warm-up bench plus its own
# teardown; bucket on elapsed time and let the caller read the trend, rather
# than trying to align exactly to bench.sh's run boundaries.
BUCKET_SECONDS = 900.0
SKIP_SECONDS = 300.0

EXCL_END = re.compile(r'<exclusive-end id="(\d+)" timestamp="([^"]+)" durationms="([\d.]+)"')
GC_END = re.compile(
    r'<gc-end id="(\d+)" type="([^"]+)"[^>]*?durationms="([\d.]+)"'
    r' usertimems="([\d.]+)" systemtimems="([\d.]+)" stalltimems="([\d.]+)"'
    r'[^>]*?activeThreads="(\d+)"'
)
TENURE = re.compile(r'<mem type="tenure" free="(\d+)" total="(\d+)"')
NURSERY = re.compile(r'<mem type="nursery" free="(\d+)" total="(\d+)"')
ALLOCATE = re.compile(r'<mem type="allocate" free="(\d+)" total="(\d+)"')
COPIED = re.compile(r'<memory-copied type="nursery" objects="(\d+)" bytes="(\d+)"')
RSET = re.compile(r'<remembered-set count="(\d+)"')
TS = re.compile(r'timestamp="([0-9T:.\-]+)"')

MIB = 1024.0 * 1024.0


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
    with open(path, "r", errors="replace") as handle:
        text = handle.read()
    first = TS.search(text)
    if not first:
        return [], {}
    start = parse_ts(first.group(1))

    records = []
    globals_seen = []
    pending = {}
    for line in text.splitlines():
        if "<gc-end" in line:
            m = GC_END.search(line)
            if m:
                # ⚠️ update, never replace: <memory-copied> is emitted by <gc-op>, which comes
                # BEFORE <gc-end>. A fresh dict here silently drops copied_kib from every record
                # and the whole table reads "no records".
                pending.update({
                    "type": m.group(2),
                    "gc_ms": float(m.group(3)),
                    "user_ms": float(m.group(4)),
                    "stall_ms": float(m.group(6)),
                    "threads": int(m.group(7)),
                })
                if m.group(2) != "scavenge":
                    when = (parse_ts(TS.search(line).group(1)) - start).total_seconds()
                    globals_seen.append((m.group(2), when, float(m.group(3))))
        elif "<memory-copied" in line:
            m = COPIED.search(line)
            if m:
                pending["copied_kib"] = int(m.group(2)) / 1024.0
        elif '<mem type="tenure"' in line:
            m = TENURE.search(line)
            if m:
                pending["tenure_free"] = int(m.group(1))
                pending["tenure_total"] = int(m.group(2))
        elif '<mem type="nursery"' in line:
            m = NURSERY.search(line)
            if m:
                pending["nursery_total"] = int(m.group(2))
        elif '<mem type="allocate"' in line:
            m = ALLOCATE.search(line)
            if m:
                pending["allocate_total"] = int(m.group(2))
        elif "<remembered-set" in line:
            m = RSET.search(line)
            if m:
                pending["rset"] = int(m.group(1))
        elif "<exclusive-end" in line:
            m = EXCL_END.search(line)
            if m and "gc_ms" in pending:
                when = (parse_ts(m.group(2)) - start).total_seconds()
                rec = dict(pending)
                rec["pause_ms"] = float(m.group(3))
                rec["at"] = when
                records.append(rec)
                pending = {}
    return records, globals_seen


def load(root, arm):
    recs, globs = [], []
    for node in NODES:
        path = os.path.join(root, arm, node)
        if os.path.exists(path):
            r, g = read_node(path)
            recs.extend(r)
            globs.extend((node, t, w, d) for (t, w, d) in g)
    return recs, globs


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "gclong-out"
    # Arms from the command line, same convention as gcvmparse.py. Without this the module-level
    # ARMS pins this tool to the long-run campaign, and pointing it at any other output directory
    # prints "no records" for every arm -- which reads as a parse failure rather than a wrong name.
    global ARMS
    if len(sys.argv) > 2:
        ARMS = sys.argv[2:]

    print("=" * 112)
    print("GLOBAL COLLECTIONS -- prediction 1: one appears inside LL (~60 min) and probably CL (~84 min)")
    print("=" * 112)
    any_global = False
    for arm in ARMS:
        _, globs = load(root, arm)
        if globs:
            any_global = True
            print(f"  {arm}: {len(globs)} non-scavenge collection(s)")
            for node, kind, when, dur in globs[:10]:
                print(f"      {node}  {kind}  at {when / 60:.1f} min  {dur:.1f} ms")
        else:
            print(f"  {arm}: NONE")
    if not any_global:
        print()
        print("  => Prediction 1 is REFUTED. Not one global collection in ~5.5 hours of")
        print("     accumulated node uptime across four arms, including LL at 1 GiB of tenure.")
    print()

    print("=" * 112)
    print("HEAP LAYOUT -- what -Xmn actually bought (OpenJ9 splits the nursery allocate/survivor)")
    print("=" * 112)
    print(f"{'arm':<6}{'nursery MiB':>13}{'allocate MiB':>14}{'tenure MiB':>12}{'scavenges':>11}"
          f"{'copied KiB':>12}")
    for arm in ARMS:
        recs, _ = load(root, arm)
        recs = [r for r in recs if r["at"] >= SKIP_SECONDS and "copied_kib" in r]
        if not recs:
            print(f"{arm:<6}  no records")
            continue
        print(f"{arm:<6}{recs[0].get('nursery_total', 0) / MIB:>13.0f}"
              f"{recs[0].get('allocate_total', 0) / MIB:>14.0f}"
              f"{recs[0].get('tenure_total', 0) / MIB:>12.0f}"
              f"{len(recs):>11}"
              f"{mean([r['copied_kib'] for r in recs]):>12.1f}")
    print()

    print("=" * 112)
    print("TENURE OCCUPANCY AND PAUSE DRIFT BY 15-MINUTE BUCKET -- prediction 2: the tail")
    print("degrades run-over-run WITHIN an arm, worst in LL, flat in HL")
    print("=" * 112)
    for arm in ARMS:
        recs, _ = load(root, arm)
        recs = [r for r in recs if "tenure_free" in r and "copied_kib" in r]
        if not recs:
            continue
        total = recs[0]["tenure_total"]
        print(f"\n  {arm}  (tenure {total / MIB:.0f} MiB)")
        # The pause (exclusive-end) is the GC itself (gc-end durationms) plus whatever else the
        # VM does inside the exclusive window -- principally getting every thread to a safepoint.
        # Splitting them says whether a climbing pause is the collector doing more work or the
        # application taking longer to stop, which have completely different levers.
        print(f"    {'bucket':<10}{'n':>7}{'tenure used MiB':>18}{'rset':>10}{'copied KiB':>12}"
              f"{'gc p50':>9}{'nonGC p50':>11}{'nonGC p99':>11}"
              f"{'pause p50':>11}{'pause p99':>11}{'user/thr':>10}{'stall':>8}")
        last = max(r["at"] for r in recs)
        bucket = 0
        while bucket * BUCKET_SECONDS < last:
            lo = bucket * BUCKET_SECONDS
            hi = lo + BUCKET_SECONDS
            inb = [r for r in recs if lo <= r["at"] < hi]
            if inb:
                used = mean([(r["tenure_total"] - r["tenure_free"]) / MIB for r in inb])
                nongc = [r["pause_ms"] - r["gc_ms"] for r in inb]
                print(f"    {int(lo / 60):>3}-{int(hi / 60):<6}{len(inb):>7}{used:>18.1f}"
                      f"{mean([r.get('rset', 0) for r in inb]):>10.0f}"
                      f"{mean([r['copied_kib'] for r in inb]):>12.1f}"
                      f"{pct([r['gc_ms'] for r in inb], 0.50):>9.2f}"
                      f"{pct(nongc, 0.50):>11.2f}"
                      f"{pct(nongc, 0.99):>11.2f}"
                      f"{pct([r['pause_ms'] for r in inb], 0.50):>11.2f}"
                      f"{pct([r['pause_ms'] for r in inb], 0.99):>11.2f}"
                      f"{mean([r['user_ms'] / r['threads'] for r in inb]):>10.2f}"
                      f"{mean([r['stall_ms'] for r in inb]):>8.2f}")
            bucket += 1
    print()


if __name__ == "__main__":
    main()
