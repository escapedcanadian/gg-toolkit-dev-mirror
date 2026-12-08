#!/usr/bin/env python3
"""
What, precisely, is each parked thread waiting FOR?

threadstats.py answers "are threads parked or contended" (parked, and BLOCKED is zero).
threaddeep.py answers "which pool, which stripe". Neither says WHICH OPERATION a parked
thread is inside, and that is the only form of the answer GridGain engineering can act on:
"threads park on futures" is a symptom, "the client-connector thread blocks synchronously in
GridDhtAtomicCache.put0 waiting on the atomic update future" names a code path.

So this walks the frames ABOVE the park and reports the awaited operation, the caller chain
that reached it, and what changes between a quiet rung and the ceiling. Everything here comes
from dumps already captured -- no lab time.

⚠️ Read the counts as thread-time, not operations. A dump is a sample of where threads ARE;
a thread parked across many samples is counted in each. That is the point -- it weights by
time spent waiting, which is what a latency budget needs -- but it is not a rate.

Usage: threadcause.py [host] [capture-dir]
"""
import re, os, sys, collections

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from threadstats import parse, norm, D, APP

HOST = sys.argv[1] if len(sys.argv) > 1 else '129.40.56.124'
if len(sys.argv) > 2:
    D = os.path.expanduser(sys.argv[2])

# Frames that are plumbing rather than an answer: the park machinery itself, and the generic
# future wait. The first frame BELOW these is the operation that chose to wait.
PLUMBING = re.compile(r'^(jdk\.internal\.misc\.Unsafe\.park'
                      r'|java\.util\.concurrent\.locks\.LockSupport\.park'
                      r'|java\.util\.concurrent\.locks\.AbstractQueuedSynchronizer'
                      r'|org\.apache\.ignite\.internal\.util\.future\.GridFutureAdapter\.(get0|get)'
                      r'|org\.apache\.ignite\.internal\.util\.future\.GridCompoundFuture\.(get0|get))')

def strip_loc(f):
    return f.rsplit('(', 1)[0]

def awaited_op(frames):
    """First non-plumbing frame: the call site that decided to block."""
    for f in frames:
        s = strip_loc(f)
        if not PLUMBING.match(s):
            return s
    return None

def entry_point(frames):
    """Deepest recognisable request-handling frame: which client request this is serving."""
    for f in reversed(frames):
        s = strip_loc(f)
        if '.platform.client.' in s or '.odbc.' in s:
            return s
    return None

print(f"captures: {D}\nnode: {HOST}")

for rung, lab in (('c1', '6 in flight'), ('c48', '288 in flight')):
    path = f"{D}/jstack-TOPO-T2x8-{rung}-run1-{HOST}.txt"
    ns, th, _ = parse(path)
    print(f"\n{'='*86}\n{lab}   ({ns} samples, {len(th)/ns:.0f} threads per dump)")

    # ---- every parked thread, by what it is waiting for -------------------------------
    ops = collections.Counter()
    for t in th:
        if t['state'] in ('WAITING', 'TIMED_WAITING') and t['frames']:
            op = awaited_op(t['frames'])
            if op and APP.match(op):
                ops[op] += 1
    tot = sum(ops.values())
    print(f"\n  parked INSIDE a GridGain call: {tot/ns:.1f} threads per dump")
    print(f"  {'per dump':>9}  {'share':>6}  awaited operation")
    for f, c in ops.most_common(10):
        print(f"  {c/ns:9.1f}  {c/max(tot,1)*100:5.1f}%  {f}")

    # ---- the synchronous-put path, in full ---------------------------------------------
    sync = collections.Counter()
    for t in th:
        if not t['frames']:
            continue
        if any('GridFutureAdapter.get0' in f for f in t['frames']):
            op = awaited_op(t['frames'])
            ep = entry_point(t['frames'])
            if op:
                sync[(norm(t['name']), op, ep)] += 1
    n = sum(sync.values())
    print(f"\n  blocked on a future: {n/ns:.1f} threads per dump")
    print(f"  {'per dump':>9}  pool -> blocking call -> client request")
    for (pool, op, ep), c in sync.most_common(6):
        print(f"  {c/ns:9.1f}  {pool}")
        print(f"  {'':9}    blocks in {op}")
        print(f"  {'':9}    serving   {ep or '(not a client request)'}")

    # ---- what the stripes do when they ARE running --------------------------------------
    run = collections.Counter()
    for t in th:
        if t['name'].startswith('sys-stripe-') and t['state'] == 'RUNNABLE' and t['frames']:
            top = [strip_loc(f) for f in t['frames'] if APP.match(strip_loc(f))]
            run[top[0] if top else '(no ignite frame)'] += 1
    rt = sum(run.values())
    print(f"\n  sys-stripe RUNNABLE: {rt/ns:.2f} of 8 threads per dump")
    for f, c in run.most_common(6):
        print(f"  {c/ns:9.2f}  {c/max(rt,1)*100:5.1f}%  {f}")
