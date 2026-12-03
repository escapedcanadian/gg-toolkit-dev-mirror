#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# DOES A G1 JVM BEAT THE TUNED OPENJ9 ONE?
#
# Every GC result this lab has is from OpenJ9's gencon, because Semeru is what the toolkit ships.
# gencon has no old-generation collector that ever ran here: across four arms and 5.5 hours of
# uptime there was not ONE global collection, tenure only ever filled, and the scavenge pause grew
# 2.3-3.5x in CPU for identical work as it filled. G1 is structurally different -- it collects old
# regions incrementally, to a pause TARGET -- so it is the first thing tried that could remove the
# uptime climb rather than tune around it.
#
# ⚠️ THE DEFAULT THREAD COUNT GETS ITS OWN ARM -- BUT IT IS NOT THE NUMBER THIS FILE FIRST CLAIMED.
# HotSpot sizes its collector off LOGICAL CPUs, and a bare `java` on these LPARs does pick
# ParallelGCThreads=43, ConcGCThreads=11 from 64 logical CPUs. The NODES do not see 64. Each node
# unit is pinned (systemd CPUAffinity: node-0 to 0-15, node-1 to 16-31, and so on), so its JVM sees
# 16 logical CPUs -- 2 physical cores -- and picks ParallelGCThreads=13, 3 marking threads. Measured
# off the running node, not computed: "Using 13 workers of 13 for evacuation".
#
# So the default is 13 against 2 physical cores, not 43 against 8, and the gap to a tuned 8 is 1.6x
# rather than 5.4x. Every campaign on this lab has found thread pools want physical cores -- the
# striped pool lost 8x when oversubscribed, and OpenJ9 at 16 GC threads tripled its stall for no
# gain -- but at 13-vs-8 that effect has far less room to show. Both are still measured: the default
# is what a user actually gets by switching JVM, and the tuned one is the fair comparison.
#
# ⚠️ THE AFFINITY ALSO SETS THE SCALE OF EVERY OTHER NUMBER HERE. Per NODE there are 2 physical
# cores, so the OJ9 reference's -Xgcthreads8 is 8 collector threads on 2 cores, and ZGC's concurrent
# tracing gets 2 cores to keep up with 318 MiB/s of allocation. Reason per node, never per machine.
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
# Usage: gcvm.sh [gate|preflight|screen|deep] [arm ...]
#          gate       -- check the lab is quiet and nothing else; changes nothing
#          preflight  -- prove GridGain runs on HotSpot with this GC-log flag and an mmap WAL on
#                        vPMEM, with one short bench, then restore. ~12 minutes. Run this FIRST.
#          screen     -- all seven arms, ONE measured run each. ~2 h 50 m. The default.
#          deep       -- four consecutive runs per arm, for the uptime climb. ~69 min per arm,
#                        so name the arms: gcvm.sh deep OJ9 ZGC SHEN OJ92
# ---------------------------------------------------------------------------------------------
set -uo pipefail

BENCH="$HOME/Code/DemoGradleProject/gridgain-demo-toolkit-dev/benchmark"
ENVF="$BENCH/lab.env.lpar-arme"
. "$ENVF"

SRV1=129.40.56.124
SRV2=129.40.56.120
CONF=/opt/gridgain-demo/power-demo/conf
LOGROOT=/var/log/gridgain-demo/power-demo
NVME_WAL=/data2/gridgain-demo/power-demo
PMEM=/mnt/pmem
SVCUSER=gridgain
JDKROOT=/opt/gridgain-demo/jdk
JDK_OJ9=17.0.20.10          # IBM Semeru / OpenJ9 -- what the toolkit ships
JDK_HS=hotspot-17           # Red Hat build of OpenJDK 17.0.21 -- HotSpot, so G1/Parallel/Z/Shenandoah
SNAP=openj9-baseline        # made by jvmswitch.sh; the return path for this whole campaign
SNAPROOT=/opt/gridgain-demo/jvm-snapshots
OUT="$(dirname "$0")/gcvm-out"
mkdir -p "$OUT"

