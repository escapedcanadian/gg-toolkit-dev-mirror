#!/usr/bin/env bash
# Switch the Power lab's GridGain nodes between installed JVMs, reversibly.
#
# WHY THIS EXISTS AS ITS OWN TOOL. A JVM change is not one change, it is two that must move
# together: the JDK behind /opt/gridgain-demo/jdk/current, and the JVM_OPTS line in each node.env.
# The two JVMs reject each other's flags in OPPOSITE ways, and one of those ways is silent:
#
#   HotSpot given -Xgcthreads1        -> refuses to start. Loud, obvious, harmless.
#   OpenJ9 given -XX:+UseG1GC         -> starts and IGNORES it. Silent, and you measure a control
#                                        while believing you measured a treatment.
#
# So the return path cannot be "sed the flags back out" -- a sed that half-matches leaves a node
# running under flags nobody chose. This tool snapshots each node.env VERBATIM and restores the
# bytes, then proves the restore by reading the running JVM back.
#
# Snapshots live in two places on purpose: on the hosts for a fast restore, and under
# benchmark/jvm-snapshots/<tag>/ in the repo so a snapshot survives losing a machine.
#
#   jvmswitch.sh save <tag>       snapshot every node.env + the current JDK symlink
#   jvmswitch.sh restore <tag>    put those bytes back, restart, verify
#   jvmswitch.sh use <jdk-dir>    point the symlink at another installed JDK
#   jvmswitch.sh status           what each node is actually running right now
#   jvmswitch.sh list             snapshots held, and JDKs installed
#
# Nodes are stopped for `use` and `restore` and started again afterwards; `save` and `status`
# touch nothing and can run against a live cluster.
set -uo pipefail

BENCH="$(cd "$(dirname "$0")" && pwd)"
ENVF="${LAB_ENV:-$BENCH/lab.env.lpar-arme}"
# shellcheck disable=SC1090
. "$ENVF"

# ⚠️ THE DEPLOYED CLUSTER'S host_instance_name, not lab.env's LAB_CLUSTER -- those are the config
# ENTRY name and they differ (the live cluster is entry `power-demo` on template `power-gg8`).
# It defaults to power-demo, so every existing invocation is unchanged; a campaign that deploys
# its own cluster overrides it, together with NODES_TOTAL, and takes its own snapshot.
INSTANCE=${INSTANCE:-power-demo}
NODES_TOTAL=${NODES_TOTAL:-4}

CONF=/opt/gridgain-demo/$INSTANCE/conf
JDKROOT=/opt/gridgain-demo/jdk
SNAPROOT=/opt/gridgain-demo/jvm-snapshots
LOCALSNAP="$BENCH/jvm-snapshots"
SRV1=$(echo "$LAB_SERVERS" | awk '{print $1}')
SRV2=$(echo "$LAB_SERVERS" | awk '{print $2}')

sshx(){ local h=$1; shift; $LAB_SSH root@"$h" "$@" 2>&1 | grep -v '^Warning: Permanently added'; }
hdr(){ echo; echo "######## $* ########"; date -u +%Y-%m-%dT%H:%M:%SZ; }
die(){ echo "ABORT: $*" >&2; exit 1; }

# The node directories, read from the CONFIG tree rather than from systemd, because `use` and
# `restore` run while the nodes are stopped and list-units returns nothing then.
nodes_of(){ sshx "$1" "ls -d $CONF/node-* 2>/dev/null | sed 's#.*/node-##'"; }

nodes_running(){
  local n=0 h
  for h in "$SRV1" "$SRV2"; do
    n=$(( n + $(sshx "$h" "systemctl list-units 'gridgain-$INSTANCE-*' --no-legend | wc -l" | tr -d ' ') ))
  done
  echo "$n"
}

stop_nodes(){
  hdr "STOP ALL NODES"
  local h
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "systemctl stop \$(systemctl list-units 'gridgain-$INSTANCE-*' --no-legend | awk '{print \$1}' | tr '\n' ' ') 2>/dev/null; true" >/dev/null
  done
  sleep 3
  local up; up=$(nodes_running)
  echo "  $up node units still running"
  [ "$up" = "0" ] || die "nodes did not stop"
}

