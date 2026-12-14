#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# PHASE 3 -- NODES x CORES, RE-MEASURED ON THE SETTLED JVM.
#
#   ./run-topology.sh plan              print the arms and the lab time, change nothing
#   ./run-topology.sh probe             run every read-only guard against the LIVE cluster and
#                                       report pass/fail, changing nothing. Run this first: it is
#                                       the only way to find out that a guard false-PASSES before
#                                       it is the thing standing between you and a wasted day.
#   ./run-topology.sh run               every arm, in order, unattended (~8 h)
#   ./run-topology.sh run T2x4 T4x2     only these arms, in the order given
#
#   ARMS="..." ./run-topology.sh plan   a different arm table entirely (see the ARMS block below;
#                                       always `plan` an override first -- it validates the table
#                                       and prints what the lab would actually be asked to do)
#
# WHY THIS EXISTS. Every topology number in the report was measured with the cluster templates'
# shipped `host_jvm_opts`:
#
#     -Xms2g -Xmx2g -XX:MaxDirectMemorySize=1g -Xgcthreads1 -DIGNITE_WAL_MMAP=false
#
# That is all three settled-JVM findings absent at once -- one collector thread, a 2 GiB heap
# instead of 8, and the memory-mapped WAL off -- and the JVM campaign then moved p99.9 from ~23 ms
# to ~1.2 ms. The throughput claims survive that (the settled JVM is worth +1.9% throughput, which
# does not overturn "2 cores per node is worth 1.54x"). EVERY TAIL CLAIM IS VOID, and the headline
# casualty is "at constant CPU, fewer fatter JVMs give better p99, more thinner ones better p99.9"
# -- plausibly an -Xgcthreads1 artefact that INVERTS once the collector has eight threads.
# See PHASE3-PLAN.md for the full scoping. ⚠️ Confirmed live, not inferred: `jvmswitch.sh status`
# on 2026-12-05 shows the deployed cluster on Semeru with exactly those three flags.
#
# ⚠️ THIS SCRIPT DEPLOYS. That is the whole reason it exists rather than another ARMS_FILE.
# gcvm25.sh discovers nodes with `ls -d $CONF/node-*` and never deploys, so it cannot change the
# node count. Here the cluster is torn down and rebuilt between arms, which means:
#
#   - every runtime edit is WIPED by the redeploy -- WAL path, mmap, JVM flags, GC logging. They
#     are re-applied per arm by `gcvm25.sh stage`, which is what that mode is for, and
#     verify_cmdline inside it refuses to leave an arm staged on the wrong flags.
#   - a fresh deploy comes up on SEMERU with -Xgcthreads1, so an arm whose staging silently failed
#     would look exactly like a topology result. The stage is not optional and its exit code is
#     checked.
#   - the return snapshot is per arm. gg8102-baseline holds power-demo's FOUR node.env files and
#     is not a return path for a two-node cluster, so each arm saves its own first.
#
# ⚠️ THE pmem WAL CAPS HOW MANY NODES SHARE A MACHINE, AND THE CAP IS NOW A SETTING. /mnt/pmem is
# 1,875 MiB usable and the WAL ring is PER NODE at 64 MiB a segment, so at the default 10 segments
# (641 MiB) two nodes fit and four do not. The five arms BELOW are all at the default and so are
# capped at 2 per machine, which is why they test the "more thinner JVMs" claim's DIRECTION across
# a 2x change in JVM count rather than its full range.
#
# That cap was a hard limit when this file was written (2026-12-05: keep the exact shipping base
# rather than hand-patch a WAL to make a packed arm fit, because a hand-patched node is an
# unmeasured variable with no control). It is now `host_storage.wal_segments` on the cluster
# template -- schema v36 -- so a packed arm is reachable by CONFIGURATION, which deploy and
# teardown reproduce like everything else. 8 nodes a machine needs 3 segments (1,538 MiB).
# ⚠️ It still is not free: a shorter ring rotates into the archive more often, so an arm that
# changes it has changed two things at once and needs its own same-segments control before any
# number from it is compared with an arm at 10.
#
# ⚠️ WHAT MUST BE HELD, OR THE CAMPAIGN MEASURES NOTHING. All four are in the arm table or the
# config, none is left to chance:
#   total heap      -- 2-node arms -Xmx16g, 4-node arms -Xmx8g. Leaving 8g on both would give the
#                      4-node arms twice the heap at "constant CPU".
#   total region    -- 2-node arms get a 12 GiB region against the 4-node arms' 6 GiB each. Equal
#                      per-node regions would halve the 2-node arms' total and they would page-
#                      replace for a reason that has nothing to do with JVM count.
#   striped pool    -- tracks PHYSICAL cores per node (4/2/8/4). 8 beats 16 beats 64 by 8x, so a
#                      copied `striped: 2` on the 8-core arm would halve it and read as topology.
#   ops in flight   -- the ladder runs four rungs on every arm so the two CPU budgets can be
#                      compared at MATCHED ops per core, never at a single absolute load.
#
# ⚠️ READ EVERYTHING AGAINST THE BRACKET. T4x2 opens and T4x2B closes, both the shipping
# arrangement, both fully redeployed. The gap between them is this campaign's noise floor -- it
# prices the deploy, not just the clock -- and anything inside it is a tie.
# ---------------------------------------------------------------------------------------------
set -uo pipefail

# ---------------------------------------------------------------------------------------------
# ⚠️ THE CONTROLLER IS A LAPTOP, AND A SLEEPING LAPTOP IS NOT A SLOW ONE.
#
# This cost a whole night on 2026-12-05/06 and was misdiagnosed three times as VPN instability,
# because every symptom it produces is a network symptom:
#
#   19:45  campaign dies, "lab unreachable"            -- idle sleep
#   21:42  campaign dies 5 min after launch            -- idle sleep
#   23:04  58 MB scp runs at 58 KB/s, "lost connection"-- slept mid-transfer; the file arrived
#          intact, 60456047 bytes, gzip -t clean, and scp still returned exit 1
#   00:45  campaign makes no progress for 6h22m        -- asleep; the first arm is stamped three
#                                                         minutes after the machine woke
#   07:19  warm-up returns 'nan ops/s'                 -- slept 89s into a 300s run
#
# macOS holds only "Prevent sleep while display is on" by default, so the machine sleeps the
# moment the display does. The VPN disconnects with it, which is why this looks like the tunnel
# every single time. `pmset -g log | grep "Entering Sleep"` is the one question that settles it,
# and it is worth asking BEFORE blaming the network on any run that spans an idle period.
#
# So: re-exec under caffeinate rather than asking an operator to remember it at 1am. -i prevents
# idle sleep, -s prevents sleep on mains. ⚠️ Neither survives the LID CLOSING -- leave it open.
if [ "${1:-}" = "run" ] && [ -z "${TOPO_AWAKE:-}" ]; then
  if command -v caffeinate >/dev/null 2>&1; then
    echo "  keeping the machine awake: caffeinate -i -s (an idle sleep suspends this campaign)"
    # ⚠️ Absolute path, and `bash` explicitly. caffeinate execs its argument directly: it does not
    # search the working directory the way `bash run-topology.sh` does, and it will not run a file
    # without the exec bit. Getting either wrong fails as "No such file or directory", naming the
    # script, from inside the one line meant to make the campaign more reliable.
    TOPO_AWAKE=1 exec caffeinate -i -s bash \
      "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" "$@"
  fi
  echo "ABORT: no caffeinate on this machine, so nothing can stop an idle sleep from suspending"
  echo "       an 8-hour campaign mid-rung. That does not fail loudly -- it produces 'nan ops/s'"
  echo "       and timestamps that look like a slow lab."
  exit 1
fi

# Mains, for the same reason. ⚠️ caffeinate keeps a battery-powered laptop AWAKE, which is a
# faster way to flatten it, and a machine that dies at hour six loses the campaign outright --
# there is no resuming from a powered-off controller. Override deliberately if you must.
if [ "${1:-}" = "run" ] && [ "${ALLOW_BATTERY:-0}" != "1" ]; then
  case "$(pmset -g ps 2>/dev/null | head -1)" in
    *"AC Power"*) echo "  on mains" ;;
    *) echo "ABORT: this machine is on BATTERY. A five-arm campaign runs about 8 hours with the"
       echo "       display asleep and the CPU held awake; a controller that powers off mid-run"
       echo "       loses every arm, and unlike a dropped tunnel there is nothing to resume from."
       echo "       Plug it in, or re-run with ALLOW_BATTERY=1 if you have measured the margin."
       pmset -g ps 2>/dev/null | sed -n '2p' | sed 's/^/       now: /'
       exit 1 ;;
  esac
fi
# ---------------------------------------------------------------------------------------------

MODE=${1:-}
case "$MODE" in
  plan|run|probe) shift ;;
  *) echo "usage: run-topology.sh [plan|probe|run] [--from ARM] [arm ...]"
     echo "ABORT: unknown mode '${MODE:-}' -- nothing has been touched."
     exit 1 ;;
esac

# --from ARM: that arm and EVERY ARM AFTER IT, in the table's own order.
#
# ⚠️ Why this exists rather than "just list the remaining arms". A campaign that loses the lab
# mid-flight (the VPN dropped twice in two hours on 2026-12-05, once five minutes after launch)
# leaves four arms to re-run, and listing them by hand is where the order goes wrong -- T4x2B is a
# REPEAT of T4x2 and exists only to price the drift between the first arm and the last, so an
# operator who retypes the remainder and drops it, or reorders it, silently destroys the control
# that makes the whole campaign interpretable. Deriving the tail from $ARMS cannot do that.
#
# Resolved AFTER $ARMS is defined; this only records the request.
FROM=""
if [ "${1:-}" = "--from" ]; then
  FROM=${2:-}
  [ -n "$FROM" ] || { echo "ABORT: --from needs an arm name."; exit 1; }
  shift 2
fi
ONLY="$*"

B="$(cd "$(dirname "$0")" && pwd)"
P="$(dirname "$B")"
CFG="src/main/resources/demo-config-lpar-pilot.yaml"
# Overridable so a sweep that invokes this script once PER RUNG does not have each invocation
# overwrite the last one's harvested gc logs and snapshots under the same arm name.
OUTROOT="${OUTROOT:-$B/topo-out}"
LOGDIR="$OUTROOT/logs"