# ⚠️ [A-Za-z0-9], NOT [A-Za-z]. "G1" has a DIGIT in it, and G1 is the only collector whose name
# does -- UseZGC, UseParallelGC and UseShenandoahGC all match a letters-only class, so a letters-
# only pattern looks correct right up until the one collector you are actually testing. It cost a
# preflight: verify_cmdline could not find -XX:+UseG1GC and aborted, and worse, jvm_set's strip
# could not REMOVE it, so a later ZGC arm would have run with both collector flags set.
# The thread flags are spelled out rather than matched as -XX:[A-Za-z]*=, which also swallowed
# -XX:MaxDirectMemorySize=1g and printed it back truncated.
GCFLAG_RE='-Xgcthreads[0-9]*\|-Xmn[0-9a-zA-Z]*\|-Xgcpolicy:[a-z]*\|-Xm[sx][0-9a-zA-Z]*\|-XX:[+-]Use[A-Za-z0-9]*GC\|-XX:ParallelGCThreads=[0-9]*\|-XX:ConcGCThreads=[0-9]*\|-XX:MaxGCPauseMillis=[0-9]*'

sshx(){ local h=$1; shift; $LAB_SSH root@"$h" "$@" 2>&1 | grep -v '^Warning: Permanently added'; }
hdr(){ echo; echo "######## $* ########"; date -u +%Y-%m-%dT%H:%M:%SZ; }
nodes_on(){ sshx "$1" "systemctl list-units 'gridgain-power-demo-*' --no-legend | awk '{print \$1}'" ; }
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
  for h in "$SRV1" "$SRV2"; do
    [ "$(sshx "$h" "[ -x $JDKROOT/$JDK_HS/bin/java ] && echo yes || echo no")" = "yes" ] \
      || { echo "  FAIL $h: no runnable java at $JDKROOT/$JDK_HS"; rc=1; }
  done
  return $rc
}

gate(){
  hdr "GATE"
  local rc=0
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
  for h in "$SRV1" "$SRV2"; do
    local c; c=$(nodes_on "$h" | wc -l | tr -d ' ')
    [ "$c" = "2" ] || { echo "  FAIL $h: $c node units running, expected 2"; rc=1; }
  done
  local st
  st=$(sshx "$SRV1" "JAVA_HOME=$JDKROOT/current $LAB_CONTROL --host $SRV1 --port $LAB_CONTROL_PORT --state 2>/dev/null | grep -i '^Cluster is' | head -1")
  echo "  cluster: ${st:-<no answer>}"
  case "$st" in
    *[Ii]nactive*|*[Rr]ead-only*) echo "  FAIL: cluster is not ACTIVE ('$st')"; rc=1 ;;
    *[Aa]ctive*)                  : ;;
    *)                            echo "  FAIL: could not read cluster state ('$st')"; rc=1 ;;
  esac
  check_pmem || rc=1
  check_snapshot || rc=1
  [ $rc -eq 0 ] || { echo; echo "GATE FAILED -- nothing was run, nothing changed."; exit 1; }
  echo "  gate passed"
}

state(){
  echo "  -- state: $1"
  for h in "$SRV1" "$SRV2"; do
    local u; u=$(nodes_on "$h" | head -1)
    sshx "$h" "echo \"    $h archive=\$(du -sm /data/gridgain-demo/power-demo/node-*/walarchive 2>/dev/null | awk '{s+=\$1} END{print s+0}')MiB store=\$(du -sm /data/gridgain-demo/power-demo/node-*/storage 2>/dev/null | awk '{s+=\$1} END{print s+0}')MiB up_since=\$(systemctl show $u -p ActiveEnterTimestamp --value)\""
  done
}

stop_nodes(){
  hdr "STOP ALL FOUR NODES (clean shutdown)"
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "systemctl stop \$(systemctl list-units 'gridgain-power-demo-*' --no-legend | awk '{print \$1}' | tr '\n' ' ')"
  done
  sleep 20
  for h in "$SRV1" "$SRV2"; do echo "  $h: $(nodes_on "$h" | wc -l | tr -d ' ') node units still running"; done
}

