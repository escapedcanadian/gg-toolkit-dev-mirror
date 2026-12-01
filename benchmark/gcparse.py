#!/usr/bin/env python3
"""Screen OpenJ9 verbose GC logs and GG8 checkpoint lines against the far tail.

The question: do JVM pauses or checkpoint mark phases produce the 40-75 ms events that sit in
p99.99 and that no WAL lever has ever moved?

WHAT TO MEASURE, AND WHY NOT gc-end/durationms.  A collection's duration is not the time the
application is stopped. OpenJ9's gencon runs concurrent phases that overlap the application, so
gc-end durationms OVERSTATES the stall. The number that blocks threads is the exclusive access
window -- <exclusive-start> to <exclusive-end durationms="..."> -- which covers the VM acquiring
exclusive access, doing the stop-the-world work, and releasing it. Report that as the pause, and
keep gc-end alongside only to show which collection type caused it.

Usage: python3 -I gcparse.py <gcscreen-out-dir>
"""
import re
import sys
import glob
import os
from datetime import datetime

EXCL = re.compile(r'<exclusive-end\b[^>]*\bdurationms="([0-9.]+)"[^>]*\btimestamp="([^"]+)"')
EXCL2 = re.compile(r'<exclusive-end\b[^>]*\btimestamp="([^"]+)"[^>]*\bdurationms="([0-9.]+)"')
GCEND = re.compile(r'<gc-end\b[^>]*\btype="([^"]+)"[^>]*\bdurationms="([0-9.]+)"')
GCSTART = re.compile(r'<gc-start\b[^>]*\btype="([^"]+)"')
CP = re.compile(r'markDuration=(\d+)ms,.*?total=(\d+)ms')

# The thresholds that matter: p99.9 lives at ~22-26 ms on the control and p99.99 at ~47-58 ms.
# A mechanism that explains the far tail must produce events at the TOP band, not merely some.
BANDS = [5, 10, 20, 40, 50, 75, 100]


def pct(xs, p):
    if not xs:
        return float("nan")
    s = sorted(xs)
    i = min(len(s) - 1, int(round((p / 100.0) * (len(s) - 1))))
    return s[i]


def parse_ts(t):
    # OpenJ9: 2026-11-30T16:30:00.123 (may carry a trailing zone)
    t = t.strip()
    for fmt in ("%Y-%m-%dT%H:%M:%S.%f", "%Y-%m-%dT%H:%M:%S"):
        try:
            return datetime.strptime(t[:26], fmt)
        except ValueError:
            pass
    return None


def screen_gc(path):
    text = open(path, "r", errors="replace").read()
    pauses = []
    for m in EXCL.finditer(text):
        ts = parse_ts(m.group(2))
        pauses.append((float(m.group(1)), ts))
    if not pauses:
        for m in EXCL2.finditer(text):
            ts = parse_ts(m.group(1))
            pauses.append((float(m.group(2)), ts))

    types = {}
    for m in GCEND.finditer(text):
        types.setdefault(m.group(1), []).append(float(m.group(2)))
    if not types:
        for m in GCSTART.finditer(text):
            types.setdefault(m.group(1), [])

    return pauses, types


