#!/usr/bin/env python3
"""Read HotSpot -Xlog GC logs the way gctrend.py reads OpenJ9's, so the two can be compared.

The OpenJ9 scripts (gcdiag.py, gcdecomp.py, gctrend.py) parse verbose:gc XML and cannot read a
word of HotSpot's -Xlog text. This is their counterpart. It deliberately reports the SAME
quantities in the SAME 15-minute buckets, because the whole point of the G1 campaign is a
like-for-like comparison against the OpenJ9 arms.

The mapping between the two VMs' logs, which is the only subtle part:

    OpenJ9 <exclusive-end durationms>  ==  HotSpot safepoint "Total: N ns"
        the FULL stop-the-world window: reaching the safepoint plus the work done at it.
    OpenJ9 <gc-end durationms>         ==  HotSpot "Pause Young (...) ... N.NNNms"
        the collection proper, excluding the ramp either side.
    pause minus gc                     ==  the cost of getting every thread stopped.

What this answers that the OpenJ9 logs could not: whether the old generation is ever actually
collected. OpenJ9's gencon ran ZERO global collections across 5.5 hours here and tenure only
filled. G1 should show Mixed pauses and Concurrent Mark cycles, and post-GC heap occupancy should
come back down rather than march upward. The 'kinds' table and the 'heap after' column are the
test.
"""

import os
import re
import sys

ARMS = ["OJ9", "PAR", "G1D", "G18", "SHEN", "ZGC", "OJ92"]
NODES = ["gc-node-0.log", "gc-node-1.log", "gc-node-2.log", "gc-node-3.log"]

BUCKET_SECONDS = 900.0
SKIP_SECONDS = 300.0

# [2026-12-02T12:20:05.456+0000][16.678s][info][gc] GC(0) Pause Young (Normal) ... 12.345ms
DECOR = re.compile(r'^\[[^\]]+\]\[([\d.]+)s\]\[[^\]]+\]\[([^\]]+)\]\s+(.*)$')
PAUSE = re.compile(r'GC\((\d+)\)\s+(Pause .+?)\s+(\d+)M->(\d+)M\((\d+)M\)\s+([\d.]+)ms')
# ⚠️ Only G1 and Parallel print a heap delta on every pause line. ZGC's and Shenandoah's short
# stop-the-world phases are logged as bare "Pause Mark Start 0.123ms" / "Pause Init Mark 0.456ms"
# with no heap figures at all -- and those ARE the pauses that matter for a concurrent collector.
# Matching only the heap-delta form would report zero pauses for exactly the two collectors this
# campaign exists to evaluate.
PAUSE_BARE = re.compile(r'GC\((\d+)\)\s+(Pause [A-Za-z()\- ]+?)\s+([\d.]+)ms\s*$')
CONCUR = re.compile(r'GC\((\d+)\)\s+(Concurrent .+?)\s+([\d.]+)ms')
# ⚠️ Shenandoah appends a heap delta to SOME concurrent phases ("Concurrent cleanup 3558M->3556M
# (4096M) 0.1ms") and not others. Left in the name, one phase becomes dozens of near-identical rows
# in the kinds table -- it looks like a collector doing many different things when it is doing one.
CONCUR_HEAP = re.compile(r'\s+\d+M->\d+M\(\d+M\)$')
# ZGC reports occupancy on its own cycle-summary line rather than on a pause line:
#   GC(3) Garbage Collection (Allocation Rate) 2048M(50%)->512M(12%)
ZHEAP = re.compile(r'GC\((\d+)\)\s+Garbage Collection \([^)]*\)\s+(\d+)M\(\d+%\)->(\d+)M\(\d+%\)')
CPU = re.compile(r'GC\((\d+)\)\s+User=([\d.]+)s\s+Sys=([\d.]+)s\s+Real=([\d.]+)s')
WORKERS = re.compile(r'GC\((\d+)\)\s+Using (\d+) workers of (\d+)')
# Safepoint "G1CollectForAllocation", Time since last: N ns, Reaching safepoint: N ns, At
# safepoint: N ns, Total: N ns      -- field order has varied between releases, so each is
# matched by name rather than by position.
SAFEPOINT = re.compile(r'Safepoint "([^"]+)"')
SAFE_TOTAL = re.compile(r'Total:\s+(\d+) ns')
SAFE_REACH = re.compile(r'Reaching safepoint:\s+(\d+) ns')


def pct(values, q):
    if not values:
        return float("nan")
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(q * len(ordered)))]