start_nodes(){
  hdr "START ALL NODES"
  local h
  # list-unit-FILES, not list-units: the nodes are stopped, so list-units returns nothing.
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "systemctl start \$(systemctl list-unit-files 'gridgain-$INSTANCE-*' --no-legend | awk '{print \$1}' | tr '\n' ' ')" >/dev/null
  done
  sleep 20
  local up; up=$(nodes_running)
  echo "  running nodes after settle: $up"
  [ "$up" = "$NODES_TOTAL" ] || die "expected $NODES_TOTAL node units running, got $up -- check 'journalctl -u gridgain-$INSTANCE-*'"
}

cmd_save(){
  local tag=${1:-} ; [ -n "$tag" ] || die "usage: jvmswitch.sh save <tag>"
  hdr "SAVE SNAPSHOT '$tag'"
  local h n
  # ⚠️ Refuse to overwrite. A snapshot is a return path; silently replacing one with the state of a
  # half-configured lab is exactly how a return path stops working when it is finally needed.
  for h in "$SRV1" "$SRV2"; do
    if [ "$(sshx "$h" "[ -d $SNAPROOT/$tag ] && echo yes || echo no")" = "yes" ]; then
      die "snapshot '$tag' already exists on $h -- pick another tag, or remove it deliberately"
    fi
  done
  [ -d "$LOCALSNAP/$tag" ] && die "local snapshot '$tag' already exists at $LOCALSNAP/$tag"

  mkdir -p "$LOCALSNAP/$tag"
  for h in "$SRV1" "$SRV2"; do
    sshx "$h" "mkdir -p $SNAPROOT/$tag && readlink -f $JDKROOT/current > $SNAPROOT/$tag/jdk.target" >/dev/null
    for n in $(nodes_of "$h"); do
      sshx "$h" "cp -p $CONF/node-$n/node.env $SNAPROOT/$tag/node-$n.env" >/dev/null
      $LAB_SSH root@"$h" "cat $CONF/node-$n/node.env" 2>/dev/null > "$LOCALSNAP/$tag/node-$n.env"
      echo "  $h node-$n  $(wc -c < "$LOCALSNAP/$tag/node-$n.env" | tr -d ' ') bytes"
    done
    sshx "$h" "readlink -f $JDKROOT/current" | sed "s#^#  $h jdk -> #"
    $LAB_SSH root@"$h" "readlink -f $JDKROOT/current" 2>/dev/null > "$LOCALSNAP/$tag/jdk.target.$h"
  done
  echo "  held on the hosts at $SNAPROOT/$tag and in the repo at $LOCALSNAP/$tag"
}

cmd_restore(){
  local tag=${1:-} ; [ -n "$tag" ] || die "usage: jvmswitch.sh restore <tag>"
  hdr "RESTORE SNAPSHOT '$tag'"
  local h n
  for h in "$SRV1" "$SRV2"; do
    [ "$(sshx "$h" "[ -d $SNAPROOT/$tag ] && echo yes || echo no")" = "yes" ] \
      || die "no snapshot '$tag' on $h (repo copy, if any, is at $LOCALSNAP/$tag -- push it back by hand)"
  done
  stop_nodes
  for h in "$SRV1" "$SRV2"; do
    local want; want=$(sshx "$h" "cat $SNAPROOT/$tag/jdk.target")
    sshx "$h" "ln -sfn $want $JDKROOT/current" >/dev/null
    for n in $(nodes_of "$h"); do
      sshx "$h" "cp -p $SNAPROOT/$tag/node-$n.env $CONF/node-$n/node.env" >/dev/null
    done
    echo "  $h restored, jdk -> $want"
  done
  start_nodes
  cmd_status
}

