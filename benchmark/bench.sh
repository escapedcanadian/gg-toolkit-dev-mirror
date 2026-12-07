#!/bin/bash
# One data point: N runs of one ops file, median throughput reported, invalid runs discarded.
#
# Usage:  bench.sh <lab.env> <label> <ops-file> [runs] [warmup-s] [window]
#
# Starts every element in LAB_ELEMENTS (one `dataGenerate` each, so one run id and run group each),
# unions their metrics, and tears them all down. A point counts only if EVERY element started --
# a half-started point silently measures a smaller client fleet and looks like a legitimate result.
set -u

ENVFILE="$1"; LABEL="$2"; OPS="$3"
[ -f "$ENVFILE" ] || { echo "no such lab file: $ENVFILE"; exit 1; }
# shellcheck disable=SC1090
source "$ENVFILE"

# Where this script lives, so its helpers can be found however it was invoked. bench.sh must run
# with the PROJECT ROOT as cwd (it calls ./gradlew), but it is reached both as `bash bench.sh`
# from benchmark/ and as `bash benchmark/bench.sh` from the root — so a bare `metrics-capture.py`
# resolves in one case and not the other. It failed silently in exactly that way: the run was
# fine, only the percentiles were missing, and the reason sat in a log nobody reads.
BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNS="${4:-$LAB_RUNS}"; WARMUP="${5:-$LAB_WARMUP}"; WINDOW="${6:-$LAB_WINDOW}"
source "$(dirname "$0")/labguard.sh"
cd "$LAB_PROJECT" || exit 1

# Each point begins from a quiet estate and an empty dataset. Both are hard stops: a stale
# generator or a failed reset does not make a run fail, it makes every run after it wrong.
lab_require_quiet || exit 1
lab_reset_cache   || exit 1

printf '### %s  (ops=%s, %s runs x %ss, %s window, elements: %s)\n' \
  "$LABEL" "$(basename "$OPS")" "$RUNS" "$WARMUP" "$WINDOW" "$LAB_ELEMENTS"
# The payload is the variable in a size comparison, so it belongs in the record of every point.
# Unset means the generator element's own `data_file` — the 1 KB schema on this lab.
printf '  payload: %s\n' "$(basename "${LAB_DATA:-<element default: data.yaml, 1 KB>}")"

start_one() {
  # Retry once and SAY WHY. An early version swallowed start failures as a one-line "FAILED TO
  # START" and lost three of four points in a sweep with nothing diagnosable.
  local el="$1" out rid
  for attempt in 1 2; do
    # ⚠️ -PdemoOutputDirectory is NOT optional when LAB_OUTPUT is set. dataGenerate stages the
    # cluster's client-endpoints.yaml from the output directory, and gradle.properties defaults
    # that to whatever the LAST campaign used. Without this the generator resolves --targetCluster
    # against another campaign's endpoints and dies with "No cluster named X was found", naming
    # clusters that have nothing to do with the run.
    out=$(./gradlew dataGenerate --mode=hosts --dataGenerator="$el" \
            --targetCluster="$LAB_CLUSTER" --scenario="$LAB_SCENARIO" --ops="$OPS" \
            ${LAB_DATA:+--data="$LAB_DATA"} \
            -PdemoConfigFile="$LAB_CONFIG" ${LAB_OUTPUT:+-PdemoOutputDirectory="$LAB_OUTPUT"} \
            --console=plain 2>&1)
    rid=$(printf '%s' "$out" | grep -oE "run:      [0-9TZ]+" | awk '{print $2}')
    [ -n "$rid" ] && { printf '%s' "$rid"; return 0; }
    # Print the CAUSE, which is the line AFTER '* What went wrong:'. Grepping for keywords
    # returns Gradle's own banner lines instead and actively misdirects: a missing
    # client-endpoints.yaml and a stranded generator both rendered as the same meaningless
    # ':checkKotlinGradlePluginConfigurationErrors SKIPPED * What went wrong:' string.
    printf '%s' "$out" | awk '/^\* What went wrong:/{f=1;next} f&&/^\* Try:/{exit} f' \
      | tr '\n' ' ' | cut -c1-400 >&2
    # ⚠️ The run may have STARTED even though the id could not be parsed. Leaving it running
    # leaks load into every later point and aborts the rest of the sweep on the quiet check.
    for h in $LAB_ALL_HOSTS; do
      $LAB_SSH "root@$h" 'systemctl list-units "gridgain-datagen-*" --state=active --no-legend --plain 2>/dev/null | awk "{print \$1}"' 2>/dev/null \
        | while read -r u; do
            [ -n "$u" ] || continue
            echo "  cleaning up stranded $u on $h" >&2
            $LAB_SSH "root@$h" "systemctl stop '$u'" 2>/dev/null || true
          done
    done
    sleep 20
  done
  return 1
}

