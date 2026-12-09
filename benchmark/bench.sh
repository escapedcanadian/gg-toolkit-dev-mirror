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

# LAB_PRELOAD_OPS: fill the key space before measuring, with a DIFFERENT ops file (a put-only one).
#
# ⚠️ Required for any rung that performs no writes, and silently wrong without it. Every point
# begins with `lab_reset_cache`, which destroys the cache, so a 0%-write rung would read a key
# space that nothing has written: every get is a MISS. A miss is a cheap, successful operation --
# no data page read, no deserialisation -- so the run completes, reports a healthy rate and a
# flattering latency, and measures something that is not reading. `read_miss_count` is the tell,
# and nothing in the harness was checking it.
#
# A mixed rung does not need this: at 10% writes over a 900 s run the generator writes far more
# than the 2,000,000 bounded keys, so the space fills within the warm-up. Only the pure-read case
# has no writer at all.
lab_preload() {
  local target="${LAB_PRELOAD_ROWS:-2000000}" deadline=$(( $(date +%s) + ${LAB_PRELOAD_MAX_SECS:-900} ))
  local saved_ops="$OPS" prids=() rid rows
  OPS="$LAB_PRELOAD_OPS"
  echo "  [preload] filling to $target rows with $(basename "$OPS")"
  for el in $LAB_ELEMENTS; do
    rid=$(start_one "$el") || { echo "  [preload] FAILED to start $el" >&2; OPS="$saved_ops"; return 1; }
    prids+=("$rid")
  done
  while :; do
    sleep 15
    rows=$(lab_q "sum(cache_${LAB_CACHE}_CacheSize{service_name=\"$LAB_CLUSTER\"})")
    # Integer compare on a Prometheus float, via awk: bash cannot, and an empty reply (a scrape
    # gap) must read as "not there yet" rather than as an error that aborts the fill.
    if awk -v r="${rows:-0}" -v t="$target" 'BEGIN{exit !(r+0 >= t+0)}'; then
      echo "  [preload] reached ${rows%%.*} rows"
      break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "  [preload] FAILED: only ${rows:-0} of $target rows after ${LAB_PRELOAD_MAX_SECS:-900}s." >&2
      echo "            A read-only point on a partly-filled space measures misses, not reads," >&2
      echo "            so this aborts rather than producing a flattering number." >&2
      for rid in ${prids[@]+"${prids[@]}"}; do
        ./gradlew dataGeneratorTeardown -PrunId="$rid" -PdemoConfigFile="$LAB_CONFIG" \
          ${LAB_OUTPUT:+-PdemoOutputDirectory="$LAB_OUTPUT"} --console=plain -q >/dev/null 2>&1
      done
      OPS="$saved_ops"
      return 1
    fi
  done
  for rid in ${prids[@]+"${prids[@]}"}; do
    ./gradlew dataGeneratorTeardown -PrunId="$rid" -PdemoConfigFile="$LAB_CONFIG" \
      ${LAB_OUTPUT:+-PdemoOutputDirectory="$LAB_OUTPUT"} --console=plain -q >/dev/null 2>&1
  done
  OPS="$saved_ops"
  # The measured run must start from a quiet estate exactly as it would without a preload.
  lab_require_quiet || return 1
  return 0
}

