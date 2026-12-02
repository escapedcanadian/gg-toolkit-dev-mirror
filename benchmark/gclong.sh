#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# DOES THE WINNING NURSERY SURVIVE A LONG RUN?  And is tenure filling the uptime climb?
#
# WHAT THE PREVIOUS CAMPAIGN FOUND. -Xmn1g gave the best p99.9 and the best throughput of six
# arms: 1.522 ms and 78,007 ops/s against a control of ~3.80 ms and ~77,250. The pause is
# 5.63 ms fixed + 1.29 ms per MiB copied, so a bigger nursery trades 1.55x longer pauses for half
# as many and wins.
#
# ⚠️ WHY THAT RESULT CANNOT YET BE RECOMMENDED. The heap is 2 GiB and -Xmn takes the nursery out
# of TENURE: 512m nursery leaves 1.5g of tenure, 1g nursery leaves 1g. Across every arm there were
# ZERO global collections and tenure free space fell monotonically -- nothing was ever reclaimed.
# Extrapolating each arm's own promotion rate, tenure is exhausted at roughly:
#       512m nursery (1.5g tenure)  ~84 min        1g nursery (1g tenure)  ~60 min
# The arms ran 24 minutes. Every one of them stopped before the first global collection, so the
# campaign measured the easy part of the curve and the winning arm is the one that reaches the
# cliff SOONEST. This is the same error class as the checkpoint-interval artefact: a run shorter
# than the period of the thing being measured.
#
# THE TWO PREDICTIONS THIS TESTS, both falsifiable:
#   1. A global collection appears inside the arm for LL (~60 min) and probably CL (~84 min), and
#      not for HL, whose 3g tenure should outlast the run. If none appears anywhere, the
#      extrapolation is wrong and the 1g nursery is safe as measured.
#   2. If global collections are what [[gg8-far-tail-climbs-with-uptime]] has been seeing, the far
#      tail should degrade run-over-run WITHIN an arm, worst in LL, and HL should stay flat. That
#      entry describes a process "reset by a restart, not by idling" -- tenure occupancy is
#      exactly such a process, and this is the first campaign shaped to catch it.
#
# ⚠️ HL changes TWO things against CL (nursery and heap) and is not a clean single-variable arm.
# It is not meant to be: it is the configuration we would actually ship if LL turns out unsafe,
# and LL-vs-HL isolates the heap while CL-vs-LL isolates the nursery.
#
# ---------------------------------------------------------------------------------------------
# Inherited from the diagnosis campaign below: the verify-by-effect gates, the WAL handling
# (MOVE, never wipe), and the output-based abort.
# ---------------------------------------------------------------------------------------------
#
# WHAT THE GC LOGS SHOWED. A scavenge on the best configuration (vPMEM log, mmap on,
# -Xgcthreads8) consumes ~481 MB of allocation and copies 1.2 MiB -- a survival rate of 0.25%.
# Copying 1.2 MiB cannot take 12 ms. Per cycle: usertimems 61 across 8 threads, wall 11.9 ms,
# stalltimems 6.4. So most of the pause is fixed per-scavenge work (root and monitor scanning,
# thread suspension), not collection volume. The node runs 123 threads, so it is not stack count.
#
# THE PREDICTION THIS TESTS, and it is falsifiable in BOTH directions:
#   If the pause is fixed-cost, nursery size changes how OFTEN a scavenge happens and barely
#   changes how long one takes. Then:
#     - a LARGER nursery  -> proportionally FEWER pauses -> BETTER p99.99
#     - a SMALLER nursery -> proportionally MORE pauses  -> WORSE  p99.99
#     - pause DURATION stays roughly flat across all three
#   If instead duration scales with nursery size, the pause is volume-bound, the fixed-cost model
#   is wrong, and the lever is the opposite one. Either outcome is a result.
#
# ⚠️ This is the counter-intuitive direction. The instinct is to shrink the nursery to shorten
# pauses; on a 0.25% survival rate that buys nothing and multiplies the number of them.
#
# BASE CONFIGURATION: arm PG -- vPMEM DAX log with mmap ON, -Xgcthreads8. Chosen deliberately:
# p99.9 is already at its ~4 ms device floor there, so anything that moves in the far tail is
# attributable to the collector rather than the write path. It is also the configuration we would
# actually ship.
#
# ⚠️ VERIFY BY EFFECT. OpenJ9 accepts bogus -X flags silently -- the pretouch/THP campaign was
# invalidated by exactly that. Every arm is checked twice: the flag on the JVM's own command line
# (proves the edit landed) AND the resulting nursery size / GC thread count / collection type read
# out of the GC log after the warm-up (proves OpenJ9 honoured it).
#
# Usage: gcdiag.sh [gate]     (six arms, about 2 h 30 m)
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
OUT="$(dirname "$0")/gclong-out"
mkdir -p "$OUT"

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
  st=$(sshx "$SRV1" "JAVA_HOME=$LAB_JAVA_HOME $LAB_CONTROL --host $SRV1 --port $LAB_CONTROL_PORT --state 2>/dev/null | grep -i '^Cluster is' | head -1")
  echo "  cluster: ${st:-<no answer>}"
  case "$st" in
    *[Ii]nactive*|*[Rr]ead-only*) echo "  FAIL: cluster is not ACTIVE ('$st')"; rc=1 ;;
    *[Aa]ctive*)                  : ;;
    *)                            echo "  FAIL: could not read cluster state ('$st')"; rc=1 ;;
  esac
  check_pmem || rc=1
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
      sshx "$h" "journalctl -u 'gridgain-power-demo-*' --since '-3 min' --no-pager 2>/dev/null | grep -i 'Caused by\|Permission denied\|Unrecognized' | tail -3 | sed 's#^#    '$h': #'"
    done
    return 1
  fi
}