def mean(values):
    return sum(values) / len(values) if values else float("nan")


def read_node(path):
    """Return (gc events, safepoint events) for one node, after the warm-up."""
    gcs = {}
    safepoints = []
    concurrents = []
    # Heap occupancy is collected separately from pauses because the three collector families
    # report it in three different places: on the pause line (G1, Parallel), on a cycle-summary
    # line (ZGC), or on only some pauses (Shenandoah). The column it feeds is the one that answers
    # whether the old generation is ever actually reclaimed, so it must work for all of them.
    heaps = []
    with open(path, "r", errors="replace") as handle:
        for line in handle:
            m = DECOR.match(line.rstrip("\n"))
            if not m:
                continue
            uptime = float(m.group(1))
            tags = m.group(2)
            msg = m.group(3)

            if tags == "safepoint":
                if SAFEPOINT.search(msg):
                    total = SAFE_TOTAL.search(msg)
                    reach = SAFE_REACH.search(msg)
                    if total:
                        safepoints.append({
                            "at": uptime,
                            "name": SAFEPOINT.search(msg).group(1),
                            "total_ms": int(total.group(1)) / 1e6,
                            "reach_ms": int(reach.group(1)) / 1e6 if reach else float("nan"),
                        })
                continue

            z = ZHEAP.search(msg)
            if z:
                heaps.append({"at": uptime, "after_mb": int(z.group(3)), "total_mb": 0})
                continue

            p = PAUSE.search(msg)
            if p:
                gid = int(p.group(1))
                rec = gcs.setdefault(gid, {"id": gid})
                heaps.append({"at": uptime, "after_mb": int(p.group(4)),
                              "total_mb": int(p.group(5))})
                rec.update({
                    "at": uptime,
                    "kind": p.group(2).strip(),
                    "before_mb": int(p.group(3)),
                    "after_mb": int(p.group(4)),
                    "total_mb": int(p.group(5)),
                    "gc_ms": float(p.group(6)),
                })
                continue

            pb = PAUSE_BARE.search(msg)
            if pb:
                # Keyed by (id, phase): a ZGC cycle has several distinct STW pauses under ONE
                # GC(n), so keying on the id alone would keep only the last of them.
                key = f"{pb.group(1)}:{pb.group(2).strip()}"
                gcs[key] = {"id": int(pb.group(1)), "at": uptime,
                            "kind": pb.group(2).strip(), "gc_ms": float(pb.group(3)),
                            "before_mb": 0, "after_mb": 0, "total_mb": 0}
                continue

            c = CONCUR.search(msg)
            if c:
                concurrents.append({"at": uptime,
                                    "kind": CONCUR_HEAP.sub("", c.group(2).strip()),
                                    "ms": float(c.group(3))})
                continue

            cp = CPU.search(msg)
            if cp:
                gcs.setdefault(int(cp.group(1)), {"id": int(cp.group(1))}).update({
                    "user_s": float(cp.group(2)),
                    "sys_s": float(cp.group(3)),
                    "real_s": float(cp.group(4)),
                })
                continue

            w = WORKERS.search(msg)
            if w:
                gcs.setdefault(int(w.group(1)), {"id": int(w.group(1))}).update({
                    "workers": int(w.group(2)), "workers_avail": int(w.group(3)),
                })

    events = [g for g in gcs.values() if "gc_ms" in g and g.get("at", 0) >= SKIP_SECONDS]
    safepoints = [s for s in safepoints if s["at"] >= SKIP_SECONDS]
    concurrents = [c for c in concurrents if c["at"] >= SKIP_SECONDS]
    heaps = [h for h in heaps if h["at"] >= SKIP_SECONDS]
    return events, safepoints, concurrents, heaps