[ -n "${LAB_PRELOAD_OPS:-}" ] && { lab_preload || exit 1; }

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

  # ⚠️ Hardware counters are read INSIDE the measurement window, which is the LAST $WINDOW of the
  # run -- not at t0, where they would describe the warm-up and look exactly as plausible. perf
  # reads counters the core is already maintaining, so the capture costs nothing measurable; the
  # only thing it can get wrong is the interval. Fires once, LAB_PERF_SECS before the end.
  #
  # This is here because "CPU utilization" cannot answer the capacity question on an SMT-8 machine:
  # a thread stalled on a memory fetch counts as fully busy, so `srv` reports occupancy of thread
  # slots rather than work performed. IPC is the instrument that separates the two. Unset
  # LAB_PERF_SECS and nothing below runs -- the column reads nan and the run is otherwise identical.
  # LAB_PERF_EVENTS, when set, is a ';'-separated list of event GROUPS, each captured as its own
  # back-to-back `perf stat` lasting LAB_PERF_SECS.
  #
  # ⚠️ Groups exist because the POWER PMU holds only FOUR events at once. Ask for more in a single
  # call and perf silently time-shares them, then scales each count up from whatever fraction of the
  # interval it actually sampled. The scaled number is printed as a whole integer; the only trace is
  # a "(40.02%)" in a column that is easy to read past. Every event here has been checked to report
  # 100% enabled in its group -- a stall breakdown is a set of RATIOS, and extrapolated counters
  # divided by each other produce a clean-looking attribution that is partly invention.
  PERF_GROUPS="$(printf '%s' "${LAB_PERF_EVENTS:-}" | tr ';' ' ')"
  PERF_N=$(echo "$PERF_GROUPS" | wc -w | tr -d ' ')
  [ "$PERF_N" -lt 1 ] && PERF_N=1
  PERF_TOTAL=$(( ${LAB_PERF_SECS:-0} * PERF_N ))
  if [ -n "$PERF_GROUPS" ]; then
    PERF_CMD='for g in '"$PERF_GROUPS"'; do echo "### GROUP $g"; perf stat -a -e "$g" -- sleep '"${LAB_PERF_SECS:-0}"'; done'
  else
    PERF_CMD="perf stat -a -- sleep ${LAB_PERF_SECS:-0}"
  fi
  # Thread-state sampling, fired in the same window. Hardware counters describe the cycles that
  # HAPPEN; on this cluster the cores are idle ~77% of the time at the ceiling, and cycles that
  # never happen cannot stall on anything -- so no counter can say why work fails to arrive. Only a
  # thread dump can: it shows the threads that are not running and names what each is waiting on.
  #
  # ⚠️ jcmd must attach as the JVM's OWN user. Run as root against a JVM owned by someone else it
  # fails with a bare "Unable to open socket file", which looks like a broken probe rather than a
  # permissions problem -- so the owner is read from /proc and runuser is used, with a direct call
  # kept as the fallback for the case where the node already runs as root.
  JS_N="${LAB_JSTACK_N:-0}"; JS_EVERY="${LAB_JSTACK_EVERY:-4}"
  JS_TOTAL=$(( JS_N * JS_EVERY ))
  # ⚠️ The bracket classes are load-bearing, and so is the /proc/PID/exe check.
  # `pgrep -f ignite.jar` matches THE PROBE'S OWN SHELL: this command string contains that text, so
  # the remote `bash -c` carries the pattern in its own cmdline and pgrep returns it. The first
  # version of this sampled two shell PIDs, got empty dumps, and printed a clean-looking run of
  # SAMPLE headers with no threads under any of them -- a probe that had measured nothing and said
  # so in a format indistinguishable from "nothing was waiting". Writing `[i]gnite` makes the
  # pattern match the real process without matching the literal text of the pattern, and the exe
  # check (the idiom jvmswitch.sh already uses) is the backstop.
  #
  # Every dump is also matched POSITIVELY on java.lang.Thread.State. An attach failure prints a
  # short error and an empty body, which would otherwise be silently counted as zero threads.
  JS_CMD='JB=/opt/gridgain-demo/jdk/current/bin
P=""
for pid in $(pgrep -f "[i]gnite.jar|org.apache.ignite.[s]tartup"); do
  exe=$(readlink -f /proc/$pid/exe 2>/dev/null)
  case "$exe" in *java) P="$P $pid" ;; esac