teardown_all() {
  # ${ARR[@]+"${ARR[@]}"} — see the warning in labguard.sh. The unguarded form aborts under
  # bash 3.2 when the array is empty, which is exactly the path a failed start takes, and it
  # killed the script before this very function could run.
  for rid in ${RIDS[@]+"${RIDS[@]}"}; do
    ./gradlew dataGeneratorTeardown -PrunId="$rid" -PdemoConfigFile="$LAB_CONFIG" ${LAB_OUTPUT:+-PdemoOutputDirectory="$LAB_OUTPUT"} \
      --console=plain -q >/dev/null 2>&1
  done
}

results=()
for i in $(seq 1 "$RUNS"); do
  # Re-checked before EVERY run, not once per point: the teardown at the bottom of this loop is the
  # thing that has failed, and when it does, runs 2 and 3 silently include the leftover's load.
  lab_require_quiet || exit 1

  # ⚠️ Capture starts BEFORE the generators and runs past the window's end. hdr.py subtracts the
  # histogram at the window's start from the one at its end, so it needs messages from before the
  # window opens; a capture that starts late silently measures a shorter interval than the
  # throughput it is compared against. +60s of slack covers start-up and the final publish.
  CAP="${LAB_CAPTURE_DIR:-/tmp}/hdr-$LABEL-run$i.jsonl"
  CAP_PID=""
  if [ -n "${LAB_HDR_PYTHON:-}" ]; then
    "$LAB_HDR_PYTHON" "$BENCH_DIR/metrics-capture.py" "$CAP" "$((WARMUP + 60))" "$LAB_KAFKA" "$LAB_METRICS_TOPIC" \
      >/tmp/capture-$$.log 2>&1 &
    CAP_PID=$!
  fi

  RIDS=()
  for el in $LAB_ELEMENTS; do
    rid=$(start_one "$el" 2>/tmp/bench.err) || { echo "  run $i: '$el' FAILED TO START — $(cat /tmp/bench.err)"; break; }
    RIDS+=("$rid")
  done
  want=$(echo $LAB_ELEMENTS | wc -w | tr -d ' ')
  if [ ${#RIDS[@]} -ne "$want" ]; then
    teardown_all
    echo "  run $i: DISCARDED — only ${#RIDS[@]} of $want elements started"
    continue
  fi

  t0=$(date +%s)
  until [ $(( $(date +%s) - t0 )) -ge "$WARMUP" ]; do sleep 15; done

  # One selector spanning every element's processes.
  alt=$(IFS='|'; echo "${RIDS[*]/%/.*}")
  sel="{service_instance_id=~\"$alt\"}"
  tput=$(lab_q "sum(rate(data_generator_op_count_total$sel[$WINDOW]))")
  flight=$(lab_q "sum(data_generator_in_flight$sel)")
  lat=$(lab_q "sum(rate(data_generator_op_latency_nanoseconds_sum$sel[$WINDOW]))/sum(rate(data_generator_op_latency_nanoseconds_count$sel[$WINDOW]))/1e6")
  put=$(lab_q "sum(rate(data_generator_op_latency_nanoseconds_sum${sel%\}},op=\"put\"}[$WINDOW]))/sum(rate(data_generator_op_latency_nanoseconds_count${sel%\}},op=\"put\"}[$WINDOW]))/1e6")
  get=$(lab_q "sum(rate(data_generator_op_latency_nanoseconds_sum${sel%\}},op=\"get\"}[$WINDOW]))/sum(rate(data_generator_op_latency_nanoseconds_count${sel%\}},op=\"get\"}[$WINDOW]))/1e6")
  # ⚠️ $WINDOW, not a hardcoded [3m]. The old version described the last THREE minutes while every
  # other figure on the line described the last twelve, so the CPU column and the throughput it sat
  # beside were measuring different intervals of the same run. Nothing flagged it because both
  # numbers were plausible.
  srv=""; cores=""
  for h in $LAB_SERVERS; do
    read -r pct eng tpc <<<"$(lab_cpu_profile "$h" "$WINDOW")"
    srv="$srv$pct/"
    cores="$cores$eng@$tpc/"
  done
  # ⚠️ BOTH SCOPED TO service_name. This Prometheus serves every cluster in the lab, and these two
  # queries used to range over all of them. A second cluster (pilot-a2) has been parked on the
  # 1-core LPARs with its own `customer` cache holding ~2.0M rows, so `rows` read ~4.0M in every
  # log when ours held 2.0M -- and a THRASH verdict could have been triggered by a neighbour's
  # replace rate, discarding a healthy run of ours for something happening on another machine.
  repl=$(lab_q "max(io_dataregion_default_PagesReplaceRate{service_name=\"$LAB_CLUSTER\"})")
  regpct=$(lab_region_pct)
  rtt=$(lab_client_rtt)
  rows=$(lab_q "sum(cache_${LAB_CACHE}_CacheSize{service_name=\"$LAB_CLUSTER\"})")
  # Live proof of the cache's backup count: 1 copy = backups 0, 2 copies = backups 1. CacheSize
  # counts PRIMARY entries only, so row count can never distinguish the two -- this can.
  copies=$(lab_q "max(cacheGroups_${LAB_CACHE}_MaximumNumberOfPartitionCopies{service_name=\"$LAB_CLUSTER\"})")

  # Percentiles from the generator's own HdrHistogram. Prometheus carries only sum/count for
  # latency — its bucketed histogram tops out at 0.01 ms against a workload at 0.15-0.3 ms, so
  # every observation lands in +Inf and histogram_quantile returns nothing usable.
  PCTL=""
  if [ -n "$CAP_PID" ]; then
    wait "$CAP_PID" 2>/dev/null
    WIN_S=$(printf '%s' "$WINDOW" | sed 's/m/*60/;s/s//' | bc 2>/dev/null || echo 180)
    PCTL=$("$LAB_HDR_PYTHON" "$BENCH_DIR/hdr.py" "$CAP" "$((WARMUP - WIN_S))" "$WARMUP" 2>&1 \
            | grep -E "p50=" | tail -1 | sed 's/^ *//')
    [ -z "$PCTL" ] && PCTL="(no percentiles: $(tail -1 /tmp/capture-$$.log 2>/dev/null | cut -c1-60))"
  fi

  line=$(python3 -c "
t,f,l,pu,ge,rp,rw = [float(x) for x in '$tput $flight $lat $put $get $repl $rows'.split()]
# Little's law: in-flight / latency must reproduce throughput. Catches a sample taken across a
# restart or against a partly-dead fleet.
implied = f/(l/1000.0) if l>0 else 0
err = abs(implied-t)/t*100 if t>0 else 999
ok = 'ok' if err <= $LAB_LITTLE_TOLERANCE else 'DISCARD'
# Independent of Little's law, which every thrashing run passed: a non-zero replace rate means the
# run measured the disk, not the variable under test.
if rp > 0: ok = 'THRASH'
if $regpct > $LAB_REGION_LIMIT: ok = 'REGION'
print(f'{t:.0f}|{f:.0f}|{l:.3f}|{pu:.3f}|{ge:.3f}|{err:.0f}|{ok}|{rp:.0f}|{rw/1e6:.1f}')
" 2>/dev/null || echo "nan|nan|nan|nan|nan|999|DISCARD|nan|nan")

  IFS='|' read -r t f l pu ge err ok rp rw <<< "$line"
  # `srv` is PERCENT of online logical CPU time, per server. `core` is <cores engaged>@<busy
  # hardware threads per engaged core> -- see lab_cpu_profile for why that pair replaced a raw
  # busy-CPU count, and why it is not lparstat's physc.
  printf '  run %d: %9s ops/s | flight %5s | mean %7s ms | put %6s | get %6s | rtt %6s | srv %%%s | core %s | little %3s%% | repl %8s | cp %s | %6sM rows %-7s\n' \
    "$i" "$t" "$f" "$l" "$pu" "$ge" "$rtt" "$srv" "$cores" "$err" "$rp" "${copies%%.*}" "$rw" "$ok"
  # On its own line: a percentile set is wider than the throughput row and wrapping it into that
  # row made both unreadable. Printed even for a discarded run — the tail is often WHY it was
  # discarded.
  [ -n "$PCTL" ] && printf '          %s\n' "$PCTL"
  [ "$ok" = "ok" ] && results+=("$t")

  teardown_all
done

if [ ${#results[@]} -gt 0 ]; then
  printf '%s\n' "${results[@]}" | python3 -c "
import sys,statistics
v=sorted(float(x) for x in sys.stdin)
sp = (max(v)-min(v))/statistics.median(v)*100 if len(v)>1 else 0
print(f'  => MEDIAN {statistics.median(v):,.0f} ops/s  from {len(v)} valid run(s), spread {sp:.0f}%')"
else
  echo "  => NO VALID RUNS"
fi
echo
