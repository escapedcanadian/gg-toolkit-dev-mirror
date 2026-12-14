#!/usr/bin/env bash
# ---------------------------------------------------------------------------------------------
# STAGE A HOTSPOT JDK ON THE CLIENT (GENERATOR) HOST.
#
#   ./stage-client-jdk.sh            stage and verify, changing nothing about which JDK is in use
#   ./stage-client-jdk.sh --use      stage, verify, THEN point `current` at it
#   ./stage-client-jdk.sh --revert   point `current` back at the Semeru tree
#   ./stage-client-jdk.sh status     report what is staged and what `current` resolves to
#
# WHY THIS EXISTS. jvmswitch.sh switches the JDK on LAB_SERVERS only -- it drives SRV1/SRV2 and
# rewrites node.env, neither of which exists on the client. But the generator finds its JVM exactly
# the same way the nodes do:
#
#     Environment=JAVA_HOME=/opt/gridgain-demo/jdk/current
#
# so a client switch is the same one-symlink operation, and it needs its own script purely because
# the host list differs. The generator unit is (re)started for every run point, so a flip takes
# effect on the next run with no redeploy.
#
# ⚠️ THE CLIENT HOST HAS NO SYSTEM JDK AT ALL. Measured 2026-12-11: no /usr/lib/jvm, no java RPMs,
# only two Semeru trees under /opt/gridgain-demo/jdk. The servers, by contrast, run an RPM-installed
# java-25-openjdk. So "switch the client to the new JVM" is a staging job first, not a symlink flip.
#
# ⚠️ THE TWO VMs TAKE DIFFERENT GC-LOG FLAGS AND FAIL IN OPPOSITE WAYS. OpenJ9 wants
# -Xverbosegclog:<path> and silently ignores -Xlog:gc. HotSpot wants -Xlog:gc*:file=<path> and
# REFUSES TO START on -Xverbosegclog. The generator's host_jvm_opts in demo-config-lpar-pilot.yaml
# currently carries the OpenJ9 form, so flipping the JDK without also changing that flag gives six
# generators that will not boot. That failure is loud, which is the good direction, but it will
# cost a run. Pair every --use with the matching host_jvm_opts edit:
#
#     OpenJ9 : -Xverbosegclog:/var/log/gridgain-demo/pilot-load-big/gc.%pid.log
#     HotSpot: -Xlog:gc*:file=/var/log/gridgain-demo/pilot-load-big/gc.%p.log
#
# ⚠️ VERIFY BY EFFECT. A staged tree that cannot execute on ppc64le looks identical to a good one
# until six generators fail at once, so this script runs `java -version` out of the staged tree and
# asserts both the major version and the HotSpot vendor string before it will call the stage good.
# ---------------------------------------------------------------------------------------------
set -u

B="$(cd "$(dirname "$0")" && pwd)"
ENVF="${ENVF:-$B/lab.env.topo-T2x8}"
# shellcheck disable=SC1090
. "$ENVF" || { echo "cannot read $ENVF" >&2; exit 1; }

JDKROOT=/opt/gridgain-demo/jdk
STAGED_NAME=hotspot-25
WANT_MAJOR=25
CLIENT=$(echo "$LAB_CLIENTS" | awk '{print $1}')
SRV=$(echo "$LAB_SERVERS"  | awk '{print $1}')

sshx(){ local h=$1; shift; $LAB_SSH root@"$h" "$@" 2>&1 | grep -v '^Warning: Permanently added'; }
hdr(){ echo; echo "######## $* ########"; date -u +%Y-%m-%dT%H:%M:%SZ; }
die(){ echo "ABORT: $*" >&2; exit 1; }

# The Semeru tree `current` pointed at before we touched anything, so --revert is a named target
# rather than a guess. Resolved live, not hardcoded: the client has carried more than one.
semeru_tree(){
  sshx "$CLIENT" "ls -1d $JDKROOT/17.* 2>/dev/null | sort | tail -1 | xargs -r basename"
}

cmd_status(){
  hdr "CLIENT $CLIENT"
  sshx "$CLIENT" "
    echo 'staged:'; ls -1 $JDKROOT 2>/dev/null | sed 's/^/  /'
    echo \"current -> \$(readlink -f $JDKROOT/current)\"
    echo 'version through current:'
    $JDKROOT/current/bin/java -version 2>&1 | sed 's/^/  /'
  "
  hdr "SERVER $SRV (for comparison)"
  sshx "$SRV" "echo \"current -> \$(readlink -f $JDKROOT/current)\"; $JDKROOT/current/bin/java -version 2>&1 | sed 's/^/  /'"
}

# Already staged and executable? Then staging is a no-op and re-running this is free.
already_staged(){
  sshx "$CLIENT" "$JDKROOT/$STAGED_NAME/bin/java -version >/dev/null 2>&1 && echo yes || echo no" | tail -1
}

