#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# GENERATIONAL ZGC ON JAVA 25 -- AND A CLEAN CONTROL FOR THE TWO THINGS THAT MOVED WITH IT.
#
# Derived from gcvm.sh, which compared seven collectors on GridGain 8.9.33 and OpenJ9/HotSpot 17.
# That campaign settled the direction: every HotSpot collector beat the tuned OpenJ9 reference on
# both tails, ZGC owned the far tail at 4.115 ms p99.99 against the reference's 10.135, and the
# pause itself turned out to be a MINOR term in p99.9 -- a 130x shorter stop-the-world window
# bought only 18% there. The far tail is what is left to win, and tails outrank throughput here.
#
# ⚠️ THREE THINGS MOVE AT ONCE AND ONLY CONTROLS SEPARATE THEM. GridGain 8.9.33 -> 8.10.2 (Java 25
# support starts at 8.10.0), JDK 17 -> 25, and non-generational -> generational ZGC. Measure only
# ZGC25 and a win is unattributable. So: PAR17 repeats the 8.9.33 Parallel arm to price the
# GridGain upgrade, and PAR25 holds the collector fixed while only the JDK moves to price Java 25.
# Whatever ZGC25 shows beyond those two is the collector.
#
# ⚠️ ON JDK 25 THERE IS NO GENERATIONAL FLAG. Non-generational ZGC was removed in JDK 24 and
# -XX:+ZGenerational went with it, so -XX:+UseZGC simply IS generational and the startup banner
# reads identically either way. Nothing on the command line distinguishes them. The proof is the
# log: generational ZGC logs "Minor Collection" and "Major Collection" where the old one logged a
# single "Garbage Collection". Each ZGC arm asserts its own form and aborts rather than report a
# number under the wrong label -- see verify_effect's want_log.
#
# ⚠️ THE NODES SEE 16 LOGICAL CPUs, NOT 64. Each node unit is pinned (systemd CPUAffinity: node-0
# to 0-15, node-1 to 16-31, ...), so a node's JVM sees 2 physical cores and sizes every ergonomic
# default off that. A bare `java` on the same host reports the 64-CPU numbers and will mislead you;
# read the running node's GC log instead. It also sets the scale of ZGC's problem: whole-heap
# tracing against 318 MiB/s per node of allocation on 2 cores is what generational ZGC should fix.
#
# ⚠️ NOTHING HERE IS COMPARABLE TO AN OLDER NUMBER. The GridGain version changed underneath. That
# is a deliberate choice -- the headline figures get re-measured at the settled configuration --
# but it means the bracket is the only reference, never a figure from another campaign.
#
# ⚠️ VERIFY BY EFFECT, AND THE TWO VMs FAIL IN OPPOSITE WAYS. HotSpot REFUSES to start on OpenJ9's
# -Xgcthreads1 (loud, safe). OpenJ9 ACCEPTS -XX:+UseG1GC and silently ignores it (quiet, and it
# would record a control under a treatment's name). So every arm is checked twice: the flags on the
# JVM's own command line, AND -- read out of the GC log after the warm-up -- the collector actually
# in use and the evacuation worker count actually employed.
#
# ⚠️ THE RETURN PATH IS A VERBATIM SNAPSHOT, NOT AN UNDO. restore() puts back the bytes of each
# node.env captured by `jvmswitch.sh save openj9-baseline` and points the JDK symlink back at
# Semeru. Nothing here tries to sed HotSpot flags out of a file; a half-matching sed would leave a
# node running under flags nobody chose.
#
# Base for every arm: WAL on vPMEM in DAX mode with memory-mapping ON (the best storage result this
# lab has), 4 GiB heap, 24 operations in flight, 1 KB values, 50/50, backups 1, persistence on.
#
# Usage: gcvm25.sh [gate|upgrade|preflight|screen|deep|soak] [arm ...]
#          gate       -- check the lab is quiet, on the right version, with a way back; changes
#                        nothing. Every other mode runs it first.
#          upgrade    -- ONCE, before anything else: install JDK 25, move the cluster to 8.10.2,
#                        re-apply the WAL/mmap base a redeploy wipes, take the return snapshot.
#          preflight  -- prove 8.10.2 runs on Java 25 with generational ZGC and an mmap WAL on
#                        vPMEM, with one short bench, then restore. ~12 minutes. Run this SECOND.
#          screen     -- all six arms, ONE measured run each. ~2 h 25 m. The default.
#          deep       -- four consecutive runs per arm, for the uptime climb. ~69 min per arm,
#                        so name the arms: gcvm25.sh deep OJ9 ZGC25 PAR25 OJ92
#          soak       -- ONE named arm, 28 consecutive runs on a single JVM (~7 h), to reach the
#                        first full collection: gcvm25.sh soak PAR25
# ---------------------------------------------------------------------------------------------
set -uo pipefail

# ⚠️ FIRST, before anything touches the lab. A soak with no arm named would run EVERY arm for
# seven hours each -- 42 hours of lab time from a one-word command. The later dispatch is too
# late to catch it: gate and the WAL/mmap base have both already run by the time it is reached.
if [ "${1:-}" = soak ] && [ -z "${2:-}" ]; then
  echo "ABORT: 'soak' runs ~7 h on ONE JVM. Name the arm:  gcvm25.sh soak PAR25"
  echo "       Unnamed, it would soak all six arms in turn -- about 42 hours."
  exit 1
fi

# ⚠️ VALIDATE THE MODE HERE, NOT AT THE DISPATCH. The case statement that rejects an unknown mode
# sits below gate and apply_base, so until this guard existed `gcvm25.sh wibble` MOVED THE WAL ONTO
# vPMEM, set mmap on, left the nodes stopped -- and then printed a usage message, looking for all
# the world like a command that had done nothing. Every typo silently reconfigured the lab, and the
# next campaign would have started from a base nobody applied on purpose. Found by mutation-testing
# the stage guard, 2026-12-04.
case "${1:-screen}" in
  gate|upgrade|preflight|screen|deep|soak|stage|restore) ;;
  *) echo "usage: gcvm25.sh [gate|upgrade|preflight|screen|deep|soak|stage|restore] [arm ...]"
     echo "ABORT: unknown mode '${1:-}' -- nothing has been touched."
     exit 1 ;;
esac

# Same trap, and worse: 'stage' LEAVES the lab configured and deliberately skips the restore, so an
# unnamed one would set up each arm in turn and walk away having left the LAST one applied -- a
# config nobody chose, under no name, with the restore suppressed.
if [ "${1:-}" = stage ] && [ -z "${2:-}" ]; then
  echo "ABORT: 'stage' leaves the lab configured and does NOT restore. Name the arm:"
  echo "         gcvm25.sh stage PHEAP8"
  echo "       Unnamed, it would stage every arm in turn and leave the last one applied."
  exit 1
fi

BENCH="$HOME/Code/DemoGradleProject/gridgain-demo-toolkit-dev/benchmark"

# ⚠️ OVERRIDABLE for the same reason INSTANCE is: a campaign that deploys its OWN cluster needs a
# lab.env naming that cluster, because bench.sh reads LAB_CLUSTER/LAB_CONTROL out of this file and
# would otherwise drive load at, and read the state of, the cluster the LAST campaign deployed.
# Leave it unset and every existing invocation is unchanged.
ENVF="${ENVF:-$BENCH/lab.env.lpar-arme}"
. "$ENVF"

SRV1=129.40.56.124
SRV2=129.40.56.120

# The deployed cluster's `host_instance_name`, which is what names EVERY path and unit below --
# /opt/gridgain-demo/<INSTANCE>, /var/log/gridgain-demo/<INSTANCE>, gridgain-<INSTANCE>-N.service.
#
# ⚠️ IT DEFAULTS TO power-demo, so every existing invocation of this script is unchanged. Override
# it only for a campaign that deploys its OWN cluster -- Phase 3's topology arms, which redeploy
# between arms and cannot all be called power-demo.
#
# ⚠️ DO NOT take the instance name from lab.env.*. Those files carry a LAB_CLUSTER (lab.env.lpar-c4
# says pilot-c4) which is the CONFIG ENTRY name, not the instance name, and the two differ: the
# live cluster is config entry `power-demo` on template `power-gg8`. Worse, a torn-down instance
# leaves its /opt/gridgain-demo/<name>/dist tree behind -- teardown keeps the distribution -- so a
# wrong name can resolve to a real, runnable, STALE control.sh instead of failing loudly.
INSTANCE=${INSTANCE:-power-demo}

# How many node units each of the two server machines runs. EVERY node-count check below derives
# from it: the gate's per-host unit count, start_nodes' target, and verify_cmdline's.
#
# ⚠️ IT WAS THE LITERAL 4, IN SIX PLACES, AND THAT IS WHY THIS EXISTS. A 2-node topology arm
# (1 node per machine) starts both its nodes, waits the full 300 s for a 4 that can never arrive,
# then reports "FAIL: 2/4 alive after the settle -- they started and died" about two perfectly
# healthy nodes and aborts the arm. The failure text names the wrong cause, which is the expensive
# part: it sends you to journalctl for a crash that did not happen.
NODES_PER_HOST=${NODES_PER_HOST:-2}
NODES_TOTAL=$(( NODES_PER_HOST * 2 ))

CONF=/opt/gridgain-demo/$INSTANCE/conf
LOGROOT=/var/log/gridgain-demo/$INSTANCE
NVME_WAL=/data2/gridgain-demo/$INSTANCE
DATAROOT=/data/gridgain-demo/$INSTANCE
PMEM=/mnt/pmem
SVCUSER=gridgain
JDKROOT=/opt/gridgain-demo/jdk
JDK_OJ9=17.0.20.10          # IBM Semeru / OpenJ9 -- what the toolkit ships
JDK_HS=hotspot-17           # Red Hat build of OpenJDK 17.0.21 -- HotSpot, so G1/Parallel/Z/Shenandoah
JDK_HS25=hotspot-25         # Red Hat build of OpenJDK 25.0.5 -- where ZGC is GENERATIONAL
# The return path. ⚠️ OVERRIDABLE, and a campaign that REDEPLOYS must override it: a snapshot is
# node.env bytes for a specific set of node directories, so gg8102-baseline (taken on power-demo's
# four nodes) is not a return path for a freshly deployed two-node cluster -- jvm_set would rebuild
# node.env from another cluster's file. Topology arms take their own, per arm, after deploying.
SNAP=${SNAP:-gg8102-baseline}
SNAPROOT=/opt/gridgain-demo/jvm-snapshots
GG_TAG=8.10.2-openjdk17     # the image tag this campaign upgrades the cluster to
GG_WANT=8.10.2              # what a running node must report; checked, never assumed
CFG="src/main/resources/demo-config-lpar-pilot.yaml"
CLUSTER=$INSTANCE
GENERATOR=pilot-load-big
OUT="$(dirname "$0")/gcvm25-out"

# ⚠️ ARMS_FILE makes a campaign DATA rather than a copy of this script. Everything above and below
# -- gate, the 8.10.2/JDK version checks, the WAL/mmap base, restore, kill_generator, the two
# verify stages -- is campaign-independent and must not be duplicated to ask a new question. An
# arms file sets CAMPAIGN_TITLE and OUT and defines campaign_arms(), which calls arm() exactly as
# the built-in table does. Sourced HERE, before the title is printed, so a Parallel campaign does
# not write its results under a banner reading "DOES GENERATIONAL ZGC ... BEAT WHAT WE HAVE?" --
# a mislabelled log is the thing that costs a day three weeks later.
if [ -n "${ARMS_FILE:-}" ]; then
  [ -r "$ARMS_FILE" ] || { echo "ABORT: ARMS_FILE '$ARMS_FILE' is not readable."; exit 1; }
  . "$ARMS_FILE"
  command -v campaign_arms >/dev/null \
    || { echo "ABORT: '$ARMS_FILE' defines no campaign_arms() -- nothing would run."; exit 1; }
fi
mkdir -p "$OUT"