# ⚠️ THE SAME DISEASE, one directory over. perf and jstack captures are named only for the arm and
# rung -- perf-TOPO-T2x8-c48-run1-<host>.txt -- and every lab.env.* defaults LAB_CAPTURE_DIR to one
# FLAT shared cache. So two campaigns that measure the same arm at the same rung write the same
# filenames, and the second silently destroys the first.
#
# That is not hypothetical. On 2026-12-08 the JDK-25 re-baseline re-ran T2x8 at c1 and c48 and
# overwrote the JDK-17 stall counters and EVERY JDK-17 thread dump -- the raw evidence behind the
# barrier and thread-state analysis. The derived numbers survived only because they had already
# been written into charts and a report; nothing in the harness noticed or warned. The gc logs and
# snapshots were already protected (that is what OUTROOT above is for); the captures were missed
# because they live outside OUTROOT.
#
# ⚠️ They stay OUT of OUTROOT deliberately. The HDR files beside them run 45-70 MB per point, and
# OUTROOT sits inside the repo working tree where harvested logs and charts do get committed.
# Namespacing the cache keeps multi-hundred-MB captures out of git while making a collision
# impossible. The tag is the OUTROOT path RELATIVE TO benchmark/, flattened -- run-curve.sh invokes
# this script once per rung with OUTROOT=<base>/c$r, so a bare basename would be "c48" for every
# campaign and would collide exactly as before.
CAPTAG=${OUTROOT#"$B"/}
CAPTAG=${CAPTAG#/}
CAPTAG=$(printf '%s' "$CAPTAG" | tr -c 'A-Za-z0-9._-' '-')
LAB_CAPTURE_DIR="${LAB_CAPTURE_DIR:-$HOME/.cache/gridgain-bench/hdr/$CAPTAG}"
export LAB_CAPTURE_DIR
mkdir -p "$LAB_CAPTURE_DIR" || { echo "cannot create capture dir $LAB_CAPTURE_DIR" >&2; exit 1; }

SRV1=129.40.56.124
SRV2=129.40.56.120
CLIENT=129.40.56.115
MONITOR=129.40.56.113
INFRA_SRV=power-two
INFRA_GEN=power-gen
GEN=pilot-load-big
LAB_OUTPUT="build/gridgain/out-lpar"

# How many generator PROCESSES the config will deploy: host_instances_per_host on the load
# element, times the number of zones (hosts) in the infrastructure it names. Prints the number,
# or nothing with a non-zero exit if either value cannot be read -- never a guess, because the
# caller feeds this to bench.sh's fleet gate and a wrong number there either aborts a good arm
# or waves through a point measured with part of the fleet.
gen_instances(){
  python3 -I - "$P/$CFG" "$GEN" <<'PY'
import re, sys
path, name = sys.argv[1], sys.argv[2]
text = open(path).read()

def block(key):
    m = re.search(r'(^  ' + re.escape(key) + r':\n)(.*?)(?=^  [a-zA-Z0-9_-]+:$|^[a-zA-Z0-9_-]+:$|\Z)',
                  text, re.S | re.M)
    return m.group(2) if m else None

el = block(name)
if el is None:
    sys.exit(1)
m = re.search(r'^    host_instances_per_host:\s*(\d+)\s*$', el, re.M)
if not m:
    sys.exit(1)
per_host = int(m.group(1))

m = re.search(r'^    infrastructure:\s*(\S+)\s*$', el, re.M)
if not m:
    sys.exit(1)
infra = block(m.group(1))
if infra is None:
    sys.exit(1)
zones = re.findall(r'^    - (\S+)\s*$', infra, re.M)
if not zones:
    sys.exit(1)

print(per_host * len(zones))
PY
}

SSHOPT="-i $HOME/.ssh/gridgain-demo -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"

# The settled JVM, minus the heap, which is per arm. Phase 1 settled the collector and thread
# count; Phase 2 settled the checkpoint interval at GridGain's default, so no property is set here.
# ⚠️ -Xmn is DELIBERATELY ABSENT. It was the single biggest OpenJ9 lever and under Parallel it
# trades p99.9 against time-to-full-GC; the settled recommendation does not carry it.
# ⚠️ Overridable ONLY so an attribution run can add -XX:+PreserveFramePointer, which perf needs to
# walk Java frames. It costs a little throughput and it is NOT the settled configuration, so a run
# that sets it is for naming code, never for quoting a number. The default is the settled JVM.
PARFLAGS="${PARFLAGS:--XX:+UseParallelGC -XX:ParallelGCThreads=8}"

# Ops in flight = 6 generator processes x the rung's `concurrency`. The knee is 3 operations in
# flight per PHYSICAL core, so these four rungs straddle it on both budgets and give three
# matched-ops-per-core pairs between them:
#       rung   in flight    8-core arms      16-core arms
#          2          12    1.5 ops/core     0.75 ops/core
#          4          24    3.0  <- knee     1.5
#          8          48    6.0              3.0  <- knee
#         16          96   12.0              6.0
#
# Overridable so a run under a time limit can go DESCENDING -- `RUNGS="16 8 4 2"`. The order is not
# cosmetic: the drift-control repeat follows the FIRST rung (see `first=` below), and every finished
# rung is a complete datapoint against a baseline. Descending therefore degrades gracefully -- walk
# away after one rung and you still have the hardest one, measured and comparable. Ascending does
# not: it spends the first hour on the rungs that discriminate least.
RUNGS="${RUNGS:-2 4 8 16}"

# ⚠️ 900 s, not sweep-lpar.sh's 300. Checkpoints fire every 180 s, so a 300 s run holds 1.67 of
# them and scores an arm partly on whether it happened to catch a burst. That artefact has already
# fooled this lab once, when 3-minute runs held exactly one checkpoint and p99 turned out to be a
# property of the run length. 900 s holds five whole checkpoints on every arm.
RUN_SECS=900
RUN_WIN=12m
RUNS_PER_RUNG=1          # the T4x2/T4x2B bracket is the noise floor, not repeats within an arm
WARM_SECS=300
WARM_WIN=3m

# name | config entry | instance | nodes/host | total nodes | phys cores/node | heap
#
# Overridable, so a campaign that asks a different question does not need this file edited. The
# columns are the whole contract -- `validate_arms` below checks every one of them before anything
# is deployed, because a table supplied from outside is the one input nobody proof-reads:
#
#   ARMS="
#   C4x1 |t4x1     |t4x1     |2|4 |1|-Xms8g -Xmx8g
#   C16x1|t16x1    |t16x1    |8|16|1|-Xms2g -Xmx2g
#   " ./run-topology.sh plan
#
# ⚠️ FOUR THINGS MUST MOVE TOGETHER and only the first is in this table. `nodes/host` and
# `cores/node` are checked against the live masks by verify_cores, but the config entry must
# separately carry a matching `host_cpus_per_node` (LOGICAL: physical x SMT 8), a `striped` pool
# equal to PHYSICAL cores per node, a per-node data region that holds TOTAL region constant across
# arms, and -- once more than two nodes share a machine -- a `host_storage.wal_segments` small
# enough that the ring fits the WAL device. Run `plan` and read the table back before trusting it.
ARMS="${ARMS:-
T2x4  |t2x4      |t2x4      |1|2|4|-Xms16g -Xmx16g
T4x2  |power-demo|power-demo|2|4|2|-Xms8g -Xmx8g
T2x8  |t2x8      |t2x8      |1|2|8|-Xms16g -Xmx16g
T4x4  |t4x4      |t4x4      |2|4|4|-Xms8g -Xmx8g
T4x2B |power-demo|power-demo|2|4|2|-Xms8g -Xmx8g
}"

# ⚠️ Every cluster entry that could be ENABLED in the config, not just the ones this campaign runs.
# select_arm turns the whole list off and the current arm back on, so an entry missing from here is
# one nobody disables -- a second cluster left running beside the arm, competing for the machine and
# never torn down. The entries named by $ARMS are folded in automatically, so an override that
# introduces a new entry cannot forget it; an entry that exists in the config but appears in no arm
# still has to be listed.
#
# ⚠️ THAT LIST USED TO BE A LITERAL, AND IT WENT STALE EXACTLY AS THE PARAGRAPH ABOVE PREDICTED.
# It read `t2x4 t2x8 t4x4 power-demo`. The cores-per-JVM campaign added t4x1, t4x1w3, t4x3 and
# t16x1 to the config through its own arm table, so when a later campaign switched back to the
# T table, nothing turned t16x1 off: validateDemoConfiguration refused with "cluster 't2x8' and
# cluster(s) t16x1 are all deployed to host infrastructure 'power-two'", and the client JVM A/B
# died at its first deploy (2026-12-14). A hand-maintained list of what is in a file is a copy of
# that file, and copies drift.
#
# Derive it from the config instead: every cluster on the SAME host infrastructure as the arms
# this campaign runs. That is precisely the set the toolkit's own one-cluster-per-infrastructure
# rule can collide over, so it cannot be short, and it cannot touch clusters on other
# infrastructures (pilot-a2 on power-small is a live neighbour and must be left alone).
if [ -n "${ALL_ENTRIES:-}" ]; then
  echo "  ALL_ENTRIES overridden: $ALL_ENTRIES"
else
  # ⚠️ The arm entries go in as ARGUMENTS, not on stdin: `python3 -` takes its PROGRAM from stdin,
  # which is what the heredoc is. Piping the entries in as well silently fed the script an empty
  # entry set, and the first version of this aborted with "could not resolve an infrastructure".
  ALL_ENTRIES=$(
    python3 - "$P/$CFG" \
      $(printf '%s\n' "$ARMS" | grep '|' | awk -F'|' '{gsub(/ /,"",$2); print $2}') <<'EOPY'
import io, re, sys
want = {a for a in sys.argv[2:] if a}
s = io.open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^clusters:\n((?:(?:  \S.*|    .*|      .*|        .*|\s*#.*)?\n)*)', s, re.M)
if not m:
    sys.exit("no 'clusters:' block in %s" % sys.argv[1])
infra = {}
for bm in re.finditer(r'^  ([A-Za-z0-9_-]+):\n((?:(?:    .*|\s*#.*)?\n)*)', m.group(1), re.M):
    i = re.search(r'^    infrastructure:\s*"?([\w-]+)"?', bm.group(2), re.M)
    if i:
        infra[bm.group(1)] = i.group(1)
missing = sorted(want - set(infra))
if missing:
    sys.exit("arm table names cluster(s) %s, which the config does not define" % ", ".join(missing))
targets = {infra[e] for e in want}
if not targets:
    sys.exit("could not resolve an infrastructure for any arm entry -- refusing to guess")
print(" ".join(sorted(n for n, i in infra.items() if i in targets)))
EOPY
  ) || { echo "ABORT: could not derive ALL_ENTRIES from $CFG (see the error above)" >&2; exit 1; }
  echo "  ALL_ENTRIES (derived): $ALL_ENTRIES"
fi

# Resolve --from into the arm list it means. ⚠️ An unknown name must ABORT, not silently select
# nothing: `--from T4X4` (wrong case) resolving to an empty list would start a campaign that runs
# no arms, print "ALL ARMS DONE", and leave an operator believing four arms had been measured.
if [ -n "$FROM" ]; then
  ARM_NAMES=$(printf '%s\n' "$ARMS" | grep '|' | awk -F'|' '{gsub(/ /,"",$1); print $1}')
  case "
$ARM_NAMES
" in *"
$FROM
"*) ;; *) echo "ABORT: --from '$FROM' is not an arm. Known arms: $(echo $ARM_NAMES)"; exit 1 ;; esac
  ONLY=$(printf '%s\n' "$ARM_NAMES" | awk -v f="$FROM" 'f==$1{go=1} go' | tr '\n' ' ')
  echo "  --from $FROM  =>  running: $ONLY"
fi

say(){ echo; echo "######## $* ########"; date -u +'%Y-%m-%dT%H:%M:%SZ'; }

# ⚠️ Every abort prints the command that resumes the campaign where it stopped. Without it the
# operator reconstructs the remaining arm list by hand, which is exactly how T4x2B -- the drift
# control, and the only thing that prices eight hours of lab movement -- gets dropped from a
# re-run. CURRENT_ARM is set by run_arm; before the first arm there is nothing to resume from.
CURRENT_ARM=""
die(){
  echo
  echo "ABORT: $*" >&2
  [ -n "$CURRENT_ARM" ] && {
    echo >&2
    echo "  Resume this campaign, from this arm onward, with:" >&2
    echo "      ./run-topology.sh run --from $CURRENT_ARM" >&2
    echo "  ⚠️ First check what this arm left behind: it is NOT torn down, deliberately, so the" >&2
    echo "     failure can be investigated -- and a resume will refuse on require_clean until it is." >&2
  }
  exit 1
}

# ⚠️ SMT must be restored on EVERY exit path, not just the happy one. A run interrupted at the
# keyboard, or killed when the controller's lid closes, leaves the machines at a reduced SMT that
# nothing downstream complains about -- the next cluster starts fine and simply scores wrong. That
# is the whole hazard, so it is handled by a trap rather than by remembering.
#
# Deliberately best-effort and non-fatal: if the trap fires because the LINK died, the restore
# cannot work either, and dying inside the trap would replace a clear message with a confusing one.
# It says so loudly instead, naming the command to run by hand.
# ⚠️ Does its own ssh rather than calling set_smt, for two reasons learned on 2026-12-07. set_smt
# can die(), and a die() inside an EXIT trap ends the trap early -- so the SECOND host would never
# be restored. And the first version called it as `set_smt 8 >/dev/null 2>&1`, which swallowed that
# die's message, so the restore ran, half-worked, and reported nothing at all. A safety net that
# cannot explain itself is not one.
restore_smt_on_exit(){
  local rc=$? h got bad=0
  [ "${LAB_SMT:-8}" = "8" ] && exit $rc
  echo >&2
  for h in "$SRV1" "$SRV2"; do
    got=$(ssh -n $SSHOPT root@"$h" "ppc64_cpu --smt=8 >/dev/null 2>&1; ppc64_cpu --smt 2>&1 | tr -d ' '" 2>/dev/null)
    case "$got" in
      "SMT=8") echo "  ok   $h: SMT restored to 8" >&2 ;;
      *)       bad=1; echo "  ⚠️ $h: SMT reads '${got:-<unreachable>}', NOT restored" >&2 ;;
    esac
  done
  [ "$bad" = "1" ] && {
    echo "     A server left below SMT=8 breaks nothing and silently skews the NEXT measurement" >&2
    echo "     taken on this lab. Put it back by hand:" >&2
    echo "         ssh root@$SRV1 ppc64_cpu --smt=8 ; ssh root@$SRV2 ppc64_cpu --smt=8" >&2
  }
  exit $rc
}
trap restore_smt_on_exit EXIT INT TERM
# ⚠️ `-n` is load-bearing, not tidiness. Without it ssh reads its own stdin to forward to the
# remote, and it inherits whatever stdin it is called under -- including, on 2026-12-06, the arms
# table the campaign loop was reading from. One arm ran, ssh swallowed the other four rows, and
# the loop hit EOF and printed "ALL ARMS DONE" with exit 0. Command substitution does not protect
# you: `$(sshx ...)` captures stdout and leaves stdin alone. No caller here feeds ssh on stdin.
sshx(){ local h=$1; shift; ssh -n $SSHOPT root@"$h" "$@" 2>&1 | grep -v '^Warning: Permanently added'; }

field(){ echo "$1" | awk -F'|' -v n="$2" '{gsub(/^ +| +$/,"",$n); print $n}'; }

want_arm(){ [ -z "$ONLY" ] && return 0; case " $ONLY " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# ⚠️ Checked BEFORE anything is deployed, and in `plan` as well as `run`. $ARMS is an input now,
# and a malformed row does not fail where it was written -- it fails in the middle of the arm that
# uses it, hours in, after the previous arms have been measured and torn down. Worse, several of
# these mistakes do not fail at all: a `total` that disagrees with `nodes/host` prices the licence
# demand and the ops-per-core axis off a node count the lab never ran, and every number the arm
# produces is then real and mislabelled. That is the failure this file exists to prevent, so the
# table is proof-read mechanically rather than by the operator who just typed it.
#
# ⚠️ A heredoc redirect, NOT `printf | while read`. The pipe puts the loop in a subshell and
# `seen` dies with it, so duplicate arm names would go undetected -- and two arms sharing a name
# share an output directory, a generated arms file and a return snapshot, so the second silently
# overwrites the first's results.
validate_arms(){
  local row name entry instance per_host total cores heap seen="" rows machines n=0
  machines=$(echo "$SRV1 $SRV2" | wc -w | tr -d ' ')
  rows=$(printf '%s\n' "$ARMS" | grep '|' || true)
  [ -n "$rows" ] || die "the arms table holds no rows (every row must contain '|').
     Set ARMS to a table of 'name|entry|instance|nodes per host|total nodes|physical cores per node|heap',
     or unset it to run the five shipped arms."
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    n=$(( n + 1 ))
    local nf; nf=$(echo "$row" | awk -F'|' '{print NF}')
    [ "$nf" = 7 ] || die "arms row $n has $nf field(s), not 7:
       $row
     Columns: name|entry|instance|nodes per host|total nodes|physical cores per node|heap"

    name=$(field "$row" 1);  entry=$(field "$row" 2);  instance=$(field "$row" 3)
    per_host=$(field "$row" 4); total=$(field "$row" 5); cores=$(field "$row" 6); heap=$(field "$row" 7)

    # The first three become file names -- lab.env.topo-$name, arms-topo-$name.sh, $OUTROOT/$name,
    # the snapshot topo-$name and a path under /opt/gridgain-demo/$instance. A space or a slash
    # here does not fail; it writes somewhere nobody looks.
    for pair in "name:$name" "entry:$entry" "instance:$instance"; do
      case "${pair#*:}" in
        "") die "arms row $n ($name) has an empty '${pair%%:*}' column:
       $row" ;;
        *[!A-Za-z0-9_-]*) die "arms row $n: '${pair%%:*}' is '${pair#*:}', which is not a bare name.
     These become file and directory names (lab.env.topo-, arms-topo-, \$OUTROOT/, the return
     snapshot, /opt/gridgain-demo/<instance>), so only letters, digits, '-' and '_' are allowed." ;;
      esac
    done

    case " $seen " in *" $name "*) die "arms row $n repeats the arm name '$name'.
     Two arms with one name share \$OUTROOT/$name, arms-topo-$name.sh and the return snapshot
     topo-$name, so the second would overwrite the first's results and the campaign would report
     both as measured. Name the repeat differently -- the shipped bracket uses T4x2 and T4x2B." ;; esac
    seen="$seen $name"

    for pair in "nodes per host:$per_host" "total nodes:$total" "physical cores per node:$cores"; do
      case "${pair#*:}" in
        ''|*[!0-9]*) die "arms row $n ($name): '${pair%%:*}' is '${pair#*:}', which is not a whole number:
       $row" ;;
      esac
      [ "${pair#*:}" -ge 1 ] || die "arms row $n ($name): '${pair%%:*}' is ${pair#*:}; it must be at least 1."
    done

    # ⚠️ The arithmetic the whole campaign is indexed by. `total` drives the licence demand
    # (total x cores x 8 logical CPUs), the core mask check and ops per physical core; `per_host`
    # drives the deploy. If they disagree the arm still runs, still produces numbers, and labels
    # them with a topology that was never on the lab.
    [ "$total" -eq $(( per_host * machines )) ] || die "arms row $n ($name): $per_host node(s) per host across $machines machine(s) is $(( per_host * machines )) nodes, but the table says $total.
     The arm would deploy one topology and be scored as another -- the licence demand, the core
     mask check and every ops-per-core figure are all computed from the total."

    case "$heap" in
      *-Xmx*) ;;
      *) die "arms row $n ($name): the heap column is '$heap', which names no -Xmx.
     Total heap is held CONSTANT across arms (2-node arms -Xmx16g, 4-node arms -Xmx8g); an arm
     without one silently runs the deployed default and is not comparable with the others." ;;
    esac

    # ⚠️ NOT a check that $entry is in $ALL_ENTRIES -- the union above puts it there, so such a
    # check could never fail, and a guard that cannot fail is the expensive kind. This asks the
    # question that is still open: does the entry EXIST? set-element.py matches `^  <name>:` and
    # exits non-zero when it does not, which today happens inside the arm, after the previous arms
    # have been measured and torn down. The same pattern is used here so the two cannot disagree.
    grep -qx "  $entry:" "$P/$CFG" || die "arms row $n ($name): no cluster entry '$entry' in $CFG.
     select_arm enables it by name before deploying, so the arm would fail there -- mid-campaign,
     with every earlier arm already torn down. Cluster entries in that file:
       $(awk '/^clusters:/{c=1;next} /^[^ ]/{c=0} c&&/^  [A-Za-z0-9_-]+:$/{gsub(/[ :]/,"");printf "%s ",$0}' "$P/$CFG")

     ⚠️ Scoped to the 'clusters:' block deliberately. set-element.py matches any indent-2 key, so
     an unscoped list would offer host, distribution and account names as though they were arms."
  done <<EOF