start_nodes(){
  hdr "START ALL FOUR NODES"
  # list-unit-FILES: the nodes are stopped, so list-units returns nothing and `systemctl start`
  # would be handed an empty argument list -- starting nothing and exiting 0.
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "systemctl start \$(systemctl list-unit-files 'gridgain-power-demo-*' --no-legend | awk '{print \$1}' | tr '\n' ' ')"
  done
  local waited=0
  while [ $waited -lt 300 ]; do
    local up=0
    for h in "$SRV1" "$SRV2"; do up=$(( up + $(nodes_on "$h" | wc -l | tr -d ' ') )); done
    echo "  running nodes: $up/4  (${waited}s)"
    [ "$up" = "4" ] && break
    sleep 15; waited=$(( waited + 15 ))
  done
  sleep 30
  # ⚠️ RE-CHECK AFTER THE SETTLE. systemd reports a unit active the instant the process forks, so
  # the loop above has reported 4/4 for four nodes that then died 2 s later.
  local up=0
  for h in "$SRV1" "$SRV2"; do up=$(( up + $(nodes_on "$h" | wc -l | tr -d ' ') )); done
  echo "  running nodes after settle: $up/4"
  if [ "$up" != "4" ]; then
    echo "  FAIL: $up/4 alive after the settle -- they started and died. Recent errors:"
    for h in "$SRV1" "$SRV2"; do
      sshx "$h" "journalctl -u 'gridgain-power-demo-*' --since '-3 min' --no-pager 2>/dev/null | grep -i 'Caused by\|Permission denied\|Unrecognized\|Error occurred during initialization' | tail -4 | sed 's#^#    '$h': #'"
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
jvm_set(){
  local flags=$1
  hdr "SET GC FLAGS: ${flags:-<none>}"
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      sshx "$h" "
        f=$CONF/node-$n/node.env
        sed -i -E 's#[ ]*-Xgcthreads[0-9]+##g; s#[ ]*-Xmn[0-9]+[kKmMgG]?##g; s#[ ]*-Xgcpolicy:[a-zA-Z]+##g; s#[ ]*-Xmx[0-9]+[kKmMgG]?##g; s#[ ]*-Xms[0-9]+[kKmMgG]?##g; s#[ ]*-XX:[+-]Use[A-Za-z0-9]+GC##g; s#[ ]*-XX:(ParallelGCThreads|ConcGCThreads|MaxGCPauseMillis|G1HeapRegionSize|G1NewSizePercent|G1MaxNewSizePercent|ZCollectionInterval|ShenandoahGCHeuristics)=[0-9A-Za-z]+##g' \$f
        sed -i 's#^\(JVM_OPTS=.*\)\$#\1 $flags#' \$f
        echo \"  node-$n: \$(grep -o -- '$GCFLAG_RE' \$f | tr '\n' ' ')\"
      "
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
        # hour. These four selectors carry the pause, its CPU, the worker count the arm is
        # verified against, and the full stop-the-world window.
        flag="-Xlog:gc=info,gc+cpu=info,gc+task=info,safepoint=info:file=$LOGROOT/node-$n/gc.log:time,uptime,level,tags"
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
  if [ "$n_up" != "4" ]; then
    echo "  FAIL: $n_up/4 nodes running -- nothing to verify."; restore; exit 1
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
  local arm=$1 vm=$2 want_a=$3 want_b=$4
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
  # ⚠️ TWO conditions, not one. Matching "FAILED TO START" anywhere let a single bad run out of
  # four kill the campaign under the message "produced no valid runs" -- printed directly beneath
  # "=> MEDIAN 74,981 ops/s from 2 valid run(s)". It cost two good ZGC runs and the closing bracket.
  case "$out" in
    *"NO VALID RUNS"*)
      echo; echo "ABORT: '$label' produced no valid runs. Restoring."; restore; exit 1 ;;
  esac
  case "$out" in
    *"FAILED TO START"*|*DISCARD*)
      echo
      echo "  ⚠️  '$label' lost at least one run -- the median above is over FEWER runs than the"
      echo "      $runs requested, so treat its uptime trend as incomplete."
      if ! require_hosts "$SRV1" "$SRV2" $LAB_CLIENTS; then
        echo; echo "ABORT: the lab went unreachable during '$label'. Not continuing."; restore; exit 1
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
snap_restore(){
  for h in "$SRV1" "$SRV2"; do
    local want; want=$(sshx "$h" "cat $SNAPROOT/$SNAP/jdk.target")
    sshx "$h" "ln -sfn $want $JDKROOT/current" >/dev/null
    for n in $(nodes_on_files "$h"); do
      sshx "$h" "cp -p $SNAPROOT/$SNAP/node-$n.env $CONF/node-$n/node.env" >/dev/null
    done
    echo "  $h: node.env restored verbatim, jdk -> $want"
  done
}

