#!/bin/bash
# One LPAR-count's ladder: several points, then the FIRST point again.
# The repeat is not ceremony — Stage 0 showed ~15% monotonic drift across three identical runs,
# so a ladder whose repeat does not reproduce is measuring time, not concurrency.
set -u
ENV="$1"; TAG="$2"; shift 2
POINTS="$*"
FIRST="${POINTS%% *}"
for p in $POINTS; do
  bash bench.sh "$ENV" "$TAG-c$p" "benchmark/ops-bounded/c$p.yaml" 3 300 3m
done
echo "### repeat of the first point, to measure drift"
bash bench.sh "$ENV" "$TAG-c$FIRST-REPEAT" "benchmark/ops-bounded/c$FIRST.yaml" 3 300 3m