def main():
    d = sys.argv[1] if len(sys.argv) > 1 else "gcscreen-out"
    gclogs = sorted(glob.glob(os.path.join(d, "gc-node-*.log")))
    cplogs = sorted(glob.glob(os.path.join(d, "cp-node-*.txt")))

    if not gclogs:
        print(f"no gc-node-*.log in {d}")
        return 1

    print("=" * 78)
    print("JVM STOP-THE-WORLD PAUSES  (exclusive access window -- what actually blocks threads)")
    print("=" * 78)

    all_pauses = []
    span_s = {}
    for f in gclogs:
        node = os.path.basename(f).replace("gc-node-", "node-").replace(".log", "")
        pauses, types = screen_gc(f)
        if not pauses:
            print(f"\n{node}: NO exclusive-access events parsed "
                  f"({os.path.getsize(f)} bytes) -- check the log is verbose GC XML")
            continue
        ds = [p for p, _ in pauses]
        all_pauses += ds
        stamps = [t for _, t in pauses if t]
        if len(stamps) >= 2:
            span = (max(stamps) - min(stamps)).total_seconds()
            span_s[node] = span
        else:
            span = 0.0

        print(f"\n{node}:  {len(ds)} pauses over {span:,.0f}s"
              f"   total STW {sum(ds):,.0f} ms ({100*sum(ds)/(span*1000) if span else 0:.3f}% of wall)")
        print(f"   mean {sum(ds)/len(ds):7.2f}   p50 {pct(ds,50):7.2f}   p90 {pct(ds,90):7.2f}"
              f"   p99 {pct(ds,99):7.2f}   MAX {max(ds):7.2f} ms")
        over = "   ".join(f">{b}ms: {sum(1 for x in ds if x > b)}" for b in BANDS)
        print(f"   {over}")
        for t, vals in sorted(types.items()):
            if vals:
                print(f"     gc type {t:<22} n={len(vals):<5} max duration {max(vals):7.2f} ms")

    if all_pauses:
        print("\n" + "-" * 78)
        print(f"ALL NODES: {len(all_pauses)} pauses, MAX {max(all_pauses):.2f} ms, "
              f"p99 {pct(all_pauses,99):.2f} ms")
        print("-" * 78)
        mx = max(all_pauses)
        n40 = sum(1 for x in all_pauses if x > 40)
        print("\nVERDICT ON GC:")
        if mx < 10:
            print(f"  RULED OUT. The longest stop-the-world pause anywhere was {mx:.2f} ms, against a")
            print(f"  far tail of 47-58 ms. GC cannot produce those events. An entire family of")
            print(f"  candidates (heap size, -Xgcthreads, GC policy) is eliminated.")
        elif n40 == 0:
            print(f"  RULED OUT at the top band. Max pause {mx:.2f} ms but NOTHING over 40 ms, and the")
            print(f"  events in question are 47-58 ms. GC may contribute to p99.9; it does not")
            print(f"  explain p99.99.")
        else:
            print(f"  CANDIDATE CONFIRMED. {n40} pauses over 40 ms, max {mx:.2f} ms -- the right order")
            print(f"  of magnitude for the 47-58 ms far tail. -Xgcthreads1 is the first thing to raise:")
            print(f"  unlike every WAL lever found so far, it costs nothing in durability.")

    print("\n" + "=" * 78)
    print("CHECKPOINT MARK PHASE  (holds a write lock on page memory)")
    print("=" * 78)
    allmark = []
    for f in cplogs:
        node = os.path.basename(f).replace("cp-node-", "node-").replace(".txt", "")
        marks, totals = [], []
        for line in open(f, errors="replace"):
            m = CP.search(line)
            if m:
                marks.append(int(m.group(1)))
                totals.append(int(m.group(2)))
        if not marks:
            print(f"\n{node}: no checkpoints parsed")
            continue
        allmark += marks
        print(f"\n{node}: {len(marks)} checkpoints   markDuration min {min(marks)} / "
              f"median {pct(marks,50)} / MAX {max(marks)} ms   (total {min(totals)}-{max(totals)} ms)")

    if allmark:
        print("\nVERDICT ON CHECKPOINT:")
        print(f"  Mark phase runs {min(allmark)}-{max(allmark)} ms. The far tail is 47-58 ms.")
        if max(allmark) < 40:
            print("  Too short to produce the events on its own.")
        else:
            print("  Long enough that an operation landing inside the mark window would see this tail.")
            print("  ⚠️ Correlate by TIME before believing it: a checkpoint every 180 s gives 4 per")
            print("  720 s window, which is far too few events to fill 0.01% of the operations.")
            print("  Count the ops a mark phase could block and compare with the p99.99 population.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
