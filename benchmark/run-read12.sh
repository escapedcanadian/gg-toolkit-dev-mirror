#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# THE READ LADDER AT 12 GENERATOR PROCESSES -- DOES THE WHOLE p99.9 CURVE MOVE, OR ONE RUNG?
#
#   ./run-read12.sh plan     print the ladder and the lab time, change nothing
#   ./run-read12.sh run      the whole ladder, one deployment, unattended (~2 h 45 min)
#
# THE QUESTION. The read ladder in the main report was measured with SIX generator processes
# throughout, concurrency varying to set the load. The fleet-shape A/B (2026-12-11/12, two
# independent passes) then showed that at a FIXED 24 operations in flight the division of that
# total across processes is not neutral:
#
#       6 x 4   142,750 ops/s   p99 0.274   p99.9 1.015      <- the shape the ladder used
#       3 x 8   140,774/141,655 p99 0.273   p99.9 0.570/0.471
#      12 x 2   153,062/152,533 p99 0.269   p99.9 0.482/0.570
#
# So the ladder's p99.9 column was measured in the one shape of the three that reads worst, and the
# report's read curve carries a bump near 23 in flight that is a property of the client fleet, not
# of the cluster. What is NOT known is how far that goes: whether 6x4 is a single bad point on an
# otherwise sound curve, or whether every rung of the ladder is biased and the whole p99.9 column
# should come down. This ladder answers that, and only that.
#
# THE RUNGS. Twelve processes, concurrency varying, read-only -- the same in-flight totals as the
# published ladder so the two are directly comparable point for point:
#
#       rung    12 x conc = in flight     published ladder reached it as
#       1w0            12                 6 x 2
#       2w0            24                 6 x 4     <- the known-bad shape
#       4w0            48                 6 x 8
#       8w0            96                 6 x 16
#      24w0           288                 6 x 48
#
# ⚠️ The published ladder's 6-in-flight point (6 x 1) has NO counterpart here: twelve processes
# would need concurrency 0.5. It is dropped rather than approximated -- a 12-in-flight point
# labelled as 6 would be the one error this campaign could not detect in its own output.
#
# ⚠️ ASCENDING, matching the published ladder's order, and that is deliberate rather than tidy.
# The far tail climbs with uptime on this lab (p99.9 ~1.9% over a campaign, p99.99 far more), so
# rung order and uptime are confounded in ANY single-deployment ladder. Running this one in the
# same order means the confound points the same way in both, and the comparison between them is
# of like with like. REPEAT_FIRST is left ON so this deployment also prices its own drift.
#
# ⚠️ ONE DEPLOYMENT for the whole ladder, as the published campaign had. A rung-per-deployment
# design would remove the uptime confound but introduce a cross-deployment one (0.5% on
# throughput, under 9% on p99.9) at every point, which is larger than the effect being chased at
# the rungs away from 24 in flight.
#
# WHAT EACH OUTCOME MEANS (written down before the run):
#   every rung's p99.9 below the published one    -> the shape bias is general; the report's whole
#                                                    read p99.9 column describes a 6x4 client and
#                                                    needs re-stating, not annotating
#   only the 24-in-flight rung moves              -> 6x4 is a single pathological point; the curve
#                                                    stands and the bump is explained, not removed
#   nothing moves                                 -> the two-pass shape result does not survive
#                                                    into a ladder and needs re-examining before
#                                                    anything in the report changes
#
# Throughput is expected to come out HIGHER here at every rung (12x2 beat 6x4 by 7% at 24 in
# flight). That is a second result, not a confound -- but it is a CLIENT result: the server saw
# more offered load, so a rung's p99.9 here and there are not at identical server load even at
# identical in-flight. Say so when quoting them.
# ---------------------------------------------------------------------------------------------
set -u

B="$(cd "$(dirname "$0")" && pwd)"
ENVF="${ENVF:-$B/lab.env.topo-T2x8}"
# shellcheck disable=SC1090
. "$ENVF" || { echo "cannot read $ENVF" >&2; exit 1; }

CONFIG="$LAB_PROJECT/src/main/resources/demo-config-lpar-pilot.yaml"
ELEMENT=pilot-load-big
GCDIR=/var/log/gridgain-demo/pilot-load-big
OUTROOT="${OUTROOT:-$B/read12-out}"
PROCS="${PROCS:-12}"
RUNGS="${RUNGS:-1w0 2w0 4w0 8w0 24w0}"
ARM="${ARM:-T2x8}"

hdr(){ echo; echo "######## $* ########"; date -u +%Y-%m-%dT%H:%M:%SZ; }
die(){ echo "ABORT: $*" >&2; exit 1; }

# Set ONE scalar key on ONE named element, scoped to that element's block, and verify by reading
# it back. Lifted from run-shape-ab.sh, where the same silent no-op would have recorded an arm
# under the wrong process count -- the one failure that looks like a result.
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

