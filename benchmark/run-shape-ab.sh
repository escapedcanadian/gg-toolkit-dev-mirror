#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# FLEET SHAPE A/B -- DOES PER-PROCESS WORKER COUNT DRIVE THE CLIENT STALLS?
#
#   ./run-shape-ab.sh plan      print the arms and the lab time, change nothing
#   ./run-shape-ab.sh run       all three arms, unattended (~3 h 15 min)
#
# THE QUESTION. Read-only at 24 operations in flight (6 processes x concurrency 4) stalls: one
# generator process at a time drops to ~16% of its throughput for ~1 second, 33-53 times per run,
# never synchronised across processes. The same workload at 48 in flight (6 x 8) has ZERO such
# samples in two independent campaigns, and half the p99.9 -- 0.423 ms against ~0.95 ms. Both GCs
# are already excluded by measurement (client max pause 22.8 ms, server max 3.8 ms, and essentially
# no GC at all during the stalled seconds), as is a metrics-sampling artefact (sample spacing is a
# flat 1002 ms, flagged and unflagged alike).
#
# So something about the SHAPE of the fleet differs between those two points -- but the rungs
# confound two variables at once: 6x4 is both fewer workers per process AND half the total load of
# 6x8. This holds total load fixed at 24 in flight and varies only the shape.
#
# ⚠️ WHY THIS IS NOT THE "THREAD PARKING" TEST AS ORIGINALLY FRAMED. I proposed testing whether
# spare worker threads park between operations at low concurrency. They cannot: per the generator's
# own contract, `concurrency` is simultaneously the worker-thread count AND the number of operations
# the process holds in flight, so a worker always owns exactly one operation and there are never
# spare threads to park. The pacing limiter does not park them either -- these rungs ask for
# ops_per_second: 1000000 against roughly 3,950 achieved per process, so it never binds. The
# original hypothesis was wrong on the config surface alone. What survives is the question beneath
# it: does per-process worker count matter at constant load? That is what this measures.
#
# THE ARMS -- all read-only, all exactly 24 operations in flight:
#   p6c4    6 processes x concurrency 4    the known-stalling baseline, re-measured in THIS campaign
#   p3c8    3 processes x concurrency 8    workers per process as at the clean rung, load as at the
#                                          stalling one
#   p12c2  12 processes x concurrency 2    the opposite extreme
#
# The baseline arm is NOT redundant even though c4w0 has been measured three times (p99.9 0.932 /
# 0.961 / 1.019). Those three runs produced 50 / 33 / 53 stalled seconds -- the stall COUNT is the
# noisy quantity here, and it is the quantity being compared, so it needs a control measured in the
# same campaign rather than across deployments.
#
# WHAT EACH OUTCOME WOULD MEAN (write it down before the run, not after):
#   p3c8 clean, p12c2 worst   -> per-process worker count drives it; the shared per-process resource
#                                is the suspect, and gotcha 18 names it (ONE thin-client connection
#                                per server node per process, setConnectionsPerServer never called)
#   stall count scales with   -> it is a per-PROCESS event at a roughly fixed rate; more processes
#   process count                simply means more chances to catch one
#   all three alike           -> shape is irrelevant and total offered load is the variable; the
#                                c4w0-vs-c8w0 difference is then NOT about fleet shape at all
#
# ⚠️ THREE DEPLOYMENTS, ONE PER ARM. run-topology.sh deploys and tears down per invocation. Cross
# deployment reproducibility on this lab is 0.5% on throughput and under 9% on p99.9, so a small
# percentile difference is not a shape effect. The stall question is robust to this because it is
# close to binary: either the one-process-at-a-time signature appears or it does not.
#
# ⚠️ HARVESTS THE GENERATOR'S OWN run.log AND result.yaml, which the 2026-12-11 stall campaign did
# NOT -- it brought back 18 files, all server-side. A thin-client channel reconnect is the leading
# remaining hypothesis for a ~840 ms process-wide stall with both GCs excluded, and that would be
# visible in the generator log and nowhere else. Measuring without collecting it would waste the run.
# ---------------------------------------------------------------------------------------------
set -u

B="$(cd "$(dirname "$0")" && pwd)"
ENVF="${ENVF:-$B/lab.env.topo-T2x8}"
# shellcheck disable=SC1090
. "$ENVF" || { echo "cannot read $ENVF" >&2; exit 1; }

CONFIG="$LAB_PROJECT/src/main/resources/demo-config-lpar-pilot.yaml"
ELEMENT=pilot-load-big
GCDIR=/var/log/gridgain-demo/pilot-load-big
OUTBASE="${OUTBASE:-$B/shape-out}"

# label | processes | rung  (processes x concurrency == 24 in flight on every arm)
ARMS="${ARMS:-p6c4:6:4w0 p3c8:3:8w0 p12c2:12:2w0}"

hdr(){ echo; echo "######## $* ########"; date -u +%Y-%m-%dT%H:%M:%SZ; }
die(){ echo "ABORT: $*" >&2; exit 1; }