cmd_stage(){
  hdr "STAGE $STAGED_NAME ON THE CLIENT $CLIENT"

  if [ "$(already_staged)" = yes ]; then
    echo "  already staged and executable at $JDKROOT/$STAGED_NAME -- nothing to copy"
  else
    # Route 1: the distro package, which is what the servers run. Preferred, because it keeps
    # client and server on bytes from the same source rather than a copy of a copy.
    echo "  trying the distro package first..."
    local out; out=$(sshx "$CLIENT" "dnf -y install java-${WANT_MAJOR}-openjdk-headless 2>&1 | tail -5")
    echo "$out" | sed 's/^/    /'

    local sys; sys=$(sshx "$CLIENT" "ls -1d /usr/lib/jvm/java-${WANT_MAJOR}-openjdk* 2>/dev/null | head -1")
    if [ -n "$sys" ]; then
      echo "  package installed at $sys -- linking it in as $STAGED_NAME"
      sshx "$CLIENT" "ln -sfn '$sys' $JDKROOT/$STAGED_NAME"
    else
      # Route 2: copy the server's tree. Self-contained for a JDK, and the servers are the same
      # architecture and OS build, so this is a sideways copy rather than a cross-platform one.
      echo "  no package available -- copying the tree from the server $SRV instead"
      local srvtree; srvtree=$(sshx "$SRV" "readlink -f /usr/lib/jvm/java-${WANT_MAJOR}-openjdk")
      [ -n "$srvtree" ] || die "server $SRV has no java-${WANT_MAJOR}-openjdk to copy from"
      echo "  source: $SRV:$srvtree"
      sshx "$CLIENT" "mkdir -p $JDKROOT/$STAGED_NAME.incoming"
      # Pull, so the bytes cross once. Trailing slash copies the CONTENTS, not the directory.
      $LAB_SSH root@"$CLIENT" \
        "rsync -a --delete -e 'ssh -i /root/.ssh/gridgain-demo -o BatchMode=yes -o StrictHostKeyChecking=no' \
           root@$SRV:$srvtree/ $JDKROOT/$STAGED_NAME.incoming/" \
        || die "could not copy the JDK tree from $SRV to $CLIENT"
      sshx "$CLIENT" "rm -rf $JDKROOT/$STAGED_NAME && mv $JDKROOT/$STAGED_NAME.incoming $JDKROOT/$STAGED_NAME"
    fi
  fi

  # ---- verify by effect, not by the presence of a directory ----
  hdr "VERIFY THE STAGED TREE ACTUALLY RUNS"
  local ver; ver=$(sshx "$CLIENT" "$JDKROOT/$STAGED_NAME/bin/java -version 2>&1")
  echo "$ver" | sed 's/^/  /'

  echo "$ver" | grep -q "version \"$WANT_MAJOR" \
    || die "the staged tree does not report version $WANT_MAJOR. It is not the JDK this script means to stage."
  # ⚠️ THE VM IDENTITY IS java.vm.name, NOT THE -version BANNER. Only Oracle's builds print the
  # word "HotSpot" in the banner. Red Hat's OpenJDK prints "OpenJDK 64-Bit Server VM" and nothing
  # else, so a banner grep for "HotSpot" rejects a perfectly good HotSpot tree -- which is exactly
  # what it did on 2026-12-14, aborting the client JVM A/B on its first arm. Measured on this
  # client that day:  hotspot-25 -> "OpenJDK 64-Bit Server VM" (vendor Red Hat, Inc.)
  #                   current    -> "Eclipse OpenJ9 VM"        (vendor Eclipse OpenJ9)
  # Match POSITIVELY on the VM names HotSpot actually uses, so an unrecognised VM fails closed
  # rather than passing because some forbidden string happened to be absent.
  local props; props=$(sshx "$CLIENT" "$JDKROOT/$STAGED_NAME/bin/java -XshowSettings:properties -version 2>&1")
  local vmname; vmname=$(echo "$props" | sed -n 's/^[[:space:]]*java\.vm\.name[[:space:]]*=[[:space:]]*//p' | head -1)
  echo "  java.vm.name = ${vmname:-<not reported>}"
  echo "$vmname" | grep -Eq '^(Java HotSpot\(TM\)|OpenJDK).*(Server|Client) VM$' \
    || die "the staged tree reports java.vm.name='${vmname:-<not reported>}', which is not a HotSpot VM.
       OpenJ9 silently ignores HotSpot flags, so an arm labelled HotSpot that is really OpenJ9
       would record a control under a treatment's name."
  local arch; arch=$(echo "$props" | grep os.arch)
  echo " $arch"

  echo
  echo "  STAGED AND VERIFIED. 'current' is UNCHANGED -- the generator still runs Semeru."
  echo "  Point it at HotSpot with:  $0 --use   (and change host_jvm_opts to the -Xlog:gc form)"
}

cmd_use(){
  local target=$1 label=$2
  hdr "POINT THE CLIENT JDK AT $label"
  sshx "$CLIENT" "ln -sfn $JDKROOT/$target $JDKROOT/current"
  local now; now=$(sshx "$CLIENT" "readlink -f $JDKROOT/current")
  echo "  current -> $now"
  sshx "$CLIENT" "$JDKROOT/current/bin/java -version 2>&1" | sed 's/^/  /'
  echo
  echo "  ⚠️ The generator picks this up on its NEXT start, which every run point does for itself."
  echo "  ⚠️ host_jvm_opts in demo-config-lpar-pilot.yaml must carry the matching GC-log flag:"
  echo "       OpenJ9 : -Xverbosegclog:/var/log/gridgain-demo/pilot-load-big/gc.%pid.log"
  echo "       HotSpot: -Xlog:gc*:file=/var/log/gridgain-demo/pilot-load-big/gc.%p.log"
}

case "${1:-stage}" in
  status)   cmd_status ;;
  --use)    cmd_stage && cmd_use "$STAGED_NAME" "HOTSPOT $WANT_MAJOR" ;;
  --revert) s=$(semeru_tree); [ -n "$s" ] || die "no Semeru tree found under $JDKROOT on $CLIENT"
            cmd_use "$s" "SEMERU (the baseline every prior number was measured on)" ;;
  stage)    cmd_stage ;;
  *)        echo "usage: stage-client-jdk.sh [stage|--use|--revert|status]"; exit 1 ;;
esac