$rows
EOF
  echo "  arms    : $n row(s) validated"
}

# --------------------------------------------------------------------------- guards
# ⚠️ Reachability FIRST and POSITIVELY. ssh merges stderr into stdout, so an unreachable host
# returns SSH error text -- which matches no expected pattern and takes the reassuring "nothing is
# running" branch of every check below. A probe that fails must never read as an answer.
require_hosts(){
  local h r bad=0
  for h in "$@"; do
    r=$(sshx "$h" "echo __LAB_OK__")
    case "$r" in *__LAB_OK__*) ;; *) echo "  UNREACHABLE: $h -- ${r:-<no output>}"; bad=1 ;; esac
  done
  [ $bad -eq 0 ] || die "lab unreachable -- on this lab that is usually the VPN, which drops on a 24 h clock"
}

# Reachability WITHOUT dying: the same positive sentinel, as a predicate.
lab_reachable(){
  local h r
  for h in "$SRV1" "$SRV2" "$CLIENT"; do
    r=$(sshx "$h" "echo __LAB_OK__")
    case "$r" in *__LAB_OK__*) ;; *) return 1 ;; esac
  done
  return 0
}

# Wait at an ARM BOUNDARY for a lab that has gone away, up to WAIT_MINUTES.
#
# ⚠️ What this can and cannot buy. It cannot repair a tunnel: AnyConnect reports "Disconnected /
# Ready to connect" and does not reconnect itself, and reconnecting needs the operator's
# credentials. What it buys is that a drop noticed at 02:00 does not cost the REST of the night --
# the campaign holds the lab's state still and resumes by itself the moment someone reconnects,
# instead of aborting four arms deep and waiting for a human to notice and retype a resume command.
#
# ⚠️ Only at an arm boundary, never mid-arm. A drop during a rung has already ruined that rung's
# measurement -- load stopped, the cluster carried on checkpointing -- and waiting it out would
# produce a plausible number from a run that was interrupted. That abort stays an abort.
WAIT_MINUTES=${WAIT_MINUTES:-90}
wait_for_lab(){
  local waited=0
  lab_reachable && return 0
  echo
  echo "######## LAB UNREACHABLE -- HOLDING ########"
  echo "  The campaign is PAUSED between arms, not aborted. Nothing is running on the lab and"
  echo "  nothing will be changed while this waits."
  echo
  echo "  👉 RECONNECT THE VPN. Nothing here can do that -- it needs your credentials."
  echo "     Check it with:  /opt/cisco/anyconnect/bin/vpn state"
  echo "  Waiting up to ${WAIT_MINUTES}m, re-testing every 60s. It resumes by itself."
  while [ $waited -lt "$WAIT_MINUTES" ]; do
    sleep 60
    waited=$(( waited + 1 ))
    if lab_reachable; then
      echo "  lab reachable again after ${waited}m -- resuming"
      return 0
    fi
    [ $(( waited % 10 )) -eq 0 ] && echo "  still unreachable after ${waited}m of ${WAIT_MINUTES}m"
  done
  die "lab still unreachable after ${WAIT_MINUTES}m -- the VPN was never reconnected"
}

