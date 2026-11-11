#!/usr/bin/env bash
# Storage A/B: does separating GG8's three write streams onto two devices remove the latency tails?
#
# ARMS, adjacent in time:
#   SHARED  — wal + storage + walarchive all on the NVMe   (what every measurement to date used)
#   SPLIT   — wal alone on the NVMe; storage + walarchive on the root disk
#   SHARED-REPEAT — one point, as the drift control
#
# Each arm begins with a wiped, re-activated cluster, so each needs its own DISCARDED warm-up: a
# freshly deployed cluster runs its first point systematically fast, and without this the arm
# ordering would masquerade as the effect being measured.
#
# Calls bench.sh directly rather than sweep-lpar.sh, because sweep-lpar.sh appends a 3-run repeat
# to EVERY arm — correct for a concurrency ladder, but here it triples the cost of a comparison
# whose points are already matched across arms.
set -euo pipefail
AB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$AB_DIR/lab.env.lpar-storage"
POINTS="${*:-16 32}"
FIRST="${1:-16}"

arm() {  # $1 = split|shared, $2 = label, $3... = points
  local mode="$1" label="$2"; shift 2
  echo
  echo "################################################################"
  echo "# ARM $label   — layout: $mode"
  echo "################################################################"
  bash "$AB_DIR/split-storage.sh" "$ENV_FILE" "$mode"
  bash "$AB_DIR/bench.sh" "$ENV_FILE" "$label-WARMUP-DISCARDED" "benchmark/ops-bounded/c$FIRST.yaml" 1 300 3m
  for p in $@; do
    bash "$AB_DIR/bench.sh" "$ENV_FILE" "$label-c$p" "benchmark/ops-bounded/c$p.yaml" 3 300 3m
  done
}

arm shared "STORAGE-SHARED" $POINTS
arm split  "STORAGE-SPLIT"  $POINTS
arm shared "STORAGE-SHARED-REPEAT" "$FIRST"

echo
echo "### A/B complete. Compare the two arms at matched throughput:"
echo "    benchmark/load-curve.py <log> 'GG8, 2 x 8-core Power11, 1 KB, 50/50, backups=1, full_sync'"