# ⚠️ SET AFTER THE ARMS FILE IS SOURCED, so a campaign can override them and the defaults still
# apply to every campaign that does not care.
#
# LABEL_PREFIX exists for the same reason CAMPAIGN_TITLE does. The label is what bench.sh writes
# into the run log and the capture filenames, so a hardcoded "GCVM25-" would file a checkpoint
# campaign's runs under the name of the generational-ZGC one -- the mislabelling this script's own
# ARMS_FILE comment calls the thing that costs a day three weeks later.
#
# ⚠️ RUN_SECS IS NOT A STYLE KNOB WHEN THE ARM CHANGES A PERIODIC EVENT. A 900 s run holds five
# 180 s checkpoints but only two and a half 360 s ones, so a long-interval arm would be scored on a
# run that happens to contain a fractional checkpoint -- and we have been bitten by exactly this
# before, when 3-minute runs held exactly one checkpoint and p99 turned out to be a run-length
# artefact rather than a property of the config. A campaign that moves the checkpoint interval must
# lengthen the run until every arm contains enough whole periods for the fraction not to matter.
LABEL_PREFIX=${LABEL_PREFIX:-GCVM25}
WARM_SECS=${WARM_SECS:-300}
WARM_WIN=${WARM_WIN:-3m}
RUN_SECS=${RUN_SECS:-900}
RUN_WIN=${RUN_WIN:-12m}

# vm kind -> installed JDK directory. The three kinds differ ONLY here and in the log format:
# hs and hs25 both write -Xlog text, so every HotSpot code path below treats them alike.
vm_jdk(){
  case $1 in
    oj9)  echo "$JDK_OJ9"  ;;
    hs)   echo "$JDK_HS"   ;;
    hs25) echo "$JDK_HS25" ;;
    *) echo "ABORT: unknown vm kind '$1'" >&2; exit 1 ;;
  esac
}
mkdir -p "$OUT"

# ⚠️ [A-Za-z0-9], NOT [A-Za-z]. "G1" has a DIGIT in it, and G1 is the only collector whose name
# does -- UseZGC, UseParallelGC and UseShenandoahGC all match a letters-only class, so a letters-
# only pattern looks correct right up until the one collector you are actually testing. It cost a
# preflight: verify_cmdline could not find -XX:+UseG1GC and aborted, and worse, jvm_set's strip
# could not REMOVE it, so a later ZGC arm would have run with both collector flags set.
# The thread flags are spelled out rather than matched as -XX:[A-Za-z]*=, which also swallowed
# -XX:MaxDirectMemorySize=1g and printed it back truncated.
# ⚠️ GENERIC, not a whitelist of the flags we happened to use so far. The old version listed
# individual flag names, so -XX:+AlwaysPreTouch matched nothing, was invisible to the command-line
# check, and the arm aborted reporting the flag absent when it was very likely present. A
# verification that can only see flags someone remembered to add is not a verification: it reports
# "not found" for anything new, which is the same reassuring-absence failure as everywhere else.
GCFLAG_RE='-Xgcthreads[0-9]*\|-Xgcpolicy:[a-z]*\|-Xm[snx][0-9a-zA-Z]*\|-XX:[+-][A-Za-z0-9]*\|-XX:[A-Za-z0-9]*=[0-9A-Za-z]*'

sshx(){ local h=$1; shift; $LAB_SSH root@"$h" "$@" 2>&1 | grep -v '^Warning: Permanently added'; }
hdr(){ echo; echo "######## $* ########"; date -u +%Y-%m-%dT%H:%M:%SZ; }
die(){ echo; echo "ABORT: $*" >&2; exit 1; }
nodes_on(){ sshx "$1" "systemctl list-units 'gridgain-$INSTANCE-*' --no-legend | awk '{print \$1}'" ; }
# From the CONFIG dirs, because these run while the nodes are STOPPED, when list-units returns
# nothing and every loop would silently do nothing.
nodes_on_files(){ sshx "$1" "ls -d $CONF/node-* 2>/dev/null | sed 's#.*/node-##'" ; }

# --------------------------------------------------------------------------- gate
check_pmem(){
  local rc=0
  for h in "$SRV1" "$SRV2"; do
    local m; m=$(sshx "$h" "mount | grep ' /mnt/pmem ' || true")
    case "$m" in
      *dax=always*) echo "  ok   $h: $PMEM mounted with dax=always" ;;
      "")           echo "  FAIL $h: $PMEM is NOT MOUNTED -- a WAL written there lands on the root disk"; rc=1 ;;
      *)            echo "  FAIL $h: $PMEM mounted WITHOUT dax=always ('$m')"; rc=1 ;;
    esac
  done
  return $rc
}

check_snapshot(){
  local rc=0 h
  for h in "$SRV1" "$SRV2"; do
    if [ "$(sshx "$h" "[ -d $SNAPROOT/$SNAP ] && echo yes || echo no")" = "yes" ]; then
      echo "  ok   $h: return snapshot '$SNAP' present"
    else
      echo "  FAIL $h: no return snapshot '$SNAP' -- run: ./jvmswitch.sh save $SNAP"; rc=1
    fi
  done
  local j
  for h in "$SRV1" "$SRV2"; do
    for j in "$JDK_HS" "$JDK_HS25"; do
      [ "$(sshx "$h" "[ -x $JDKROOT/$j/bin/java ] && echo yes || echo no")" = "yes" ] \
        || { echo "  FAIL $h: no runnable java at $JDKROOT/$j -- run: ./gcvm25.sh upgrade"; rc=1; }
    done
  done
  return $rc
}

# The cluster must already BE the version this campaign claims to measure. Read from a running
# node, never from the config file: the config says what we asked for, and a deploy that skipped
# on config drift exits 0 having changed nothing.
# ⚠️ Reads the CURRENT log, not every log in the directory. Teardown deliberately KEEPS the logs
# ("Logs are kept under /var/log/gridgain-demo/<cluster>"), so that directory accumulates the
# startup banner of every version ever run on this machine. The old check grepped all of them and
# took `sort -u | tail -1` -- a LEXICOGRAPHIC sort, in which 8.9.33 sorts AFTER 8.10.2. It
# therefore reported 8.9.33 against a node that was running 8.10.2, and would just as readily
# report a version that had not run for months. It is a false NEGATIVE here and a false POSITIVE
# on any downgrade.
#
# Two independent facts, because they fail differently:
#   jar     -- what is INSTALLED under dist/current
#   banner  -- what the running JVM actually loaded
# They disagree exactly when a deploy installed a new version and the nodes were never restarted,
# which is a real state this campaign has been in and which neither check alone would catch.
check_gg_version(){
  local rc=0 h jar ver dist="${CONF%/conf}/dist"
  for h in "$SRV1" "$SRV2"; do
    # Strip the whole filename, not a greedy digit class: '[0-9][0-9.]*' on
    # gridgain-core-8.10.2.jar swallows the dot before "jar" and yields "8.10.2." -- which then
    # fails to equal "8.10.2" and reports a mismatch against a correct install.
    jar=$(sshx "$h" "ls $dist/current/libs/ 2>/dev/null | grep -E '^gridgain-core-.*\\.jar$' | head -1 | sed 's/^gridgain-core-//; s/\\.jar$//'")
    # ⚠️ THE WHOLE ROTATION FAMILY OF THE CURRENT NODE START, not just its newest file.
    # The log rotates at 10 MB into ignite-<id>.0.log (current), .1, .2, .3 (oldest), and the
    # startup banner is written ONCE, so it lives in the OLDEST member. Any run long enough to
    # write 40 MB of log pushes the banner out of the current file -- the 13 h soak did exactly
    # that -- and reading only the newest file then reports the version as 'unknown' for a cluster
    # that is running precisely what was asked of it. That is a false negative on a gate whose
    # entire job is to refuse to measure the wrong version, and it blocks the campaign hardest
    # right after the long run that earned the right to start one.
    # Scoping to the current <id> keeps the original fix intact: logs of OTHER node starts, which
    # a lexicographic sort once picked a months-old version out of, are still not read.
    ver=$(sshx "$h" "
      newest=\$(ls -t $LOGROOT/node-*/ignite-*.log 2>/dev/null | head -1)
      [ -n \"\$newest\" ] || exit 0
      fam=\$(echo \"\$newest\" | sed -E 's/\\.[0-9]+\\.log\$//')
      grep -hoE '>>> ver\\. [0-9][^ #]*' \"\$fam\".*.log 2>/dev/null | head -1 | awk '{print \$3}'")
    if [ "$ver" = "$GG_WANT" ] && [ "$jar" = "$GG_WANT" ]; then
      echo "  ok   $h: running GridGain $GG_WANT (jar and banner agree)"
    elif [ "$jar" = "$GG_WANT" ]; then
      echo "  FAIL $h: $GG_WANT is INSTALLED but the running node reports '${ver:-unknown}'"
      echo "       -- the nodes were never restarted onto it. Restart them, do not redeploy."; rc=1
    else
      echo "  FAIL $h: installed '${jar:-unknown}', running '${ver:-unknown}', want '$GG_WANT'"
      echo "       -- run: ./gcvm25.sh upgrade"; rc=1
    fi
  done
  return $rc
}

gate(){
  hdr "GATE"
  local rc=0

  # ⚠️ FIRST, because every check below reads sshx OUTPUT as the machine's answer and sshx merges
  # stderr into stdout. An unreachable host does not make these checks fail quietly -- it makes
  # them fail LOUDLY AND FALSELY. Measured 2026-12-06, when the lab VPN dropped between the
  # datagen loop and check_pmem:
  #     FAIL 129.40.56.124: /mnt/pmem mounted WITHOUT dax=always ('ssh_dispatch_run_fatal: ...')
  #     FAIL 129.40.56.124: no return snapshot 'topo-T2x4' -- run: ./jvmswitch.sh save topo-T2x4
  #     FAIL 129.40.56.124: no runnable java at /opt/gridgain-demo/jdk/hotspot-17
  # Six consecutive confident claims about the machines' CONFIGURATION, every one of them untrue,
  # each prescribing a remedy for a problem that did not exist. The only accurate word in the
  # section -- "timed out" -- appeared inside a parenthetical on a line whose headline said
  # something else entirely. require_hosts was already here, with this reasoning in its own
  # comment, and the gate simply never called it.
  if ! require_hosts "$SRV1" "$SRV2" $LAB_CLIENTS; then
    echo
    echo "GATE FAILED -- the lab is unreachable. Nothing was run, nothing changed, and NOTHING"
    echo "below this point was checked: a probe cannot be read as an answer until the host that"
    echo "would have answered it is proven reachable."
    exit 1
  fi

  for h in "$SRV1" "$SRV2" $LAB_CLIENTS; do
    local act failed procs
    act=$(sshx "$h" "systemctl list-units 'gridgain-datagen-*' --no-legend --all | awk '\$3==\"active\"||\$3==\"activating\"' | wc -l")
    failed=$(sshx "$h" "systemctl list-units 'gridgain-datagen-*' --no-legend --all | awk '\$3==\"failed\"||\$4==\"failed\"' | wc -l")
    procs=$(sshx "$h" "pgrep -c -f 'data-generator-gg[89]' 2>/dev/null; true" | head -1 | tr -cd '0-9')
    procs=${procs:-0}
    if [ "${act:-0}" != "0" ] || [ "${procs:-0}" != "0" ]; then
      echo "  FAIL $h: $act active datagen unit(s), $procs live generator process(es) -- a leaked run"; rc=1
    elif [ "${failed:-0}" != "0" ]; then
      sshx "$h" "systemctl reset-failed 'gridgain-datagen-*' 2>/dev/null; true" >/dev/null
      echo "  ok   $h: cleared $failed failed datagen unit record(s), no live processes"
    else
      echo "  ok   $h: no datagen units"
    fi
  done
  check_pmem || rc=1
  # ⚠️ Four checks, all skipped in upgrade mode, and for one reason: they are preconditions for
  # MEASURING, not for upgrading. The upgrade tears the cluster down and redeploys it, so a live
  # 4-node ACTIVE cluster is not something it needs -- it is something it destroys. Demanding it
  # made the upgrade unrunnable from the one state it most often starts in: a torn-down cluster,
  # which is also exactly where a failed previous upgrade leaves you. The snapshot and the version
  # are likewise what this run CREATES.
  #
  # Every other mode demands all four: they are what proves an arm measures the stack it claims,
  # against a live cluster, with a way back.
  if [ "${SKIP_STACK_CHECKS:-0}" = "1" ]; then
    echo "  --   upgrade mode: node, cluster-state, snapshot and version checks skipped"
    echo "       (this run tears the cluster down and rebuilds it, and creates both the others)"
  else
    for h in "$SRV1" "$SRV2"; do
      local c; c=$(nodes_on "$h" | wc -l | tr -d ' ')
      [ "$c" = "$NODES_PER_HOST" ] || { echo "  FAIL $h: $c node units running, expected $NODES_PER_HOST"; rc=1; }
    done
    local st
    st=$(sshx "$SRV1" "JAVA_HOME=$JDKROOT/current $LAB_CONTROL --host $SRV1 --port $LAB_CONTROL_PORT --state 2>/dev/null | grep -i '^Cluster is' | head -1")
    echo "  cluster: ${st:-<no answer>}"
    case "$st" in
      *[Ii]nactive*|*[Rr]ead-only*) echo "  FAIL: cluster is not ACTIVE ('$st')"; rc=1 ;;
      *[Aa]ctive*)                  : ;;
      *)                            echo "  FAIL: could not read cluster state ('$st')"; rc=1 ;;
    esac
    check_snapshot || rc=1
    check_gg_version || rc=1
  fi
  [ $rc -eq 0 ] || { echo; echo "GATE FAILED -- nothing was run, nothing changed."; exit 1; }
  echo "  gate passed"
}