# ⚠️ A LOCAL precondition, and the only one. deployCluster pulls the GridGain image ON THIS LAPTOP
# to extract the distribution, so a stopped Docker Desktop fails the deploy -- with a message about
# a unix socket that says nothing about Docker Desktop being shut. It bit the second dry run.
# An already-deployed instance does not show this, because its artifact is cached; a FRESH one
# does, and every arm here is fresh.
require_docker(){
  docker info >/dev/null 2>&1 \
    || die "the Docker daemon is not reachable. deployCluster extracts the GridGain distribution
       from the image on THIS machine, so a fresh instance cannot deploy without it.
       Start it and wait for the daemon:  open -a Docker"
  echo "  docker daemon reachable"
}

# No GridGain and no generator anywhere. A leaked generator once added 35k ops/s to an unrelated
# measurement for 4.5 h, and a surviving node turns a deploy into a BindException.
require_clean(){
  local h n g bad=0
  for h in "$SRV1" "$SRV2"; do
    n=$(sshx "$h" 'ps -eo comm | awk "\$1==\"java\"" | wc -l' | tr -cd '0-9')
    [ "${n:-x}" = "0" ] || { echo "  FAIL $h: $n java process(es) still running"; bad=1; }
  done
  for h in "$CLIENT"; do
    g=$(sshx "$h" "systemctl list-units 'gridgain-datagen-*' --no-legend | wc -l" | tr -cd '0-9')
    [ "${g:-x}" = "0" ] || { echo "  FAIL $h: $g generator unit(s) still running"; bad=1; }
  done
  [ $bad -eq 0 ] || die "the estate is not quiet -- a deploy here would fail and a measurement here would be poisoned"
  echo "  estate quiet: no java on the servers, no generator units on $CLIENT"
}

# ⚠️ READ THE DEPLOYED LICENCE, NOT THE REPO'S. The config names a licence FILE; what the node
# loads is the copy staged into $CONF, and a deploy that skipped on config drift exits 0 having
# staged nothing. Demand is nodes x host_cpus_per_node (LOGICAL CPUs), so T2x8 and T4x4 each demand
# 128 against a cap of 64. Under the capped licence the nodes run for a 120-MINUTE GRACE PERIOD and
# then shut themselves down while the deployment record still reads ACTIVE -- which is to say, the
# arm would produce a plausible ladder and then quietly stop being a cluster.
assert_licence(){
  local instance=$1 demand=$2 h lic caps exp
  for h in "$SRV1" "$SRV2"; do
    lic=/opt/gridgain-demo/$instance/conf/gridgain-license.xml
    caps=$(sshx "$h" "grep -oE '<max-cpus>[0-9]+</max-cpus>' $lic 2>/dev/null | grep -oE '[0-9]+' | sort -un | tr '\n' ' '")
    exp=$(sshx  "$h" "grep -oE '<expire-date>[^<]*</expire-date>' $lic 2>/dev/null | head -1 | sed 's/<[^>]*>//g'")
    case "$caps" in
      "") die "$h: no max-cpus in $lic -- refusing to run an arm whose licence ceiling is unknown" ;;
      "0 ") echo "  ok   $h: unlimited licence (max-cpus 0), expires $exp; this arm demands $demand CPUs" ;;
      *) for c in $caps; do
           [ "$c" = "0" ] && continue
           [ "$demand" -le "$c" ] || die "$h: licence caps CPUs at $c but this arm demands $demand.
       The nodes WILL start, run for a 120-minute grace period and then shut down, with the
       deployment record still reading ACTIVE. Install the unlimited licence before running this."
         done
         echo "  ok   $h: licence cap '$caps' covers this arm's $demand CPUs, expires $exp" ;;
    esac
    # Expiry is a date in MM/DD/YYYY. Compared as a date, not as text.
    python3 - "$exp" <<'EOPY' || die "$h: the licence at $lic has expired or its date is unreadable"
import sys, datetime
try: d = datetime.datetime.strptime(sys.argv[1].strip(), "%m/%d/%Y").date()
except Exception: sys.exit(1)
left = (d - datetime.date.today()).days
print("       licence expires in %d day(s)" % left)
sys.exit(0 if left > 0 else 1)
EOPY
  done
}

# --------------------------------------------------------------------------- per-arm steps
# Exactly one cluster entry enabled, and the generator pointed at it. ⚠️ Both halves matter: the
# toolkit SKIPS disabled elements including for teardown, so an entry left enabled while another
# deploys is a cluster nobody tears down, and a generator still targeting the previous arm would
# load a cluster that no longer exists (or, worse, one that does).
select_arm(){
  local entry=$1 e args=""
  for e in $ALL_ENTRIES; do
    if [ "$e" = "$entry" ]; then args="$args on:$e"; else args="$args off:$e"; fi
  done
  ( cd "$P" && python3 "$B/set-element.py" "$CFG" $args ) || die "could not set the cluster entries"
  # ⚠️ SCOPED TO THE GENERATOR'S OWN BLOCK. The config holds SEVEN target_cluster lines -- every
  # generator and proxy element has one -- so a file-wide substitution would repoint all of them
  # at this arm, including elements belonging to clusters that are not even deployed. Found by
  # running this against the real config, where the unscoped version refused rather than rewrote.
  ( cd "$P" && python3 - "$CFG" "$entry" "$GEN" <<'EOPY'
import io, re, sys
path, entry, gen = sys.argv[1], sys.argv[2], sys.argv[3]
s = io.open(path, encoding="utf-8").read()
m = re.search(r'^  ' + re.escape(gen) + r':\n(?:(?:    |\t| *#).*\n|\n)*', s, re.M)
if not m:
    sys.exit("no generator element named '%s' in the config" % gen)
block = m.group(0)
new_block, n = re.subn(r'^(\s+target_cluster:\s*)"?[A-Za-z0-9_-]+"?[ \t]*$',
                       lambda mm: '%s"%s"' % (mm.group(1), entry), block, flags=re.M)
if n != 1:
    sys.exit("expected exactly one target_cluster inside '%s', found %d -- refusing to guess" % (gen, n))
io.open(path, "w", encoding="utf-8").write(s[:m.start()] + new_block + s[m.end():])
print("  %s target_cluster -> %s" % (gen, entry))
EOPY
  ) || die "could not retarget the generator"
}

# ⚠️ THE EXIT STATUS MUST COME FROM GRADLE, NOT FROM grep. The first version of this ran
#     ./gradlew -q validateDemoConfiguration ... | grep -E "✅ All|❌" || die
# and it is wrong twice over. `-q` suppresses the task's own output, so the ✅ line never appears,
# grep finds nothing, and a PERFECTLY VALID config is reported as invalid -- which is how the first
# dry run died. Worse is the other direction: in a pipeline `$?` is the LAST command's, so a build
# that genuinely FAILED while printing ❌ would make grep succeed and the guard pass. A guard whose
# sense depends on which error text happened to be printed is not a guard.
#
# ⚠️ AND AN EXIT CODE IS NOT ENOUGH FOR A DEPLOY, only for a validation. deployCluster SKIPS on
# config drift and exits 0 having changed nothing, so every deploy here is followed by
# verify_topology, which counts the units that are actually running.
# Evidence that a step died of the LINK rather than of anything about the lab.
#
# ⚠️ Matched against the step's own log, and nothing else is ever retried. A deploy that failed
# because the config is wrong, the licence is expired or a unit will not start must fail on the
# first attempt and stay failed -- retrying those would turn a real defect into three identical
# failures and an operator who has stopped reading.
TRANSPORT_LOSS='lost connection|Connection closed|Connection reset|Operation timed out|ssh_dispatch_run_fatal|Broken pipe|Connection timed out|kex_exchange_identification'

# ⚠️ Why retrying a transport failure is honest here, and why it is specifically NOT "retry until
# it works". Measured 2026-12-06: the 58 MB generator archive reached vm03 complete and
# gzip-valid -- same byte count as the local file -- and scp STILL returned exit 1 with "lost
# connection", because the tunnel died as the session closed. The artefact was correct; only the
# control channel was gone. That abort cost an eight-hour campaign at its first arm over work
# that had actually succeeded.
#
# Every step this runs is a deploy, a teardown or a validation -- all idempotent, all designed to
# be re-run. ⚠️ No MEASUREMENT passes through here: run_point calls bench.sh directly, precisely
# so that a rung interrupted by a dropped link can never be quietly re-run into a plausible
# number. Keep it that way.
GRADLE_TRIES=${GRADLE_TRIES:-3}
gradle_step(){
  local what=$1; shift
  local try=1 rc log
  while :; do
    log="$LOGDIR/$(date +%H%M%S)-${what// /-}.log"
    ( cd "$P" && ./gradlew "$@" -PdemoConfigFile=$CFG -PdemoOutputDirectory=$LAB_OUTPUT ) > "$log" 2>&1
    rc=$?
    grep -E "✅|⚠️|🙈|❌" "$log" | tail -4
    [ $rc -eq 0 ] && return 0

    if [ $try -lt "$GRADLE_TRIES" ] && grep -qE "$TRANSPORT_LOSS" "$log"; then
      echo "  ⚠️ '$what' failed on the LINK, not on the lab (attempt $try of $GRADLE_TRIES):"
      grep -oE "$TRANSPORT_LOSS" "$log" | sort -u | sed 's/^/       /'
      wait_for_lab
      try=$(( try + 1 ))
      echo "  retrying '$what'"
      continue
    fi

    echo "  --- last 20 lines of $log:"; tail -20 "$log"
    [ $try -gt 1 ] && echo "  (this was attempt $try of $GRADLE_TRIES)"
    die "$what failed (gradle exit $rc)"
  done
}

