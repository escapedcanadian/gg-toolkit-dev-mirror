#!/bin/bash
# ---------------------------------------------------------------------------------------------
# Is a periodic tail spike the CHECKPOINT'S I/O, or the GC the checkpoint PROVOKES?
#
#   ./cp-gc-correlate.sh <host> <node-N> <ignite-log-glob> <harvested-gc.log> [pause-ms]
#   ./cp-gc-correlate.sh 129.40.56.124 node-0 'ignite-cf31120a.*.log' \
#                        partune-out/SOAK-PHEAP8/gc-node-0.log
#
# WHY THIS EXISTS. The 13.4 h Parallel soak showed ~300 operations over 10 ms every 3 minutes --
# the checkpoint interval -- and the cycle appeared to STOP after the last full GC and never
# return for 4.5 h. Run on that soak, this script showed the attribution was backwards:
#
#   - 100% of the >10 ms young pauses after the full GC fell within 30 s of a checkpoint start
#     (89% before it), and NONE beyond 60 s. The spike is the scavenge the checkpoint triggers.
#   - The checkpoints never changed: 180.0 s median interval, no gap over 400 s in 13.4 h, mean
#     345,058 pages AFTER versus 343,273 before. Identical work, right through the "quiet" period.
#   - What changed was the price: 2.21 -> 0.91 slow pauses per checkpoint, and checkpoints with
#     ZERO slow pauses 20% -> 50%, with runs up to 11 in a row (33 minutes).
#
# ⚠️ SO THE SIGNAL NEVER STOPPED -- ITS AMPLITUDE FELL BELOW WHAT A PER-MINUTE PLOT RESOLVES.
# A regular 3-minute comb becoming sparse irregular spikes with 33-minute gaps reads as "it went
# away". Treat "a periodic signal disappeared" as a measurement claim until the underlying event
# is COUNTED directly, which is what this script does.
#
# ⚠️ IT ALSO FALSIFIES THE OBVIOUS MECHANISM. "A shorter interval runs the same burst more often,
# so it costs write amplification" cannot be right: amplification would surface as lost throughput,
# and throughput was flat to within the control bracket across a 6x change in checkpointFrequency.
# The interval governs how often the scavenge is PROVOKED, which is why it is a pure tail knob.
#
# ⚠️ TIME ZONES. GG8's ignite log prints bare local time (Eastern on this lab, no offset). The GC
# log prints an ISO-8601 offset because gcvm25.sh asks for `time`. They are the same clock, so the
# correlation below is valid -- but anything quoted to the user is Pacific, which is Eastern - 3.
#
# ⚠️ THE BANNER TRAP. The ignite log rotates at 10 MB into <id>.0/.1/.2/.3, so a long soak spreads
# one run across the whole family and the NEWEST file holds only its tail. Always glob the family.
# ---------------------------------------------------------------------------------------------
set -u
[ $# -ge 4 ] || { sed -n '2,8p' "$0"; exit 1; }
HOST=$1; NODE=$2; GLOB=$3; GCLOG=$4; SLOW_MS=${5:-10}
[ -f "$GCLOG" ] || { echo "ABORT: no GC log at $GCLOG"; exit 1; }

. "$(dirname "$0")/lab.env.lpar-c4"
CPFILE=$(mktemp)
trap 'rm -f "$CPFILE"' EXIT

# Pull every checkpoint the node logged, across the whole rotation family.
$LAB_SSH root@"$HOST" "grep -h 'Checkpoint started' /var/log/gridgain-demo/power-demo/$NODE/$GLOB 2>/dev/null \
  | grep -oE '^\[[0-9T:.-]+\]|pages=[0-9]+' | paste - -" > "$CPFILE"
[ -s "$CPFILE" ] || { echo "ABORT: no checkpoints matched $GLOB on $HOST:$NODE"; exit 1; }

SLOW_MS=$SLOW_MS GCLOG=$GCLOG CPFILE=$CPFILE python3 - <<'PY'
import os, re, bisect
from datetime import datetime

slow_ms = float(os.environ['SLOW_MS'])

cps = sorted(datetime.strptime(m.group(1), '%Y-%m-%dT%H:%M:%S.%f')
             for m in (re.match(r'\[([\d\-T:.]+)\]\s+pages=(\d+)', l)
                       for l in open(os.environ['CPFILE'])) if m)
pages = {}
for l in open(os.environ['CPFILE']):
    m = re.match(r'\[([\d\-T:.]+)\]\s+pages=(\d+)', l)
    if m: pages[datetime.strptime(m.group(1), '%Y-%m-%dT%H:%M:%S.%f')] = int(m.group(2))

# The ergonomic full GC is the pivot; metadata-threshold full GCs at start-up are not.
full, ys = None, []
for line in open(os.environ['GCLOG'], errors='replace'):
    m = re.match(r'\[([\d\-T:.]+)[+-]\d{4}\].*Pause (Young|Full) \(([^)]*)\).*?([\d.]+)ms', line)
    if not m: continue
    t = datetime.strptime(m.group(1), '%Y-%m-%dT%H:%M:%S.%f')
    if m.group(2) == 'Full' and m.group(3) == 'Ergonomics': full = t
    elif m.group(2) == 'Young': ys.append((t, float(m.group(4))))

gaps = sorted((cps[i+1]-cps[i]).total_seconds() for i in range(len(cps)-1))
print("checkpoints : %d   %s .. %s" % (len(cps), cps[0], cps[-1]))
print("interval    : median %.1fs  min %.1f  max %.1f" % (gaps[len(gaps)//2], gaps[0], gaps[-1]))
print("pause pivot : %s" % (full or "NO ergonomic full GC -- reporting one window only"))

def report(label, cs, ps):
    if not cs: return
    slow = [t for t, ms in ps if ms > slow_ms]
    bins, counts = [0]*6, {c: 0 for c in cs}
    for t in slow:
        i = bisect.bisect_right(cps, t) - 1
        if i < 0: continue
        off = (t - cps[i]).total_seconds()
        if off <= 180:
            bins[min(int(off//30), 5)] += 1
            if cps[i] in counts: counts[cps[i]] += 1
    n = sum(bins) or 1
    pg = [pages[c] for c in cs if c in pages]
    zero = sum(1 for c in cs if counts[c] == 0)
    print("\n%s  checkpoints=%d  mean pages=%d" % (label, len(cs), sum(pg)/len(pg) if pg else 0))
    print("   >%gms pauses=%d   per checkpoint=%.2f   with ZERO: %d (%.0f%%)"
          % (slow_ms, len(slow), len(slow)/len(cs), zero, 100*zero/len(cs)))
    print("   offset from checkpoint start: " +
          "  ".join("%3ds:%4.0f%%" % ((i+1)*30, 100*bins[i]/n) for i in range(6)))

if full:
    report("BEFORE", [c for c in cps if c < full], [(t, ms) for t, ms in ys if t < full])
    report("AFTER ", [c for c in cps if c > full], [(t, ms) for t, ms in ys if t > full])
else:
    report("WHOLE ", cps, ys)
print("\nAll mass in the 30s/60s bins means the spike is the GC the checkpoint provokes,")
print("not the checkpoint's I/O. Mass spread evenly across all six means it is not checkpoint-led.")
PY
