#!/usr/bin/env bash
# Creates the Python environment the percentile tooling needs.
#
# bench.sh reports percentiles from the generator's own HdrHistogram, published to the Kafka
# metrics topic. That needs two packages — hdrh (to decode the histograms) and kafka-python (to
# read the topic) — and neither is on the laptop's system Python. Installing them there would
# change an interpreter the rest of the machine shares, so they live in a venv of their own.
#
# The lab.env.* files default LAB_HDR_PYTHON to the interpreter this script creates. Both that
# and LAB_CAPTURE_DIR honour an existing value, so exporting either one overrides what is here
# without editing eleven env files.
#
# If LAB_HDR_PYTHON points at nothing, bench.sh still runs — it just prints no percentile line.
# That is deliberate: a missing dependency should cost you the percentiles, not the run. It is
# also easy to miss, which is why this script exists rather than a line in a README.

set -euo pipefail

VENV="${1:-$HOME/.cache/gridgain-bench/venv}"
CAPTURE_DIR="${LAB_CAPTURE_DIR:-$HOME/.cache/gridgain-bench/hdr}"

# Refuse a path that could collapse to something destructive. --clear removes the target's
# contents, and this argument is operator-supplied.
case "$VENV" in
  ""|"/"|"$HOME"|"$HOME/"|.|./|..|../) echo "refusing to build a venv at '$VENV'" >&2; exit 1 ;;
esac

echo "venv:    $VENV"
echo "capture: $CAPTURE_DIR"

mkdir -p "$(dirname "$VENV")" "$CAPTURE_DIR"
python3 -m venv --clear "$VENV"
"$VENV/bin/python" -m pip install --quiet --upgrade pip
# ⚠️ The distribution is `hdrhistogram`; the module it installs is `hdrh`. Installing "hdrh"
# fails with "No matching distribution found", which reads like a network or index problem
# rather than a wrong name.
"$VENV/bin/python" -m pip install --quiet hdrhistogram kafka-python

# Prove it, rather than trusting pip's exit code. An import that fails here fails identically
# inside bench.sh, where the only symptom is a missing percentile line in one run's output.
"$VENV/bin/python" - <<'EOF'
import hdrh.histogram, kafka
print("ok: hdrh and kafka-python import cleanly")
EOF

echo
echo "Done. bench.sh will pick this up automatically via the lab.env.* defaults."
echo "To use a different interpreter instead:  export LAB_HDR_PYTHON=/path/to/python"