# THE JDK SYMLINK IS HOST-GLOBAL AND SURVIVES TEARDOWN, so reset_jdk points it at the shipped JDK
# before every deploy and `gcvm25.sh stage` then moves the flags to the arm's.
#
# The shipped JDK is Red Hat's OpenJDK 25.0.5 (hotspot-25). It used to be Semeru 17.0.20.10, and
# the switch removed a safety property that has to be replaced deliberately rather than missed:
#
#   Semeru shipped alongside OpenJ9-only flags (-Xgcthreads1), which HotSpot REFUSES to start on.
#   That made a silently-failed stage LOUD -- the node simply would not come up. With a HotSpot
#   JDK on both sides those flags start fine, so a failed stage would leave a node on the shipped
#   2 GiB heap and report a plausible topology result that is quietly wrong.
#
# ⚠️ What replaces it: the shipped host_jvm_opts deliberately name NO COLLECTOR, so a fresh deploy
# comes up on JDK 25's default, G1. Every arm here demands Parallel and the post-deploy GC-log
# check asserts "Using Parallel", so a stage that failed to apply shows G1 and aborts the arm.
# Do NOT put -XX:+UseParallelGC into the shipped config: it would make the failure silent again.
JDK_SHIPPED=hotspot-25
# ⚠️ The verification compares RESOLVED TARGETS, not the spelling of the path. It used to match
# the shipped JDK's *name* as a substring of `readlink -f current`, which worked only because
# every JDK then lived as a real directory under /opt/gridgain-demo/jdk/ -- `17.0.20.10` resolved
# to `/opt/gridgain-demo/jdk/17.0.20.10` and the name survived into the resolved path.
#
# hotspot-25 is a SYMLINK to /usr/lib/jvm/java-25-openjdk (the distro's own install), so `-f`
# resolves straight past it and the shipped name is nowhere in the answer. On 2026-12-08 that
# aborted the arm on a host whose symlink had just been set CORRECTLY, reporting a JDK mismatch
# that did not exist. The check had always been a path-spelling check wearing an identity check's
# error message; a JDK installed outside that directory was all it took to expose it.
#
# Comparing `readlink -f current` to `readlink -f <shipped>` asks the question actually meant --
# do these two names reach the same JDK -- and is indifferent to how many symlink levels lie
# between, so it keeps working wherever a future JDK is installed.
reset_jdk(){
  local h t want
  for h in "$SRV1" "$SRV2"; do
    [ "$(sshx "$h" "[ -x /opt/gridgain-demo/jdk/$JDK_SHIPPED/bin/java ] && echo yes || echo no")" = "yes" ] \
      || die "$h: no runnable java at /opt/gridgain-demo/jdk/$JDK_SHIPPED -- refusing to deploy a cluster that cannot start"
    sshx "$h" "ln -sfn /opt/gridgain-demo/jdk/$JDK_SHIPPED /opt/gridgain-demo/jdk/current" >/dev/null
    t=$(sshx "$h" "readlink -f /opt/gridgain-demo/jdk/current")
    want=$(sshx "$h" "readlink -f /opt/gridgain-demo/jdk/$JDK_SHIPPED")
    [ -n "$want" ] || die "$h: cannot resolve /opt/gridgain-demo/jdk/$JDK_SHIPPED -- refusing to verify against an empty target"
    if [ "$t" = "$want" ]; then
      echo "  ok   $h: jdk/current -> $JDK_SHIPPED -> $t"
    else
      die "$h: jdk/current resolves to '$t', but the shipped $JDK_SHIPPED resolves to '$want' -- the deploy would fail at node start"
    fi
  done
}

# ⚠️ SMT is MACHINE-WIDE and does NOT survive a reboot, and nothing in the toolkit manages it.
# `ppc64_cpu --smt=N` is an OS call inside the LPAR -- no HMC, no IBM. Physical cores are untouched;
# only the hardware threads per core change, so an arm at SMT=4 is the SAME cores as one at SMT=8.
#
# The CPUAffinity masks in the node units survive the change untouched, which is what makes this a
# clean experiment. Power allocates 8 CPU ids PER CORE regardless of SMT level (verified on the lab:
# cpu0-7 -> core 0, cpu8-15 -> core 8, cpu56-63 -> core 56), so lowering SMT takes ids offline
# *within* each core's block and a mask like `CPUAffinity=8-15` still means exactly core 8 at
# SMT=8, 4, 2 or 1.
#
# Set it BEFORE the nodes start: the JVM reads availableProcessors() once, at startup, and that
# reading is the entire mechanism under test. Changing SMT under a running node proves nothing.
#
# ⚠️ Comparing the `srv` CPU column ACROSS SMT levels is wrong without renormalising. It is
# sum(rate(node_cpu_seconds_total{mode!="idle"})) -- busy logical CPUs, not a percentage -- and the
# denominator moves with SMT (64 -> 32 -> 16). "16 busy" is 25% at SMT=8 and 50% at SMT=4.
# Throughput and the latency percentiles are unaffected.
LAB_SMT="${LAB_SMT:-8}"
set_smt(){
  local want=$1 h got
  for h in "$SRV1" "$SRV2"; do
    # ⚠️ The result is read from OUTPUT and never from sshx's exit status, and that is not fussiness.
    # sshx pipes through `grep -v`, and under `set -o pipefail` a pipeline whose grep matched nothing
    # exits 1 -- so ANY remote command that succeeds SILENTLY reports failure. `ppc64_cpu --smt=N` is
    # exactly that: exit 0, no output. The first version of this checked the status and aborted the
    # campaign on a change it had just made correctly, which also left one machine at the new SMT
    # while claiming it had failed to set it. Nothing else in this script trusts sshx's status
    # either; the convention is to capture output and match it positively.
    got=$(sshx "$h" "command -v ppc64_cpu >/dev/null 2>&1 || { echo NO_PPC64_CPU; exit 0; }
                     ppc64_cpu --smt=$want >/dev/null 2>&1
                     ppc64_cpu --smt 2>&1 | tr -d ' '")
    case "$got" in
      # "SMT=4" is the only acceptable answer. `ppc64_cpu --smt` says "SMT: Partially enabled" when a
      # change half-applied across cores, which must fail here rather than score an arm on a machine
      # whose cores disagree with each other.
      "SMT=$want") echo "  ok   $h: $got  ($(sshx "$h" nproc | tr -cd '0-9') online cpus)" ;;
      NO_PPC64_CPU) die "$h: ppc64_cpu is not installed -- cannot set SMT (package: powerpc-utils)" ;;
      *) die "$h: asked for SMT=$want, machine reports '${got:-<no answer>}' -- refusing to measure a half-applied SMT change" ;;
    esac
  done
}

# ⚠️ DESTRUCTIVE, DELIBERATELY, AND ONLY FOR AN INSTANCE ABOUT TO BE DEPLOYED FRESH. Teardown keeps
# the page store and the WAL, and the previous arm MOVED that instance's WAL onto /mnt/pmem. A
# redeploy writes a node config pointing at the empty NVMe WAL directory while the surviving page
# store still records a WAL pointer, and GG8 refuses to start ("Failed to read checkpoint record
# from WAL"). Clearing is safe here and nowhere else: these caches hold generated rows and no real
# data, and the instance is being rebuilt from nothing in the next breath.
# ⚠️ /mnt/pmem/node-N is NOT instance-scoped -- wal_move writes straight into $PMEM -- so a
# leftover from a previous arm sits exactly where this arm's WAL will go.
clear_instance_state(){
  local instance=$1 h
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "rm -rf /data/gridgain-demo/$instance /data2/gridgain-demo/$instance /mnt/pmem/node-*" >/dev/null
    echo "  cleared $h: page store, NVMe WAL and /mnt/pmem for '$instance'"
  done
}

deploy_arm(){
  local entry=$1
  gradle_step "validate the config"      validateDemoConfiguration
  gradle_step "deploy infrastructure $INFRA_SRV" deployInfrastructure -PinfraName=$INFRA_SRV
  gradle_step "deploy infrastructure $INFRA_GEN" deployInfrastructure -PinfraName=$INFRA_GEN
  # ⚠️ Not in the template, and it has to go back after every infrastructure deploy: node_exporter's
  # fibrechannel collector SEGFAULTS on these LPARs. It presents as "up=0 ... EOF" in Prometheus
  # while systemctl reports the unit active, so the metrics simply stop without anything failing.
  local h
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" 'U=$(systemctl list-units --no-legend "gg-node-exporter-*" | awk "{print \$1}" | head -1 | sed "s/\.service//")
       [ -n "$U" ] && { mkdir -p /etc/systemd/system/$U.service.d
       printf "[Service]\nExecStart=\nExecStart=/opt/gridgain-demo/metrics/current/node_exporter --web.listen-address=0.0.0.0:9100 --no-collector.fibrechannel\n" > /etc/systemd/system/$U.service.d/zz-no-fibrechannel.conf
       systemctl daemon-reload; systemctl reset-failed $U; systemctl restart $U; }' >/dev/null
  done
  gradle_step "deploy cluster $entry"  deployCluster      -PclusterName=$entry
  # ⚠️ THE GENERATOR'S SPEC CHANGES BY DESIGN EVERY ARM -- target_cluster is this arm's cluster --
  # and `deployDataGenerator` treats a changed spec as CONFIG DRIFT:
  #     ⚠️ data_generator 'pilot-load-big' has config drift since deploy
  #        (recorded b0c0690d43e4…, current ee0520217369…). Skipping.
  #        Tear down + redeploy to apply changes, or rerun with -PforceRedeploy=true.
  # It then exits 0. On the first dry run that left vm03 with no unit template at all, every run
  # failed with "No files found for gridgain-datagen-pilot-load-big@.service", and because
  # bench.sh also exits 0 on a discarded run the arm reported SUCCESS having measured nothing.
  #
  # ⚠️ THE FIRST REMEDY IN THAT MESSAGE DID NOT WORK, measured 2026-12-05.
  # teardownDataGenerator removed the host artefacts and reported "✅ Data generator
  # 'pilot-load-big' removed from 'vm03'" while LEAVING config_hash in the deployment record.
  # The entry still read deployed_at 2026-12-03 after two teardowns, and grepping the hash
  # immediately before and after one more teardown left the count at 1 both times. So
  # tear-down-then-redeploy drifted exactly as before, and -PforceRedeploy=true was the only one
  # of the two remedies that did anything.
  #
  # FIXED the same day in the plugin (HostDataGeneratorDestroyer now calls removeDataGenerator,
  # as every sibling destroyer already did), and confirmed on this lab: after a teardown the
  # state file reads `data_generators: {}`. Both remedies work now.
  #
  # -PforceRedeploy=true stays anyway, and is honest here rather than a paper-over: the drift is
  # intended and known -- it is this arm's target_cluster -- it costs nothing when the record is
  # already gone, and verify_generator below checks the ARTEFACT afterwards, so a deploy that
  # silently did nothing still cannot reach a measurement. ⚠️ Keeping it also means this campaign
  # does not depend on which plugin build the workspace happens to resolve.
  gradle_step "teardown generator $GEN" teardownDataGenerator -PdataGeneratorName=$GEN
  gradle_step "deploy generator $GEN"   deployDataGenerator -PgeneratorName=$GEN -PforceRedeploy=true
  verify_generator
}

