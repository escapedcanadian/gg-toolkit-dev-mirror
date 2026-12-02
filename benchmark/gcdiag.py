#!/usr/bin/env python3
"""Separate pause DURATION from pause FREQUENCY, because p99.99 alone cannot tell two models apart.

THE DISAGREEMENT THIS SETTLES.

  FIXED-COST model: most of a scavenge is per-cycle work (root scanning, monitor scanning, thread
  suspension) that does not scale with how much memory is being collected. Then nursery size sets
  how OFTEN a pause happens and barely touches how LONG it is. Total stall time falls as the
  nursery grows, and the right tuning is fewer pauses of the same length.

  VOLUME-BOUND model: pause length scales with the nursery. Then total stall time is invariant and
  nursery size merely moves work between frequency and duration. The right tuning is the opposite
  -- MANY SHORT pauses, because p99.99 is set by the long ones, and more nodes with smaller
  nurseries beats fewer nodes with large ones.

⚠️ p99.99 CANNOT DISTINGUISH THEM on its own: both models can move it, in either direction,
depending on which term dominates. The discriminator is whether pause DURATION tracks nursery size.
So this script reports duration and frequency as separate columns and never collapses them.

Evidence each model predicts, at HALF the nursery (arm S) and DOUBLE it (arm L) against control:

  quantity                 fixed-cost          volume-bound
  pause p50 duration       flat                scales with nursery
  scavenges per second     scales inversely    scales inversely   (both agree)
  stall occupancy          scales inversely    flat
  bytes copied per cycle   flat                flat-ish           (both: the live set is set by
                                                                   in-flight work, not by nursery)
  remembered-set entries   flat                grows with nursery (the mechanism that would make
                                                                   volume-bound correct)

Usage: python3 -I gcdiag.py gcdiag-out [campaign.log]
"""
import os
import re
import sys
import glob
import statistics
from datetime import datetime, timedelta

# Match the TAG then pull attributes out of it: OpenJ9 emits these attributes in varying order,
# and a single pattern that fixes the order silently matches nothing -- which reads as "no pauses"
# rather than as a broken parser.
EXCL = re.compile(r'<exclusive-end\b[^>]*>')
ATTR_DUR = re.compile(r'\bdurationms="([0-9.]+)"')
ATTR_TS = re.compile(r'\btimestamp="([^"]+)"')

GCOP = re.compile(r'<gc-op\b[^>]*\btype="(\w+)"[^>]*\btimems="([0-9.]+)"')
NURSERY = re.compile(r'type="nursery" free="\d+" total="(\d+)"')
COPIED = re.compile(r'<memory-copied type="nursery" objects="(\d+)" bytes="(\d+)"')
REMSET = re.compile(r'<remembered-set count="(\d+)"')
THREADS = re.compile(r'\bactiveThreads="(\d+)"')
GCSTART_TYPE = re.compile(r'<gc-start\b[^>]*\btype="([a-z ]+)"')
STALL = re.compile(r'\bstalltimems="([0-9.]+)"')
USERT = re.compile(r'\busertimems="([0-9.]+)"')

WINDOW_LEAD, WINDOW_SPAN = 200, 720   # the measured window: last 720 s of a 900 s run


def pct(xs, p):
    if not xs:
        return float("nan")
    s = sorted(xs)
    return s[min(len(s) - 1, int(round((p / 100.0) * (len(s) - 1))))]


def parse_campaign(path):
    """Arm name -> (measured-run start as EST datetime, measured percentiles)."""
    arms = {}
    if not path or not os.path.exists(path):
        return arms
    text = open(path, errors="replace").read().splitlines()
    pending = None
    for i, line in enumerate(text):
        m = re.search(r'BENCH GCD-([A-Za-z0-9]+): 1 x 900s', line)
        if m:
            ts = text[i + 1].strip() if i + 1 < len(text) else ""
            try:
                utc = datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ")
            except ValueError:
                continue
            pending = (m.group(1), utc - timedelta(hours=5))   # GC logs are local, EST = UTC-5
        r = re.search(r'p50=\s*([0-9.]+)\s+p90=\s*([0-9.]+)\s+p99=\s*([0-9.]+)\s+'
                      r'p99\.9=\s*([0-9.]+)\s+p99\.99=\s*([0-9.]+)\s+max=\s*([0-9.]+)', line)
        if r and pending:
            ops = re.search(r'run 1:\s*(\d+) ops/s', text[i - 1]) if i else None
            arms[pending[0]] = dict(
                start=pending[1],
                ops=int(ops.group(1)) if ops else 0,
                p50=float(r.group(1)), p99=float(r.group(3)),
                p999=float(r.group(4)), p9999=float(r.group(5)), mx=float(r.group(6)),
            )
            pending = None
    return arms


