#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# CLIENT JVM A/B -- IS THE MEASURING INSTRUMENT NEUTRAL?
#
#   ./run-clientjvm-ab.sh plan      print the arms and the lab time, change nothing
#   ./run-clientjvm-ab.sh run       both arms, unattended (~3 h)
#
# THE QUESTION. Every latency number this lab has ever published was measured through a generator
# running Semeru/OpenJ9 17, while the servers moved to HotSpot 25. Before adopting HotSpot on the
# client for future work, measure what the switch costs -- the same discipline the SERVER switch
# got, where JDK 25 was adopted only after being shown performance-neutral.
#
# THREE THINGS THIS ANSWERS, IN PRIORITY ORDER:
#   1. Is throughput neutral?                 -> compare ops/s per rung, arm to arm
#   2. Are p50 and p99 neutral?               -> the percentiles the report quotes most
#   3. Do the client stalls change?           -> sweep the HDR jsonl for the one-process-at-a-time
#                                                stall signature that contaminated 4 of 31 points
#                                                in the 2026-12-10 campaign
# (3) is the reason 4w0 is in the rung list: it is the rung that stalled worst.
#
# ⚠️ TWO DEPLOYMENTS, NOT ONE, AND THAT IS A REAL CONFOUND. run-topology.sh deploys and tears down
# per invocation, so each arm gets its own cluster. Cross-deployment reproducibility on this lab was
# measured at 0.8-1.7% on throughput and p99 (Dec 7 vs Dec 10, same rungs, two weeks apart), so a
# difference under ~2% here is NOT a JVM effect. Uptime is matched -- both arms measure a freshly
# deployed cluster -- which is what makes the comparison fair at all. The far-tail question (3) is
# robust to this because it is binary: either ~800 ms stalls appear or they do not.
#
# ⚠️ HOTSPOT RUNS FIRST, ON PURPOSE. It is the arm that can fail outright: the generator's
# host_jvm_opts carries an OpenJ9-only -Xverbosegclog flag, and HotSpot REFUSES TO START on it.
# Running the risky arm first means a misconfiguration costs minutes instead of an hour and a half
# of Semeru measurement first. This script sets the matching flag per arm, so the failure should
# not happen -- but the ordering is the cheap insurance if it does.
#
# ⚠️ THE LAB IS LEFT ON SEMERU. The Semeru arm runs second and sets the symlink back as it goes, so
# the resting state is the baseline every prior number was measured on. Adopting HotSpot for future
# work is then a deliberate, separate act -- not something this script leaves behind by accident.
# ---------------------------------------------------------------------------------------------
set -u

B="$(cd "$(dirname "$0")" && pwd)"
ENVF="${ENVF:-$B/lab.env.topo-T2x8}"
# shellcheck disable=SC1090
. "$ENVF" || { echo "cannot read $ENVF" >&2; exit 1; }

CONFIG="$LAB_PROJECT/src/main/resources/demo-config-lpar-pilot.yaml"
ELEMENT=pilot-load-big
GCDIR=/var/log/gridgain-demo/pilot-load-big

# One low-ish rung, the knee, and saturation. 4w0 is the stall-prone read-only rung; 8w50 is the
# knee at 3 ops per physical core; 48w50 is where the client works hardest and a JVM difference
# would show first. REPEAT_FIRST=0: each arm owns its deployment, so there is no within-arm drift
# left to price and the repeat would buy nothing for 15 minutes.
RUNGS="${RUNGS:-4w0 8w50 48w50}"
OUTBASE="${OUTBASE:-$B/clientjvm-out}"

OPTS_OPENJ9="-Xms2g -Xmx2g -Xverbosegclog:$GCDIR/gc.%pid.log"
OPTS_HOTSPOT="-Xms2g -Xmx2g -Xlog:gc*:file=$GCDIR/gc.%p.log"

hdr(){ echo; echo "######## $* ########"; date -u +%Y-%m-%dT%H:%M:%SZ; }
die(){ echo "ABORT: $*" >&2; exit 1; }

# Set host_jvm_opts on ONE named element, scoped to that element's block so the other nine
# host_jvm_opts lines in this config are untouched. Verifies the write by reading it back:
# a silent no-op here would record an arm under the other arm's flags.
set_opts(){
  local want=$1
  python3 -I - "$CONFIG" "$ELEMENT" "$want" <<'PY'
import re, sys
path, name, want = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path).read()
pat = re.compile(r'(^  ' + re.escape(name) + r':\n)(.*?)(?=^  [a-zA-Z0-9_-]+:$|^[a-zA-Z0-9_-]+:$|\Z)', re.S | re.M)
m = pat.search(text)
if not m:
    raise SystemExit(f"no element named '{name}' in {path}")