# --------------------------------------------------------------------------- WAL (move, never wipe)
# ⚠️ The page store records the WAL pointer of its last checkpoint. Pointed at an EMPTY WAL
# directory GG8 refuses to start ("Failed to read checkpoint record from WAL"). A clean stop does
# NOT make the WAL disposable. Move it; never recreate it. chown is equally not optional: these
# run as root over ssh and the node runs as `gridgain`.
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

# --------------------------------------------------------------------------- the GC flags under test
# Strips every flag this campaign varies, then appends the arm's own set. Stripping first is what
# makes an arm independent of the one before it -- an append-only edit would accumulate
# contradictory flags across six arms and the last one would silently win.
jvm_set(){
  local flags=$1
  hdr "SET GC FLAGS: ${flags:-<none>}"
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      sshx "$h" "
        f=$CONF/node-$n/node.env
        sed -i -E 's#[ ]*-Xgcthreads[0-9]+##g; s#[ ]*-Xmn[0-9]+[kKmMgG]?##g; s#[ ]*-Xgcpolicy:[a-zA-Z]+##g; s#[ ]*-Xmx[0-9]+[kKmMgG]?##g; s#[ ]*-Xms[0-9]+[kKmMgG]?##g' \$f
        sed -i 's#^\(JVM_OPTS=.*\)\$#\1 $flags#' \$f
        echo \"  node-$n: \$(grep -o -- '-Xgcthreads[0-9]*\|-Xmn[0-9a-zA-Z]*\|-Xgcpolicy:[a-z]*\|-Xm[sx][0-9a-zA-Z]*' \$f | tr '\n' ' ')\"
      "
    done
  done
}