state(){
  echo "  -- state: $1"
  for h in "$SRV1" "$SRV2"; do
    local u; u=$(nodes_on "$h" | head -1)
    sshx "$h" "echo \"    $h archive=\$(du -sm $DATAROOT/node-*/walarchive 2>/dev/null | awk '{s+=\$1} END{print s+0}')MiB store=\$(du -sm $DATAROOT/node-*/storage 2>/dev/null | awk '{s+=\$1} END{print s+0}')MiB up_since=\$(systemctl show $u -p ActiveEnterTimestamp --value)\""
  done
}

# ⚠️ EVERY probe in this script reads sshx OUTPUT as data, and sshx merges stderr into stdout. So
# when a host is unreachable the probe returns the SSH ERROR TEXT, which matches none of the
# expected patterns and silently takes the "nothing to do" branch. On 2026-12-02 that made the
# restore announce "walPath is already on the NVMe" and "running nodes: 4/4" about two machines it
# could not reach -- leaving the cluster on ZGC with its WAL on vPMEM while reporting success.
# Nothing may be DECIDED from a probe until the hosts are proven reachable. This is the proof.
require_hosts(){
  local h r bad=0
  for h in "$@"; do
    r=$(sshx "$h" "echo __LAB_OK__")
    case "$r" in
      *__LAB_OK__*) ;;
      *) echo "  UNREACHABLE: $h -- ${r:-<no output>}"; bad=1 ;;
    esac
  done
  return $bad
}

# ⚠️ An aborting run leaves the generator RUNNING on the client. bench.sh tears it down between
# runs, but not when the abort happens above bench.sh. On 2026-12-02 six datagen JVMs were left
# hammering the cluster for over three hours after the campaign died -- the exact leak that has
# previously added 35k ops/s to an unrelated measurement. Abort paths must clear it.
kill_generator(){
  local c units
  for c in $LAB_CLIENTS; do
    # Reachability FIRST: an unreachable client returns SSH error text, which contains no unit
    # name and would otherwise read as the reassuring "nothing is running" -- the same bug again.
    if ! require_hosts "$c"; then
      echo "  WARNING: cannot reach client $c, so a generator may STILL BE RUNNING there."
      echo "           Check before trusting any later measurement:"
      echo "             ssh $c 'systemctl list-units \"gridgain-datagen-*\"'"
      continue
    fi
    units=$(sshx "$c" "systemctl list-units 'gridgain-datagen-*' --no-legend | awk '{print \$1}' | tr '\n' ' '")
    case "$units" in
      *gridgain-datagen-*)
        echo "  stopping stranded generator units on $c: $units"
        sshx "$c" "systemctl stop $units" >/dev/null
        sleep 5
        echo "  $c: $(sshx "$c" "systemctl list-units 'gridgain-datagen-*' --no-legend | wc -l" | tr -d ' ') generator units left" ;;
      *) echo "  no generator units running on $c" ;;
    esac
  done
}

stop_nodes(){
  hdr "STOP ALL $NODES_TOTAL NODES (clean shutdown)"
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "systemctl stop \$(systemctl list-units 'gridgain-$INSTANCE-*' --no-legend | awk '{print \$1}' | tr '\n' ' ')"
  done
  sleep 20
  for h in "$SRV1" "$SRV2"; do echo "  $h: $(nodes_on "$h" | wc -l | tr -d ' ') node units still running"; done
}

start_nodes(){
  hdr "START ALL $NODES_TOTAL NODES"
  # list-unit-FILES: the nodes are stopped, so list-units returns nothing and `systemctl start`
  # would be handed an empty argument list -- starting nothing and exiting 0.
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "systemctl start \$(systemctl list-unit-files 'gridgain-$INSTANCE-*' --no-legend | awk '{print \$1}' | tr '\n' ' ')"
  done
  local waited=0
  while [ $waited -lt 300 ]; do
    local up=0
    for h in "$SRV1" "$SRV2"; do up=$(( up + $(nodes_on "$h" | wc -l | tr -d ' ') )); done
    echo "  running nodes: $up/$NODES_TOTAL  (${waited}s)"
    [ "$up" = "$NODES_TOTAL" ] && break
    sleep 15; waited=$(( waited + 15 ))
  done
  sleep 30
  # ⚠️ RE-CHECK AFTER THE SETTLE. systemd reports a unit active the instant the process forks, so
  # the loop above has reported all nodes up for nodes that then died 2 s later.
  local up=0
  for h in "$SRV1" "$SRV2"; do up=$(( up + $(nodes_on "$h" | wc -l | tr -d ' ') )); done
  echo "  running nodes after settle: $up/$NODES_TOTAL"
  if [ "$up" != "$NODES_TOTAL" ]; then
    echo "  FAIL: $up/$NODES_TOTAL alive after the settle -- they started and died. Recent errors:"
    for h in "$SRV1" "$SRV2"; do
      sshx "$h" "journalctl -u 'gridgain-$INSTANCE-*' --since '-3 min' --no-pager 2>/dev/null | grep -i 'Caused by\|Permission denied\|Unrecognized\|Error occurred during initialization' | tail -4 | sed 's#^#    '$h': #'"
    done
    return 1
  fi
}

# --------------------------------------------------------------------------- WAL (move, never wipe)
# ⚠️ The page store records the WAL pointer of its last checkpoint. Pointed at an EMPTY WAL
# directory GG8 refuses to start ("Failed to read checkpoint record from WAL"). A clean stop does
# NOT make the WAL disposable. Move it; never recreate it.
wal_move(){
  local src=$1 dest=$2
  hdr "MOVE THE WAL $src -> $dest (moved, never recreated)"
  local rc=0
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      local out
      out=$(sshx "$h" "
        set -e
        src=$src/node-$n/wal; dst=$dest/node-$n/wal
        before=\$(find \$src -mindepth 1 2>/dev/null | wc -l)
        if [ \"\$before\" -eq 0 ]; then echo \"  node-$n: SOURCE EMPTY (\$src)\"; exit 9; fi
        rm -rf \$dst; mkdir -p $dest/node-$n; mv \$src \$dst; mkdir -p \$src
        chown -R $SVCUSER:$SVCUSER $dest/node-$n \$src; chmod 750 \$dst \$src
        after=\$(find \$dst -mindepth 1 | wc -l)
        if [ \"\$after\" -lt \"\$before\" ]; then echo \"  node-$n: MOVE INCOMPLETE \$before -> \$after\"; exit 8; fi
        echo \"  node-$n: moved \$before entries -> \$after at \$dst\"
      ")
      echo "$out"
      case "$out" in *"SOURCE EMPTY"*|*"MOVE INCOMPLETE"*) rc=1 ;; esac
    done
  done
  return $rc
}

# walPath is COLUMN-ALIGNED in the rendered XML; a single-space regex reads a present property as
# absent. Match by name, rewrite only the value.
wal_set(){
  local dest=$1
  hdr "POINT THE WAL AT $dest"
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      sshx "$h" "
        f=$CONF/node-$n/ignite-node-cfg.xml
        sed -i -E 's#(<property name=\"walPath\"[[:space:]]+value=\")[^\"]*(\")#\1$dest/node-$n/wal\2#' \$f
        mkdir -p $dest/node-$n/wal; chown -R $SVCUSER:$SVCUSER $dest/node-$n; chmod 750 $dest/node-$n/wal
        echo \"  node-$n: \$(grep -oE '<property name=\"walPath\"[[:space:]]+value=\"[^\"]*\"' \$f | grep -oE 'value=\"[^\"]*\"')\"
      "
    done
  done
}

# IGNITE_WAL_MMAP is a JVM SYSTEM PROPERTY inside JVM_OPTS, not a bare environment variable.
mmap_set(){
  local v=$1
  hdr "SET -DIGNITE_WAL_MMAP=$v"
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      sshx "$h" "
        f=$CONF/node-$n/node.env
        if grep -q -- '-DIGNITE_WAL_MMAP' \$f; then
          sed -i 's#-DIGNITE_WAL_MMAP=[a-zA-Z]*#-DIGNITE_WAL_MMAP=$v#' \$f
        else
          sed -i 's#^\(JVM_OPTS=.*\)\$#\1 -DIGNITE_WAL_MMAP=$v#' \$f
        fi
        echo \"  node-$n: \$(grep -o -- '-DIGNITE_WAL_MMAP=[a-zA-Z]*' \$f | head -1)\"
      "
    done
  done
}

# --------------------------------------------------------------------------- cluster XML properties
# Properties of DataStorageConfiguration that no JVM flag can reach -- checkpointFrequency,
# walSegmentSize and the like. They live in the rendered cluster XML next to walPath.
#
# ⚠️ THE RENDERED XML CARRIES NONE OF THEM. The toolkit emits storagePath, walPath and
# walArchivePath and nothing else, so every one of these settings is currently at GridGain's
# built-in default -- which is WHY an arm has to INSERT a property rather than rewrite a value, and
# why the walPath substitution pattern above cannot simply be reused.
#
# ⚠️ INSERTING A SECOND COPY OF A PROPERTY THAT IS ALREADY THERE IS THE FAILURE MODE TO FEAR.
# Spring takes the last definition of a duplicated property, so a duplicate does not error -- it
# silently decides the arm, and which one wins depends on insertion order. props_apply refuses to
# insert over an existing unmarked property for exactly that reason. If the toolkit ever starts
# emitting checkpointFrequency, every arm here must abort rather than quietly stack a second one.
#
# Inserted lines carry a marker comment so they can be removed exactly, the way jvm_set rebuilds
# node.env from pristine bytes instead of trying to subtract flags by name. Stripping by marker
# cannot leak an arm into the next one; stripping by property name could not strip a property an
# arm stopped setting.
PROP_MARK="CAMPAIGN-PROP"

# ⚠️ DONE IN PYTHON ON THE HOST, FED OVER STDIN, rather than with an in-line sed. Not a style
# preference -- the obvious sed is WRONG and looks right:
#
#   s#(<property name="walArchivePath"[^/]*/>)#\1\n  ...#
#
# `[^/]*` can never reach that element's `/>`, because the value it has to cross is a PATH and is
# full of slashes. The expression simply never matches, so the insert silently does nothing, the
# read-back finds no property, and the arm would have been reported as failing to apply for a
# reason that had nothing to do with the lab. Appending after a matched LINE needs no pattern for
# the value at all, and the quoting to express that through two levels of shell is worse than the
# problem it solves.
props_apply(){
  local props=$1
  hdr "CLUSTER PROPERTIES: ${props:-<none -- shipped defaults>}"
  local rc=0
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      local out
      out=$($LAB_SSH root@"$h" \
            "python3 - $CONF/node-$n/ignite-node-cfg.xml node-$n '$PROP_MARK' '$props'" 2>&1 <<'PY'
import sys, re, io

path, label, mark, props = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4].split()
try:
    lines = open(path).read().splitlines(True)
except OSError as e:
    print("  %s: NO CONFIG FILE (%s)" % (label, e)); raise SystemExit(1)

# Strip this campaign's previous inserts first, unconditionally -- an arm that sets nothing must
# measure nothing left over.
lines = [l for l in lines if mark not in l]

anchor = None
for i, l in enumerate(lines):
    if '<property name="walArchivePath"' in l:
        anchor = i
if anchor is None:
    print("  %s: NO ANCHOR -- walArchivePath not in the config" % label); raise SystemExit(4)

indent = re.match(r'\s*', lines[anchor]).group(0)
for kv in props:
    name, _, val = kv.partition("=")
    if any('<property name="%s"' % name in l for l in lines):
        print("  %s: DUPLICATE %s already in the config" % (label, name)); raise SystemExit(2)
    lines.insert(anchor + 1,
                 '%s<property name="%s" value="%s"/> <!-- %s -->\n' % (indent, name, val, mark))

open(path, "w").writelines(lines)   # in place, so owner and mode are kept

# Read back from DISK, not from the list we just built: the claim is about the file.
text = open(path).read()
for kv in props:
    name = kv.partition("=")[0]
    m = re.search(r'<property name="%s"\s+value="([^"]*)"' % re.escape(name), text)
    if not m:
        print("  %s: INSERT FAILED for %s" % (label, name)); raise SystemExit(3)
    print("  %s: %s = %s" % (label, name, m.group(1)))
if not props:
    print("  %s: cleared, shipped defaults" % label)
PY
      )
      echo "$out"
      case "$out" in
        *"NO CONFIG FILE"*|*DUPLICATE*|*"INSERT FAILED"*|*"NO ANCHOR"*) rc=1 ;;
      esac
    done
  done
  return $rc
}