body = m.group(2)
if not re.search(r'^(\s+)host_jvm_opts:.*$', body, re.M):
    raise SystemExit(f"element '{name}' has no host_jvm_opts line to set")
body2 = re.sub(r'^(\s+)host_jvm_opts:.*$', lambda s: f"{s.group(1)}host_jvm_opts: {want}", body, count=1, flags=re.M)
out = text[:m.start(2)] + body2 + text[m.end(2):]
open(path, 'w').write(out)
# read back, from the file, scoped to the same element
check = pat.search(open(path).read()).group(2)
got = re.search(r'^\s+host_jvm_opts:\s*(.*)$', check, re.M).group(1).strip()
if got != want.strip():
    raise SystemExit(f"host_jvm_opts did not take: wanted {want!r}, file now says {got!r}")
print(f"    host_jvm_opts({name}) = {got}")
PY
}

arm(){
  local label=$1 jdkcmd=$2 opts=$3 out="$OUTBASE/$1"
  hdr "ARM $label -- point the client JDK and set the matching GC-log flag"
  bash "$B/stage-client-jdk.sh" "$jdkcmd" || die "arm $label: could not point the client JDK"
  set_opts "$opts" || die "arm $label: could not set host_jvm_opts"

  hdr "ARM $label -- rungs: $RUNGS"
  OUTROOT="$out" RUNGS="$RUNGS" REPEAT_FIRST=0 bash "$B/run-topology.sh" run T2x8 \
    || die "arm $label: the rung ladder did not complete"

  # Harvest the GC logs before anything tears the host down, and keep them OUT of the repo tree
  # beside the HDR captures -- same reason: they are bulky and they are measurement artefacts.
  local gcdest="$LAB_CAPTURE_DIR/../$(basename "$OUTBASE")-$label-gclogs"
  mkdir -p "$gcdest"
  rsync -az -e "$LAB_SSH" "root@$(echo "$LAB_CLIENTS" | awk '{print $1}'):$GCDIR/" "$gcdest/" 2>/dev/null \
    || echo "  (could not harvest GC logs for $label -- they may already be gone)"
  echo "  GC logs for $label: $(ls "$gcdest" 2>/dev/null | wc -l | tr -d ' ') files in $gcdest"
}

case "${1:-plan}" in
  plan)
    n=$(echo "$RUNGS" | wc -w | tr -d ' ')
    per=$(( 300 + n * 900 ))
    echo "######## CLIENT JVM A/B (plan) ########"
    echo "  config  : $CONFIG"
    echo "  element : $ELEMENT  (6 generator processes on $LAB_CLIENTS)"
    echo "  rungs   : $RUNGS"
    echo "  arm 1   : HOTSPOT 25   $OPTS_HOTSPOT"
    echo "  arm 2   : SEMERU 17    $OPTS_OPENJ9   (control; the lab is left here)"
    printf "  per arm : %ds of measurement (~%d min) plus ~45 min of preload, deploy and teardown\n" "$per" "$((per/60))"
    printf "  total   : 2 arms, roughly %d h %d min unattended\n" $(( (2*(per+2700))/3600 )) $(( ((2*(per+2700))%3600)/60 ))
    echo "  output  : $OUTBASE/{hotspot25,semeru17}"
    echo
    echo "  plan mode -- nothing was touched. Run it with:  ./run-clientjvm-ab.sh run"
    ;;
  run)
    command -v rsync >/dev/null || die "rsync is needed to harvest the GC logs"
    [ -f "$CONFIG" ] || die "no config at $CONFIG"
    cp -p "$CONFIG" "$CONFIG.clientjvm-ab.bak" && echo "backup: $CONFIG.clientjvm-ab.bak"
    hdr "CLIENT JVM A/B -- 2 arms, rungs: $RUNGS"
    arm hotspot25 --use     "$OPTS_HOTSPOT"
    arm semeru17  --revert  "$OPTS_OPENJ9"
    hdr "BOTH ARMS DONE -- the lab is back on Semeru, which is the baseline"
    bash "$B/stage-client-jdk.sh" status
    ;;
  *) echo "usage: run-clientjvm-ab.sh [plan|run]"; exit 1 ;;
esac