gclog_set(){
  hdr "ENABLE GC LOGGING"
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      sshx "$h" "
        f=$CONF/node-$n/node.env
        sed -i 's#[ ]*-Xverbosegclog:[^ ]*##g' \$f
        sed -i 's#^\(JVM_OPTS=.*\)\$#\1 -Xverbosegclog:$LOGROOT/node-$n/gc.log#' \$f
        rm -f $LOGROOT/node-$n/gc.log
        echo \"  node-$n: \$(grep -o '\\-Xverbosegclog:[^ ]*' \$f)\"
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

gclog_clear(){
  hdr "REVERT GC LOGGING"
  for h in "$SRV1" "$SRV2"; do
    for n in $(nodes_on_files "$h"); do
      sshx "$h" "f=$CONF/node-$n/node.env; sed -i 's#[ ]*-Xverbosegclog:[^ ]*##g' \$f; echo \"  node-$n: \$(grep -c Xverbosegclog \$f) remain\""
    done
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
      local pid cmd mm wal gclog ok="ok  "
      pid=$(sshx "$h" "systemctl show $u -p MainPID --value")
      # MainPID is the ignite.sh bash wrapper; the JVM is its child.
      cmd=$(sshx "$h" "c=\$(pgrep -P $pid | head -1); tr '\0' ' ' < /proc/\$c/cmdline 2>/dev/null | grep -o -- '-Xgcthreads[0-9]*\|-Xmn[0-9a-zA-Z]*\|-Xgcpolicy:[a-z]*\|-Xm[sx][0-9a-zA-Z]*' | tr '\n' ' '")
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
    done
  done
  [ $rc -eq 0 ] || { echo; echo "FLAGS NOT LIVE -- restoring, nothing measured."; restore; exit 1; }
}

# Stage 2: what OpenJ9 actually DID with them, read out of the GC log after the warm-up.
# ⚠️ This is the one that matters. OpenJ9 accepts nonsense -X flags silently, so a flag present on
# the command line proves only that sed worked. Nursery size, GC thread count and collection type
# are the effects; if they do not match, the arm would have measured the control under a label.
verify_effect(){
  # ⚠️ Order matches the call site AND the arm table's columns: nursery, tenure, threads. The
  # first draft declared threads third and tenure fourth while the call passed tenure third, so
  # every arm compared the thread count against a tenure size and aborted on arm 1.
  local arm=$1 want_nursery=$2 want_tenure=$3 want_threads=$4
  hdr "VERIFY STAGE 2 -- what OpenJ9 did with them (arm $arm)"
  local rc=0
  for h in "$SRV1" "$SRV2"; do
    for u in $(nodes_on "$h"); do
      local n=${u##*-}; n=${n%%.service}
      local nursery threads types tenure ok="ok  "
      nursery=$(sshx "$h" "grep -o 'type=\"nursery\" free=\"[0-9]*\" total=\"[0-9]*\"' $LOGROOT/node-$n/gc.log 2>/dev/null | tail -1 | grep -o 'total=\"[0-9]*\"' | tr -cd '0-9'")
      # ⚠️ Tenure is the quantity this campaign actually varies. -Xmn takes its space straight out
      # of tenure at a fixed -Xmx, so an arm that set the nursery correctly can still be sized
      # wrong where it matters. Checked explicitly rather than inferred from heap minus nursery.
      tenure=$(sshx "$h" "grep -o 'type=\"tenure\" free=\"[0-9]*\" total=\"[0-9]*\"' $LOGROOT/node-$n/gc.log 2>/dev/null | tail -1 | grep -o 'total=\"[0-9]*\"' | tr -cd '0-9'")
      threads=$(sshx "$h" "grep -o 'activeThreads=\"[0-9]*\"' $LOGROOT/node-$n/gc.log 2>/dev/null | tail -1 | tr -cd '0-9'")
      types=$(sshx "$h" "grep -o '<gc-start[^>]*type=\"[a-z ]*\"' $LOGROOT/node-$n/gc.log 2>/dev/null | grep -o 'type=\"[a-z ]*\"' | sort | uniq -c | tr '\n' ' '")
      if [ -n "$want_nursery" ]; then
        [ "${nursery:-0}" = "$want_nursery" ] || { ok="FAIL"; rc=1; }
      fi
      if [ -n "$want_tenure" ]; then
        [ "${tenure:-0}" = "$want_tenure" ] || { ok="FAIL"; rc=1; }
      fi
      if [ -n "$want_threads" ]; then
        [ "${threads:-0}" = "$want_threads" ] || { ok="FAIL"; rc=1; }
      fi
      echo "  $ok node-$n: nursery=${nursery:-?} (want ${want_nursery:-any})  tenure=${tenure:-?} (want ${want_tenure:-any})  gcThreads=${threads:-?} (want ${want_threads:-any})  types: $types"
    done
  done
  if [ $rc -ne 0 ]; then
    echo
    echo "ABORT: OpenJ9 did not honour the flags for arm '$arm'. Measuring would record the"
    echo "control under this arm's name, which is worse than measuring nothing."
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
  case "$out" in
    *"NO VALID RUNS"*|*"FAILED TO START"*)
      echo; echo "ABORT: '$label' produced no valid runs. Restoring."; restore; exit 1 ;;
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
restore(){
  hdr "RESTORE -- WAL to NVMe, mmap off, -Xgcthreads1, no -Xmn/-Xgcpolicy, GC logging off"
  stop_nodes
  local live
  live=$(sshx "$SRV1" "grep -oE '<property name=\"walPath\"[[:space:]]+value=\"[^\"]*\"' $CONF/node-0/ignite-node-cfg.xml")
  case "$live" in
    *"$PMEM"*) echo "  live walPath is on vPMEM -- moving the WAL back"
               wal_move "$PMEM" "$NVME_WAL" || echo "  WARNING: move back reported a problem; inspect before running anything" ;;
    *)         echo "  live walPath is already on the NVMe ($live) -- nothing to move" ;;
  esac
  wal_set "$NVME_WAL"
  mmap_set false
  jvm_set "-Xgcthreads1"      # what demo-config-lpar-pilot.yaml specifies
  gclog_clear
  start_nodes
  echo "  NOTE: $PMEM is left MOUNTED on both machines. There is no fstab entry, so a reboot drops it."
}