# Stage 2 for cluster properties: what the NODE DID with them, not what the file says.
#
# ⚠️ A checkpoint fires on whichever comes first, the timer or the dirty-page threshold, so the
# configured frequency is an upper bound on the observed interval and not a prediction of it. An
# arm whose checkpoints are actually being driven by dirty pages is not measuring its own setting,
# and it would still produce a perfectly plausible number. Reading the interval AND the reason is
# the only way to tell those apart.
verify_checkpoints(){
  local arm=$1 want_ms=$2
  [ -n "$want_ms" ] || return 0
  hdr "VERIFY STAGE 2b -- the checkpoint interval the nodes actually kept (arm $arm)"
  local rc=0
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      local out
      # The CURRENT ignite log only: the directory holds one per node start, dozens of them, and
      # the newest is this arm's. Reading them all would average this arm with every arm before it.
      out=$(sshx "$h" "
        d=$LOGROOT/node-$n
        cur=\$(ls -t \$d/ignite-*.log 2>/dev/null | head -1)
        [ -n \"\$cur\" ] || { echo 'NOLOG'; exit 0; }
        grep 'Checkpoint started' \"\$cur\" | tail -12 \
          | sed -E 's/^\[([0-9T:.-]+)\].*reason='\"'\"'([a-z ]*)'\"'\"'.*/\1 \2/'
      ")
      local median reasons
      median=$(printf '%s\n' "$out" | python3 -c "
import sys,datetime
ts=[];rs=[]
for line in sys.stdin:
    p=line.split()
    if len(p)<2 or p[0]=='NOLOG': continue
    try: ts.append(datetime.datetime.fromisoformat(p[0]))
    except ValueError: continue
    rs.append(' '.join(p[1:]))
if len(ts)<3: print('FEW 0'); raise SystemExit
d=sorted((ts[i+1]-ts[i]).total_seconds() for i in range(len(ts)-1))
print('%.1f %s' % (d[len(d)//2], ','.join(sorted(set(rs)))))
" 2>/dev/null)
      local secs=${median%% *}; reasons=${median#* }
      local want_s=$(( want_ms / 1000 ))
      local ok="ok  "
      case "$secs" in
        FEW) ok="FAIL"; rc=1 ;;
        *) # within 15% of the configured period
           awk -v a="$secs" -v b="$want_s" 'BEGIN{exit !(a>b*0.85 && a<b*1.15)}' \
             || { ok="FAIL"; rc=1; } ;;
      esac
      echo "  $ok node-$n: median checkpoint interval ${secs}s (configured ${want_s}s)  reasons: ${reasons:-?}"
    done
  done
  if [ $rc -ne 0 ]; then
    echo
    echo "ABORT: arm '$arm' did not keep its configured checkpoint interval. Either the property"
    echo "did not take, or dirty pages are driving checkpoints and the interval is not the thing"
    echo "being varied. Measuring now would file someone else's experiment under this arm's name."
    restore; exit 1
  fi
}

# --------------------------------------------------------------------------- the JDK behind the nodes
jdk_use(){
  local which=$1
  hdr "SWITCH JDK -> $which"
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "ln -sfn $JDKROOT/$which $JDKROOT/current" >/dev/null
    echo "  $h: $(sshx "$h" "$JDKROOT/current/bin/java -version 2>&1 | sed -n 2p")"
  done
}

# --------------------------------------------------------------------------- the GC flags under test
# ⚠️ Strips BOTH VMs' flags, not just the one in use. An arm that left -Xgcthreads8 behind would
# stop HotSpot from starting at all, and an arm that left -XX:+UseG1GC behind would be silently
# ignored by OpenJ9 -- the second is the dangerous one, because it still produces a number.
# -XX:MaxDirectMemorySize is deliberately NOT stripped: it is required, and it is not under test.
# ⚠️ REBUILDS node.env from the snapshot's pristine bytes, then appends this arm's flags. It used
# to SUBTRACT instead -- a sed with a hand-maintained list of flag names to strip. Any flag outside
# that list survived into every later arm: -XX:+AlwaysPreTouch is not in it, so the pretouch arm
# would have leaked pretouch into the 8 GiB arm AND into the bracket-closing repeat of the
# baseline, quietly turning the control into a contaminated arm. The whole point of a closing
# bracket is that it is byte-identical to the opening one.
#
# Rebuilding cannot leak: every arm starts from the same bytes whatever the previous arm set.
#
# ⚠️ REBUILDING ALONE IS NOT ENOUGH, and assuming it was nearly cost every HotSpot arm. The
# snapshot is the PRISTINE shipped config, and the shipped config reads:
#
#   JVM_OPTS=-Xms2g -Xmx2g -XX:MaxDirectMemorySize=1g -XX:ParallelGCThreads=1 -DIGNITE_WAL_MMAP=false ...
#
# It used to read -Xgcthreads1 there, an OPENJ9 flag. Appended to a HotSpot arm that was an
# unrecognised -X option and HotSpot refused to start rather than ignoring it -- so a missed strip
# killed the arm at start_nodes instead of mismeasuring it. -Xms2g/-Xmx2g would also have
# duplicated the arm's own heap flags.
#
# So: rebuild, THEN strip, THEN append. The strip list here is a different animal from the one
# this function used to carry. That one had to anticipate every flag any arm might ever set, which
# is why -XX:+AlwaysPreTouch escaped it. This one only has to cover what is actually IN the
# pristine file -- a fixed, short, inspectable set that cannot grow as campaigns add arms.
# -XX:MaxDirectMemorySize is deliberately KEPT: no arm controls it, and dropping it would quietly
# change the baseline for every measurement.
#
# ⚠️ THE STRIP LIST IS A FUNCTION OF THE PRISTINE FILE, so editing one without the other breaks the
# invariant silently. On 2026-12-08 the JDK-25 switchover rewrote the shipped -Xgcthreads1 as
# -XX:ParallelGCThreads=1 (HotSpot on both sides now, so the OpenJ9 spelling could not stay) and
# did NOT extend this list. The new spelling matched nothing here, survived the strip, and every
# measured command line carried BOTH the shipped =1 and the arm's =8 -- precisely the "two values
# for one knob" the guard below exists to refuse, waved through because the guard was looking for
# the old spelling too. Measured on the lab afterwards: HotSpot takes the LAST occurrence, so =8
# won and that campaign's numbers stood. An arm that sets no GC-thread count would not have been
# so lucky -- it would have run the shipped 1 and reported it as the default.
#
# If you change the shipped JVM_OPTS, change this list in the same edit.
#
# ⚠️ The snapshot carries -DIGNITE_WAL_MMAP=FALSE, the shipped default, not the measurement base's
# true. Callers must re-apply mmap_set after this; arm() does, and verify_cmdline fails the arm if
# it was forgotten. The WAL PATH is safe -- it lives in the cluster XML, not in node.env.
jvm_set(){
  local flags=$1
  hdr "SET GC FLAGS: ${flags:-<none>}  (node.env rebuilt from snapshot '$SNAP')"
  for h in "$SRV1" "$SRV2"; do
    case "$(sshx "$h" "[ -d $SNAPROOT/$SNAP ] && echo __YES__ || echo __NO__")" in
      *__YES__*) ;;
      *) echo "ABORT: $h has no snapshot '$SNAP' to rebuild node.env from."; restore; exit 1 ;;
    esac
    for n in $(nodes_on_files "$h"); do
      local out
      out=$(sshx "$h" "
        f=$CONF/node-$n/node.env
        s=$SNAPROOT/$SNAP/node-$n.env
        if [ ! -r \$s ]; then echo \"MISSING_SNAPSHOT_ENV\"; exit 0; fi
        cp -p \$s \$f || { echo 'COPY_FAILED'; exit 0; }
        # Strip only what the PRISTINE file itself carries: the VM-specific and heap flags this
        # campaign controls. -XX:MaxDirectMemorySize and every -D property are left alone.
        sed -i -E 's#[ ]*-Xgcthreads[0-9]+##g; s#[ ]*-Xgcpolicy:[a-zA-Z]+##g; s#[ ]*-Xm[sxn][0-9]+[kKmMgG]?##g; s#[ ]*-XX:ParallelGCThreads=[0-9]+##g' \$f
        # Nothing the arm sets may survive from the pristine file. If one did, the arm would run
        # with two values for the same knob and the VM would silently pick one.
        if grep -qE 'JVM_OPTS=.*(-Xgcthreads|-Xgcpolicy:|-Xm[sxn][0-9]|-XX:ParallelGCThreads=)' \$f; then
          echo \"STRIP_FAILED \$(grep -o '^JVM_OPTS=.*' \$f)\"; exit 0
        fi
        sed -i 's#^\(JVM_OPTS=.*\)\$#\1 $flags#' \$f
        echo \"OK \$(grep -o -- '$GCFLAG_RE' \$f | tr '\n' ' ')\"
      ")
      # Match the success token POSITIVELY. A node left un-rebuilt would silently keep the PREVIOUS
      # arm's flags -- precisely the contamination this function exists to prevent -- and an SSH
      # error string matches neither token, so it must abort too rather than fall through.
      case "$out" in
        OK*) echo "  node-$n: ${out#OK }" ;;
        *)   echo "  node-$n: FAILED TO REBUILD -- ${out:-<no output>}"
             echo; echo "ABORT: node.env was not rebuilt, so this arm would run on the previous"
             echo "       arm's flags under a new name. Restoring."
             restore; exit 1 ;;
      esac
    done
  done
}

# ⚠️ The two VMs have completely different GC logging flags and completely different log FORMATS.
# OpenJ9 writes XML that gcdecomp.py/gctrend.py parse; HotSpot writes -Xlog text that they cannot.
# The analysis for HotSpot arms is a separate parser -- do not point the OpenJ9 scripts at them.
gclog_set(){
  local vm=$1 flag
  hdr "ENABLE GC LOGGING ($vm)"
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      if [ "$vm" = "oj9" ]; then
        flag="-Xverbosegclog:$LOGROOT/node-$n/gc.log"
      else
        # Deliberately NOT gc*: that pulls in gc+ergo and friends and writes hundreds of MiB an
        # hour. These selectors carry the pause, its CPU, the worker count the arm is verified
        # against, and the full stop-the-world window.
        #
        # ⚠️ gc+phases is here because of what the 8.9.33 campaign lost. At gc=info ZGC prints ONLY
        # its cycle summary -- its stop-the-world phases live at gc+phases -- so the ZGC arm came
        # back with zero pause records and the parser skipped it in silence. Its pauses had to be
        # reconstructed from the safepoint log. ZGC is the lead candidate here, so log its phases.
        flag="-Xlog:gc=info,gc+phases=info,gc+cpu=info,gc+task=info,safepoint=info:file=$LOGROOT/node-$n/gc.log:time,uptime,level,tags"
      fi
      sshx "$h" "
        f=$CONF/node-$n/node.env
        sed -i 's#[ ]*-Xverbosegclog:[^ ]*##g; s#[ ]*-Xlog:[^ ]*##g' \$f
        sed -i 's#^\(JVM_OPTS=.*\)\$#\1 $flag#' \$f
        rm -f $LOGROOT/node-$n/gc.log
        echo \"  node-$n: \$(grep -o -- '-Xverbosegclog:[^ ]*\|-Xlog:[^ ]*' \$f)\"
      "
    done
  done
}

gclog_reset(){
  # Fresh log per arm, so the verification below reads THIS arm and not the one before it.
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do sshx "$h" "rm -f $LOGROOT/node-$n/gc.log" >/dev/null; done
  done
}

# --------------------------------------------------------------------------- verification
# Stage 1: the flag is on the JVM's own command line. Proves the edit landed.
verify_cmdline(){
  local flags=$1
  hdr "VERIFY STAGE 1 -- the flags on the JVM command line"
  local rc=0 n_up=0
  for h in "$SRV1" "$SRV2"; do n_up=$(( n_up + $(nodes_on "$h" | wc -l | tr -d ' ') )); done
  # ⚠️ An empty loop is not a pass. With no nodes running every check below would print nothing,
  # rc would stay 0 and the campaign would benchmark a cluster that does not exist.
  if [ "$n_up" != "$NODES_TOTAL" ]; then
    echo "  FAIL: $n_up/$NODES_TOTAL nodes running -- nothing to verify."; restore; exit 1
  fi
  for h in "$SRV1" "$SRV2"; do
    for u in $(nodes_on "$h"); do
      local n=${u##*-}; n=${n%%.service}
      local pid cmd mm wal gclog jdk ok="ok  "
      pid=$(sshx "$h" "systemctl show $u -p MainPID --value")
      # MainPID is the ignite.sh bash wrapper; the JVM is its child.
      cmd=$(sshx "$h" "c=\$(pgrep -P $pid | head -1); tr '\0' ' ' < /proc/\$c/cmdline 2>/dev/null | grep -o -- '$GCFLAG_RE' | tr '\n' ' '")
      # ⚠️ The JDK the process is actually running, not the symlink's current target. A node that
      # survived a failed arm could be running the other VM entirely.
      jdk=$(sshx "$h" "c=\$(pgrep -P $pid | head -1); readlink -f /proc/\$c/exe 2>/dev/null")
      mm=$(sshx "$h" "c=\$(pgrep -P $pid | head -1); tr '\0' ' ' < /proc/\$c/cmdline 2>/dev/null | grep -o -- '-DIGNITE_WAL_MMAP=[a-zA-Z]*' | head -1")
      wal=$(sshx "$h" "find $PMEM/node-$n/wal -name '*.wal' 2>/dev/null | wc -l" | tr -cd '0-9')
      gclog=$(sshx "$h" "stat -c %s $LOGROOT/node-$n/gc.log 2>/dev/null || echo 0" | tr -cd '0-9')
      for want in $flags; do
        case "$cmd" in *"$want"*) : ;; *) ok="FAIL"; rc=1 ;; esac
      done
      [ "${mm:-}" = "-DIGNITE_WAL_MMAP=true" ] || { ok="FAIL"; rc=1; }
      [ "${wal:-0}" -gt 0 ] 2>/dev/null || { ok="FAIL"; rc=1; }
      [ "${gclog:-0}" -ge 200 ] 2>/dev/null || { ok="FAIL"; rc=1; }
      echo "  $ok node-$n: [$cmd] $mm  ${wal} wal segments on pmem  gc.log=${gclog}B"
      echo "       jvm: $jdk"
    done
  done
  [ $rc -eq 0 ] || { echo; echo "FLAGS NOT LIVE -- restoring, nothing measured."; restore; exit 1; }
}

# Stage 2: what the VM actually DID, read out of the GC log after the warm-up. This is the one that
# matters -- a flag on a command line proves sed worked, nothing more.
#   oj9 arms: nursery total, tenure total, activeThreads (OpenJ9 XML)
#   hs  arms: the collector named in the log, and the evacuation worker count actually used
verify_effect(){
  local arm=$1 vm=$2 want_a=$3 want_b=$4 want_log=$5
  hdr "VERIFY STAGE 2 -- what $vm did with the flags (arm $arm)"
  local rc=0
  for h in "$SRV1" "$SRV2"; do
    for u in $(nodes_on "$h"); do
      local n=${u##*-}; n=${n%%.service}
      local ok="ok  " line
      if [ "$vm" = "oj9" ]; then
        local nursery threads types
        nursery=$(sshx "$h" "grep -o 'type=\"nursery\" free=\"[0-9]*\" total=\"[0-9]*\"' $LOGROOT/node-$n/gc.log 2>/dev/null | tail -1 | grep -o 'total=\"[0-9]*\"' | tr -cd '0-9'")
        threads=$(sshx "$h" "grep -o 'activeThreads=\"[0-9]*\"' $LOGROOT/node-$n/gc.log 2>/dev/null | tail -1 | tr -cd '0-9'")
        types=$(sshx "$h" "grep -o '<gc-start[^>]*type=\"[a-z ]*\"' $LOGROOT/node-$n/gc.log 2>/dev/null | grep -o 'type=\"[a-z ]*\"' | sort | uniq -c | tr '\n' ' '")
        [ -n "$want_a" ] && { [ "${nursery:-0}" = "$want_a" ] || { ok="FAIL"; rc=1; }; }
        [ -n "$want_b" ] && { [ "${threads:-0}" = "$want_b" ] || { ok="FAIL"; rc=1; }; }
        line="nursery=${nursery:-?} (want ${want_a:-any})  gcThreads=${threads:-?} (want ${want_b:-any})  types: $types"
      else
        local collector workers kinds
        # ⚠️ Matched against the known collector banners, not a loose 'Using ...'. The log also
        # carries "Using 8 workers of 8 for evacuation" and may carry "Using Transparent Huge
        # Pages"; a loose match would pick one of those and abort the campaign over a log line.
        collector=$(sshx "$h" "grep -o 'Using G1\|Using Serial\|Using Parallel\|Using Shenandoah\|Using The Z Garbage Collector' $LOGROOT/node-$n/gc.log 2>/dev/null | head -1")
        workers=$(sshx "$h" "grep -o 'Using [0-9]* workers of [0-9]* for evacuation' $LOGROOT/node-$n/gc.log 2>/dev/null | tail -1 | grep -o 'of [0-9]*' | tr -cd '0-9'")
        kinds=$(sshx "$h" "grep -o 'Pause [A-Za-z()]* *[A-Za-z()]*' $LOGROOT/node-$n/gc.log 2>/dev/null | sort | uniq -c | sort -rn | head -4 | tr '\n' ' '")
        case "$collector" in *"$want_a"*) : ;; *) ok="FAIL"; rc=1 ;; esac
        [ -n "$want_b" ] && { [ "${workers:-0}" = "$want_b" ] || { ok="FAIL"; rc=1; }; }
        line="collector='${collector:-?}' (want '$want_a')  evacWorkers=${workers:-?} (want ${want_b:-any})  pauses: $kinds"
      fi
      # ⚠️ The ONLY honest test that ZGC on JDK 25 is GENERATIONAL. The banner is the same string
      # on both ("Using The Z Garbage Collector"), and -XX:+ZGenerational no longer exists -- it
      # was removed with non-generational ZGC in JDK 24 -- so there is no flag to read back and
      # nothing on the command line distinguishes them. Generational ZGC splits its work into
      # "Minor Collection" and "Major Collection"; the non-generational one logs a single
      # undifferentiated "Garbage Collection". Assert the log line, not the flag.
      if [ -n "$want_log" ]; then
        local hits
        hits=$(sshx "$h" "grep -c '$want_log' $LOGROOT/node-$n/gc.log 2>/dev/null" | tr -cd '0-9')
        [ "${hits:-0}" -gt 0 ] || { ok="FAIL"; rc=1; }
        line="$line  '$want_log' x${hits:-0}"
      fi
      echo "  $ok node-$n: $line"
    done
  done
  if [ $rc -ne 0 ]; then
    echo
    echo "ABORT: $vm did not honour the flags for arm '$arm'. Measuring would record something"
    echo "other than this arm under this arm's name, which is worse than measuring nothing."
    restore; exit 1
  fi
}

