#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# PHASE 4 -- THE PERFORMANCE CURVE.
#
#   ./run-curve.sh plan      print the rungs and the lab time, change nothing
#   ./run-curve.sh run       the whole sweep, unattended (~3.8 h)
#
# WHY THIS EXISTS RATHER THAN ANOTHER run-topology.sh LADDER. run-topology.sh deploys ONCE per arm
# and walks its rungs inside that one deployment. That is correct for comparing topologies, where
# the rungs exist to match ops-per-core across arms -- but it cannot produce a far-tail curve,
# because of a result measured on 2026-12-07:
#
#     identical rung, 75 minutes apart, same deployment
#       throughput  180,135 -> 178,875   (-0.7%)
#       p50/p90     0.485/0.751 -> 0.485/0.752   (unmoved)
#       p99         1.142 -> 1.148       (+0.5%)
#       p99.9       2.933 -> 4.021       (+37%)
#       p99.99     10.079 -> 14.679      (+46%)
#
# Throughput, p50, p90 and p99 are safe to walk inside one deployment. p99.9 and p99.99 are NOT:
# a rung measured late in a ladder carries tens of minutes of accumulated tenure that a rung
# measured early does not, and the far tail tracks tenure, not load. Plot such a ladder and the
# far-tail line rises with BOTH -- indistinguishably, and in the direction that flatters the story
# least, so it does not even look wrong.
#
# So: every rung gets its OWN deployment, and every rung is measured at the same elapsed time from
# it (deploy, 300 s discarded warm-up, 900 s run, window = its last 12 min). Uptime stops being a
# variable instead of being corrected for. The cost is a redeploy per rung, about 5 minutes each.
#
# ⚠️ WHAT THIS SWEEP IS FOR. Not for finding where a threshold is crossed. Every such crossing is
# an interpolation off this curve anyway, and quoting three of them as certified tiers implies a
# precision that a far tail moving 46% with uptime does not support. The deliverable is the CURVE:
# a reader brings their own latency budget, reads across, and gets their own throughput.
#
# ⚠️ THE DRIFT IS STILL REPORTED, once, deliberately. $DRIFT_RUNG runs with REPEAT_FIRST=1 so one
# rung measures the same point twice inside one deployment. That number is not a correction to
# apply to the curve -- it is a property of the platform the report has to state, because a reader
# who runs for a day will not reproduce a freshly-deployed far tail.
# ---------------------------------------------------------------------------------------------
set -uo pipefail

MODE=${1:-}
case "$MODE" in
  plan|run) ;;
  *) echo "usage: run-curve.sh [plan|run]"; exit 1 ;;
esac

B="$(cd "$(dirname "$0")" && pwd)"

# Rung -> operations in flight is x6, the generator process count. Roughly doubling, which is what
# a log-x curve wants: 6 12 24 48 96 144 288. The bottom rung is NOT there to certify anything --
# it is there so the curve shows where the far tail bottoms out, which is the one question a
# latency-sensitive reader asks that an interpolation cannot answer.
RUNGS_SWEEP="${RUNGS_SWEEP:-1 2 4 8 16 24 48}"
DRIFT_RUNG="${DRIFT_RUNG:-16}"
ARM="${ARM:-T2x8}"

OUTBASE="$B/curve-out"
LOGDIR="$OUTBASE/logs"

if [ "$MODE" = "plan" ]; then
  echo "######## PHASE 4 -- PERFORMANCE CURVE (plan) ########"
  echo "  arm     : $ARM  (the settled JVM; vPMEM WAL, mmap on DAX, ParallelGC x8, striped 8)"
  printf '  rungs   :'; for r in $RUNGS_SWEEP; do printf ' %s' "$(( r * 6 ))"; done
  echo "  operations in flight"
  echo "  shape   : ONE DEPLOYMENT PER RUNG -- 300 s discarded warm-up, 900 s run, 12 m window"
  echo "  drift   : rung c$DRIFT_RUNG repeats inside its deployment, to price the far-tail drift once"
  n=$(echo "$RUNGS_SWEEP" | wc -w | tr -d ' ')
  mins=$(( n * 30 + 17 ))
  echo "  time    : ~$(( mins / 60 ))h$(( mins % 60 ))m for $n rungs, plus the drift repeat"
  echo "  output  : $OUTBASE"
  echo
  echo "  plan mode -- nothing was touched."
  exit 0
fi

# ⚠️ Held awake HERE, once, rather than letting each of seven child invocations re-exec itself.
# An idle sleep suspends the sweep exactly as it suspends a campaign, and the symptoms are network
# symptoms every time. TOPO_AWAKE=1 tells run-topology.sh the job is already done.
if [ -z "${CURVE_AWAKE:-}" ]; then
  command -v caffeinate >/dev/null 2>&1 || { echo "ABORT: no caffeinate -- an idle sleep would suspend a 4-hour sweep."; exit 1; }
  echo "  keeping the machine awake: caffeinate -i -s"
  CURVE_AWAKE=1 exec caffeinate -i -s bash "$B/$(basename "$0")" "$@"
fi

mkdir -p "$LOGDIR"
echo "######## PHASE 4 -- PERFORMANCE CURVE (run) ########"
echo "  started $(date '+%Y-%m-%d %H:%M %Z')"
echo

status=""
for r in $RUNGS_SWEEP; do
  flight=$(( r * 6 ))
  log="$LOGDIR/rung-c$r.log"
  rep=0; [ "$r" = "$DRIFT_RUNG" ] && rep=1

  echo "======== rung c$r -- $flight operations in flight$([ "$rep" = "1" ] && echo '  (+ drift repeat)') ========"
  echo "  $(date '+%H:%M %Z')  -> $log"

  TOPO_AWAKE=1 OUTROOT="$OUTBASE/c$r" REPEAT_FIRST=$rep \
    RUNGS="$r" LAB_PERF_SECS=60 \
    bash "$B/run-topology.sh" run "$ARM" > "$log" 2>&1

  # ⚠️ NOT the exit code. bench.sh returns 0 when every run of a point was DISCARDED -- a cluster
  # that came up INACTIVE, a Little's-law failure, a thrashing region all exit 0 with "NO VALID
  # RUNS" in the log. The artefact is the only honest signal, so match on it POSITIVELY: an absent
  # failure string is not a success, and a grep -v would call a vanished log a clean run.
  if grep -q "=> MEDIAN" "$log" 2>/dev/null; then
    got=$(grep -c "=> MEDIAN" "$log")
    echo "  ok   c$r: $got measured point(s)"
    grep -E '^  run 1:|=> MEDIAN|COMBINED' "$log" | sed 's/^/    /'
    status="$status c$r:ok"
  else
    echo "  ⚠️ c$r: NO MEASURED POINT -- see $log"
    tail -5 "$log" | sed 's/^/    /'
    status="$status c$r:FAILED"
  fi
  echo
done

echo "######## SWEEP COMPLETE -- $(date '+%H:%M %Z') ########"
echo " $status"
echo
echo "  ⚠️ The lab is torn down but /opt/gridgain-demo/jdk/current still points at HotSpot."
echo "     Put it back before any other deploy:  ./jvmswitch.sh use 17.0.20.10"