def load(root, arm):
    ev, sp, cc, hp = [], [], [], []
    for node in NODES:
        path = os.path.join(root, arm, node)
        if not os.path.exists(path):
            continue
        with open(path, "r", errors="replace") as h:
            head = h.read(400)
        if "<?xml" in head or "<verbosegc" in head or "<gc-start" in head:
            print(f"  {arm}/{node}: OpenJ9 XML, not HotSpot -Xlog -- read it with gctrend.py")
            continue
        a, b, c, d = read_node(path)
        ev.extend(a)
        sp.extend(b)
        cc.extend(c)
        hp.extend(d)
    return ev, sp, cc, hp


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "gcvm-out"
    arms = sys.argv[2:] or ARMS

    print("=" * 118)
    print("COLLECTION KINDS -- does the old generation ever actually get collected?")
    print("OpenJ9's gencon ran ZERO old-generation collections here across 5.5 hours.")
    print("=" * 118)
    for arm in arms:
        ev, sp, cc, _ = load(root, arm)
        # ⚠️ `not ev` is NOT "this arm is missing". At -Xlog:gc=info ZGC prints only its cycle
        # summary; its stop-the-world phases are at gc+phases, which this campaign did not enable.
        # So ZGC has zero GC pause events and a full safepoint log, and skipping on `not ev` drops
        # the single most interesting arm in silence. Safepoints are the better measure anyway --
        # they are the whole STW window, which is what the application actually feels.
        if not ev and not sp:
            continue
        if not ev:
            names = {}
            for s in sp:
                names[s["name"]] = names.get(s["name"], 0) + 1
            conc = {}
            for c in cc:
                conc[c["kind"]] = conc.get(c["kind"], 0) + 1
            print(f"\n  {arm}: no GC pause lines (gc+phases not logged) -- "
                  f"{len(sp)} safepoints, read as the STW record")
            for k, v in sorted(names.items(), key=lambda kv: -kv[1])[:6]:
                print(f"      {v:>7}  [safepoint] {k}")
            for k, v in sorted(conc.items(), key=lambda kv: -kv[1]):
                print(f"      {v:>7}  [concurrent] {k}")
            continue
        kinds = {}
        for e in ev:
            kinds[e["kind"]] = kinds.get(e["kind"], 0) + 1
        conc = {}
        for c in cc:
            conc[c["kind"]] = conc.get(c["kind"], 0) + 1
        # Searched across all events, not read off ev[0]: the first event is often a bare pause
        # with no worker line attached, and only G1 logs workers at all.
        w = next((e["workers"] for e in ev if "workers" in e), "?")
        wa = next((e["workers_avail"] for e in ev if "workers_avail" in e), "?")
        print(f"\n  {arm}: {len(ev)} pauses, {len(sp)} safepoints, evacuation workers={w}/{wa}")
        for k, v in sorted(kinds.items(), key=lambda kv: -kv[1]):
            print(f"      {v:>7}  {k}")
        for k, v in sorted(conc.items(), key=lambda kv: -kv[1]):
            print(f"      {v:>7}  [concurrent] {k}")
    print()

    print("=" * 118)
    print("BY 15-MINUTE BUCKET -- the same shape gctrend.py prints for the OpenJ9 arms")
    print("'heap after' is post-collection occupancy: under OpenJ9 the equivalent only ever rose.")
    print("=" * 118)
    for arm in arms:
        ev, sp, _, hp = load(root, arm)
        # Same reason as the kinds table: an arm with safepoints but no GC pause lines (ZGC here)
        # still has everything the application feels. 'n' then counts safepoints, and the two gc
        # columns read nan, which is the honest display -- the collector did not log them.
        if not ev and not sp:
            continue
        heap_mb = max([h["total_mb"] for h in hp] or [0])
        print(f"\n  {arm}  (heap {heap_mb or '?'} MiB)")
        print(f"    {'bucket':<10}{'n':>7}{'heap after MiB':>17}{'gc p50':>9}{'gc p99':>9}"
              f"{'STW p50':>10}{'STW p99':>10}{'reach p99':>11}{'cpu/gc s':>10}")
        last = max(e["at"] for e in (ev or sp))
        bucket = 0
        while bucket * BUCKET_SECONDS < last:
            lo = bucket * BUCKET_SECONDS
            hi = lo + BUCKET_SECONDS
            inb = [e for e in ev if lo <= e["at"] < hi]
            insp = [s for s in sp if lo <= s["at"] < hi]
            inhp = [h for h in hp if lo <= h["at"] < hi]
            if inb or insp:
                print(f"    {int(lo / 60):>3}-{int(hi / 60):<6}{len(inb or insp):>7}"
                      f"{mean([h['after_mb'] for h in inhp]):>17.0f}"
                      f"{pct([e['gc_ms'] for e in inb], 0.50):>9.2f}"
                      f"{pct([e['gc_ms'] for e in inb], 0.99):>9.2f}"
                      f"{pct([s['total_ms'] for s in insp], 0.50):>10.2f}"
                      f"{pct([s['total_ms'] for s in insp], 0.99):>10.2f}"
                      f"{pct([s['reach_ms'] for s in insp], 0.99):>11.2f}"
                      f"{mean([e.get('user_s', float('nan')) for e in inb]):>10.3f}")
            bucket += 1
    print()


if __name__ == "__main__":
    main()