# --------------------------------------------------------------------------- main
hdr "DOES THE WINNING NURSERY SURVIVE A LONG RUN?"
cat <<'EOF'

  DOES THE WINNING NURSERY SURVIVE A LONG RUN? -- and is tenure filling the uptime climb?

  The previous campaign found -Xmn1g best on p99.9 (1.522 ms vs a ~3.80 ms control) AND on
  throughput (78,007 vs ~77,250 ops/s). The pause is 5.63 ms fixed + 1.29 ms per MiB copied, so a
  bigger nursery buys half as many pauses for 1.55x the length and wins the trade.

  ⚠️ WHY THAT CANNOT YET BE RECOMMENDED. -Xmn takes the nursery out of TENURE at a fixed -Xmx.
  At 2 GiB of heap, 512m of nursery leaves 1.5g of tenure and 1g of nursery leaves 1g. Across all
  six arms there were ZERO global collections and tenure free space fell monotonically. On each
  arm's own promotion rate tenure is exhausted at roughly:

        512m nursery (1.5g tenure)  ~84 min          1g nursery (1g tenure)  ~60 min

  The arms ran 24 minutes. All of them stopped short of the first global collection, so the
  winning arm is also the one that reaches the cliff soonest. Same error class as the
  checkpoint-interval artefact: a run shorter than the period of the thing being measured.

  TWO PREDICTIONS, both falsifiable:
    1. A global collection appears inside LL (~60 min) and probably CL (~84 min), not inside HL.
       If none appears anywhere, the extrapolation is wrong and the 1g nursery is safe as measured.
    2. If global collections are what the far tail has been climbing toward with uptime, the tail
       should degrade run-over-run WITHIN an arm -- worst in LL, flat in HL.

  FIVE CONSECUTIVE MEASURED RUNS PER ARM, nodes NOT restarted between them, so uptime accumulates
  to ~102 min and each run reports its own percentiles. A single long run would average the before
  and after of a global collection into one number and show nothing.

  ⚠️ HL moves two things at once (nursery AND heap) by design: it is what we would ship if LL is
  unsafe. CL-vs-LL isolates the nursery; LL-vs-HL isolates the heap.

  BRACKETED CL ... CL2, because p99.99 on this lab drifts with uptime -- 44% between the two
  controls last night -- so an unbracketed arm would be credited with the drift or hidden by it.
