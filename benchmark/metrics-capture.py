#!/usr/bin/env python3
"""Capture the generator's Kafka metrics topic to a jsonl file, for `hdr.py` to read.

Why this exists: `hdr.py` has always been able to produce real percentiles, and nothing ever fed
it. It takes a `metrics-stream.jsonl`; no script in `benchmark/` produced one, so every campaign
reported throughput with a mean latency and no tail. The 2026-11-02 LPAR campaign went all the way
to a written report before that was noticed, and the report had to carry "percentiles are not
recoverable for these runs" as a stated limitation.

It is a plain consumer: subscribe, append every message as one JSON line, stop on a deadline or a
signal. The topic is small — one message per generator process every few seconds — so there is no
batching or back-pressure to worry about.

⚠️ Run it for the WHOLE point, starting before the generator does. `hdr.py` subtracts the
histogram at the window's start from the one at its end, so it needs messages from before the
window opens; a capture that starts late silently measures a shorter interval than the throughput
it will be compared against.

Usage:
    metrics-capture.py <out.jsonl> <seconds> [bootstrap] [topic]

Defaults: bootstrap 129.40.56.113:9092 (the lab's broker, as `uiKafkaBootstrap` names it),
topic datagen-metrics.
"""
import json
import signal
import sys
import time

from kafka import KafkaConsumer

DEFAULT_BOOTSTRAP = "129.40.56.113:9092"
DEFAULT_TOPIC = "datagen-metrics"

# The fields hdr.py needs. A message lacking them is not a run-metrics message, and writing it
# would make hdr.py raise a KeyError on a line that was never meant for it.
#
# ⚠️ `runLatencyHistograms` is PLURAL -- a map of operation kind to encoded histogram. It was
# singular until 2026-12-08, when the generator started keeping one histogram per operation kind.
# This file is the FOURTH consumer of that wire field (generator, UI, plugin dashboard, here), and
# it was the one missed: every message then failed this membership test, was counted as "not a
# metrics message", and the capture wrote an empty file. Nothing failed loudly -- bench.sh printed
# a tidy "(no percentiles: ...)" and the campaign carried on measuring throughput with no tail,
# which is the exact failure metrics-capture.py was written to end. If you rename a field on this
# feed, grep every repo in the workspace for it, not just the Kotlin.
REQUIRED = ("runId", "updatedAtMs", "runLatencyHistograms")

stop = False


def _handle(_sig, _frame):
    global stop
    stop = True


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    out_path = sys.argv[1]
    seconds = float(sys.argv[2])
    bootstrap = sys.argv[3] if len(sys.argv) > 3 else DEFAULT_BOOTSTRAP
    topic = sys.argv[4] if len(sys.argv) > 4 else DEFAULT_TOPIC

    signal.signal(signal.SIGINT, _handle)
    signal.signal(signal.SIGTERM, _handle)

    consumer = KafkaConsumer(
        topic,
        bootstrap_servers=bootstrap,
        # Only what this run produces. `earliest` would pull a previous campaign's messages into
        # the same file and hdr.py groups by runId, so they would appear as extra run groups.
        auto_offset_reset="latest",
        enable_auto_commit=False,
        consumer_timeout_ms=2000,
        group_id=None,
    )

    deadline = time.time() + seconds
    written = skipped = 0
    with open(out_path, "w") as f:
        while not stop and time.time() < deadline:
            for msg in consumer:
                if stop or time.time() >= deadline:
                    break
                try:
                    m = json.loads(msg.value)
                except (ValueError, TypeError):
                    skipped += 1
                    continue
                if not all(k in m for k in REQUIRED):
                    skipped += 1
                    continue
                f.write(json.dumps(m) + "\n")
                f.flush()          # so a killed capture still yields a readable file
                written += 1

    consumer.close()
    runs = len({json.loads(l)["runId"] for l in open(out_path) if l.strip()}) if written else 0
    print(f"captured {written} message(s) across {runs} run(s) -> {out_path}"
          + (f"  ({skipped} non-metrics message(s) skipped)" if skipped else ""))
    # A capture with nothing in it is a failed measurement, not a successful empty one.
    sys.exit(0 if written else 1)


main()
