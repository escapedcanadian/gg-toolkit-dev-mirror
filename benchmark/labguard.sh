#!/bin/bash
# Guards that decide whether a measurement is allowed to happen, and whether to believe it.
#
# Every one of these exists because of a specific way a measurement went wrong on the Power lab.
# None of them is defensive programming for its own sake; each cost a day or more before it existed.
# Sourced by bench.sh after lab.env.
#
# ⚠️ This file is run by `#!/bin/bash`, which on macOS is bash 3.2. Empty-array expansion under
# `set -u` errors there and does not in bash 5.x, so `${ARR[@]+"${ARR[@]}"}` is required and is not
# a style choice -- the unguarded form killed a sweep mid-run and stranded four generator processes.

lab_q() {
  # One Prometheus instant query -> a bare number, or nan. Never fails the caller: a monitoring
  # hiccup should discard a run, not abort a sweep.
  #
  # $2 = OPTIONAL evaluation time (epoch seconds). Default is the server's now, and for a
  # measurement that default is WRONG.
  #
  # ⚠️ NEVER READ A MEASUREMENT AT "NOW". The OTLP path from the generators into Prometheus lags
  # by up to ~2 minutes, and not evenly across processes. A rate() evaluated at wall-clock now
  # therefore covers a window whose most recent samples have not all arrived: the instances that
  # are behind contribute a partial rate or drop out of the expression altogether, and sum()
  # returns their share of the fleet as if it were the fleet. Measured 2026-12-09: a run whose
  # own histograms counted 49,960 ops/s read as 33,422 ops/s live, with 3 of 6 processes matching
  # -- and the SAME query, for the SAME instant, replayed minutes later returned 49,517 across all
  # 6. Nothing was wrong with the run; the question was asked too early.
  #
  # So a measurement passes the window's end explicitly and asks after ingestion has settled. That
  # also makes the figure reproducible: the query can be re-run next week and give the same answer,
  # which is how the lag was found at all.
  local args=(--data-urlencode "query=$1")
  [ -n "${2:-}" ] && args+=(--data-urlencode "time=$2")
  curl -s --max-time 15 "${args[@]}" "$LAB_PROM/api/v1/query" \
    | python3 -c "import json,sys
r=json.load(sys.stdin)['data']['result']
print(float(r[0]['value'][1]) if r else 'nan')" 2>/dev/null || echo nan
}

