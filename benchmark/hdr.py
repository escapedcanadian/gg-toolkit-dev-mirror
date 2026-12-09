#!/usr/bin/env python3
"""Per-operation percentiles for each benchmark point, from the generator's HdrHistograms on Kafka.

Why this exists: Prometheus carries only sum/count for operation latency. It also carries
`data_generator_op_latency_nanoseconds_bucket`, and that series is no longer broken -- the
generator sets explicit boundaries, log-spaced 10 us to 10 s -- but it is still the wrong
instrument here. Only SEVEN of those buckets span 0.1-10 ms, where this workload lives.

⚠️ Measured 2026-12-08 against these histograms over an all-write run, where both instruments
describe the IDENTICAL population: p50 -5.6%, p90 +37.7%, p99 +4.8%, p99.9 +37.5%. A 38% error at
p90 is not a tail-resolution quibble, so percentiles come from here and not from `histogram_quantile`.
(An earlier version of this comment said every observation landed in +Inf. That was true, it was
fixed, and the conclusion survives for a different reason -- re-check the claim, not just the verdict.)

⚠️ ONE HISTOGRAM PER OPERATION KIND since 2026-12-08 (`runLatencyHistograms`: put / get / put_get).
A blended p99 over puts and gets moves when the read/write MIX changes even though neither operation
got slower, because on GridGain 8 the put rate saturates near ~117k/s per node while the get rate
does not. That makes a blended number a property of the benchmark rather than of the cluster, and it
does not decompose afterwards. Percentiles compose neither across a fleet nor across kinds, so the
merged figure below is computed by merging HISTOGRAMS, never by averaging percentiles.

⚠️ Units are MICROSECONDS. Recorded values run 52 .. 346,623 against a `runAvgLatencyMs` of
0.136, so the scale is microseconds and not the nanoseconds the Prometheus metric name implies.
Dividing by 1e6 silently yields p50 = 0.000 and looks plausible, which is how that was nearly
missed.

The histogram is CUMULATIVE from run start, so the last message of a run includes JIT warm-up and
the first-operation outlier (a 347 ms max was observed that way). Subtracting the histogram at the
window's start from the one at its end gives the interval alone -- matching the window
bench.sh measures throughput over, which is what makes the two comparable.

Usage: hdr.py <metrics-stream.jsonl> [window_start_s] [window_end_s]
       defaults 120 300, i.e. bench.sh's 3-minute window ending at its 300s warm-up mark.
"""
import json
import sys
from collections import defaultdict

from hdrh.histogram import HdrHistogram

US_PER_MS = 1000.0


def interval(end, start):
    """end minus start, bucket by bucket.

    The Python hdrh port has `add` but no `subtract`, so this walks the later histogram's recorded
    buckets and removes the counts the earlier one already held. Counts are per equivalent-value
    bucket, so this is exact at the histogram's own resolution rather than an approximation.
    """
    out = HdrHistogram(end.lowest_trackable_value,
                       end.highest_trackable_value,
                       end.significant_figures)
    for item in end.get_recorded_iterator():
        v = item.value_iterated_to
        delta = item.count_at_value_iterated_to - start.get_count_at_value(v)
        if delta > 0:
            out.record_value(v, delta)
    return out


def pct_line(h, label, indent="  "):
    n = h.get_total_count()
    if n == 0:
        print(f"{indent}{label:<26} (no samples in window)")
        return
    v = lambda p: h.get_value_at_percentile(p) / US_PER_MS
    print(f"{indent}{label:<26} n={n:>11,}  mean={h.get_mean_value()/US_PER_MS:6.3f}  "
          f"p50={v(50):6.3f}  p90={v(90):6.3f}  p99={v(99):6.3f}  "
          f"p99.9={v(99.9):7.3f}  p99.99={v(99.99):7.3f}  max={h.get_max_value()/US_PER_MS:8.3f}")


def main():
    path = sys.argv[1]
    w0 = float(sys.argv[2]) if len(sys.argv) > 2 else 120.0
    w1 = float(sys.argv[3]) if len(sys.argv) > 3 else 300.0

    by_run = defaultdict(list)
    for line in open(path):
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            m = json.loads(line)
        except json.JSONDecodeError:
            continue                      # a truncated tail line while the collector is still writing
        by_run[m["runId"]].append(m)

    # runId is the timestamp the run started, so grouping by its prefix groups a benchmark point's
    # processes together (…-i0, …-i1 share a run group).
    groups = defaultdict(list)
    for rid in by_run:
        groups[rid.rsplit("-i", 1)[0]].append(rid)

    for group in sorted(groups):
        print(f"\n=== run group {group} ===")
        # kind -> merged histogram across every instance in this group.
        by_kind = {}
        for rid in sorted(groups[group]):
            ms = sorted(by_run[rid], key=lambda m: m["updatedAtMs"])
            t0 = ms[0]["updatedAtMs"]
            start = min(ms, key=lambda m: abs((m["updatedAtMs"] - t0) / 1000.0 - w0))
            end = min(ms, key=lambda m: abs((m["updatedAtMs"] - t0) / 1000.0 - w1))
            span = (end["updatedAtMs"] - start["updatedAtMs"]) / 1000.0
            if span <= 0:
                print(f"  {rid}: run too short for the {w0:.0f}-{w1:.0f}s window "
                      f"({(ms[-1]['updatedAtMs']-t0)/1000.0:.0f}s of data)")
                continue
            # ⚠️ Keyed access, not .get(...) with a default. A missing kind means a generator older
            # than the per-op split, and quietly reporting the kinds that happen to be present
            # would produce a report that silently describes fewer operations than it claims to.
            end_h, start_h = end["runLatencyHistograms"], start["runLatencyHistograms"]
            if set(end_h) != set(start_h):
                print(f"  {rid}: operation kinds changed mid-window "
                      f"({sorted(start_h)} -> {sorted(end_h)}); refusing to subtract")
                continue
            for kind in sorted(end_h):
                h = interval(HdrHistogram.decode(end_h[kind]),
                             HdrHistogram.decode(start_h[kind]))
                if kind in by_kind:
                    by_kind[kind].add(h)
                else:
                    by_kind[kind] = h
            per_instance = " ".join(
                f"{k}={HdrHistogram.decode(end_h[k]).get_total_count() - HdrHistogram.decode(start_h[k]).get_total_count():,}"
                for k in sorted(end_h))
            print(f"  {rid}  [{span:.0f}s]  {per_instance}")

        # Per kind first, because that is the number this harness exists to report. The merged
        # line stays, computed by merging the histograms, since the run's overall latency cannot
        # be recovered from per-kind percentiles once the histograms are gone.
        for kind in sorted(by_kind):
            pct_line(by_kind[kind], f"{kind.upper()}", indent="  -> ")
        if len(by_kind) > 1:
            merged = None
            for h in by_kind.values():
                if merged is None:
                    merged = HdrHistogram(h.lowest_trackable_value,
                                          h.highest_trackable_value,
                                          h.significant_figures)
                merged.add(h)
            if merged is not None:
                pct_line(merged, "MERGED (all kinds)", indent="  -> ")


main()