# ⚠️ sshx merges stderr into stdout, so an unreachable host returns SSH ERROR TEXT as the probe's
# answer. That text matches no expected pattern and silently takes the "nothing to do" branch.
# On 2026-12-02 this restore announced "walPath is already on the NVMe" and "running nodes: 4/4"
# about two machines it could not reach, left the cluster on ZGC with its WAL on vPMEM, and left
# six generator JVMs hammering it for three hours. Prove reachability before deciding anything.
require_hosts(){
  local h r bad=0
  for h in "$@"; do
    r=$(sshx "$h" "echo __LAB_OK__")
    case "$r" in *__LAB_OK__*) ;; *) echo "  UNREACHABLE: $h -- ${r:-<no output>}"; bad=1 ;; esac
  done
  return $bad
}

kill_generator(){
  local c units
  for c in $LAB_CLIENTS; do
    if ! require_hosts "$c"; then
      echo "  WARNING: cannot reach client $c -- a generator may STILL BE RUNNING there."
      continue
    fi
    units=$(sshx "$c" "systemctl list-units 'gridgain-datagen-*' --no-legend | awk '{print \$1}' | tr '\n' ' '")
    case "$units" in
      *gridgain-datagen-*) echo "  stopping stranded generator units on $c: $units"
                           sshx "$c" "systemctl stop $units" >/dev/null ;;
      *) echo "  no generator units running on $c" ;;
    esac
  done
}

restore(){
  hdr "RESTORE -- WAL to NVMe, then node.env and the JDK from snapshot '$SNAP'"
  if ! require_hosts "$SRV1" "$SRV2"; then
    echo
    echo "ABORT: cannot reach the lab, so NOTHING HAS BEEN RESTORED. The cluster is still on this"
    echo "       campaign's JDK and GC flags, and its WAL may still be on $PMEM."
    echo "       When the hosts are back:  ./jvmswitch.sh restore $SNAP"
    return 1
  fi
  kill_generator
  stop_nodes
  local live
  live=$(sshx "$SRV1" "grep -oE '<property name=\"walPath\"[[:space:]]+value=\"[^\"]*\"' $CONF/node-0/ignite-node-cfg.xml")
  # Match walPath POSITIVELY: "does not contain $PMEM" is true of every SSH error string too.
  case "$live" in
    *walPath*) ;;
    *) echo; echo "ABORT: could not read the live walPath from $SRV1. Got: ${live:-<empty>}"
       echo "       The WAL location is unknown, so moving it either way could lose it."
       return 1 ;;
  esac
  case "$live" in
    *"$PMEM"*) echo "  live walPath is on vPMEM -- moving the WAL back"
               wal_move "$PMEM" "$NVME_WAL" || echo "  WARNING: move back reported a problem; inspect before running anything" ;;
    *)         echo "  live walPath is already on the NVMe ($live) -- nothing to move" ;;
  esac
  wal_set "$NVME_WAL"
  snap_restore
  start_nodes
  echo "  NOTE: $PMEM is left MOUNTED on both machines. There is no fstab entry, so a reboot drops it."
}