done
[ -z "$P" ] && { echo "### PROBE FAILED: no java process matched"; exit 0; }
echo "### PIDS$P"
n=1
while [ $n -le '"$JS_N"' ]; do
  for p in $P; do
    echo "### SAMPLE $n PID $p T$(date +%s)"
    U=$(stat -c %U /proc/$p 2>/dev/null)
    out=$(runuser -u "$U" -- $JB/jcmd $p Thread.print -l 2>&1)
    case "$out" in
      *java.lang.Thread.State*) printf "%s\n" "$out" ;;
      *) echo "### PROBE FAILED pid $p owner $U: $(printf "%s" "$out" | head -2 | tr "\n" " ")" ;;
    esac
  done
  n=$(( n + 1 )); sleep '"$JS_EVERY"'
done'

  # LAB_PERFREC_SECS: sample a HARDWARE event and attribute it to Java methods, rather than merely
  # counting it. perf stat says 25% of cycles go to hwsync barriers; it cannot say which code
  # issues them, and that attribution is the whole question.
  #
  # ⚠️ JIT symbols do not exist in any binary. perf resolves them from /tmp/perf-<pid>.map, which
  # the JVM only writes when asked. Ask with `jcmd <pid> Compiler.perfmap` (JDK 21+, verified
  # present on this lab's JDK 25) and ask BEFORE teardown -- the map is useless once the JVM is
  # gone, and a profile taken without it resolves to bare addresses that look like a working
  # report with unreadable symbols rather than an error.
  #
  # ⚠️ Call graphs need -XX:+PreserveFramePointer on the JVM, which is NOT the settled config and
  # costs throughput. The driver only adds it when PARFLAGS is overridden for an attribution run,
  # so a run that forgets it still produces valid LEAF attribution -- `--call-graph fp` simply
  # yields one-frame stacks. That degrades quietly, so the report prints which mode it got.
  #
  # ⚠️ --no-call-graph ON THE FLAT REPORT, and it is not a style choice. `perf report` prints each
  # symbol's call-graph tree whenever the data has one, so a `head -N` spends ~15 lines per symbol
  # on trees. The 2026-12-08 attribution run asked for head -40 and captured THREE symbols --
  # about 46% of samples -- while looking like a full report. Flat, the same budget reaches ~76%.
  # If you cap this report with head, cap a report that is one line per symbol.
  #
  # ⚠️ The callers report needs --no-children. With children accumulated, every Java frame rolls
  # up into the thread entry and the whole section reports `__clone 96.51%`, which is true and
  # useless. --percent-limit 1 keeps the trees to symbols worth reading.
  #
  # ⚠️ perf.data is named PER POINT. It used to be one /tmp/perfrec.data that each point
  # overwrote, so when the flat-report bug above was found, only the LAST point could be
  # re-reported and the write-heavy half of the differential had to be re-measured. ~1.5 GB per
  # point per host against 110 GB free; keeping them means a report bug costs a re-report, not a
  # re-run.
  PR_SECS="${LAB_PERFREC_SECS:-0}"
  PR_EVENT="${LAB_PERFREC_EVENT:-pm_cmpl_stall_hwsync}"
  PR_CMD='JB=/opt/gridgain-demo/jdk/current/bin
P=""
for pid in $(pgrep -f "[i]gnite.jar|org.apache.ignite.[s]tartup"); do
  exe=$(readlink -f /proc/$pid/exe 2>/dev/null)
  case "$exe" in *java) P="$P $pid" ;; esac
done
[ -z "$P" ] && { echo "### PROBE FAILED: no java process matched"; exit 0; }
echo "### PIDS$P"
for p in $P; do
  U=$(stat -c %U /proc/$p 2>/dev/null)
  out=$(runuser -u "$U" -- $JB/jcmd $p Compiler.perfmap 2>&1)
  case "$out" in
    *successfully*) echo "### PERFMAP ok pid $p owner $U: $(ls -la /tmp/perf-$p.map 2>/dev/null | awk "{print \$5\" bytes\"}")" ;;
    *)              echo "### PERFMAP FAILED pid $p owner $U: $(printf "%s" "$out" | head -2 | tr "\n" " ")" ;;
  esac
  grep -q PreserveFramePointer /proc/$p/cmdline 2>/dev/null \
    && echo "### FRAMEPOINTER on (call graphs valid)" \
    || echo "### FRAMEPOINTER OFF -- leaf attribution only, stacks will be one frame deep"