lab_cpu_profile() {
  # $1 = server host, $2 = rate window (e.g. 12m), $3 = OPTIONAL evaluation time (RFC3339 or epoch;
  # default now). The time argument is not decoration: it is how this gets tested against a window
  # whose answer is already known, and how the CPU figures for an OLD campaign can be re-derived
  # from Prometheus after the fact -- which was needed the day this was written, because every
  # campaign before it recorded the wrong quantity. Prints three fields:
  #     <percent of ONLINE logical CPU time busy>  <physical cores engaged>  <busy threads per core>
  # or "nan nan nan". Never fails the caller, for the same reason lab_q does not.
  #
  # ⚠️ WHY A PERCENT AND NOT A COUNT. This used to print
  # `sum(rate(node_cpu_seconds_total{mode!="idle"}))` raw -- busy logical CPUs -- under a column
  # headed `srv`, which reads irresistibly as a percentage and is not one. It was quoted as
  # "16% of 64 logical CPUs" in a written summary when the machine was at 25%. Worse, the
  # denominator MOVES: at SMT=4 only 32 CPUs are online, so the identical number means twice as
  # much. Dividing by the count of online CPUs makes the figure mean the same thing at any SMT.
  #
  # ⚠️ WHY NOT lparstat's physc, which is the obvious instrument and was the plan. These LPARs are
  # `type=Dedicated mode=Capped`, and on a dedicated partition physc is the ENTITLEMENT, not
  # consumption: measured 2026-12-07 on vm01, physc=8.00 at 100% idle AND physc=8.00 with 16
  # threads spinning. It never moves, so a physc column would have been a constant dressed as a
  # measurement. (On a SHARED partition it would mean what everyone expects. Ours are not.)
  #
  # So physical engagement is derived from the per-CPU series instead. Power allocates 8 CPU ids
  # per core regardless of SMT level (cpu0-7 -> core 0, cpu8-15 -> core 8; verified on the lab),
  # so `cpu // 8` is the core id at SMT=8, 4, 2 and 1 alike.
  #
  # `threads per core` is the figure that survives an SMT change: it says how much work each
  # PHYSICAL core carries, in units of hardware threads. Cores-engaged saturates at 8 on this
  # workload and discriminates nothing, but it is printed because a run that engages 3 cores
  # instead of 8 is a pinning fault, and that must not be invisible.
  curl -s --max-time 25 --data-urlencode \
    "query=sum by (cpu) (rate(node_cpu_seconds_total{instance=\"$1:9100\",mode!=\"idle\"}[$2]))" \
    ${3:+--data-urlencode "time=$3"} \
    "$LAB_PROM/api/v1/query" \
    | python3 -c "import json,sys,collections
r=json.load(sys.stdin)['data']['result']
if not r: print('nan nan nan'); raise SystemExit
per={int(x['metric']['cpu']):float(x['value'][1]) for x in r}
n=len(per); total=sum(per.values())
cores=collections.defaultdict(float)
for c,v in per.items(): cores[c//8]+=v
eng=sum(1 for v in cores.values() if v>0.05)
print('%.1f %d %.2f'%(100*total/n, eng, (total/eng) if eng else 0.0))" 2>/dev/null || echo "nan nan nan"
}

lab_finite() {
  # True only when $1 is a plain finite number.
  #
  # ⚠️ DO NOT replace this with an awk comparison. awk on this controller (BSD awk 20200816)
  # parses the string "nan" into a NaN and then returns TRUE for BOTH `<=` and `>=` against it,
  # which is not IEEE behaviour and is the opposite of safe:
  #
  #     awk -v r=nan -v t=1980000 'BEGIN{print (r+0 >= t)}'   ->   1
  #     awk -v r=nan -v f=495000  'BEGIN{print (r+0 <= f)}'   ->   1
  #
  # lab_q prints 'nan' for an empty result set or a failed curl, so every numeric gate built on
  # that idiom passed on a monitoring blip. Measured 2026-12-09: the c16w25 preload read nan,
  # passed its fill gate twice in 30s, announced "reached nan rows" having written almost nothing,
  # and left six generators running on vm03 for 3.5 hours. Match positively on digits instead.
  case "${1:-}" in
    *[0-9]*) ;;                   # must contain at least one digit
    *) return 1 ;;
  esac
  case "$1" in
    *[!0-9.eE+-]*) return 1 ;;    # and nothing that is not part of a number
  esac
  return 0
}

lab_active_generators() {
  # Every active generator unit across the estate, as "<host> <unit>" lines.
  #
  # ⚠️ A host that cannot be reached reports "<host> UNREACHABLE-PROBE", never silence. This
  # function used to send ssh's stderr to /dev/null and return its empty stdout, so a refused
  # connection was indistinguishable from a quiet machine -- a failed probe read as a reassuring
  # answer. On 2026-12-09 vm03's sshd started resetting connections under load at the exact moment
  # six generators were starting; the quiet check could not reach it, reported quiet, and the
  # campaign carried on into a point it then lost. The remote prints a sentinel last, so presence
  # of the sentinel is what proves the probe ran.
  # ⚠️ The monitor is excluded, deliberately. It runs Prometheus and Kafka in Docker, never a
  # generator, and it does not accept this key for root -- so while it sat in the probe list every
  # check quietly failed on one host and called the silence "quiet". That is the very confusion
  # the sentinel above exists to end, so the host that can never answer is not asked.
  local h out
  for h in $LAB_ALL_HOSTS; do
    [ "$h" = "${LAB_MONITOR:-}" ] && continue
    out=$($LAB_SSH "root@$h" \
      'systemctl list-units "gridgain-datagen-*" --state=active --no-legend --plain 2>/dev/null | awk "{print \$1}"; echo __PROBED__' \
      2>/dev/null)
    case "$out" in
      *__PROBED__*) printf '%s\n' "$out" | grep -v '^__PROBED__$' | grep . | sed "s|^|$h |" ;;
      *) echo "$h UNREACHABLE-PROBE" ;;
    esac
  done
}

lab_require_quiet() {
  # A HARD STOP, not a discard.
  #
  # A leaked generator does not fail anything: throughput stays plausible, spreads stay tight, and
  # Little's law still passes. It simply rescales every number, invisibly, because metric selectors
  # are per run id. One such run added ~35,000 ops/s for 4h31m before anyone noticed, and a second
  # incident stranded four processes at ~300% CPU each when a teardown reported success without
  # stopping them. Checking the machines is the only reliable signal -- the run record is not
  # evidence, in either direction.
  local found; found=$(lab_active_generators)
  if [ -n "$found" ]; then
    case "$found" in
      *UNREACHABLE-PROBE*)
        echo "  ABORT: a host could not be probed, so the estate cannot be shown to be quiet." ;;
      *)
        echo "  ABORT: generators already running — every measurement would include their load:" ;;
    esac
    printf '    %s\n' "$found"
    echo "  Recover with: for u in \$(systemctl list-units 'gridgain-datagen-*' --state=active" \
         "--no-legend --plain | awk '{print \$1}'); do systemctl stop \"\$u\"; done"
    return 1
  fi
  return 0
}