# --------------------------------------------------------------------------- main
hdr "DOES A G1 JVM BEAT THE TUNED OPENJ9 ONE?"
cat <<'EOF'

  Every GC result this lab holds comes from OpenJ9's gencon, because Semeru is what the toolkit
  ships. The long-run campaign showed gencon never collects the old generation here AT ALL: four
  arms, 5.5 hours of uptime, not one global collection, tenure only filling -- and the scavenge
  pause growing 2.3-3.5x in CPU for identical work as it filled. That climb is the one thing no
  OpenJ9 lever has touched, and more heap did not stop it.

  G1 collects old regions incrementally, to a pause TARGET. So it is the first thing tried that
  could REMOVE the uptime climb rather than tune around it.

  THE REFERENCE is the best configuration this lab has measured: 4 GiB heap, 1 GiB nursery, 8
  collector threads, on a vPMEM DAX log with memory-mapping on -- 77,076 ops/s, p99.9 ~1.5 ms.

  ⚠️ EACH NODE IS PINNED TO 2 PHYSICAL CORES, AND THAT SETS EVERY THREAD NUMBER BELOW. The node
  units carry a systemd CPUAffinity of 16 logical CPUs each (node-0 0-15, node-1 16-31, ...), so a
  node's JVM sees 16 CPUs, not the machine's 64. HotSpot sizes its collector off what it sees and
  picks ParallelGCThreads=13 with 3 marking threads -- measured on the running node, not computed.
  A bare `java` on the same host does report 43/11; the nodes never get that. The default arm is
  therefore 13 workers against 2 cores, and the gap to a tuned 8 is 1.6x, not 5.4x. The default is
  still worth an arm, because it is what a user actually gets by switching JVM.

  WHY NOT G1 ALONE. The evidence says our problem is PAUSE DURATION, not GC throughput:
  throughput varies only 3% (75.5k-78.0k) across every GC setting ever tried here, and p50/p90/p99
  are flat to three digits across all of them. GC touches this workload at p99.9 and p99.99 only.
  G1 bounds a pause by collecting LESS per pause -- that is, by shrinking young. We already
  measured that trade on OpenJ9 and it went the wrong way: halving the nursery made p99.9 2.2x
  WORSE, because 86% of the pause is fixed cost that no amount of shrinking reaches. So G1's
  headline lever is the one our own data says backfires. The collectors whose pause does NOT scale
  with what is copied -- Shenandoah and ZGC, both concurrent-compacting -- are the better fit, and
  they are in this screen for that reason, not as an afterthought.

  ⚠️ THE NUMBER THAT DECIDES ZGC: 318 MiB/s of allocation per node, derived two independent ways
  from the long-run campaign (512m and 1g nursery arms agree to 0.1%). A 4 GiB heap fills every
  12.9 s at that rate. ZGC on JDK 17 is NON-GENERATIONAL, so it must trace the whole heap each
  cycle to keep up -- on the 2 physical cores this node is pinned to, which are already the
  bottleneck. That is a harder budget than it first looked. If ZGC loses, this is
  the most likely reason, and the answer would be Generational ZGC on JDK 21, which traces only
  the young generation. java-21-openjdk is in the same repo and GG8 supports it from 8.9.10.

  ALREADY MEASURED, first attempt of this campaign (same day, same bracket):
    OJ9  77,267 ops/s   p99 0.649   p99.9 1.535   p99.99 10.135   max 18.687
    PAR  78,703 ops/s   p99 0.629   p99.9 1.282   p99.99  4.655   max 21.167
  That attempt then aborted at the G1D gate -- correctly, on a gate assertion that was itself
  wrong (it wanted 43 evacuation workers; the pinned node gives 13). Nothing was measured under a
  wrong label. PAR's numbers already refute prediction 4 below: HotSpot's throughput collector beat
  the tuned OpenJ9 reference on BOTH tails, and its only Full collections were metadata-triggered
  at startup, not the heap-exhaustion pauses that prediction expected to own p99.99.

  FIVE PREDICTIONS, all falsifiable:
    1. G1D (defaults, 13 workers) is WORSE than G18 (8 workers). If not, collector threads behave
       unlike every other pool measured on this machine. Weakened since it was written: the default
       turned out to be 13, not 43, so this now tests a 1.6x oversubscription, not a 5.4x one, and
       a null result here says much less than it would have.
    2. ZGC and Shenandoah beat every stop-the-world collector on p99.9, because their pause does
       not scale with copy volume and ours is 86% fixed cost.
    3. ZGC costs throughput, and may show allocation stalls, for the 318 MiB/s reason above.
    4. PAR shows the first FULL old-generation collection this lab has ever recorded, and it is
       long enough to own p99.99 by itself.
    5. p99.99 stops climbing with uptime under any collector that actually reclaims the old
       generation. If it climbs everywhere, the uptime process is not the old generation at all
       and the hunt moves off the JVM entirely. (This one needs `deep`, not `screen`.)

  BRACKETED OJ9 ... OJ92, because the far tail on this lab drifts with campaign time. Arms are
  compared to the bracket, never to a number from another day.