EOF
gate
state "before"

[ "${1:-}" = "gate" ] && { echo; echo "gate-only mode: nothing changed, nothing measured."; exit 0; }

# ---- one-time: the WAL moves ONCE, not per arm. After the first move the NVMe source is empty,
# so a per-arm move would find nothing and abort.
hdr "ONE-TIME SETUP: WAL onto vPMEM, memory-mapping on, GC logging on"
stop_nodes
if ! wal_move "$NVME_WAL" "$PMEM"; then
  echo; echo "ABORT: the WAL could not be moved onto vPMEM. Restoring."; restore; exit 1
fi
wal_set "$PMEM"
mmap_set true
gclog_set

# ⚠️ FIVE CONSECUTIVE MEASURED RUNS, and the nodes are NOT restarted between them. That is the
# whole design: bench.sh tears down only the generator between runs, so node uptime accumulates
# across the arm and each run reports its own percentiles. Run 5 sees a JVM ~85 minutes old.
# A single long run would average the before and after of a global collection into one number and
# show nothing.
RUNS_PER_ARM=5

# arm <name> <flags> <expected nursery bytes|""> <expected tenure bytes|""> <expected gc threads|""> <note>
arm(){
  local name=$1 flags=$2 want_nursery=$3 want_tenure=$4 want_threads=$5 note=$6
  hdr "ARM $name: $flags -- $note"
  stop_nodes
  jvm_set "$flags"
  gclog_reset
  if ! start_nodes; then
    echo; echo "ABORT: arm $name never reached 4 live nodes. Restoring."; restore; exit 1
  fi
  verify_cmdline "$flags"
  state "arm $name, before warm-up"
  run_bench "GCL-$name-WARMUP-DISCARDED" 1 300 3m
  # Only after the warm-up has produced collections can the EFFECT be read.
  verify_effect "$name" "$want_nursery" "$want_tenure" "$want_threads"
  run_bench "GCL-$name" "$RUNS_PER_ARM" 900 12m
  harvest "$name"
  state "arm $name, after"
}

# ⚠️ Every arm states -Xms/-Xmx explicitly. jvm_set strips them along with the GC flags, so an arm
# that omitted them would run on OpenJ9's default heap -- a different experiment under this name.
#
#    name  flags                                           nursery       tenure        thr  note
arm  CL   "-Xms2g -Xmx2g -Xgcthreads8"                     "536870912"  "1610612736"  "8"  "control -- today's heap, 512m nursery, 1.5g tenure; predicted to fill at ~84 min"
arm  LL   "-Xms2g -Xmx2g -Xmn1g -Xgcthreads8"              "1073741824" "1073741824"  "8"  "last night's winner -- the 1g nursery comes OUT of tenure, leaving 1g; predicted to fill at ~60 min"
# ⚠️ HL's tenure is left unasserted on purpose. 1610612736 and 1073741824 are values this lab has
# MEASURED; a 4g heap has never run here, so an asserted third value would be a guess, and a wrong
# guess aborts six hours of campaign over arithmetic rather than over a real fault. -Xmx is checked
# on the command line and the nursery is checked by effect; the tenure total is printed and
# confirmed in analysis.
arm  HL   "-Xms4g -Xmx4g -Xmn1g -Xgcthreads8"              "1073741824" ""            "8"  "the same 1g nursery with the heap raised to pay for it -- ~3g tenure, predicted NOT to fill inside the arm"
arm  CL2  "-Xms2g -Xmx2g -Xgcthreads8"                     "536870912"  "1610612736"  "8"  "control again, closing the bracket"

restore
hdr "DONE -- artefacts in $OUT"
ls -R "$OUT" | head -40