lab_region_pct() {
  # Percent of the data region in use, max across nodes. With persistence off this is a hard wall:
  # Ignite fails writes with IgniteOutOfMemoryException rather than degrading, and both nodes of the
  # Power lab halted that way once.
  #
  # ⚠️ SCOPED TO service_name. Unscoped, this max() ranged over EVERY cluster reporting to this
  # Prometheus. On 2026-11-18 a second, idle cluster (pilot-a2 on the four 1-core LPARs) sat at
  # 22.5% while ours was at 10-13%, so the "region holds 22% of pages" line printed in every run log
  # for weeks was a foreign cluster's number. It never discarded a run -- 22% is far below the 80%
  # limit -- but a busy neighbour would have failed our healthy runs with no hint as to why.
  lab_q "max(100*io_dataregion_default_OffheapUsedSize{service_name=\"$LAB_CLUSTER\"}/io_dataregion_default_MaxSize{service_name=\"$LAB_CLUSTER\"})" \
    | python3 -c "import sys; v=sys.stdin.read().strip(); print(int(float(v)) if v not in ('','nan') else 0)"
}

lab_client_rtt() {
  # The kernel's MINIMUM observed TCP round trip to the cluster, in ms, from the first client.
  #
  # minrtt and not rtt: the smoothed `rtt` is inflated by delayed ACKs (ato:40) and read ~0.12 ms on
  # a path whose whole application `get` was 0.081 ms -- it cannot be a network round trip. minrtt
  # is the fastest the kernel actually saw, which is the floor of the wire and the number a latency
  # decomposition needs.
  #
  # ⚠️ Match `minrtt:` specifically. A naive /rtt:[0-9.]+/ also matches `rcv_rtt:` (seen at 244 ms)
  # and reported a 72 ms average for a sub-millisecond path.
  local h; h=$(echo $LAB_CLIENTS | awk '{print $1}')
  $LAB_SSH "root@$h" \
    "ss -ti state established '( dport = :$LAB_CLIENT_PORT )' 2>/dev/null | grep -oE 'minrtt:[0-9.]+' | cut -d: -f2" \
    2>/dev/null | python3 -c "
import sys
v=[float(x) for x in sys.stdin.read().split() if x]
print(f'{sum(v)/len(v):.3f}' if v else 'nan')" 2>/dev/null || echo nan
}

lab_reset_cache() {
  # Empty the dataset so each data point starts from the same place.
  #
  # Three things here are load-bearing, all learned the hard way:
  #   - JAVA_HOME. control.sh does not inherit one over ssh and exits with a help message about
  #     downloading a JDK; piping that to /dev/null made the reset a silent no-op.
  #   - --host/--port. Without them control.sh reports "Connection to cluster failed", because the
  #     node binds its advertised address rather than loopback.
  #   - the POST-CONDITION is the cache being gone, NOT the region shrinking. Destroying a cache
  #     does not return its pages to the data region: OffheapUsedSize stays at the high-water mark
  #     and is reused. An earlier version asserted region occupancy and failed a sweep at 16% with
  #     the cache correctly destroyed.
  #
  # `--cache destroy` reports "have been stopped: <name>" and exit 0 whether or not the cache
  # existed, so its output is not an existence check. `--cache list` is.
  local h; h=$(echo $LAB_SERVERS | awk '{print $1}')
  $LAB_SSH "root@$h" "JAVA_HOME=$LAB_JAVA_HOME $LAB_CONTROL \
      --host $h --port $LAB_CONTROL_PORT --cache destroy --caches $LAB_CACHE --yes" >/dev/null 2>&1
  sleep 5
  local caches
  caches=$($LAB_SSH "root@$h" "JAVA_HOME=$LAB_JAVA_HOME $LAB_CONTROL \
             --host $h --port $LAB_CONTROL_PORT --cache list '.*'" 2>&1)
  if printf '%s' "$caches" | grep -qi "$LAB_CACHE"; then
    echo "  [reset] FAILED — the $LAB_CACHE cache still exists after destroy"
    return 1
  fi
  echo "  [reset] cache destroyed; region holds $(lab_region_pct)% of pages (reused, not leaked)"
  return 0
}