EOF
gate
state "before"

[ "${1:-}" = "gate" ] && { echo; echo "gate-only mode: nothing changed, nothing measured."; exit 0; }

# ---- one-time: the WAL moves ONCE, not per arm. After the first move the NVMe source is empty,
# so a per-arm move would find nothing and abort.
hdr "ONE-TIME SETUP: WAL onto vPMEM, memory-mapping on"
stop_nodes
if ! wal_move "$NVME_WAL" "$PMEM"; then
  echo; echo "ABORT: the WAL could not be moved onto vPMEM. Restoring."; restore; exit 1
fi
wal_set "$PMEM"
mmap_set true

# ⚠️ PREFLIGHT. The expensive unknown is not G1, it is whether GridGain runs AT ALL on HotSpot with
# a memory-mapped WAL on DAX and this -Xlog flag string. Finding that out 70 minutes into a 6-hour
# campaign wastes the evening; finding it out here costs twelve minutes.
preflight(){
  hdr "PREFLIGHT -- GridGain on HotSpot, mmap WAL on vPMEM, with this -Xlog flag"
  jdk_use "$JDK_HS"
  jvm_set "-Xms4g -Xmx4g -XX:+UseG1GC -XX:ParallelGCThreads=8 -XX:ConcGCThreads=2"
  gclog_set hs
  gclog_reset
  if ! start_nodes; then
    echo; echo "PREFLIGHT FAILED: nodes did not come up on HotSpot. Restoring."; restore; exit 1
  fi
  verify_cmdline "-Xmx4g -XX:+UseG1GC -XX:ParallelGCThreads=8"
  run_bench "GCVM-PREFLIGHT" 1 240 2m
  verify_effect "PREFLIGHT" hs "Using G1" "8"
  echo
  echo "  PREFLIGHT PASSED -- GridGain runs on HotSpot here, G1 is in force with 8 evacuation"
  echo "  workers, the mmap WAL on DAX is fine, and the -Xlog flag string is accepted."
  restore
}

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
MODE=${1:-screen}
case "$MODE" in
  screen) RUNS_PER_ARM=1 ;;
  deep)   RUNS_PER_ARM=4 ;;
  *) echo "usage: gcvm.sh [gate|preflight|screen|deep] [arm ...]"; exit 1 ;;
esac
shift || true
ONLY="$*"          # optional: run only these arms, by name

