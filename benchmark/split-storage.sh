#!/usr/bin/env bash
# Put GridGain 8's three write streams on separate devices, or put them back, and prove which.
#
# WHY. Measured on vm01 2026-11-06: the lab's NVMe does a 4 KiB fdatasync in 41 us at rest, but
# 996-1991 us while a checkpoint-shaped load runs beside it, and its WAL throughput collapses
# 132 -> 1.9 MiB/s. The drive is not faulty and not virtualised (real PCIe Samsung, write-through
# cache, no SLC cliff, 1430 MiB/s flat for 60 s). It is simply SATURATED: 1430 MiB/s is its media
# limit, so at QD32 every command waits 32/22953 IOPS ~ 1.39 ms and the WAL's sync queues behind
# that backlog INSIDE the drive, past anything the kernel can reorder. No scheduler (none,
# mq-deadline, kyber, bfq), no wbt_lat_usec and no nr_requests setting moved it; only separation did.
#
# GG8 writes three streams under host_data_root, all on one device today:
#   wal/         small latency-critical fdatasyncs  <- on the critical path of every write
#   storage/     the page store, part-*.bin         <- the ACTUAL DATABASE, written by checkpoints
#   walarchive/  bulk sequential segment copies     <- largest on disk (2.2 G vs 794 M vs 641 M)
#
# This script moves `storage` and `walarchive` to the root disk (VIOS-backed, 2041 MiB/s randwrite,
# 2348 MiB/s sequential - FASTER than the NVMe for bulk) and leaves the NVMe to the WAL alone.
#
# ⚠️ `storage` is the database, not a scratch area. On these LPARs / is 139 G, which bounds the
#    dataset. The script refuses to split if the root filesystem has less headroom than $MIN_FREE_GIB.
#
# ⚠️ Swapping the layout invalidates the persistent store, so all three directories are wiped and
#    the cluster is re-activated. That is safe here only because the lab's caches hold no real data.
#
# ⚠️ The toolkit cannot express this: wal_subdir/storage_subdir/walarchive_subdir are all
#    subdirectories of one host_data_root. This is a measurement scaffold, not a product feature.
#    If the result holds, the plugin needs a real host_storage_root key.
#
# Usage:  split-storage.sh <lab.env> <split|shared|status>
set -euo pipefail

SPLIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${1:?usage: split-storage.sh <lab.env> <split|shared|status>}"
ACTION="${2:?usage: split-storage.sh <lab.env> <split|shared|status>}"
[ -f "$ENV_FILE" ] || ENV_FILE="$SPLIT_DIR/$(basename "$ENV_FILE")"
# shellcheck disable=SC1090
. "$ENV_FILE"

DATA_ROOT="${LAB_DATA_ROOT:-/data/gridgain-demo}"     # NVMe
ALT_ROOT="${LAB_ALT_ROOT:-/var/lib/gg-split}"         # root disk
MIN_FREE_GIB="${LAB_SPLIT_MIN_FREE_GIB:-60}"
MOVED="storage walarchive"

say() { printf '%s\n' "$*"; }

# Refuse to touch anything while load is running — a swap mid-sweep would silently poison points.
if [ "$ACTION" != "status" ]; then
  for h in $LAB_CLIENTS $LAB_SERVERS; do
    # ⚠️ The glob is `gridgain-datagen-*`, NOT `gridgain-demo-*`. Generator units are named
    # gridgain-datagen-<element>@<runid>-iN.service; cluster units are gridgain-<cluster>-N.service.
    # Checking the wrong prefix returns "0 running" on a host that is generating full load, which
    # is a false quiet signal, not an error — it cost real measurements on 2026-11-06.
    if $LAB_SSH "root@$h" 'systemctl list-units "gridgain-datagen-*" --state=active --no-legend --plain 2>/dev/null | grep -q .' 2>/dev/null; then
      say "REFUSING: generator units are ACTIVE on $h. Stop them first:"
      say "  systemctl list-units 'gridgain-datagen-*' --state=active --no-legend --plain | awk '{print \$1}' | xargs -r -n1 systemctl stop"
      exit 1
    fi
  done
fi

