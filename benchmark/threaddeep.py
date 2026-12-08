import re, os, collections, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from threadstats import parse, norm, D, APP

# D honours LAB_CAPTURE_DIR, which run-topology.sh namespaces per campaign. Name it: two
# campaigns write identically-named dumps, so the wrong one reads as a valid report.
print(f"captures: {D}")

for rung,lab in (('c1','6 in flight'),('c48','288 in flight')):
    ns,th,_ = parse(f"{D}/jstack-TOPO-T2x8-{rung}-run1-129.40.56.124.txt")
    print(f"\n{'='*76}\n{lab}  ({ns} samples)")

    # --- is the striped pool evenly loaded, or are some stripes hot?
    st = collections.defaultdict(collections.Counter)
    for t in th:
        if t['name'].startswith('sys-stripe-'):
            idx = t['name'].split('-')[2]
            st[idx][t['state']] += 1
    print("  sys-stripe RUNNABLE rate per stripe:")
    line = "   "
    for k in sorted(st, key=lambda x:int(x)):
        c = st[k]; n = sum(c.values())
        line += f" s{k}:{c.get('RUNNABLE',0)/n*100:.0f}%"
    print(line)

    # --- what are RUNNABLE stripe threads actually executing?
    runf = collections.Counter()
    for t in th:
        if t['name'].startswith('sys-stripe-') and t['state']=='RUNNABLE':
            for f in t['frames']:
                if APP.match(f): runf[f.rsplit('(',1)[0]] += 1; break
            else: runf['(no ignite frame: '+ (t['frames'][0].rsplit('(',1)[0] if t['frames'] else 'empty') +')'] += 1
    tot = sum(runf.values())
    print(f"  RUNNABLE sys-stripe observations: {tot}  (={tot/ns:.1f} of 8 threads busy per dump)")
    for f,c in runf.most_common(6): print(f"    {c/max(tot,1)*100:5.1f}%  {f}")

    # --- client-connector: what are they waiting on, exactly?
    cc = collections.Counter(); ccstate = collections.Counter()
    for t in th:
        if t['name'].startswith('client-connector'):
            ccstate[t['state']] += 1
            if t['wait']: cc[t['wait'][1]] += 1
    n=sum(ccstate.values())
    print(f"  client-connector: {n/ns:.0f} threads/dump, states {dict(ccstate)}")
    for f,c in cc.most_common(4): print(f"    parked on {f}: {c} ({c/max(n,1)*100:.1f}%)")

    # --- who is sitting in GridFutureAdapter.get0?
    fut = collections.Counter()
    for t in th:
        if any('GridFutureAdapter.get0' in f for f in t['frames']):
            fut[norm(t['name'])] += 1
    print(f"  threads inside GridFutureAdapter.get0: {sum(fut.values())/ns:.1f} per dump")
    for f,c in fut.most_common(4): print(f"    {f}: {c/ns:.1f}/dump")
