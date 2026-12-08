import re, glob, os, sys
# ⚠️ Captures are namespaced per campaign -- see the note in threadstats.py. Honour
# LAB_CAPTURE_DIR, fall back to the old flat path for pre-2026-12-08 captures, and accept a
# directory as argv[1] to read one specific campaign.
D=os.path.expanduser(
    (sys.argv[1] if len(sys.argv) > 1 else None)
    or os.environ.get("LAB_CAPTURE_DIR")
    or "~/.cache/gridgain-bench/hdr")
print(f"captures: {D}")
def parse(path):
    groups={}; cur=None
    for ln in open(path):
        if ln.startswith("### GROUP"): cur={}; groups[ln.split()[-1]]=cur; continue
        m=re.match(r'\s+([\d,]+)\s+([a-z_0-9\-]+)', ln)
        if m and cur is not None: cur[m.group(2)]=int(m.group(1).replace(',',''))
    flat={}
    for g,ev in groups.items():
        cyc=ev.get('cycles')
        for k,v in ev.items():
            if k=='cycles': continue
            flat[k]=(v, v/cyc*100 if cyc else None)
    return flat

EV=[('instructions','IPC (insn/cycle)'),
    ('pm_exec_stall','execution stall (total)'),
    ('pm_cmpl_stall','completion stall (total)'),
    ('pm_cmpl_stall_hwsync','  hwsync  heavyweight barrier'),
    ('pm_cmpl_stall_stcx','  stcx    store-conditional / CAS'),
    ('pm_cmpl_stall_lwsync','  lwsync  lightweight barrier'),
    ('pm_exec_stall_dmiss_l2l3','  dmiss   served by L2/L3'),
    ('pm_exec_stall_dmiss_l3miss','  dmiss   missed L3'),
    ('pm_exec_stall_dmiss_lmem','  dmiss   from local memory')]

for host in ['129.40.56.124','129.40.56.120']:
    a=parse(f"{D}/perf-TOPO-T2x8-c1-run1-{host}.txt")
    b=parse(f"{D}/perf-TOPO-T2x8-c48-run1-{host}.txt")
    print(f"\n===== node {host} =====")
    print(f"{'counter':42} {'c1 (6 in flight)':>18} {'c48 (288 in flight)':>20}")
    for k,lab in EV:
        if k=='instructions':
            print(f"{lab:42} {a[k][1]/100:>18.3f} {b[k][1]/100:>20.3f}"); continue
        print(f"{lab:42} {a[k][1]:>17.2f}% {b[k][1]:>19.2f}%")
    sa=sum(a[k][1] for k in ['pm_cmpl_stall_hwsync','pm_cmpl_stall_stcx','pm_cmpl_stall_lwsync'])
    sb=sum(b[k][1] for k in ['pm_cmpl_stall_hwsync','pm_cmpl_stall_stcx','pm_cmpl_stall_lwsync'])
    ma=sum(a[k][1] for k in ['pm_exec_stall_dmiss_l2l3','pm_exec_stall_dmiss_l3miss'])
    mb=sum(b[k][1] for k in ['pm_exec_stall_dmiss_l2l3','pm_exec_stall_dmiss_l3miss'])
    print(f"{'SYNCHRONISATION subtotal':42} {sa:>17.2f}% {sb:>19.2f}%")
    print(f"{'MEMORY subtotal (L2/L3 + L3-miss)':42} {ma:>17.2f}% {mb:>19.2f}%")
    print(f"{'ratio sync : memory':42} {sa/ma:>17.1f}x {sb/mb:>19.1f}x")
