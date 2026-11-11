#!/bin/bash
# One LPAR-count's ladder: several points, then the FIRST point again.
# The repeat is not ceremony — Stage 0 showed ~15% monotonic drift across three identical runs,
# so a ladder whose repeat does not reproduce is measuring time, not concurrency.
set -u
ENV="$1"; TAG="$2"; shift 2
POINTS="$*"

# Same anchoring as bench.sh, and for the same reason it needed it: this is run both from
# benchmark/ and from the project root, and an unqualified `bench.sh` resolves in only one of those.
# From the root it failed instantly, seven times, and the sweep reported nothing but its own two
# section headings — which reads a lot like a sweep that ran and found nothing.
SWEEP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIRST="${POINTS%% *}"

# ⚠️ Throwaway warm-up, DISCARDED. A freshly deployed cluster runs its first point systematically
# fast — 32.9k against a 30-31.5k steady state over eight identical runs — so a ladder that starts
# on a fresh deploy and ends an hour later reads as 19% "degradation" that is really just the
# first point being special. Burn that advantage before any point is recorded.
echo "### warm-up (discarded): one run to take the fresh-deploy edge off"
bash "$SWEEP_DIR/bench.sh" "$ENV" "$TAG-WARMUP-DISCARDED" "benchmark/ops-bounded/c$FIRST.yaml" 1 300 3m

for p in $POINTS; do
  bash "$SWEEP_DIR/bench.sh" "$ENV" "$TAG-c$p" "benchmark/ops-bounded/c$p.yaml" 3 300 3m
done
echo "### repeat of the first point, to measure drift"
bash "$SWEEP_DIR/bench.sh" "$ENV" "$TAG-c$FIRST-REPEAT" "benchmark/ops-bounded/c$FIRST.yaml" 3 300 3m