# The generator's own logs. A client-side stall is visible here and nowhere else, and this ladder
# runs the shape that stalls LESS -- so the absence has to be collected, not assumed.
harvest(){
  local host gcdest gendest dirs n=0 d
  host=$(echo "$LAB_CLIENTS" | awk '{print $1}')

  gcdest="$LAB_CAPTURE_DIR/../$(basename "$OUTROOT")-gclogs"
  mkdir -p "$gcdest"
  rsync -az -e "$LAB_SSH" "root@$host:$GCDIR/" "$gcdest/" 2>/dev/null \
    || echo "  (could not harvest GC logs)"
  echo "  GC logs: $(ls "$gcdest" 2>/dev/null | wc -l | tr -d ' ') files in $gcdest"

  gendest="$OUTROOT/generator"
  mkdir -p "$gendest"
  dirs=$($LAB_SSH "root@$host" \
      "find /opt/gridgain-demo /var/lib/gridgain-demo -maxdepth 6 \
         \( -name result.yaml -o -name run.log \) -mmin -600 2>/dev/null \
       | sed 's|/[^/]*\$||' | sort -u" 2>/dev/null)
  if [ -z "$dirs" ]; then
    echo "  ⚠️ no generator run.log/result.yaml found on $host"
    return 0
  fi
  for d in $dirs; do
    rsync -az -e "$LAB_SSH" --include='result.yaml' --include='run.log' --exclude='*' \
      "root@$host:$d/" "$gendest/$(echo "$d" | tr '/' '_')/" 2>/dev/null && n=$((n+1))
  done
  echo "  generator run dirs harvested: $n -> $gendest"
}

case "${1:-plan}" in
  plan)
    echo "######## READ LADDER AT $PROCS PROCESSES (plan) ########"
    echo "  config  : $CONFIG"
    echo "  element : $ELEMENT  on $LAB_CLIENTS"
    echo "  arm     : $ARM  (2 nodes x 8 physical cores, one per machine)"
    echo
    printf "  %-7s %-10s %-12s %s\n" RUNG "IN FLIGHT" "PER CORE" "published ladder's shape"
    for r in $RUNGS; do
      c=${r%%[!0-9]*}
      printf "  %-7s %-10s %-12s %s\n" "$r" "$(( c * PROCS ))" \
        "$(python3 -c "print('%.2f' % ($c*$PROCS/16))")" "6 x $(( c * PROCS / 6 ))"
    done
    n=$(echo "$RUNGS" | wc -w | tr -d ' ')
    # warm-up (300s) + n rungs + one drift repeat, each carrying ~450s of preload, fleet gate and
    # ingestion settle, plus one deploy and teardown.
    secs=$(( 300 + 450 + (n + 1) * (900 + 450) + 900 ))
    echo
    printf "  total   : %d rungs + warm-up + drift repeat, roughly %d h %d min unattended\n" \
           "$n" $(( secs / 3600 )) $(( (secs % 3600) / 60 ))
    echo "  output  : $OUTROOT, HDR under $LAB_CAPTURE_DIR, GC logs beside it"
    echo
    echo "  ⚠️ sets host_instances_per_host=$PROCS; 'run' backs the config up and restores it at the end."
    echo "  plan mode -- nothing was touched. Run it with:  ./run-read12.sh run"
    ;;
  run)
    command -v rsync >/dev/null || die "rsync is needed to harvest the logs"
    [ -f "$CONFIG" ] || die "no config at $CONFIG"
    BAK="$CONFIG.read12.bak"
    cp -p "$CONFIG" "$BAK" && echo "backup: $BAK"

    hdr "READ LADDER AT $PROCS PROCESSES -- rungs: $RUNGS"
    set_key host_instances_per_host "$PROCS" || die "could not set the process count"

    # ⚠️ The restore runs even if the ladder dies, and it is a RESTORE OF THE FILE, not a re-set of
    # the key: anything else the campaign touched comes back too. Leaving the config at 12 would
    # silently re-shape every later measurement on this lab, and nothing downstream would say so.
    rc=0
    OUTROOT="$OUTROOT" RUNGS="$RUNGS" bash "$B/run-topology.sh" run "$ARM" || rc=$?

    hdr "HARVEST"
    harvest

    hdr "RESTORE THE SHIPPED PROCESS COUNT"
    cp -p "$BAK" "$CONFIG" && echo "  restored from $BAK"
    python3 -I - "$CONFIG" "$ELEMENT" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r'(^  ' + re.escape(sys.argv[2]) + r':\n)(.*?)(?=^  [a-zA-Z0-9_-]+:$|^[a-zA-Z0-9_-]+:$|\Z)',
              text, re.S | re.M)
print("  host_instances_per_host now:",
      re.search(r'^\s+host_instances_per_host:\s*(.*)$', m.group(2), re.M).group(1).strip())
PY
    [ "$rc" = 0 ] || die "the ladder did not complete (run-topology.sh exit $rc) -- config restored"
    hdr "LADDER DONE"
    echo "  points : $OUTROOT"
    ;;
  *) echo "usage: run-read12.sh [plan|run]"; exit 1 ;;
esac