# --------------------------------------------------------------------------- run
# ABSOLUTE ops path (bench.sh cd's to LAB_PROJECT first) and ops-bounded/ not ops/ -- the latter
# has no key_space, so reads MISS and it is a different workload that still reports a number.
run_bench(){
  local label=$1 runs=$2 secs=$3 win=$4
  hdr "BENCH $label: $runs x ${secs}s, $win window"
  local out
  out=$( cd "$BENCH" && ./bench.sh "$ENVF" "$label" "$BENCH/ops-bounded/c4.yaml" "$runs" "$secs" "$win" 2>&1 )
  echo "$out"
  # Check the OUTPUT, never the exit code: bench.sh returns 0 having discarded every run.
  #
  # ⚠️ These are TWO different conditions and the old gate conflated them. It matched
  # "FAILED TO START" anywhere in the output, so a single bad run out of four killed the whole
  # campaign under the message "produced no valid runs" -- printed directly beneath a line reading
  # "=> MEDIAN 74,981 ops/s from 2 valid run(s)". That cost the deep stage two good ZGC runs AND
  # the closing bracket arm that measures campaign drift.
  case "$out" in
    *"NO VALID RUNS"*)
      echo; echo "ABORT: '$label' produced no valid runs. Restoring."
      restore; exit 1 ;;
  esac
  # Some runs lost, some kept. A flaky run is worth continuing through; a dead lab is not, and the
  # difference is decided by asking the hosts rather than by the wording of the failure.
  case "$out" in
    *"FAILED TO START"*|*DISCARD*)
      echo
      echo "  ⚠️  '$label' lost at least one run -- the median above is over FEWER runs than the"
      echo "      $runs requested, so treat its uptime trend as incomplete."
      if ! require_hosts "$SRV1" "$SRV2" $LAB_CLIENTS; then
        echo
        echo "ABORT: the lab went unreachable during '$label'. Not continuing."
        restore; exit 1
      fi
      echo "      Hosts still reachable -- continuing." ;;
  esac
}