# The unit TEMPLATE on the client, which is what `dataGenerate` instantiates per process. Its
# absence is the whole failure above, and nothing before this point reports it.
verify_generator(){
  local f
  f=$(sshx "$CLIENT" "systemctl list-unit-files 'gridgain-datagen-$GEN@.service' --no-legend | awk '{print \$1}'")
  case "$f" in
    *gridgain-datagen-$GEN@.service*) echo "  ok   $CLIENT: unit template $f installed" ;;
    *) die "no unit template 'gridgain-datagen-$GEN@.service' on $CLIENT -- the generator deploy
       reported success but installed nothing, so every run of this arm would start no load
       and be silently discarded. Got: ${f:-<nothing>}" ;;
  esac
}

teardown_arm(){
  local entry=$1
  gradle_step "teardown generator $GEN" teardownDataGenerator -PdataGeneratorName=$GEN
  gradle_step "teardown cluster $entry" teardownCluster       -PclusterName=$entry
}

# ⚠️ VERIFY THE NODE COUNT AGAINST THE ARM, not against a constant. A deploy that quietly brought
# up the previous arm's node count is the single failure this campaign cannot survive, because the
# ladder would run, the numbers would be plausible, and they would be the other arm's.
verify_topology(){
  local instance=$1 per_host=$2 total=$3 h c sum=0
  for h in "$SRV1" "$SRV2"; do
    c=$(sshx "$h" "systemctl list-units 'gridgain-$instance-*' --no-legend | wc -l" | tr -cd '0-9')
    echo "  $h: ${c:-0} node unit(s), expected $per_host"
    [ "${c:-0}" = "$per_host" ] || die "$h runs ${c:-0} nodes, this arm is $per_host per machine"
    sum=$(( sum + ${c:-0} ))
  done
  [ "$sum" = "$total" ] || die "$sum nodes total, expected $total"
}