# Set ONE scalar key on ONE named element, scoped to that element's block so the other elements'
# copies of the same key are untouched. Verifies by reading back from the file: a silent no-op
# here would record an arm under the previous arm's process count, which is the one failure that
# would look like a real result.
set_key(){
  local key=$1 want=$2
  python3 -I - "$CONFIG" "$ELEMENT" "$key" "$want" <<'PY'
import re, sys
path, name, key, want = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
text = open(path).read()
pat = re.compile(r'(^  ' + re.escape(name) + r':\n)(.*?)(?=^  [a-zA-Z0-9_-]+:$|^[a-zA-Z0-9_-]+:$|\Z)', re.S | re.M)
m = pat.search(text)
if not m:
    raise SystemExit(f"no element named '{name}' in {path}")
body = m.group(2)
if not re.search(r'^(\s+)' + re.escape(key) + r':.*$', body, re.M):
    raise SystemExit(f"element '{name}' has no {key} line to set")
body2 = re.sub(r'^(\s+)' + re.escape(key) + r':.*$',
               lambda s: f"{s.group(1)}{key}: {want}", body, count=1, flags=re.M)
out = text[:m.start(2)] + body2 + text[m.end(2):]
open(path, 'w').write(out)
check = pat.search(open(path).read()).group(2)
got = re.search(r'^\s+' + re.escape(key) + r':\s*(.*)$', check, re.M).group(1).strip()
if got != want.strip():
    raise SystemExit(f"{key} did not take: wanted {want!r}, file now says {got!r}")
print(f"    {key}({name}) = {got}")
PY
}

# Pull back everything the generator wrote. The GC logs and HDR captures are bulky measurement
# artefacts and stay OUT of the repo tree; run.log/result.yaml are small and go beside the arm.
harvest(){
  local label=$1 out=$2 host
  host=$(echo "$LAB_CLIENTS" | awk '{print $1}')

  local gcdest="$LAB_CAPTURE_DIR/../$(basename "$OUTBASE")-$label-gclogs"
  mkdir -p "$gcdest"
  rsync -az -e "$LAB_SSH" "root@$host:$GCDIR/" "$gcdest/" 2>/dev/null \
    || echo "  (could not harvest GC logs for $label)"
  echo "  GC logs: $(ls "$gcdest" 2>/dev/null | wc -l | tr -d ' ') files in $gcdest"

  # Discover the generator's run directories rather than hardcoding a path that has moved before.
  local gendest="$out/generator"
  mkdir -p "$gendest"
  local dirs
  dirs=$($LAB_SSH "root@$host" \
      "find /opt/gridgain-demo /var/lib/gridgain-demo -maxdepth 6 \
         \( -name result.yaml -o -name run.log \) -mmin -240 2>/dev/null \
       | sed 's|/[^/]*\$||' | sort -u" 2>/dev/null)
  if [ -z "$dirs" ]; then
    echo "  ⚠️ no generator run.log/result.yaml found on $host -- the stall hypothesis cannot be"
    echo "     checked from this arm. Find where the element writes them before the next campaign."
    return 0
  fi
  local n=0
  for d in $dirs; do
    rsync -az -e "$LAB_SSH" --include='result.yaml' --include='run.log' --exclude='*' \
      "root@$host:$d/" "$gendest/$(echo "$d" | tr '/' '_')/" 2>/dev/null && n=$((n+1))
  done
  echo "  generator run dirs harvested: $n -> $gendest"
}

arm(){
  local label=$1 procs=$2 rung=$3 out="$OUTBASE/$1"
  hdr "ARM $label -- $procs processes x $rung  (24 operations in flight)"
  set_key host_instances_per_host "$procs" || die "arm $label: could not set the process count"

  OUTROOT="$out" RUNGS="$rung" REPEAT_FIRST=0 bash "$B/run-topology.sh" run T2x8 \
    || die "arm $label: the rung did not complete"

  harvest "$label" "$out"
}

case "${1:-plan}" in
  plan)
    echo "######## FLEET SHAPE A/B (plan) ########"
    echo "  config  : $CONFIG"
    echo "  element : $ELEMENT  on $LAB_CLIENTS"
    echo "  question: at a FIXED 24 operations in flight, does per-process worker count change the"
    echo "            one-process-at-a-time stalls? (both GCs are already excluded by measurement)"
    echo
    printf "  %-7s %-10s %-7s %s\n" ARM PROCESSES RUNG "in flight"
    for a in $ARMS; do
      l=${a%%:*}; rest=${a#*:}; p=${rest%%:*}; r=${rest#*:}
      c=${r%w*}; c=${c#c}
      printf "  %-7s %-10s %-7s %s\n" "$l" "$p" "$r" "$(( p * ${c:-0} ))"
    done
    n=$(echo "$ARMS" | wc -w | tr -d ' ')
    per=$(( 300 + 900 ))
    echo
    printf "  per arm : %ds measured (~%d min) plus ~45 min deploy, preload and teardown\n" "$per" "$((per/60))"
    printf "  total   : %d arms, roughly %d h %d min unattended\n" "$n" \
           $(( (n*(per+2700))/3600 )) $(( ((n*(per+2700))%3600)/60 ))
    echo "  output  : $OUTBASE/<arm>, HDR under \$LAB_CAPTURE_DIR, GC logs beside it"
    echo
    echo "  ⚠️ leaves host_instances_per_host at the LAST arm's value; 'run' backs the config up first."
    echo "  plan mode -- nothing was touched. Run it with:  ./run-shape-ab.sh run"
    ;;
  run)
    command -v rsync >/dev/null || die "rsync is needed to harvest the logs"
    [ -f "$CONFIG" ] || die "no config at $CONFIG"
    cp -p "$CONFIG" "$CONFIG.shape-ab.bak" && echo "backup: $CONFIG.shape-ab.bak"
    hdr "FLEET SHAPE A/B -- arms: $ARMS"
    for a in $ARMS; do
      l=${a%%:*}; rest=${a#*:}; p=${rest%%:*}; r=${rest#*:}
      arm "$l" "$p" "$r"
    done
    hdr "ALL ARMS DONE"
    echo "  Restore the shipped process count with:"
    echo "      cp $CONFIG.shape-ab.bak $CONFIG"
    ;;
  *) echo "usage: run-shape-ab.sh [plan|run]"; exit 1 ;;
esac