cmd_use(){
  local want=${1:-} ; [ -n "$want" ] || die "usage: jvmswitch.sh use <jdk-dir-under-$JDKROOT-or-absolute>"
  hdr "SWITCH JDK -> $want"
  local h target
  for h in "$SRV1" "$SRV2"; do
    case "$want" in
      /*) target="$want" ;;
      *)  target="$JDKROOT/$want" ;;
    esac
    [ "$(sshx "$h" "[ -x $target/bin/java ] && echo yes || echo no")" = "yes" ] \
      || die "$h: no runnable java at $target/bin/java"
  done
  stop_nodes
  for h in "$SRV1" "$SRV2"; do
    case "$want" in /*) target="$want" ;; *) target="$JDKROOT/$want" ;; esac
    sshx "$h" "ln -sfn $target $JDKROOT/current" >/dev/null
    echo "  $h jdk -> $(sshx "$h" "readlink -f $JDKROOT/current")"
  done
  echo
  echo "  ⚠️ The JVM moved but JVM_OPTS did NOT. Set flags for the new JVM before starting nodes,"
  echo "     or they will start under the other VM's flags -- which HotSpot refuses outright and"
  echo "     OpenJ9 accepts and silently ignores."
}

cmd_status(){
  hdr "STATUS"
  local h n
  for h in "$SRV1" "$SRV2"; do
    echo "  $h"
    echo "    jdk -> $(sshx "$h" "readlink -f $JDKROOT/current")"
    sshx "$h" "$JDKROOT/current/bin/java -version 2>&1 | head -2" | sed 's/^/    /'
    for n in $(nodes_of "$h"); do
      echo "    node-$n JVM_OPTS: $(sshx "$h" "grep '^JVM_OPTS=' $CONF/node-$n/node.env | cut -c10-")"
    done
    # What the RUNNING process actually has, which is the only thing that settles an argument
    # about whether a flag took -- node.env is what we asked for, not what is in force.
    #
    # ⚠️ NOT systemd's MainPID. The unit's main process is the launcher shell, so MainPID's
    # cmdline carries no JVM flags at all and this check printed a reassuring blank line for
    # every node. Find the java children instead, and report the JVM binary with them, since
    # under a JDK switch the binary IS the thing being verified.
    sshx "$h" "for pid in \$(pgrep -f 'ignite.jar|org.apache.ignite.startup'); do
        [ -r /proc/\$pid/cmdline ] || continue
        exe=\$(readlink -f /proc/\$pid/exe); case \"\$exe\" in *java) ;; *) continue ;; esac
        echo \"    pid \$pid  \$exe\"
        echo \"       flags: \$(tr '\\0' ' ' < /proc/\$pid/cmdline | grep -o -- '-Xm[sx][0-9a-zA-Z]*\\|-Xgc[a-z]*[0-9:a-zA-Z]*\\|-Xmn[0-9a-zA-Z]*\\|-XX:[+-]Use[A-Za-z0-9]*GC\\|-XX:[A-Za-z]*GCThreads=[0-9]*\\|-XX:MaxGCPauseMillis=[0-9]*' | tr '\\n' ' ')\"
        echo \"       threads named 'GC Thread': \$(ps -L -p \$pid -o comm= | grep -ci 'gc thread') (a HotSpot check -- OpenJ9 names its collector threads differently and reads 0 here)\"
      done"
  done
}

cmd_list(){
  hdr "SNAPSHOTS AND INSTALLED JDKS"
  local h
  for h in "$SRV1" "$SRV2"; do
    echo "  $h snapshots: $(sshx "$h" "ls $SNAPROOT 2>/dev/null | tr '\n' ' '")"
    echo "  $h jdks:      $(sshx "$h" "ls $JDKROOT 2>/dev/null | tr '\n' ' '")"
  done
  echo "  repo copies: $(ls "$LOCALSNAP" 2>/dev/null | tr '\n' ' ')"
}

case "${1:-}" in
  save)    shift; cmd_save "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  use)     shift; cmd_use "$@" ;;
  status)  cmd_status ;;
  list)    cmd_list ;;
  *) sed -n '2,30p' "$0"; exit 1 ;;
esac
