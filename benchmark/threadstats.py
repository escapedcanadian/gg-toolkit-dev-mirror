#!/usr/bin/env python3
"""
Aggregate jcmd Thread.print samples into a thread-state picture.

The question: at the ceiling the cores are idle ~77% of the time. Are the node's worker threads
PARKED (no work has arrived) or BLOCKED/contended (work arrived and they are queueing behind each
other)? Those two have opposite remedies, and no hardware counter can tell them apart.
"""
import re, sys, os, collections

# ⚠️ Captures are namespaced per campaign. They used to land in one flat cache keyed only by arm
# and rung, so re-running T2x8/c48 overwrote the previous campaign's dumps -- which is how the
# JDK-17 thread dumps were lost on 2026-12-08. run-topology.sh now exports LAB_CAPTURE_DIR as
# <cache>/hdr/<campaign-tag>; honour it, and fall back to the old flat path for captures taken
# before the change. Pass a directory explicitly to read a specific campaign.
D = os.path.expanduser(
    os.environ.get("LAB_CAPTURE_DIR") or "~/.cache/gridgain-bench/hdr")

THREAD_RE = re.compile(r'^"(?P<name>.*?)"\s')
STATE_RE  = re.compile(r'^\s*java\.lang\.Thread\.State:\s*(\w+)')
FRAME_RE  = re.compile(r'^\s+at\s+(\S+)')
PARK_RE   = re.compile(r'^\s+-\s+(parking to wait for|waiting to lock|locked)\s+<[^>]+>\s*\((a .*)\)')

APP = re.compile(r'^(org\.apache\.ignite|org\.gridgain|com\.gridgain)')


def norm(name):
    """Collapse per-instance thread names into a pool name."""
    n = re.sub(r'%[^%]*%', '', name)       # %instance%
    n = re.sub(r'-#\d+', '', n)            # -#42
    n = re.sub(r'[-_]?\d+$', '', n)        # trailing index
    n = re.sub(r'\s+', ' ', n).strip()
    return n or name


def parse(path):
    """-> (samples, threads, probe_failures). threads = list of dicts."""
    threads, nsamples, fails = [], 0, 0
    cur = None
    for ln in open(path, errors='replace'):
        if ln.startswith('### SAMPLE'):
            nsamples += 1; continue
        if ln.startswith('### PROBE FAILED'):
            fails += 1; print("  !! " + ln.strip()); continue
        if ln.startswith('### PIDS'):
            continue
        m = THREAD_RE.match(ln)
        if m:
            cur = {'name': m.group('name'), 'state': None, 'frames': [], 'wait': None}
            threads.append(cur); continue
        if cur is None:
            continue
        m = STATE_RE.match(ln)
        if m:
            cur['state'] = m.group(1); continue
        m = PARK_RE.match(ln)
        if m and cur['wait'] is None and m.group(1) != 'locked':
            cur['wait'] = (m.group(1), m.group(2)); continue
        m = FRAME_RE.match(ln)
        if m:
            cur['frames'].append(m.group(1))
    return nsamples, threads, fails


def app_frame(t):
    for f in t['frames']:
        if APP.match(f):
            return f.rsplit('(', 1)[0]
    return '(no ignite frame)'


def report(label, path):
    print(f"\n{'='*78}\n{label}\n  {os.path.basename(path)}")
    if not os.path.exists(path):
        print("  MISSING"); return None
    ns, th, fails = parse(path)
    if fails:
        print(f"  ⚠️ {fails} probe failures in this capture")
    if not th:
        print("  NO THREADS PARSED -- the probe produced nothing usable"); return None
    print(f"  {ns} samples, {len(th)} thread observations, "
          f"{len(th)//max(ns,1)} threads per dump")

    st = collections.Counter(t['state'] for t in th)
    tot = sum(st.values())
    print(f"\n  {'state':22} {'obs':>9} {'share':>8}")
    for s, c in st.most_common():
        print(f"  {str(s):22} {c:>9,} {c/tot*100:>7.1f}%")

    # Which pools, and what each is doing.
    pools = collections.defaultdict(collections.Counter)
    for t in th:
        pools[norm(t['name'])][t['state']] += 1
    big = sorted(pools.items(), key=lambda kv: -sum(kv[1].values()))[:12]
    print(f"\n  {'pool':34} {'threads/dump':>12} {'RUNNABLE':>9} {'parked/waiting':>15}")
    for name, c in big:
        n = sum(c.values()); per = n / max(ns, 1)
        run = c.get('RUNNABLE', 0)
        wait = c.get('WAITING', 0) + c.get('TIMED_WAITING', 0)
        blk = c.get('BLOCKED', 0)
        tag = f"{wait/n*100:.0f}%" + (f"  BLOCKED {blk/n*100:.0f}%" if blk else "")
        print(f"  {name[:34]:34} {per:>12.1f} {run/n*100:>8.0f}% {tag:>15}")

    # Where the non-running threads are waiting, in GridGain's own code.
    waits = collections.Counter(app_frame(t) for t in th
                                if t['state'] in ('WAITING', 'TIMED_WAITING', 'BLOCKED'))
    print(f"\n  top wait sites (first GridGain frame below the park):")
    for f, c in waits.most_common(8):
        print(f"    {c/max(tot,1)*100:5.1f}%  {f}")

    blocked = [t for t in th if t['state'] == 'BLOCKED']
    print(f"\n  BLOCKED (monitor contention): {len(blocked):,} obs "
          f"= {len(blocked)/tot*100:.2f}% of observations")
    if blocked:
        for f, c in collections.Counter(app_frame(t) for t in blocked).most_common(5):
            print(f"    {c:>7,}  {f}")
    return st


if __name__ == '__main__':
    host = sys.argv[1] if len(sys.argv) > 1 else '129.40.56.124'
    if len(sys.argv) > 2:
        D = os.path.expanduser(sys.argv[2])
    # Name the directory being read. Two campaigns produce identically-named files, so a report
    # built from the wrong one is indistinguishable from the right one by its contents alone.
    print(f"captures: {D}")
    for rung, lab in (('c1', '6 operations in flight'), ('c48', '288 operations in flight')):
        report(f"{lab}   (node {host})",
               f"{D}/jstack-TOPO-T2x8-{rung}-run1-{host}.txt")
