#!/usr/bin/env python3
"""
True per-thread CPU utilisation, differenced from the cpu= counter in consecutive dumps.

WHY THIS AND NOT THREAD STATE. RUNNABLE does not mean running. An NIO selector parked in
epoll_wait reports RUNNABLE and burns no CPU; a stripe spinning in StripeConcurrentQueue.take
reports RUNNABLE and burns a core. Thread state cannot tell them apart, and on this cluster the
difference decides where the latency goes: at the ceiling 117 puts are in flight inside the
server while the stripes appear to sit on EMPTY queues.

Each jcmd Thread.print line carries `cpu=<ms> elapsed=<s>`. Differencing the same thread across
two dumps taken T apart gives its real utilisation over that interval -- the same technique that
found the serial WAL writer.

⚠️ Attribute by POOL, not by thread name: names carry a %instance% suffix and an ordinal, and
GridGain recycles connector threads, so a raw name is not a stable identity across a campaign.
Threads that appear in only one dump are skipped rather than counted as zero.

Usage: threadcpu.py [host] [capture-dir]
"""
import re, os, sys, collections

HOST = sys.argv[1] if len(sys.argv) > 1 else '129.40.56.124'
D = os.path.expanduser(
    (sys.argv[2] if len(sys.argv) > 2 else None)
    or os.environ.get("LAB_CAPTURE_DIR")
    or "~/.cache/gridgain-bench/hdr")

SAMPLE = re.compile(r'^### SAMPLE (\d+) PID (\d+) T(\d+)')
# "name" #id [tid] prio=5 os_prio=0 cpu=12345.67ms elapsed=123.45s ...
THREAD = re.compile(r'^"(?P<name>.*?)"\s.*?\scpu=(?P<cpu>[\d.]+)ms\s+elapsed=(?P<el>[\d.]+)s')

def pool(name):
    n = re.sub(r'%[^%]*%', '', name)          # strip %instance%
    n = re.sub(r'-?#\d+$', '', n)              # strip trailing #N
    n = re.sub(r'-\d+$', '', n)                # strip trailing -N
    return n

def load(path):
    """-> list of (epoch, {thread_name: cpu_ms})"""
    out, cur, ts = [], None, None
    for ln in open(path, errors='replace'):
        m = SAMPLE.match(ln)
        if m:
            if cur is not None:
                out.append((ts, cur))
            ts, cur = int(m.group(3)), {}
            continue
        if cur is None:
            continue
        m = THREAD.match(ln)
        if m:
            cur[m.group('name')] = float(m.group('cpu'))
    if cur:
        out.append((ts, cur))
    return out

print(f"captures: {D}\nnode: {HOST}")

for rung, lab in (('c1', '6 in flight'), ('c48', '288 in flight')):
    path = f"{D}/jstack-TOPO-T2x8-{rung}-run1-{HOST}.txt"
    samples = load(path)
    # ⚠️ Consecutive samples of the SAME pid only; two pids would interleave into nonsense.
    busy = collections.Counter()      # pool -> cpu-ms accumulated
    span = 0.0
    for (t0, a), (t1, b) in zip(samples, samples[1:]):
        dt = t1 - t0
        if dt <= 0:
            continue
        span += dt
        for name, c1v in a.items():
            if name in b:
                d = b[name] - c1v
                if d >= 0:
                    busy[pool(name)] += d
    if span == 0:
        print(f"\n{lab}: no usable consecutive samples")
        continue

    print(f"\n{'='*78}\n{lab}   ({len(samples)} samples spanning {span:.0f}s of wall time)")
    print(f"  {'cores busy':>11}  {'of host':>8}  pool")
    tot = 0.0
    for p, ms in busy.most_common(14):
        cores = ms / 1000.0 / span           # cpu-seconds per wall second = cores
        tot += cores
        if cores < 0.005:
            continue
        print(f"  {cores:11.2f}  {cores/64*100:7.1f}%  {p}")
    print(f"  {tot:11.2f}  {tot/64*100:7.1f}%  TOTAL (host has 64 logical / 8 physical cores)")