# ⚠️ COUNT THE CORES, not just the node units. verify_topology above was the only check, and it
# passed on every arm of the 2026-12-06 campaign while T2x4 ran on twice the cores its own table
# claimed. The table said "2 nodes x 4 physical cores"; the arm actually used all 8 cores of each
# machine at half SMT depth, so the headline "fat beats thin at equal total cores" compared 16
# cores against 8. Nothing failed. The numbers were real; the label was not.
#
# ⚠️ AND THE PLUGIN IS RIGHT. `host_cpus_per_node` counts LOGICAL CPUs, and for a single node on a
# machine CpuAffinity.spread hands them out round-robin BY CORE deliberately -- 32 on this hardware
# is "four threads on each of eight cores", not "eight threads on each of four". That is tested
# (CpuAffinityTest."spreads across every core rather than filling cores in turn") and it is the
# right default, because a lone node should use every core's execution units. The toolkit simply
# has no way to say "one node, four WHOLE cores, leave four idle" -- wholeCores() exists but is
# reachable only when two elements share a machine. So a core-count sweep cannot be expressed with
# one node per machine at all, and this check is what says so instead of letting an arm quietly
# measure something other than its name.
#
# Reads the rendered mask rather than observed load, so it runs at deploy time and is deterministic.
verify_cores(){
  local instance=$1 cores_per_node=$2 total_nodes=$3 h masks sum=0
  local want=$(( cores_per_node * total_nodes ))
  for h in "$SRV1" "$SRV2"; do
    masks=$(sshx "$h" "for u in \$(systemctl list-units 'gridgain-$instance-*' --no-legend --plain | awk '{print \$1}'); do
                         printf '%s\n' \"\$(systemctl show -p CPUAffinity --value \"\$u\")\"
                       done")
    # Power gives 8 CPU ids per core at every SMT level, so cpu/8 is the core id. An EMPTY mask is
    # not "no opinion" -- it is an unpinned node on the whole machine, and must be counted as such.
    local n
    n=$(printf '%s\n' "$masks" | python3 -c "
import sys
cores=set(); unpinned=0
for line in sys.stdin.read().splitlines():
    line=line.strip()
    if not line: unpinned+=1; continue
    for part in line.replace(',',' ').split():
        a,_,b=part.partition('-')
        for c in range(int(a), int(b or a)+1): cores.add(c//8)
print(len(cores) if not unpinned else -1)" 2>/dev/null || echo -1)
    [ "$n" = "-1" ] && die "$h: a node unit of '$instance' has NO CPUAffinity -- it is running on the whole machine, so this arm's core count is whatever the machine has"
    echo "  $h: mask covers ${n} physical core(s)"
    sum=$(( sum + n ))
  done
  [ "$sum" = "$want" ] || die "this arm's masks cover $sum physical cores across both machines, but the arms table says $cores_per_node cores x $total_nodes nodes = $want.
     The numbers a run produces will be real and the arm's NAME will be wrong, which is worse than a failure.
     'host_cpus_per_node' is LOGICAL CPUs and a lone node on a machine is spread across every core -- see the note above verify_cores."
  echo "  cores: $sum total, matching $cores_per_node x $total_nodes"
}

# The settled JVM is proved twice, and both are needed. verify_cmdline (inside `gcvm25.sh stage`)
# reads the flags off the running JVM's own command line; this reads the COLLECTOR ACTUALLY IN USE
# out of the GC log. HotSpot refuses to start on OpenJ9's flags, so stage 1 is loud; but a node
# that fell back to the shipped config must not be scored.
#
# ⚠️ THE BANNER ALONE IS NOT EVIDENCE, AND THIS IS NOT HYPOTHETICAL. The first version of this
# check grepped "Using Parallel" out of $LOGROOT/node-N/gc.log and certified all four nodes of the
# live cluster as Parallel -- while `jvmswitch.sh status` showed those same four JVMs running
# Semeru with -Xgcthreads1. The log was a LEFTOVER written by the previous campaign's HotSpot
# nodes; restore() puts node.env back and does not delete it, and a Semeru JVM writes no gc.log at
# all, so the stale file simply survives and answers for its successor. Caught by running the
# probe against a lab the check was predicted to fail on, 2026-12-05.
#
# So the banner is only believed when the log BELONGS TO THE RUNNING JVM: its first line must be
# stamped at or after the unit's own start. A log written before this node started is another
# JVM's, whatever it says.
verify_collector(){
  local instance=$1 total=$2 h n ok=0 out
  for h in "$SRV1" "$SRV2"; do
    for n in $(sshx "$h" "ls -d /opt/gridgain-demo/$instance/conf/node-* 2>/dev/null | sed 's#.*/node-##'"); do
      out=$(sshx "$h" "
        log=/var/log/gridgain-demo/$instance/node-$n/gc.log
        [ -r \$log ] || { echo 'NOLOG'; exit 0; }
        started=\$(date -d \"\$(systemctl show gridgain-$instance-$n -p ActiveEnterTimestamp --value)\" +%s 2>/dev/null)
        first=\$(head -1 \$log | grep -oE '^\[[0-9T:.-]+[+-][0-9]{4}\]' | tr -d '[]')
        fsec=\$(date -d \"\$first\" +%s 2>/dev/null)
        banner=\$(grep -m1 -oE 'Using [A-Za-z0-9 ]+' \$log)
        echo \"\${started:-0}|\${fsec:-0}|\$banner\"")
      case "$out" in
        NOLOG*)
          echo "  FAIL $h node-$n: no GC log -- the node is not logging GC, so it is not the staged JVM" ;;
        *)
          local started=${out%%|*} rest=${out#*|} fsec banner
          fsec=${rest%%|*}; banner=${rest#*|}
          if [ "${started:-0}" = "0" ] || [ "${fsec:-0}" = "0" ]; then
            echo "  FAIL $h node-$n: could not read the unit start ('$started') or the log's first stamp ('$fsec')"
          elif [ "$fsec" -lt $(( started - 10 )) ]; then
            echo "  FAIL $h node-$n: gc.log starts $(( started - fsec ))s BEFORE this node did -- it is a"
            echo "       leftover from an earlier JVM and its banner ('$banner') is not evidence about this one"
          else
            case "$banner" in
              "Using Parallel"*) echo "  ok   $h node-$n: $banner, logged $(( fsec - started ))s after the unit started"; ok=$(( ok + 1 )) ;;
              *) echo "  FAIL $h node-$n: collector banner is '${banner:-<none>}'" ;;
            esac
          fi ;;
      esac
    done
  done
  [ "$ok" = "$total" ] || die "$ok/$total nodes are provably on Parallel -- this arm would be measuring the shipped VM under a topology name"
}

harvest(){
  local name=$1 instance=$2 h n d="$OUTROOT/$name"
  mkdir -p "$d"
  for h in "$SRV1" "$SRV2"; do
    for n in $(sshx "$h" "ls -d /opt/gridgain-demo/$instance/conf/node-* 2>/dev/null | sed 's#.*/node-##'"); do
      ssh $SSHOPT root@"$h" "cat /var/log/gridgain-demo/$instance/node-$n/gc.log" 2>/dev/null > "$d/gc-node-$n.log"
      echo "  $d/gc-node-$n.log  $(wc -l < "$d/gc-node-$n.log" | tr -d ' ') lines"
    done
  done
}

# --------------------------------------------------------------------------- one scored point
# ⚠️ bench.sh EXITS 0 ON A POINT THAT MEASURED NOTHING. It prints "=> NO VALID RUNS" and returns
# success, so `bench.sh ... || die` is not a gate -- it is decoration. On the first dry run of
# T2x4 all six points printed NO VALID RUNS, the arm ran to completion, tore the cluster down and
# exited 0. A full five-arm campaign would have done the same thing for eight hours and produced
# an empty topo-out, and the only sign would have been in a log nobody had reason to open.
#
# So the gate is the ARTEFACT: a scored point must print "=> MEDIAN". Nothing else counts, and a
# point that does not produce one aborts the arm where it stands, with the cluster still up so the
# failure can be looked at.
run_point(){
  local arm=$1 label=$2 rung=$3 secs=$4 win=$5
  local out rc preload=""
  # ⚠️ EVERY rung that performs any read is preloaded, not just `w0`. Every point starts by
  # destroying the cache, so a rung's reads begin against a key space nothing has written. A miss
  # is cheap and successful -- no data page read, no deserialisation -- so the run reports a
  # healthy rate and a flattering latency while measuring the wrong thing.
  #
  # This used to cover `w0` only, on the reasoning that a rung with writes fills its own space.
  # It does, but not fast enough and not uniformly: measured on 2026-12-09, the c1w10 point still
  # took 28.98% misses across its whole measurement window, climbing from ~0 to 1.79M of 2M rows
  # as it went. Comparing a `get` at w10 against a `get` at w50 would then be comparing miss
  # rates, not write mixes -- and the miss rate differs per rung precisely BECAUSE the mix does,
  # so the artefact aligns with the variable under test and looks like a result.
  #
  # w100 is preloaded too, even though it issues no gets and so has nothing to miss. The reason is
  # the OTHER half of the comparison: on a full 2M space every put is an UPDATE of an existing key,
  # while on an empty one every put is an INSERT, and those are not the same operation -- an insert
  # allocates an entry and can split a page. Leaving w100 empty would make it the only rung whose
  # puts are inserts, so the put-versus-mix curve would carry a step at its right-hand end that is
  # an artefact of the fill, not of the mix. Uniformity across rungs is worth the extra minute.
  #
  # The fill uses the all-writes file at the same key space, which is already in the ladder, so
  # the preload and the measurement cannot drift apart as separate files would.
  preload="$B/ops-bounded/c48w100.yaml"
  # 99% of the 2,000,000-key space, not all of it. The space is `distribution: uniform`, i.e.
  # random WITH replacement, so filling it is the coupon-collector problem: the last 1% of keys
  # costs as long as the first 99%. Measured on the 2026-12-09 warm-up, 0 -> 1.97M took 60s and
  # 1.97M -> 2.00M took four more minutes. Across 31 points that tail is ~2.5 hours spent on keys
  # that cannot change the answer: the residual misses are FAST operations, so they sit at the
  # bottom of the distribution and leave the p99/p99.9 this campaign exists to measure untouched.
  # 1% is also comfortably inside the LAB_MISS_LIMIT gate, which stays armed at 2%.
  local preload_rows=1980000
  # The ladder's whole in-flight axis is "concurrency x generator processes" (see the header).
  # Tell bench.sh how many processes to expect so it can refuse a point that measured fewer,
  # instead of reporting their share of the throughput as the fleet's.
  #
  # ⚠️ READ from the config, never written as a literal here. It was a literal 6 until
  # 2026-12-11, which is correct for every arm that varies SERVER topology -- and silently wrong
  # for any experiment that varies the generator fleet. run-shape-ab.sh sets
  # host_instances_per_host per arm; its 3-process arm deployed 3, this gate still expected 6,
  # and the arm aborted on "selector matched 3 of 6" after a full 300s warm-up. Deriving it means
  # the expectation cannot drift from what was deployed.
  local want_procs
  want_procs=$(gen_instances) || die "could not read host_instances_per_host for element '$GEN'
       from $P/$CFG. bench.sh cannot gate the fleet without it, and a point measured with part
       of the fleet reports that part's throughput as the whole."
  out=$( cd "$B" && LAB_PRELOAD_OPS="$preload" LAB_PRELOAD_ROWS="$preload_rows" LAB_EXPECT_PROCS="$want_procs" \
                    bash bench.sh "$envf" "TOPO-$arm-$label" "$B/ops-bounded/c$rung.yaml" \
                                  "$RUNS_PER_RUNG" "$secs" "$win" 2>&1 )
  rc=$?
  printf '%s\n' "$out"
  printf '%s\n' "$out" > "$LOGDIR/point-$arm-$label.log"
  case "$out" in
    *"=> MEDIAN"*) return 0 ;;
    *) die "point $arm/$label produced no valid run (bench.sh exit $rc, which is 0 even for this).
       The cluster is left UP so this can be investigated. Full output: $LOGDIR/point-$arm-$label.log" ;;
  esac
}

# --------------------------------------------------------------------------- one arm
run_arm(){
  local row=$1
  local name entry instance per_host total cores heap
  name=$(field "$row" 1); entry=$(field "$row" 2);  instance=$(field "$row" 3)
  per_host=$(field "$row" 4); total=$(field "$row" 5); cores=$(field "$row" 6); heap=$(field "$row" 7)
  want_arm "$name" || { echo; echo "---- skipping arm $name (not in '$ONLY')"; return 0; }
  CURRENT_ARM="$name"

  local flags="$heap $PARFLAGS"
  local envf="$B/lab.env.topo-$name" armsf="$B/arms-topo-$name.sh" snap="topo-$name"
  local demand=$(( total * cores * 8 ))      # host_cpus_per_node is LOGICAL: physical x SMT 8

  say "ARM $name -- $total nodes x $cores physical cores, $per_host per machine ($instance)"
  echo "  heap    : $heap   (total heap held constant across arms)"
  echo "  licence : demands $demand logical CPUs"

  # ⚠️ wait_for_lab, not require_hosts. This is the arm boundary -- the one place in the campaign
  # where a lost tunnel costs nothing yet, because the previous arm is finished and torn down and
  # this one has not started. Dying here threw away every remaining arm over an outage that was
  # often minutes long.
  wait_for_lab
  require_docker
  require_clean

  say "ARM $name -- config"
  select_arm "$entry"

  say "ARM $name -- put the JDK back to the shipped $JDK_SHIPPED, and clear this instance's leftovers"
  reset_jdk
  set_smt "$LAB_SMT"
  clear_instance_state "$instance"

  say "ARM $name -- deploy"
  deploy_arm "$entry"
  verify_topology "$instance" "$per_host" "$total"
  verify_cores "$instance" "$cores" "$total"
  assert_licence "$instance" "$demand"

  # ⚠️ Per arm, because a snapshot is node.env BYTES for a specific set of node directories. Taken
  # here, from the clean deploy, before anything is tuned -- which is what makes it a return path
  # rather than a copy of a half-configured lab. jvmswitch refuses to overwrite one, so a re-run of
  # an arm must remove its snapshot deliberately.
  say "ARM $name -- return snapshot '$snap'"
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "rm -rf /opt/gridgain-demo/jvm-snapshots/$snap" >/dev/null
  done
  rm -rf "$B/jvm-snapshots/$snap"
  INSTANCE="$instance" NODES_TOTAL="$total" LAB_ENV="$envf" \
    bash "$B/jvmswitch.sh" save "$snap" || die "no return snapshot for $name -- refusing to tune the nodes"

  say "ARM $name -- stage the settled JVM"
  cat > "$armsf" <<EOF
# Generated by run-topology.sh for arm $name. One arm: the settled JVM at this arm's heap.
# Regenerated on every run, so edit run-topology.sh, not this file.
CAMPAIGN_TITLE="PHASE 3 TOPOLOGY: $name -- $total nodes x $cores cores, $per_host per machine"
OUT="$OUTROOT/$name"
LABEL_PREFIX=TOPO
campaign_arms(){
arm  $name  hs25  "$flags"  "Using Parallel"  ""  ""  "the settled JVM on this arm's topology"
}
EOF
  INSTANCE="$instance" NODES_PER_HOST="$per_host" SNAP="$snap" ENVF="$envf" ARMS_FILE="$armsf" \
    bash "$B/gcvm25.sh" stage "$name" || die "arm $name could not be staged on the settled JVM"

  local first; first=$(echo "$RUNGS" | awk '{print $1}')

  say "ARM $name -- warm-up (DISCARDED, but it must still SUCCEED)"
  # ⚠️ Discarded on purpose. A freshly deployed cluster runs its first point systematically fast --
  # 32.9k against a 30-31.5k steady state over eight identical runs -- so a ladder that starts on a
  # fresh deploy reads as degradation that is really the first point being special. Burn it first.
  #
  # ⚠️ But DISCARDED IS NOT THE SAME AS ALLOWED TO FAIL, and the first version had it backwards:
  # it printed "(the warm-up reported a failure; it is discarded either way)" and carried on into
  # 80 minutes of ladder. The warm-up is the cheapest possible proof that this arm can generate
  # load at all. If it cannot, nothing after it can either, and the right cost of finding out is
  # five minutes rather than an hour and a half.
  run_point "$name" "WARMUP-DISCARDED" "$first" "$WARM_SECS" "$WARM_WIN"

  say "ARM $name -- verify the collector actually in use"
  verify_collector "$instance" "$total"

  # ⚠️ A rung token is the OPS-FILE SUFFIX (ops-bounded/c$r.yaml), not a number. Usually it is a
  # bare concurrency -- 48 -> c48.yaml -- but a variant family appends a tag, as the write-mix
  # ladder does with 48w10 .. 48w100: same concurrency 48, different put/get split.
  #
  # The arithmetic here needs the CONCURRENCY, so take the leading integer and keep $r for the
  # file and the label. Before this, a tagged rung reached $(( r * 6 )) and bash failed with
  # "value too great for base (error token is 48w10)". That killed the arm in mid-loop, and the
  # only loud symptom was the stdin guard reporting that the ARMS table had ended early -- a
  # second-order effect that points at ssh eating stdin, which was not what happened at all.
  # ⚠️ PROCESSES, read from the config -- not a literal 6. Ops in flight is `concurrency x
  # generator processes`, and it is the ladder's whole x-axis: every chart, every "ops per core"
  # and every cross-arm comparison is indexed by it. A literal is right only while the fleet never
  # changes, and the moment an experiment varies host_instances_per_host (12x2 read ladder,
  # 2026-12-12) it labels each rung with half the load that was actually applied -- a number that
  # is wrong, plausible, and copied straight into the report.
  local conc procs
  procs=$(gen_instances) || die "could not read host_instances_per_host for element '$GEN'
       from $P/$CFG. Without it a rung cannot be priced in operations in flight, which is the
       ladder's x-axis."
  for r in $RUNGS; do
    conc=${r%%[!0-9]*}
    [ -n "$conc" ] || die "rung '$r' does not begin with a concurrency number, so ops-bounded/c$r.yaml cannot be priced.
       Name variant rungs <concurrency><tag>, e.g. 48w10 for concurrency 48 at a 10% write mix."
    say "ARM $name -- rung c$r ($(( conc * procs )) operations in flight = $procs processes x $conc, $(python3 -c "print('%.2f' % ($conc*$procs/($total*$cores)))") per physical core)"
    run_point "$name" "c$r" "$r" "$RUN_SECS" "$RUN_WIN"
  done
  # ⚠️ Optional, and ON by default. The repeat is what prices drift WITHIN a deployment, so any
  # multi-rung ladder must keep it -- without it, a ladder cannot tell a load effect from an uptime
  # effect, and the far tail moves 46% over 75 minutes while throughput and p99 do not move at all.
  #
  # A sweep that gives every rung its OWN deployment has designed that confound away instead: every
  # point starts from the same uptime, so there is no within-arm drift left to price, and paying 15
  # minutes per rung to re-measure the only rung it has would double the campaign to answer a
  # question it has already answered structurally. Set REPEAT_FIRST=0 there, and price the drift
  # ONCE, deliberately, on one chosen rung.
  if [ "${REPEAT_FIRST:-1}" = "1" ]; then
    say "ARM $name -- repeat of rung c$first, to price the drift WITHIN this arm"
    run_point "$name" "c$first-REPEAT" "$first" "$RUN_SECS" "$RUN_WIN"
  else
    say "ARM $name -- drift repeat SKIPPED (REPEAT_FIRST=0: this rung owns its own deployment)"
  fi

  say "ARM $name -- harvest and tear down"
  harvest "$name" "$instance"
  teardown_arm "$entry"
  require_clean
}

# --------------------------------------------------------------------------- lab.env per arm
# bench.sh reads LAB_CLUSTER and LAB_CONTROL from here. ⚠️ LAB_CLUSTER is the CONFIG ENTRY name and
# LAB_CONTROL is a path under the INSTANCE name; they differ for every arm but T4x2. Worse, a
# torn-down instance keeps its dist/ tree, so a stale LAB_CONTROL resolves to a real, runnable
# control.sh belonging to a cluster that no longer exists -- it answers, and it answers wrongly.
write_env(){
  local name=$1 entry=$2 instance=$3
  sed -e "s|^LAB_SERVERS=.*|LAB_SERVERS=\"$SRV1 $SRV2\"|" \
      -e "s|^LAB_CLIENTS=.*|LAB_CLIENTS=\"$CLIENT\"|" \
      -e "s|^LAB_ALL_HOSTS=.*|LAB_ALL_HOSTS=\"$SRV1 $SRV2 $CLIENT $MONITOR\"|" \
      -e "s|^LAB_CLUSTER=.*|LAB_CLUSTER=\"$entry\"|" \
      -e "s|^LAB_ELEMENTS=.*|LAB_ELEMENTS=\"$GEN\"|" \
      -e "s|^LAB_CONTROL=.*|LAB_CONTROL=\"/opt/gridgain-demo/$instance/dist/current/bin/control.sh\"|" \
      "$B/lab.env.lpar-arme" > "$B/lab.env.topo-$name"
}

# --------------------------------------------------------------------------- dispatch
mkdir -p "$OUTROOT" "$LOGDIR"

echo "######## PHASE 3 -- TOPOLOGY ON THE SETTLED JVM ($MODE) ########"

# ⚠️ Before the table is printed, not after. A bad row must not get as far as being displayed as
# though it were a plan -- `plan` is exactly where an operator goes to check an override, so it is
# the one mode that must not accept a table `run` would refuse.
validate_arms

printf "  %-6s %-11s %-10s %5s %6s %6s %6s  %s\n" ARM ENTRY INSTANCE NODES CORES/N TOTAL CPUs HEAP
secs=0; n_arms=0
echo "$ARMS" | while read -r row; do
  [ -n "$row" ] || continue
  printf "  %-6s %-11s %-10s %5s %6s %6s %6s  %s\n" \
    "$(field "$row" 1)" "$(field "$row" 2)" "$(field "$row" 3)" \
    "$(field "$row" 5)" "$(field "$row" 6)" \
    "$(( $(field "$row" 5) * $(field "$row" 6) ))" \
    "$(( $(field "$row" 5) * $(field "$row" 6) * 8 ))" "$(field "$row" 7)"
done
n_rungs=$(echo "$RUNGS" | wc -w | tr -d ' ')
# ⚠️ The arms that will RUN, not the arms that exist. This counted every row of $ARMS and so
# quoted a 41-hour campaign for a one-arm run of 12 -- an operator budgeting a weekend around that
# figure is being told the opposite of the truth, and the number is most load-bearing exactly when
# the campaign is long enough that nobody will sit and watch it.
n_arms=$(if [ -n "$ONLY" ]; then echo "$ONLY" | wc -w; else echo "$ARMS" | grep -c '|'; fi | tr -d ' ')
per_arm=$(( WARM_SECS + (n_rungs + 1) * RUNS_PER_RUNG * RUN_SECS ))
# Per-point overhead, which is NOT measurement and used to be a flat 1500s per arm -- written when
# a point was "start the generators, wait, read". A point now also preloads the key space (~2 min:
# confirm the destroy, fill, confirm the fill), waits for all six generator processes to become
# visible in Prometheus before starting the clock (~2.5 min), and then waits out the OTLP
# ingestion lag so the measurement can be read at a pinned instant (2 min). Those three gates are
# why the figures can be trusted; they are also why a 7.8-hour measurement is a 12-hour campaign.
per_point_overhead=450
echo
# ⚠️ Same rule as the loop in run_arm: a rung token is the ops-file suffix, so take the leading
# integer. This line had the identical bug and is the reason to say it twice -- run_arm died loudly
# in mid-campaign, but `plan` only printed a bash arithmetic error above its own table and then
# carried on with an empty in-flight column, which reads as cosmetic. Both sites parse rungs, so
# both sites need the rule; if a third appears, factor it out.
plan_procs=$(gen_instances) || die "could not read host_instances_per_host for element '$GEN'
       from $P/$CFG, so the plan cannot price a rung in operations in flight."
inflight=""; for r in $RUNGS; do
  c=${r%%[!0-9]*}
  [ -n "$c" ] || die "rung '$r' does not begin with a concurrency number, so ops-bounded/c$r.yaml cannot be priced.
       Name variant rungs <concurrency><tag>, e.g. 48w10 for concurrency 48 at a 10% write mix."
  inflight="$inflight$(( c * plan_procs )) "
done
echo "  rungs   : $RUNGS  (x$plan_procs generator processes = ${inflight}operations in flight)"
arm_overhead=$(( (n_rungs + 1) * RUNS_PER_RUNG * per_point_overhead + 900 ))
echo "  per arm : ${per_arm}s of measurement (~$(( per_arm / 60 )) min) plus ~$(( arm_overhead / 60 )) min of preload, fleet gate, settle and deploy"
echo "  total   : $n_arms arm(s), roughly $(( (per_arm + arm_overhead) * n_arms / 3600 )) h unattended"
echo "  output  : $OUTROOT"
echo "  captures: $LAB_CAPTURE_DIR"

if [ "$MODE" = plan ]; then
  echo
  echo "  plan mode -- nothing was touched. Run it with:  ./run-topology.sh run"
  exit 0
fi

# --------------------------------------------------------------------------- probe
# Every read-only guard, against whatever is deployed RIGHT NOW, each in a subshell so a die()
# ends that check and not the probe. Nothing is written, nothing is restarted.
#
# ⚠️ WHAT THIS IS FOR IS THE FALSE PASS, NOT THE FAILURE. A guard that cannot fail is the
# expensive kind: on this lab an SSH error once landed in an `else` branch and a restore reported
# success about two machines it could not reach. So the probe is read against EXPECTATIONS --
# before Phase 3 deploys anything, the live cluster is power-demo on SEMERU with -Xgcthreads1, so
# verify_collector MUST FAIL here. A probe where every line says ok is a probe that proved nothing.
if [ "$MODE" = probe ]; then
  PROBE_INSTANCE=${PROBE_INSTANCE:-power-demo}
  PROBE_PER_HOST=${PROBE_PER_HOST:-2}
  PROBE_TOTAL=${PROBE_TOTAL:-4}
  PROBE_DEMAND=${PROBE_DEMAND:-64}
  say "PROBE -- read-only guards against the live instance '$PROBE_INSTANCE'"
  rc=0
  for check in \
    "require_hosts $SRV1 $SRV2 $CLIENT" \
    "require_clean" \
    "verify_topology $PROBE_INSTANCE $PROBE_PER_HOST $PROBE_TOTAL" \
    "assert_licence $PROBE_INSTANCE $PROBE_DEMAND" \
    "verify_collector $PROBE_INSTANCE $PROBE_TOTAL"
  do
    echo; echo "---- $check"
    if ( eval "$check" ); then echo "     => PASS"; else echo "     => FAIL"; rc=1; fi
  done
  echo
  echo "  probe done (overall rc=$rc). Nothing was changed."
  echo "  ⚠️ Expected on an untouched lab BEFORE Phase 3 deploys: require_clean and"
  echo "     verify_collector both FAIL -- the shipped cluster is up, and it is on the shipped"
  echo "     flags, which name no collector and so come up on JDK 25's default G1, not Parallel."
  echo "     If those two PASS here, they are not checking what they claim to."
  exit 0
fi

# ⚠️ Written into a file per arm rather than kept in a variable, because `read` in a pipeline runs
# in a subshell: the loop below must NOT be `echo "$ARMS" | while read`, or every arm would run in
# its own subshell and an `exit 1` from die() would kill the subshell and let the campaign carry on
# to the next arm with the lab in whatever state the failure left it.
#
# ⚠️ AND THE TABLE IS READ ON FD 3, NOT STDIN. `done < arms.txt` makes the arms table the standard
# input of every command in the loop body, and ssh reads stdin to forward it. On 2026-12-06 the
# first arm's ssh calls ate rows two to five, the loop reached EOF, and the campaign announced
# "ALL ARMS DONE" and exited 0 having measured one arm of five. Nothing failed; nothing said so.
# `sshx` now passes -n as well -- either fix alone is sufficient, which is exactly why both are
# here: the next command added to an arm might also read stdin, and the next ssh call might be
# written without the helper.
printf '%s\n' "$ARMS" | grep '|' > "$LOGDIR/arms.txt"
arms_wanted=0; arms_ran=0
while read -r row <&3; do
  [ -n "$row" ] || continue
  want_arm "$(field "$row" 1)" && arms_wanted=$(( arms_wanted + 1 ))
  write_env "$(field "$row" 1)" "$(field "$row" 2)" "$(field "$row" 3)"
  run_arm "$row"
  arms_ran=$(( arms_ran + 1 ))
done 3< "$LOGDIR/arms.txt"

# ⚠️ "ALL ARMS DONE" is a claim, so it has to be earned. die() exits, so a failed arm never
# reaches here -- the only way to arrive with a short count is the loop ending quietly, which is
# the failure above and is invisible by construction. Count the rows actually read against the
# rows in the file, and refuse to print the banner if they disagree.
arms_total=$(grep -c '|' "$LOGDIR/arms.txt")
if [ "$arms_ran" -ne "$arms_total" ]; then
  echo
  echo "ABORT: the arm loop ended after $arms_ran of $arms_total rows without any arm failing."
  echo "  That is not a result. Something in an arm consumed the arms table on stdin -- see the"
  echo "  fd-3 note above. The arms that DID run are valid; the rest were never attempted."
  echo "  Arms in the table : $(awk -F'|' '{gsub(/ /,"",$1); printf "%s ", $1}' "$LOGDIR/arms.txt")"
  exit 1
fi

say "ALL ARMS DONE ($arms_ran of $arms_total arms; $arms_wanted selected) -- artefacts in $OUTROOT"

# ⚠️ SMT is restored HERE, not left to the operator, because unlike the JDK symlink nothing
# downstream fails loudly on it. A cluster deployed later at SMT=4 comes up perfectly and simply
# scores differently, which is the worst kind of leftover: it does not break anything, it just
# quietly invalidates the next measurement. Restored even when this run never lowered it.
if [ "$LAB_SMT" != "8" ]; then
  say "RESTORE SMT=8 (this run measured at SMT=$LAB_SMT)"
  set_smt 8
  LAB_SMT=8          # the trap is the safety net for every OTHER exit path; disarm it here
fi

ls -R "$OUTROOT" | head -40
echo
echo "  The lab is left TORN DOWN, with no cluster and no generator. The JDK symlink is left"
echo "  where the campaign put it, and that is now FINE: shipped and measured are both"
echo "  $JDK_SHIPPED, so the next deploy by any route starts. No restore step is needed."
echo "  (It used to point back at Semeru 17.0.20.10, whose OpenJ9-only flags HotSpot refused.)"