want_arm(){ [ -z "$ONLY" ] && return 0; case " $ONLY " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# arm <name> <vm: oj9|hs> <flags> <effect-a> <effect-b> <note>
#   oj9: effect-a = expected nursery bytes, effect-b = expected GC threads
#   hs : effect-a = expected collector string, effect-b = expected evacuation workers
arm(){
  local name=$1 vm=$2 flags=$3 want_a=$4 want_b=$5 note=$6
  want_arm "$name" || { echo; echo "---- skipping arm $name (not in '$ONLY')"; return 0; }
  hdr "ARM $name ($vm): $flags -- $note"
  stop_nodes
  if [ "$vm" = "oj9" ]; then jdk_use "$JDK_OJ9"; else jdk_use "$JDK_HS"; fi
  jvm_set "$flags"
  gclog_set "$vm"
  gclog_reset
  if ! start_nodes; then
    echo; echo "ABORT: arm $name never reached 4 live nodes. Restoring."; restore; exit 1
  fi
  verify_cmdline "$flags"
  state "arm $name, before warm-up"
  run_bench "GCVM-$name-WARMUP-DISCARDED" 1 300 3m
  # Only after the warm-up has produced collections can the EFFECT be read.
  verify_effect "$name" "$vm" "$want_a" "$want_b"
  run_bench "GCVM-$name" "$RUNS_PER_ARM" 900 12m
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
#    name vm    flags                                                                        effect-a                       effect-b  note
arm  OJ9  oj9  "-Xms4g -Xmx4g -Xmn1g -Xgcthreads8"                                           "1073741824"                   "8"  "the reference -- best configuration this lab has measured; opens the bracket"
arm  PAR  hs   "-Xms4g -Xmx4g -XX:+UseParallelGC -XX:ParallelGCThreads=8"                    "Using Parallel"               ""   "the throughput collector: the closest HotSpot analogue to OpenJ9 gencon, and the only arm that will show what a FULL old-generation collection costs here -- gencon never ran one"
# ⚠️ G1D asserts NO worker count. It sets no thread flag, so the only honest check is that G1 is
# in force; asserting an ergonomic number means asserting our own arithmetic, and that is exactly
# what aborted the first attempt (predicted 43 from 64 logical CPUs, got 13 from the node's pinned
# 16). The count is still printed on the verify line, so a change in it is visible rather than fatal.
arm  G1D  hs   "-Xms4g -Xmx4g -XX:+UseG1GC"                                                  "Using G1"                     ""   "G1 exactly as a user gets it: whatever the pinned 16 logical CPUs make ergonomics choose -- measured at 13 evacuation workers and 3 marking"
arm  G18  hs   "-Xms4g -Xmx4g -XX:+UseG1GC -XX:ParallelGCThreads=8 -XX:ConcGCThreads=2"      "Using G1"                     "8"  "G1 with the collector sized to PHYSICAL cores, as every other pool on this machine wants"
arm  SHEN hs   "-Xms4g -Xmx4g -XX:+UseShenandoahGC -XX:ParallelGCThreads=8 -XX:ConcGCThreads=2" "Using Shenandoah"          ""   "concurrent compaction: pause does NOT scale with what is copied, which is the one thing our pause model says would help"
arm  ZGC  hs   "-Xms4g -Xmx4g -XX:+UseZGC -XX:ParallelGCThreads=8 -XX:ConcGCThreads=2"       "Using The Z Garbage Collector" ""  "the strongest theoretical fit AND the biggest risk: sub-millisecond pauses, but non-generational on JDK 17, so it must trace the WHOLE heap every cycle against 318 MiB/s/node of allocation -- watch for allocation stalls and a throughput drop"
arm  OJ92 oj9  "-Xms4g -Xmx4g -Xmn1g -Xgcthreads8"                                           "1073741824"                   "8"  "the reference again, closing the bracket"

# Not in the screen, deliberately:
#   Serial      -- effectively already measured. One collector thread was the shipped setting and
#                  read p99.9 23.10 against 15.44 for eight; there is nothing left to learn.
#   G1 + 50 ms pause target -- held back for the deep stage, and predicted to LOSE. G1 hits a pause
#                  target by collecting less per pause, i.e. by shrinking young. We measured that
#                  exact trade on OpenJ9: halving the nursery made p99.9 2.2x WORSE, because 86% of
#                  the pause is fixed cost no amount of shrinking reaches. Our own data says G1's
#                  headline lever backfires on this workload.

restore
hdr "DONE -- artefacts in $OUT"
ls -R "$OUT" | head -40