remote_status() {  # prints one line per directory: which device backs it
  $LAB_SSH "root@$1" "
    for nd in $DATA_ROOT/$LAB_CLUSTER/node-*; do
      [ -d \"\$nd\" ] || continue
      for d in wal storage walarchive; do
        p=\"\$nd/\$d\"
        [ -e \"\$p\" ] || { printf '    %-12s %-28s MISSING\n' \"\$d\" '-'; continue; }
        link=\$( [ -L \"\$p\" ] && echo '-> '\$(readlink \"\$p\") || echo 'real dir' )
        dev=\$(df --output=source \"\$p\" 2>/dev/null | tail -1)
        printf '    %-12s %-28s %s\n' \"\$d\" \"\$dev\" \"\$link\"
      done
    done"
}

case "$ACTION" in
status)
  for h in $LAB_SERVERS; do say "  $h"; remote_status "$h"; done
  ;;

split|shared)
  for h in $LAB_SERVERS; do
    say "  $h: stopping cluster units"
    # ⚠️ Enumerate unit NAMES; do not pass a glob. `systemctl stop 'x-*'` happens to work because
    # globs expand to LOADED units, but `systemctl start 'x-*'` matches nothing and exits 0 with
    # only a hint on stderr — so the nodes stay down and the activation that follows fails with
    # code 2. Unit indices are per cluster, not per host (vm01 has -0/-1, vm02 has -2/-3), so they
    # cannot be derived from the node directories either.
    $LAB_SSH "root@$h" "
      ls /etc/systemd/system | grep -E '^gridgain-$LAB_CLUSTER-[0-9]+\\.service\$' | while read -r u; do
        systemctl stop \"\$u\" 2>/dev/null || true
      done"

    if [ "$ACTION" = split ]; then
      # Check the filesystem the ALT_ROOT actually lives on. Before 2026-11-10 that was always /
      # (the VIOS-backed root disk); with a second NVMe fitted it is /data2, and checking / would
      # pass or fail on the wrong device entirely.
      free=$($LAB_SSH "root@$h" "df -BG --output=avail \"$(dirname "$ALT_ROOT")\" | tail -1 | tr -dc 0-9")
      if [ "${free:-0}" -lt "$MIN_FREE_GIB" ]; then
        say "  REFUSING on $h: / has ${free}G free, need ${MIN_FREE_GIB}G for the page store."; exit 1
      fi
      say "  $h: / has ${free}G free; moving [$MOVED] to $ALT_ROOT, WAL stays on the NVMe"
    else
      say "  $h: restoring all three to $DATA_ROOT (shared device)"
    fi

    $LAB_SSH "root@$h" "
      set -e
      for nd in $DATA_ROOT/$LAB_CLUSTER/node-*; do
        [ -d \"\$nd\" ] || continue
        n=\$(basename \"\$nd\")
        # Wipe all three together: a half-swapped store is an unrecoverable cluster, not a fast one.
        rm -rf \"\$nd/wal\" \"\$nd/storage\" \"\$nd/walarchive\"
        rm -rf $ALT_ROOT/$LAB_CLUSTER/\$n
        mkdir -p \"\$nd/wal\"
        for d in $MOVED; do
          if [ '$ACTION' = split ]; then
            mkdir -p $ALT_ROOT/$LAB_CLUSTER/\$n/\$d
            ln -s $ALT_ROOT/$LAB_CLUSTER/\$n/\$d \"\$nd/\$d\"
          else
            mkdir -p \"\$nd/\$d\"
          fi
        done
        chown -R ${LAB_SERVICE_USER:-gridgain}:${LAB_SERVICE_GROUP:-gridgain} \"\$nd\" 2>/dev/null || true
        [ '$ACTION' = split ] && chown -R ${LAB_SERVICE_USER:-gridgain}:${LAB_SERVICE_GROUP:-gridgain} $ALT_ROOT/$LAB_CLUSTER/\$n || true
      done"

    $LAB_SSH "root@$h" "
      ls /etc/systemd/system | grep -E '^gridgain-$LAB_CLUSTER-[0-9]+\\.service\$' | while read -r u; do
        systemctl start \"\$u\" || echo \"    FAILED to start \$u\"
      done"
  done

  say "  waiting for nodes to come up, then activating (a wiped persistent cluster starts INACTIVE)"
  sleep 25
  # Prove the nodes are up before activating; otherwise ACTIVATE fails with code 2 and the real
  # cause (units never started) is three steps upstream of the message.
  up=0
  for h in $LAB_SERVERS; do
    n=$($LAB_SSH "root@$h" "systemctl list-units 'gridgain-$LAB_CLUSTER-*' --state=running --no-legend 2>/dev/null | wc -l")
    say "    $h: ${n:-0} node unit(s) running"
    up=$((up + ${n:-0}))
  done
  if [ "$up" -eq 0 ]; then say "  ABORT: no cluster nodes are running; not attempting activation."; exit 1; fi
  # ⚠️ --host must be the machine's own ADDRESS, not 127.0.0.1: GridGain binds the connector to
  # the node's configured address only, so a loopback connect fails with the misleading
  # "Connection to cluster failed. Latest topology update failed." And --activate is deprecated in
  # 8.9.33 ("Command deprecated. Use --set-state instead."), so use --set-state ACTIVE.
  first=$(echo $LAB_SERVERS | awk '{print $1}')
  $LAB_SSH "root@$first" "JAVA_HOME=$LAB_JAVA_HOME $LAB_CONTROL --host $first --port $LAB_CONTROL_PORT --set-state ACTIVE --yes" \
    2>&1 | grep -E 'Cluster state|finished with code|Failed' | sed 's/^/    /'

  say ""
  say "  VERIFY — each directory and the device actually backing it:"
  for h in $LAB_SERVERS; do say "  $h"; remote_status "$h"; done
  ;;
*) say "unknown action: $ACTION"; exit 2 ;;
esac