harvest(){
  local arm=$1
  hdr "HARVEST $arm"
  mkdir -p "$OUT/$arm"
  for h in "$SRV1" "$SRV2"; do
    for u in $(nodes_on "$h"); do
      local n=${u##*-}; n=${n%%.service}
      $LAB_SSH root@"$h" "cat $LOGROOT/node-$n/gc.log" > "$OUT/$arm/gc-node-$n.log" 2>/dev/null
      echo "  $arm/gc-node-$n.log  $(wc -c < "$OUT/$arm/gc-node-$n.log") bytes"
    done
  done
}

# --------------------------------------------------------------------------- restore
# ⚠️ Restores the node.env BYTES captured by jvmswitch.sh, rather than trying to sed this
# campaign's flags back out. The WAL path lives in the XML, not node.env, so it is moved back
# separately and first.
# ⚠️ The snapshot must EXIST before this claims to have used it. With a missing snapshot, `cat` of
# jdk.target returns an error STRING, `ln -sfn <that string> current` fails with "Too few
# arguments", the cp fails too -- and the old code still printed "node.env restored verbatim",
# having restored nothing whatsoever. That is what `gcvm25.sh upgrade` did on 2026-12-03: it
# restored from 'gg8102-baseline' before the upgrade that creates it had ever run.
snap_restore(){
  local h n want
  for h in "$SRV1" "$SRV2"; do
    case "$(sshx "$h" "[ -d $SNAPROOT/$SNAP ] && echo __YES__ || echo __NO__")" in
      *__YES__*) ;;
      *) echo
         echo "ABORT: no snapshot '$SNAP' on $h -- NOTHING was restored on this host."
         echo "       Snapshots present: $(sshx "$h" "ls $SNAPROOT 2>/dev/null | tr '\n' ' '")"
         return 1 ;;
    esac
    want=$(sshx "$h" "cat $SNAPROOT/$SNAP/jdk.target")
    # An absolute path or nothing: any other answer is an error message wearing a value's clothes.
    case "$want" in
      /*) ;;
      *) echo; echo "ABORT: $h: snapshot '$SNAP' has no usable jdk.target (got: ${want:-<empty>})"
         return 1 ;;
    esac
    sshx "$h" "ln -sfn $want $JDKROOT/current" >/dev/null
    for n in $(nodes_on_files "$h"); do
      sshx "$h" "cp -p $SNAPROOT/$SNAP/node-$n.env $CONF/node-$n/node.env" >/dev/null
    done
    echo "  $h: node.env restored verbatim, jdk -> $want"
  done
}

restore(){
  hdr "RESTORE -- WAL to NVMe, then node.env and the JDK from snapshot '$SNAP'"
  # A restore that cannot reach the lab must say so. The old code went on to "restore" four nodes
  # over dead SSH and printed a clean bill of health; see require_hosts.
  if ! require_hosts "$SRV1" "$SRV2"; then
    echo
    echo "ABORT: cannot reach the lab, so NOTHING HAS BEEN RESTORED. The cluster is still on this"
    echo "       campaign's JDK and GC flags, and its WAL may still be on $PMEM."
    echo "       When the hosts are back:"
    echo "         ./jvmswitch.sh restore $SNAP"
    echo "         grep walPath $CONF/node-0/ignite-node-cfg.xml   # then move it back if on $PMEM"
    return 1
  fi
  # Every abort route reaches here, so this is the one place that reliably clears a generator the
  # campaign left running. Doing it per-abort-site missed the arm-setup and WAL paths entirely.
  kill_generator
  stop_nodes
  # ⚠️ The cluster XML is NOT covered by snap_restore, which restores node.env bytes and the JDK
  # symlink and nothing else. A campaign property left behind would survive every later restore and
  # silently become part of the baseline -- the same class of leak that made an arm's -XX flag
  # contaminate the bracket that was supposed to measure drift. Clearing by marker is unconditional
  # and costs nothing when there is nothing to clear.
  props_apply "" || echo "  WARNING: could not clear campaign properties; check the cluster XML by hand"
  local live
  live=$(sshx "$SRV1" "grep -oE '<property name=\"walPath\"[[:space:]]+value=\"[^\"]*\"' $CONF/node-0/ignite-node-cfg.xml")
  # ⚠️ Match walPath POSITIVELY before deciding. "does not contain $PMEM" is true of every SSH
  # error string, so the absence of the pmem path is not evidence that the WAL is on the NVMe.
  case "$live" in
    *walPath*) ;;
    *) echo
       echo "ABORT: could not read the live walPath from $SRV1. Got: ${live:-<empty>}"
       echo "       The WAL location is unknown, so moving it either way could lose it."
       return 1 ;;
  esac
  case "$live" in
    *"$PMEM"*) echo "  live walPath is on vPMEM -- moving the WAL back"
               wal_move "$PMEM" "$NVME_WAL" || echo "  WARNING: move back reported a problem; inspect before running anything" ;;
    *)         echo "  live walPath is already on the NVMe ($live) -- nothing to move" ;;
  esac
  wal_set "$NVME_WAL"
  # A failed snap_restore must not be followed by "START ALL FOUR NODES" and a clean-looking exit:
  # the nodes would come up on whatever JDK and flags the campaign last set.
  if ! snap_restore; then
    echo
    echo "       The WAL is back on the NVMe, but the JDK and node.env are STILL THIS CAMPAIGN'S."
    echo "       Nodes left stopped deliberately. Put them back by hand before measuring anything:"
    echo "         ./jvmswitch.sh list                 # which snapshots exist"
    echo "         ./jvmswitch.sh restore <tag>"
    return 1
  fi
  start_nodes
  echo "  NOTE: $PMEM is left MOUNTED on both machines. There is no fstab entry, so a reboot drops it."
}

# --------------------------------------------------------------------------- main

# ⚠️ THE RETURN PATH NEEDS AN ENTRY POINT OF ITS OWN. There is no trap in this script, so a
# campaign killed from outside -- Ctrl-C, a stopped background task, a laptop going offline --
# leaves the lab exactly as the running arm had it: WAL on vPMEM, this campaign's JDK and GC
# flags in node.env, and, worst of all, a GENERATOR STILL LOADING THE CLUSTER from its own
# systemd units, which nothing on the hosts will ever stop. That happened on 2026-12-03 and
# stranded six generator JVMs.
#
# restore() already does all of it in the right order and refuses to lie about a lab it cannot
# reach. It was simply unreachable except by finishing a campaign. This gives it a door:
#
#     ./gcvm25.sh restore
#
# It must sit AFTER the function definitions and BEFORE gate, so that it touches nothing on the
# way in -- the whole point is to be callable when the lab is in an unknown state.
if [ "${1:-}" = restore ]; then
  hdr "RESTORE ONLY -- no gate, no base, no arms"
  restore || exit 1
  hdr "RESTORED"
  exit 0
fi

hdr "${CAMPAIGN_TITLE:-DOES GENERATIONAL ZGC ON JAVA 25 BEAT WHAT WE HAVE?}"
# ⚠️ THE PREAMBLE BELONGS TO THE BUILT-IN CAMPAIGN AND ONLY TO IT. CAMPAIGN_TITLE was made
# overridable so a campaign would not file its results under another one's banner, but the forty
# lines under the banner stayed hardcoded -- so a checkpoint campaign printed its own title and
# then forty lines about generational ZGC, PAR25 and five falsifiable ZGC predictions, into the log
# a reader will later use to work out what was run. A half-overridden banner is worse than one that
# was never overridden, because the title now vouches for the prose. An arms file states its own
# reasoning in its own header.
if [ -z "${ARMS_FILE:-}" ]; then
cat <<'EOF'

  THE STACK MOVED. This campaign runs on GridGain 8.10.2, not the 8.9.33 everything before it was
  measured on. Nothing here is comparable to an older number and no attempt is made to pretend
  otherwise -- the headline figures get re-measured at the settled configuration afterwards.

  WHERE WE ARE. Seven collectors were compared on 8.9.33. Every HotSpot collector beat the tuned
  OpenJ9 reference on both tails. The far-tail order was ZGC 4.115 ms, Parallel 4.655, against the
  reference's 10.135. The decisive negative result: ZGC's stop-the-world window is 0.06 ms median
  against gencon's 7.84 -- about 130x shorter -- and it bought only 18% of application p99.9. So
  the GC pause is a MINOR term in p99.9, roughly 1.2 ms of floor belongs to something else, and
  what is left to win is the far tail.

  THE CHOICE THIS CAMPAIGN SERVES. Latency tails are worth more than throughput here, so ZGC's
  5.1% throughput cost is acceptable and its best-in-campaign p99.99 is what we want. Generational
  ZGC should reduce that cost: the 5.1% is the price of tracing the WHOLE 4 GiB heap every cycle
  against 318 MiB/s per node of allocation on 2 physical cores. Tracing mostly young should give
  most of it back while keeping the 0.06 ms pause.

  ⚠️ ON JDK 25 THERE IS NO GENERATIONAL FLAG TO SET, AND NONE TO READ BACK. Non-generational ZGC
  was removed in JDK 24 and -XX:+ZGenerational went with it, so -XX:+UseZGC simply IS generational.
  The startup banner is the same string in both. The only honest proof is the log: generational ZGC
  splits its work into "Minor Collection" and "Major Collection" where the old one logged a single
  "Garbage Collection". Each ZGC arm asserts its own form, so an arm that quietly ran the other
  collector aborts instead of reporting a number.

  ⚠️ PAR25 IS NOT PADDING. Without it, 17 -> 25 and non-generational -> generational move together
  and a ZGC25 win cannot be told apart from "Java 25 is faster". PAR25 holds the collector fixed
  while the JDK moves, so its gap to PAR17 is the JDK effect, and whatever ZGC25 shows beyond that
  is the collector. PAR17 plays the same role for the GridGain upgrade: same arm as the 8.9.33
  campaign, so its shift is 8.9.33 -> 8.10.2 and nothing else.

  FIVE THINGS THIS CAN SHOW, all falsifiable:
    1. ZGC25 recovers most of ZGC17's throughput deficit. If it does not, generational tracing is
       not what was costing us and the 5.1% is somewhere else entirely.
    2. ZGC25 holds or improves ZGC17's p99.99 of 4.115 ms. A worse far tail would mean the young
       collection's own pauses cost more than whole-heap tracing did.
    3. PAR25 ties PAR17. A gap here is a pure JDK effect and every other comparison has to be
       corrected by it before it means anything.
    4. PAR17 ties the 8.9.33 Parallel arm (78,703 ops/s, p99.9 1.282, p99.99 4.655). A gap is the
       GridGain upgrade, and worth knowing on its own.
    5. p99.9 stays near 1.2 ms whatever wins, because the pause is already a minor term in it. If
       something here breaks 1.0 ms, that model is wrong and the floor is not where we think.

  BRACKETED OJ9 ... OJ92, because the far tail on this lab drifts with campaign time. Arms are
  compared to the bracket, never to a number from another day.
EOF
fi
[ "${1:-}" = "upgrade" ] && SKIP_STACK_CHECKS=1
gate
state "before"

[ "${1:-}" = "gate" ] && { echo; echo "gate-only mode: nothing changed, nothing measured."; exit 0; }
# ⚠️ The `upgrade` and `preflight` dispatches are NOT here, they are below their own definitions.
# bash executes this file as it reads it, so a call placed above the function it names fails with
# "command not found" -- after the gate has already run and said everything was fine.

# ---- the measurement base: the WAL moves ONCE, not per arm. After the first move the NVMe source
# is empty, so a second move finds nothing there.
#
# ⚠️ IDEMPOTENT ON PURPOSE, and it was not before. The old block treated "the NVMe source is empty"
# as a hard failure, so applying the base a second time aborted into a restore. That made
# `gcvm25.sh upgrade` impossible to run: this block sits ABOVE the upgrade dispatch (which has to
# live below its own definition), so on 2026-12-03 `upgrade` moved nothing, hit SOURCE EMPTY
# because the WAL was already on vPMEM, and aborted into a restore for the very snapshot the
# upgrade had not yet taken. `preflight` after `upgrade` would have hit exactly the same wall.
# "Already where we want it" is success. wal_move's empty-source guard still catches the real
# case, where NEITHER location holds a WAL.
apply_base(){
  hdr "MEASUREMENT BASE: WAL on vPMEM, memory-mapping on"
  stop_nodes
  local live
  live=$(sshx "$SRV1" "grep -oE '<property name=\"walPath\"[[:space:]]+value=\"[^\"]*\"' $CONF/node-0/ignite-node-cfg.xml")
  case "$live" in
    *walPath*) ;;
    *) echo; echo "ABORT: could not read the live walPath from $SRV1. Got: ${live:-<empty>}"
       echo "       Refusing to move a WAL whose location is unknown."; exit 1 ;;
  esac
  case "$live" in
    *"$PMEM"*) echo "  walPath already points at $PMEM -- base already applied, moving nothing" ;;
    *) if ! wal_move "$NVME_WAL" "$PMEM"; then
         echo; echo "ABORT: the WAL could not be moved onto vPMEM. Restoring."; restore; exit 1
       fi ;;
  esac
  wal_set "$PMEM"
  mmap_set true
}

# `upgrade` tears the cluster down and redeploys, which wipes this; it applies the base itself at
# the end. Every other mode needs it applied now.
case "${1:-}" in
  upgrade) echo; echo "---- deferring the measurement base: 'upgrade' redeploys first and applies it itself" ;;
  *)       apply_base ;;
esac

# --------------------------------------------------------------------------- upgrade
# Moves the lab to GridGain $GG_WANT and installs the JDK 25 this campaign needs. Run ONCE, before
# any arm. It tears the cluster down and redeploys, so every runtime edit the previous campaign
# made -- WAL path, mmap, JVM flags -- is wiped and has to be re-applied here.
#
# ⚠️ The generator caches are destroyed by this and that is fine: they hold generated rows, no real
# data. The first warm-up run after it repopulates them.
upgrade(){
  hdr "UPGRADE -- JDK 25 on the hosts, GridGain -> $GG_WANT"
  local h

  hdr "INSTALL JDK 25 (from the RHEL ppc64le repos, the way hotspot-17 was set up)"
  local d v
  for h in "$SRV1" "$SRV2"; do
    # ⚠️ Assigned, not piped into `while read`. A `while` on the right of a pipe runs in a SUBSHELL,
    # so an `exit` or a `die` inside it kills only that subshell and the upgrade carries on with no
    # JDK 25 installed -- failing later, somewhere unrelated.
    sshx "$h" "dnf -y -q install java-25-openjdk-devel" >/dev/null 2>&1
    # ⚠️ The ppc64le java-25 package DOES NOT lay out like java-17. Java 17 gives both
    # /usr/lib/jvm/java-17-openjdk and a versioned java-17-openjdk-17.0.21.0.9-2.2.el9.ppc64le;
    # Java 25 gives ONLY the unversioned /usr/lib/jvm/java-25-openjdk. A glob copied from the 17
    # layout matches nothing, which is how this died with "no Java 25 is present" against a host
    # where Java 25 was installed and reporting 25.0.5 perfectly well.
    #
    # Test the EXECUTABLE, not the path string: `readlink -f` happily prints a canonical path for
    # something that does not exist, so it cannot answer "is it installed".
    d=/usr/lib/jvm/java-25-openjdk
    case "$(sshx "$h" "[ -x $d/bin/java ] && echo __YES__ || echo __NO__")" in
      *__YES__*) ;;
      *) die "$h: java-25-openjdk-devel did not install -- nothing executable at $d/bin/java" ;;
    esac
    sshx "$h" "ln -sfn $d $JDKROOT/$JDK_HS25" >/dev/null
    v=$(sshx "$h" "$JDKROOT/$JDK_HS25/bin/java -version 2>&1 | sed -n 1p")
    # Verify the JDK by what it REPORTS, not by the directory name that happened to match a glob.
    case "$v" in
      *\"25*) echo "  ok   $h: $JDK_HS25 -> $d"; echo "       $v" ;;
      *)      die "$h: $JDKROOT/$JDK_HS25 does not report Java 25: ${v:-no output}" ;;
    esac
  done

  hdr "TEARDOWN cluster and generator (caches are generated data -- disposable)"
  ( cd "$LAB_PROJECT" || exit 1
    ./gradlew -q teardownDataGenerator -PdataGeneratorName=$GENERATOR -PdemoConfigFile=$CFG -PdemoOutputDirectory=$LAB_OUTPUT 2>&1 | tail -2
    ./gradlew -q teardownCluster       -PclusterName=$CLUSTER         -PdemoConfigFile=$CFG -PdemoOutputDirectory=$LAB_OUTPUT 2>&1 | tail -2 )

  hdr "POINT THE CONFIG AT $GG_TAG (image tag AND media version)"
  # Narrow anchors: only these two values move. A bare s/8.9.33/8.10.2/ would also rewrite prose,
  # comments and any other element that happens to name the old version.
  #
  # ⚠️ BOTH KEYS, and the second one is the one that actually matters. `images.gridgain8.tag` names
  # the image the archive is extracted FROM; `media.gg8.version` names the installed distribution,
  # and it is what the host directory is called (/opt/.../dist/<version>). Teardown deliberately
  # KEEPS the distribution ("redeploying does not re-download them"), so with only the tag changed
  # the deploy found dist/8.9.33 already present, re-pointed `current` at it and never looked at
  # the image at all -- a redeploy that exits 0 having installed nothing. The version check caught
  # it, which is the entire reason that check reads a running node instead of a build result.
  python3 - "$LAB_PROJECT/$CFG" "$GG_TAG" "$GG_WANT" <<'EOPY'
import re, sys
path, tag, ver = sys.argv[1], sys.argv[2], sys.argv[3]
src = open(path).read()
new, n = re.subn(r"(?s)(\n  gridgain8:\n(?:.*?\n)??    tag: )[^\n]+", r"\g<1>" + tag, src, count=1)
if n != 1:
    sys.exit(f"ABORT: expected exactly one images.gridgain8 tag, replaced {n}")
new, m = re.subn(r"(?s)(\n  gg8:\n(?:.*?\n)??    version: )[^\n]+", r"\g<1>" + ver, new, count=1)
if m != 1:
    sys.exit(f"ABORT: expected exactly one media.gg8 version, replaced {m}")
open(path, "w").write(new)
print(f"  media.gg8.version  -> {ver}")
print(f"  images.gridgain8.tag -> {tag}")
EOPY
  [ $? -eq 0 ] || die "config edit failed -- nothing deployed"

  hdr "VALIDATE AND DEPLOY"
  ( cd "$LAB_PROJECT" || exit 1
    ./gradlew -q validateDemoConfiguration -PdemoConfigFile=$CFG -PdemoOutputDirectory=$LAB_OUTPUT 2>&1 | grep -E "✅|🙈|❌" | tail -3
    ./gradlew -q deployCluster       -PclusterName=$CLUSTER   -PdemoConfigFile=$CFG -PdemoOutputDirectory=$LAB_OUTPUT 2>&1 | grep -E "✅|⚠️|❌" | tail -4
    ./gradlew -q deployDataGenerator -PgeneratorName=$GENERATOR -PdemoConfigFile=$CFG -PdemoOutputDirectory=$LAB_OUTPUT 2>&1 | grep -E "✅|❌" | tail -2 )

  # ⚠️ THE EXIT CODE ABOVE IS NOT THE TEST. A deploy that decides the config has drifted prints a
  # skip and exits 0, leaving the OLD version running -- which would quietly make every arm below
  # an 8.9.33 measurement wearing an 8.10.2 label.
  hdr "VERIFY THE RUNNING VERSION (not the exit code)"
  check_gg_version || die "the cluster is not running $GG_WANT -- fix the deploy before measuring"

  # ⚠️ SNAPSHOT FIRST, THEN CHANGE THINGS. The snapshot is what `restore` puts back, and restore
  # also moves the WAL to the NVMe. Taking it AFTER the lines below would capture a node.env that
  # says memory-mapping is on, and restore would then pair that with an NVMe WAL -- a combination
  # nobody chose and no arm measured. Taken here it captures the clean 8.10.2 deploy, which is a
  # coherent state to come back to.
  #
  # The old 8.9.33 snapshot is not a way back from here: it describes node.env files for a cluster
  # that no longer exists.
  hdr "TAKE THE RETURN SNAPSHOT '$SNAP' -- the clean $GG_WANT deploy, before any tuning"
  "$BENCH/jvmswitch.sh" save "$SNAP" || die "could not save the return snapshot -- do not run arms without one"

  hdr "RE-APPLY THE MEASUREMENT BASE (the redeploy wiped it)"
  apply_base
  start_nodes || die "nodes did not return after the WAL move"
  echo
  echo "UPGRADE COMPLETE. Now run: ./gcvm25.sh screen"
}

# ⚠️ PREFLIGHT probes THIS campaign's expensive unknown, which is no longer "does HotSpot work" --
# that was answered on 8.9.33. It is whether GridGain 8.10.2 runs on JAVA 25 at all, on ppc64le,
# with a memory-mapped WAL on DAX, and whether ZGC there is really generational. Every one of those
# is a yes/no that costs twelve minutes here and seventy minutes' wasted campaign if left to chance.
#
# It deliberately runs the ZGC25 arm's exact flags: a preflight on a configuration nobody will
# measure proves nothing about the one everybody will.
preflight(){
  hdr "PREFLIGHT -- GridGain $GG_WANT on Java 25, generational ZGC, mmap WAL on vPMEM"
  jdk_use "$JDK_HS25"
  jvm_set "-Xms4g -Xmx4g -XX:+UseZGC -XX:ParallelGCThreads=8 -XX:ConcGCThreads=2"
  gclog_set hs25
  gclog_reset
  if ! start_nodes; then
    echo; echo "PREFLIGHT FAILED: nodes did not come up on Java 25. Restoring."; restore; exit 1
  fi
  verify_cmdline "-Xmx4g -XX:+UseZGC -XX:ParallelGCThreads=8"
  run_bench "GCVM25-PREFLIGHT" 1 240 2m
  # "Minor Collection" is the generational proof. If this fails on a JDK that reports 25, the
  # assumption that UseZGC implies generational there is wrong and the arm table needs rethinking
  # BEFORE five arms run under labels that would then be lies.
  verify_effect "PREFLIGHT" hs25 "Using The Z Garbage Collector" "" "Minor Collection"
  echo
  echo "  PREFLIGHT PASSED -- GridGain $GG_WANT runs on Java 25 here, ZGC is generational"
  echo "  (Minor/Major collections in the log), and the mmap WAL on DAX is fine."
  restore
}

[ "${1:-}" = "upgrade" ]   && { upgrade; exit 0; }
[ "${1:-}" = "preflight" ] && { preflight; hdr "PREFLIGHT DONE -- lab restored"; exit 0; }

# ⚠️ TWO MODES, because ranking five collectors and measuring the uptime climb are different jobs
# with different costs.
#
#   screen -- ONE measured 15-minute run per arm, seven arms, about 2 h 50 m. Enough to rank:
#             p99.9 was flat across all five runs of every arm in the long-run campaign, so one run
#             settles it, and one run is thousands of pauses per node in the GC log. What it CANNOT
#             answer is the uptime climb, which needs consecutive runs.
#   deep   -- FOUR consecutive measured runs per arm, nodes NOT restarted between them, so uptime
#             accumulates to ~65 min and each run reports its own percentiles. Run on the two or
#             three collectors the screen leaves standing. About 69 min per arm.
#
# bench.sh tears down only the generator between runs, which is what lets uptime accumulate.
#   soak   -- ONE arm, many consecutive measured runs on a SINGLE JVM, to answer a question no
#             short run can reach: HotSpot Parallel ran 3925 young collections and ZERO full ones,
#             its heap climbing ~190 MiB per 15 min from 225 MiB. At that rate a 4 GiB heap fills
#             in roughly five hours, and the full collection that must then happen is a pause
#             nothing in this campaign has ever measured. Every number we have is from runs of 15
#             minutes or less -- far too short to reach it. Until we know what that pause costs and
#             when it arrives, recommending Parallel for a long-lived cluster is a guess.
#
#             28 runs x 900 s is ~7 h of unbroken uptime, with margin over the 5.1 h estimate in
#             case the fill rate slows as the heap fills. SOAK_RUNS overrides it.
#
#             MEASURED 2026-12-04, Phase 1: the old generation fills at ~14 MiB/min and is utterly
#             indifferent to how the young generation is sized -- PBASE, PMN2G and PHEAP8 all gain
#             ~350 MiB of post-collection heap over a 25-minute run. Young sizing changes only HOW
#             OFTEN you collect, never how much tenures. So time-to-first-full-collection is set by
#             the OLD generation's size alone:
#                4 GiB heap (old ~2.7 GiB)  ->  ~3.2 h
#                8 GiB heap (old ~5.4 GiB)  ->  ~6.4 h
#             ⚠️ Which means -Xmn CUTS the headroom: -Xmn2g on a 4 GiB heap leaves 2 GiB of old gen
#             and reaches the cliff in ~2.3 h, for 4% of p99.9. Soak at 8 GiB with SOAK_RUNS=36 to
#             clear the 6.4 h estimate with margin.
#
#             ⚠️ This arm needs NO control. "Did a full collection happen, and how long was it" is
#             read straight out of the GC log as a 'Pause Full' record, so it is self-evidencing.
#             Any claim about the throughput TREND across those seven hours would need one, because
#             the far tail drifts across a campaign -- see the OJ9/OJ92 bracket, which moved 36% on
#             p99.99 while p99.9 moved 1.8%.
MODE=${1:-screen}
STAGE_ONLY=0
case "$MODE" in
  screen) RUNS_PER_ARM=1 ;;
  deep)   RUNS_PER_ARM=4 ;;
  soak)   RUNS_PER_ARM=${SOAK_RUNS:-28} ;;
  # stage -- apply the base and ONE arm, verify it, and stop with the nodes running on it.
  #
  # ⚠️ FOR A SOAK ON AN UNRELIABLE LINK. Every mode above drives the whole run from this laptop
  # over SSH, so a dropped connection kills the campaign mid-run; on a flaky network an 11 h soak
  # will not survive. But the generator is deployed as SYSTEMD UNITS ON THE HOSTS and runs until
  # it is torn down -- it does not self-terminate, which is exactly why a leaked one once added
  # 35k ops/s for 4.5 h. So the soak's real question, "does a full collection happen and what does
  # it cost", needs no driver at all: stage the arm, start ONE generator, and read the answer out
  # of the GC log on the hosts afterwards. The laptop can come and go.
  #
  # ⚠️ IT DOES NOT RESTORE, and that is the point -- the lab is left on the arm's JDK, GC flags
  # and vPMEM WAL so load can run against it. Nothing else will put it back:
  #     ./gcvm25.sh restore
  # ⚠️ What is LOST versus a real soak: the HDR capture is written on this laptop, so there are no
  # per-window p99.9/p99.99 figures. Throughput and mean latency survive in Prometheus on the
  # monitor host. The full-GC pause itself is in the GC log either way.
  stage)  RUNS_PER_ARM=0; STAGE_ONLY=1 ;;
  *) echo "usage: gcvm25.sh [gate|upgrade|preflight|screen|deep|soak|stage|restore] [arm ...]"; exit 1 ;;
esac
shift || true
ONLY="$*"          # optional: run only these arms, by name

want_arm(){ [ -z "$ONLY" ] && return 0; case " $ONLY " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# arm <name> <vm: oj9|hs|hs25> <flags> <effect-a> <effect-b> <effect-log> <note> [props]
#   oj9       : effect-a = expected nursery bytes, effect-b = expected GC threads
#   hs / hs25 : effect-a = expected collector banner, effect-b = expected evacuation workers
#   effect-log: a string that MUST appear in the GC log, "" to skip. This is the only way to tell
#               generational ZGC from the old one, since they share a banner and have no flag.
#   props     : OPTIONAL, space-separated name=value pairs inserted into the cluster XML, e.g.
#               "checkpointFrequency=60000". Omitted or empty means the shipped defaults, and
#               props_apply still runs to STRIP any property a previous arm inserted -- an arm that
#               sets nothing must measure nothing left over, which is the whole reason jvm_set
#               rebuilds rather than subtracts.
arm(){
  local name=$1 vm=$2 flags=$3 want_a=$4 want_b=$5 want_log=$6 note=$7 props=${8:-}
  want_arm "$name" || { echo; echo "---- skipping arm $name (not in '$ONLY')"; return 0; }
  hdr "ARM $name ($vm): $flags ${props:+[$props] }-- $note"
  stop_nodes
  jdk_use "$(vm_jdk "$vm")"
  jvm_set "$flags"
  # ⚠️ While the nodes are STOPPED. These are read once at start-up; editing the XML under a
  # running node changes the file and nothing else, and the arm would measure the previous value.
  if ! props_apply "$props"; then
    echo; echo "ABORT: arm $name could not set its cluster properties. Restoring."; restore; exit 1
  fi
  # ⚠️ jvm_set rebuilds node.env from the PRISTINE SHIPPED config, which carries
  # -DIGNITE_WAL_MMAP=FALSE -- and jvm_set strips only -Xgcthreads/-Xgcpolicy/-Xm[sxn], never a -D
  # property. So the rebuild does not merely drop the measurement base, it actively reinstates the
  # opposite of it. Re-apply here or every arm silently measures a non-mmap WAL, which is not the
  # base this campaign claims to run on and is worth a large chunk of the tail
  # (mmap-on-DAX is the single biggest p99.9 lever we hold). verify_cmdline fails the arm if this
  # line is ever lost, and it is the only thing standing between a rebuild and a false base.
  mmap_set true
  gclog_set "$vm"
  gclog_reset
  if ! start_nodes; then
    echo; echo "ABORT: arm $name never reached $NODES_TOTAL live nodes. Restoring."; restore; exit 1
  fi
  verify_cmdline "$flags"
  if [ "$STAGE_ONLY" = 1 ]; then
    echo
    echo "  STAGED: the nodes are up on arm $name and the lab is NOT restored."
    echo "    flags : $flags"
    echo "    base  : WAL on $PMEM, mmap on, GC logging to $LOGROOT/node-N/gc.log"
    echo
    echo "  ⚠️ verify_effect has NOT run. It reads the collector and worker count out of the GC"
    echo "     log, which needs collections to have happened, and no load has run yet. Check it"
    echo "     once the generator has been going a few minutes:"
    echo "       grep -m1 'Using ' $LOGROOT/node-0/gc.log"
    echo
    echo "  Next: start ONE generator, give it a host-side stop so it cannot outlive its welcome,"
    echo "  and when you are done:  ./gcvm25.sh restore"
    state "arm $name, staged"
    return 0
  fi
  state "arm $name, before warm-up"
  run_bench "$LABEL_PREFIX-$name-WARMUP-DISCARDED" 1 "$WARM_SECS" "$WARM_WIN"
  # Only after the warm-up has produced collections can the EFFECT be read.
  verify_effect "$name" "$vm" "$want_a" "$want_b" "$want_log"
  run_bench "$LABEL_PREFIX-$name" "$RUNS_PER_ARM" "$RUN_SECS" "$RUN_WIN"
  # ⚠️ AFTER the measured run, not after the warm-up like verify_effect. Two reasons, and the
  # second is the real one:
  #   1. A median interval needs at least three checkpoints. A 360 s arm would not have three
  #      until 18 minutes in, so checking after a warm-up would either force every arm to warm up
  #      for twenty minutes or fail the long arms for having too little data -- a verification that
  #      fails honest arms is worse than none.
  #   2. Checked here it covers the window that was actually SCORED. The warm-up proves the setting
  #      took; this proves it HELD for the measurement, which is the claim the number rests on.
  # The cost of checking late is one wasted run on an arm that turns out void, and a void arm that
  # is detected is still worth more than a plausible number that is quietly someone else's.
  case "$props" in
    *checkpointFrequency=*)
      local cf=${props##*checkpointFrequency=}; cf=${cf%% *}
      verify_checkpoints "$name" "$cf" ;;
  esac
  harvest "$name"
  state "arm $name, after"
}

# ⚠️ Every arm states -Xms/-Xmx explicitly. jvm_set strips them along with the GC flags, so an arm
# that omitted them would run on the VM's default heap -- a different experiment under this name.
# Both VMs get 4 GiB, so heap is held constant across the whole comparison.
#
# ⚠️ effect-b (the evacuation worker count) is a G1 line. Parallel, Shenandoah and ZGC do not log
# "Using N workers of M for evacuation" at all, so asserting it would abort those arms over a log
# line they never write. For them the collector banner IS the effect check, and the thread count is
# covered by the command-line check in stage 1.
#
builtin_arms(){
#    name   vm    flags                                                                      effect-a                        effect-b  effect-log            note
arm  OJ9    oj9  "-Xms4g -Xmx4g -Xmn1g -Xgcthreads8"                                         "1073741824"                    "8"  ""                    "the shipped VM on the new stack -- opens the bracket"
arm  PAR17  hs   "-Xms4g -Xmx4g -XX:+UseParallelGC -XX:ParallelGCThreads=8"                  "Using Parallel"                ""   ""                    "Parallel on Java 17: the SAME arm as the 8.9.33 campaign, so a difference here is the GridGain upgrade and nothing else"
arm  ZGC17  hs   "-Xms4g -Xmx4g -XX:+UseZGC -XX:ParallelGCThreads=8 -XX:ConcGCThreads=2"     "Using The Z Garbage Collector" ""   "Garbage Collection"  "non-generational ZGC on Java 17 -- the current far-tail winner, and the thing generational ZGC has to beat"
arm  PAR25  hs25 "-Xms4g -Xmx4g -XX:+UseParallelGC -XX:ParallelGCThreads=8"                  "Using Parallel"                ""   ""                    "⚠️ THE CONTROL THAT MAKES THIS CAMPAIGN MEAN ANYTHING. Same collector, only the JDK moves 17 -> 25. Without it, a ZGC25 win cannot be told apart from 'Java 25 is simply faster'"
arm  ZGC25  hs25 "-Xms4g -Xmx4g -XX:+UseZGC -XX:ParallelGCThreads=8 -XX:ConcGCThreads=2"     "Using The Z Garbage Collector" ""   "Minor Collection"    "generational ZGC -- on JDK 25 UseZGC IS generational, there is no flag to set and none to read back, so the Minor/Major split in the log is the only proof. Expected to recover most of ZGC17's 5.1% throughput cost by tracing mostly young"
arm  OJ92   oj9  "-Xms4g -Xmx4g -Xmn1g -Xgcthreads8"                                         "1073741824"                    "8"  ""                    "the reference again, closing the bracket"

# Not in the screen, deliberately:
#   Serial      -- effectively already measured. One collector thread was the shipped setting and
#                  read p99.9 23.10 against 15.44 for eight; there is nothing left to learn.
#   G1 + 50 ms pause target -- held back for the deep stage, and predicted to LOSE. G1 hits a pause
#                  target by collecting less per pause, i.e. by shrinking young. We measured that
#                  exact trade on OpenJ9: halving the nursery made p99.9 2.2x WORSE, because 86% of
#                  the pause is fixed cost no amount of shrinking reaches. Our own data says G1's
#                  headline lever backfires on this workload.
}

if [ -n "${ARMS_FILE:-}" ]; then campaign_arms; else builtin_arms; fi

# ⚠️ stage must NOT reach restore -- restoring is precisely what it exists to skip. Reaching here
# would undo the staging it just did and report success for a lab back on its pristine config.
if [ "$STAGE_ONLY" = 1 ]; then
  hdr "STAGED -- lab left configured ON PURPOSE. Put it back with: ./gcvm25.sh restore"
  exit 0
fi

restore
hdr "DONE -- artefacts in $OUT"
ls -R "$OUT" | head -40