done
D=/tmp/perfrec-'"$LABEL"'-run'"$i"'.data
perf record -q -e '"$PR_EVENT"' -a --call-graph fp -o $D -- sleep '"$PR_SECS"' 2>&1 | head -3
echo "### DATA $D $(ls -la $D 2>/dev/null | awk "{print \$5}") bytes"
echo "### REPORT (self, by symbol)"
perf report -i $D --stdio --no-children --no-call-graph -s sym,dso 2>/dev/null | grep -vE "^#|^$" | head -60
echo "### REPORT (callers, symbols above 1%)"
perf report -i $D --stdio --no-children -g graph,0.5,caller -s sym --percent-limit 1 2>/dev/null | grep -vE "^#|^$" | head -150'

  t0=$(date +%s)
  PERF_PIDS=(); perf_fired=0; js_fired=0; pr_fired=0
  until [ $(( $(date +%s) - t0 )) -ge "$WARMUP" ]; do
    if [ "$perf_fired" = "0" ] && [ -n "${LAB_PERF_SECS:-}" ] \
       && [ $(( WARMUP - ($(date +%s) - t0) )) -le $(( PERF_TOTAL + 20 )) ]; then
      perf_fired=1
      for h in $LAB_SERVERS; do
        $LAB_SSH "root@$h" "$PERF_CMD" \
          > "${LAB_CAPTURE_DIR:-/tmp}/perf-$LABEL-run$i-$h.txt" 2>&1 &
        PERF_PIDS+=($!)
      done
    fi
    # ⚠️ THE THREE PROBES MUST NOT OVERLAP, and the offsets are what keeps them apart. jcmd
    # Thread.print stops the world briefly for every dump; 30 of them landing inside a perf window
    # would be counted as the workload's own cycles and quietly shift the stall ratios the whole
    # analysis rests on. perf record samples the same PMU perf stat counts, so overlapping those
    # two would make each measure a fraction of an interval it reports as whole -- the
    # multiplexing trap again, one level up.
    #
    # Read the arithmetic backwards from the END of the warmup window, which is where each probe
    # finishes. perf stat occupies [PERF_TOTAL+20, 20]; perf record the window before it,
    # [PR+PERF_TOTAL+45, PERF_TOTAL+45]; jstack the window before THAT. Each offset is the next
    # probe's start plus its own duration plus a 25 s guard band. Any probe left unset contributes
    # 0 to the others' offsets, so each subset reduces cleanly to the window it needs.
    if [ "$js_fired" = "0" ] && [ "$JS_N" -gt 0 ] \
       && [ $(( WARMUP - ($(date +%s) - t0) )) -le $(( JS_TOTAL + PR_SECS + PERF_TOTAL + 70 )) ]; then
      js_fired=1
      for h in $LAB_SERVERS; do
        $LAB_SSH "root@$h" "$JS_CMD" \
          > "${LAB_CAPTURE_DIR:-/tmp}/jstack-$LABEL-run$i-$h.txt" 2>&1 &
        PERF_PIDS+=($!)
      done
    fi
    # Middle probe: after jstack, before perf stat. It also calls jcmd (for the symbol map), so it
    # has to clear the thread-dump window on one side and the counter window on the other.
    if [ "$pr_fired" = "0" ] && [ "$PR_SECS" -gt 0 ] \
       && [ $(( WARMUP - ($(date +%s) - t0) )) -le $(( PR_SECS + PERF_TOTAL + 45 )) ]; then
      pr_fired=1
      for h in $LAB_SERVERS; do
        $LAB_SSH "root@$h" "$PR_CMD" \
          > "${LAB_CAPTURE_DIR:-/tmp}/perfrec-$LABEL-run$i-$h.txt" 2>&1 &
        PERF_PIDS+=($!)
      done
    fi
    sleep 15
  done
  # ${ARR[@]+"${ARR[@]}"} -- bash 3.2 aborts on an unset array under `set -u`, and the empty case
  # is exactly the path taken when LAB_PERF_SECS is unset.
  for p in ${PERF_PIDS[@]+"${PERF_PIDS[@]}"}; do wait "$p" 2>/dev/null; done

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
  # ⚠️ The CLIENT, which no column has ever carried. `pilot-load-big` is annotated "Client CPU
  # peaked at 3% of a machine, so one suffices" -- a claim made in the same occupancy metric this
  # campaign has since shown cannot answer a capacity question, and the entire topology ladder
  # rests on it. If the generator host runs out first, every number above is a measurement of vm03
  # wearing a cluster's name.
  cli=""
  for h in $LAB_CLIENTS; do
    read -r cpct ceng ctpc <<<"$(lab_cpu_profile "$h" "$WINDOW")"
    cli="$cli$cpct/"
  done
  # Instructions per cycle, per server, from the capture fired inside the window above. Low IPC
  # beside a high `srv` is the signature of cores stalling rather than working -- the one reading
  # that distinguishes "no capacity left" from "capacity that cannot be reached".
  ipc=""
  for h in $LAB_SERVERS; do
    v=$(awk '/insn per cycle/{for(k=1;k<=NF;k++) if($k=="insn"){print $(k-1); exit}}' \
          "${LAB_CAPTURE_DIR:-/tmp}/perf-$LABEL-run$i-$h.txt" 2>/dev/null)
    ipc="$ipc${v:-nan}/"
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

  # Percentiles from the generator's own HdrHistograms, now ONE PER OPERATION KIND. Prometheus
  # carries only sum/count for latency; its bucketed histogram is correctly configured these days
  # but puts just seven buckets across 0.1-10 ms, measuring 37.7% high at p90 against these
  # histograms on the same population. See hdr.py's header for that comparison.
  PCTL=""
  if [ -n "$CAP_PID" ]; then
    wait "$CAP_PID" 2>/dev/null
    WIN_S=$(printf '%s' "$WINDOW" | sed 's/m/*60/;s/s//' | bc 2>/dev/null || echo 180)
    # ⚠️ EVERY percentile line, not `tail -1`. hdr.py now prints one line per operation kind
    # followed by the merged line, and taking the last would silently reduce the whole per-op
    # split back to the single blended number it exists to replace -- while still looking like
    # output. If you ever cap this again, cap it at the top, not the bottom.
    PCTL=$("$LAB_HDR_PYTHON" "$BENCH_DIR/hdr.py" "$CAP" "$((WARMUP - WIN_S))" "$WARMUP" 2>&1 \
            | grep -E "p50=" | sed 's/^ *//')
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
  printf '  run %d: %9s ops/s | flight %5s | mean %7s ms | put %6s | get %6s | rtt %6s | srv %%%s | core %s | cli %%%s | ipc %s | little %3s%% | repl %8s | cp %s | %6sM rows %-7s\n' \
    "$i" "$t" "$f" "$l" "$pu" "$ge" "$rtt" "$srv" "$cores" "$cli" "$ipc" "$err" "$rp" "${copies%%.*}" "$rw" "$ok"
  # On its own line: a percentile set is wider than the throughput row and wrapping it into that
  # row made both unreadable. Printed even for a discarded run — the tail is often WHY it was
  # discarded.
  # %s on a multi-line value would print one blob with the indent applied only to the first line,
  # so the PUT/GET/MERGED rows would not align under each other. Indent each line.
  [ -n "$PCTL" ] && printf '%s\n' "$PCTL" | sed 's/^/          /'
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