def arm_stats(d, start):
    """Per-cycle figures from the four nodes' GC logs, restricted to the measured window."""
    a = start + timedelta(seconds=WINDOW_LEAD) if start else None
    b = a + timedelta(seconds=WINDOW_SPAN) if a else None

    pauses, ops_ms, copied, objs, remset, nurseries, threads, stalls, users = [], [], [], [], [], set(), set(), [], []
    types = {}
    found = 0

    for f in sorted(glob.glob(os.path.join(d, "gc-node-*.log"))):
        text = open(f, errors="replace").read()
        for t in GCSTART_TYPE.findall(text):
            types[t] = types.get(t, 0) + 1
        for m in NURSERY.findall(text):
            nurseries.add(int(m))
        for m in THREADS.findall(text):
            threads.add(int(m))

        # Walk exclusive-end tags, keeping only those inside the window, and pair each with the
        # nearest preceding gc-op / memory-copied / remembered-set figures.
        for tag in EXCL.finditer(text):
            s = tag.group(0)
            dur, ts = ATTR_DUR.search(s), ATTR_TS.search(s)
            if not (dur and ts):
                continue
            found += 1
            if a:
                try:
                    when = datetime.strptime(ts.group(1)[:23], "%Y-%m-%dT%H:%M:%S.%f")
                except ValueError:
                    continue
                if not (a <= when < b):
                    continue
            pauses.append(float(dur.group(1)))
            seg = text[max(0, tag.start() - 4000):tag.start()]
            c = COPIED.findall(seg)
            if c:
                objs.append(int(c[-1][0])); copied.append(int(c[-1][1]))
            r = REMSET.findall(seg)
            if r:
                remset.append(int(r[-1]))
            o = GCOP.findall(seg)
            if o:
                ops_ms.append(float(o[-1][1]))
            # ⚠️ stalltimems and usertimems live on <gc-end>, which sits BEFORE the <exclusive-end>
            # this loop is anchored on -- not on the exclusive-end line itself. Searching the
            # anchor line found neither and the stall column silently read NaN for every arm.
            st = STALL.search(seg)
            if st:
                stalls.append(float(st.group(1)))
            ut = USERT.search(seg)
            if ut:
                users.append(float(ut.group(1)))

    return dict(found=found, pauses=pauses, copied=copied, objs=objs, remset=remset,
                ops_ms=ops_ms, nurseries=nurseries, threads=threads, types=types,
                stalls=stalls, users=users)


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "gcdiag-out"
    campaign = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.path.dirname(root) or ".", "gcdiag.log")
    measured = parse_campaign(campaign)

    order = ["C1", "S", "L", "T16", "B", "C2"]
    present = [a for a in order if os.path.isdir(os.path.join(root, a))]
    if not present:
        print(f"no arm directories under {root}")
        return 1

    rows = {}
    for arm in present:
        st = measured.get(arm, {}).get("start")
        rows[arm] = arm_stats(os.path.join(root, arm), st)
        if rows[arm]["found"] == 0:
            print(f"PARSE FAILURE in arm {arm}: no <exclusive-end> tags with both durationms and")
            print("timestamp. This is NOT a result -- fix the parser before reading anything below.")
            return 2

    print("=" * 108)
    print("WHAT OPENJ9 ACTUALLY DID  (verify by effect -- a flag on the command line proves only that sed ran)")
    print("=" * 108)
    print(f"{'arm':<5} {'nursery MiB':>12} {'gcThreads':>10}  collection types")
    for arm in present:
        r = rows[arm]
        nur = ", ".join(str(n // 1048576) for n in sorted(r["nurseries"])) or "?"
        thr = ", ".join(str(t) for t in sorted(r["threads"])) or "?"
        ty = " ".join(f"{k}={v}" for k, v in sorted(r["types"].items()))
        print(f"{arm:<5} {nur:>12} {thr:>10}  {ty}")

    print()
    print("=" * 108)
    print("DURATION vs FREQUENCY -- the two columns that separate the models")
    print("=" * 108)
    print(f"{'arm':<5} {'n':>5} {'per sec':>8} {'--- pause ms ---':>26} {'stall':>7} {'occupancy':>10} "
          f"{'copied KiB':>11} {'remset':>8}")
    print(f"{'':<5} {'':>5} {'':>8} {'p50':>8}{'p99':>9}{'max':>9} {'ms p50':>7} {'% node':>10} "
          f"{'per cycle':>11} {'p50':>8}")
    for arm in present:
        r = rows[arm]
        p = r["pauses"]
        if not p:
            print(f"{arm:<5}  no pauses inside the measured window -- check the window derivation")
            continue
        rate = len(p) / (WINDOW_SPAN * 4)          # per second per node (4 nodes pooled)
        occ = sum(p) / 1000.0 / (WINDOW_SPAN * 4) * 100
        cop = statistics.median(r["copied"]) / 1024 if r["copied"] else float("nan")
        rem = statistics.median(r["remset"]) if r["remset"] else float("nan")
        stl = statistics.median(r["stalls"]) if r["stalls"] else float("nan")
        print(f"{arm:<5} {len(p):>5} {rate:>8.3f} {pct(p,50):>8.2f}{pct(p,99):>9.2f}{max(p):>9.2f} "
              f"{stl:>7.2f} {occ:>9.2f}% {cop:>11.1f} {rem:>8.0f}")

    print()
    print("=" * 108)
    print("WHAT THE CLIENT SAW")
    print("=" * 108)
    print(f"{'arm':<5} {'ops/s':>9} {'p50':>7} {'p99':>7} {'p99.9':>8} {'p99.99':>9} {'max':>9}")
    for arm in present:
        m = measured.get(arm)
        if not m:
            print(f"{arm:<5}  (no measured run found in the campaign log)")
            continue
        print(f"{arm:<5} {m['ops']:>9,} {m['p50']:>7.3f} {m['p99']:>7.3f} {m['p999']:>8.3f} "
              f"{m['p9999']:>9.3f} {m['mx']:>9.3f}")

    # ---------------------------------------------------------------- the verdict
    print()
    print("=" * 108)
    print("WHICH MODEL?")
    print("=" * 108)
    c = [a for a in ("C1", "C2") if a in rows and rows[a]["pauses"]]
    if not c:
        print("  no control arm parsed -- cannot judge.")
        return 0
    cdur = statistics.mean([pct(rows[a]["pauses"], 50) for a in c])
    crate = statistics.mean([len(rows[a]["pauses"]) / (WINDOW_SPAN * 4) for a in c])
    cnur = statistics.mean([min(rows[a]["nurseries"]) for a in c if rows[a]["nurseries"]]) / 1048576

    if len(c) == 2:
        d1, d2 = (pct(rows[a]["pauses"], 50) for a in c)
        spread = abs(d1 - d2) / min(d1, d2) * 100
        print(f"  control bracket: pause p50 {d1:.2f} and {d2:.2f} ms ({spread:.1f}% apart). "
              f"{'⚠️ WIDE -- treat small differences below as noise.' if spread > 15 else 'Tight.'}")

    for arm, label in (("S", "HALF the nursery"), ("L", "DOUBLE the nursery")):
        if arm not in rows or not rows[arm]["pauses"]:
            continue
        r = rows[arm]
        nur = min(r["nurseries"]) / 1048576 if r["nurseries"] else float("nan")
        dur = pct(r["pauses"], 50)
        rate = len(r["pauses"]) / (WINDOW_SPAN * 4)
        nratio, dratio, rratio = nur / cnur, dur / cdur, rate / crate
        print()
        print(f"  {arm} -- {label}: nursery x{nratio:.2f}, pause duration x{dratio:.2f}, "
              f"frequency x{rratio:.2f}")
        if r["remset"] and rows[c[0]]["remset"]:
            rr = statistics.median(r["remset"]) / statistics.median(rows[c[0]]["remset"])
            print(f"     remembered set x{rr:.2f}")

    # ⚠️ This deliberately no longer prints a FIXED-COST / VOLUME-BOUND verdict. It used to pick
    # whichever of the two the duration ratio sat nearer, arm by arm, and on the 2026-12-01
    # campaign that produced OPPOSITE verdicts from the two arms of one ladder -- which is not a
    # result, it is the sign that the dichotomy is false. It is both: the pause is a large fixed
    # term plus a real volume term (5.63 ms + 1.29 ms per MiB copied on that campaign, the fixed
    # part being 86% of the pause at a 512m nursery). Halving the nursery cannot get under the
    # fixed term, so it only multiplies the count; doubling it pays 1.55x the duration for half
    # the pauses and wins. Fit the two terms rather than choosing between them:
    print()
    print("  Pause model: run gcdecomp.py, which fits pause = fixed + slope x copied across the")
    print("  nursery ladder. A single arm's duration ratio cannot separate the two terms.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
