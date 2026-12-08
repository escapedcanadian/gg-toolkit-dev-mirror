#!/usr/bin/env python3
"""
The write-mix discriminator.

Five points at FIXED concurrency (48 per process x 6 = 288 operations in flight), varying only
the put/get split. Concurrency, key space, payload and topology are identical throughout, so the
only thing that moves is how much of the offered load is a write.

THE TWO HYPOTHESES, which predict opposite shapes:

  serial WAL writer  -- writes queue for one shared resource. Put latency is then a function of
                        the PUT rate, the put rate saturates, and total throughput collapses as
                        the write fraction rises because reads are crowded out.
  per-operation ack  -- each put pays its own FULL_SYNC round trip. Put latency is then roughly
                        FLAT across mixes, and the put rate keeps climbing with the write
                        fraction.

⚠️ Every query is scoped to job="power-two/t2x8". The lab Prometheus also serves pilot-a2.
⚠️ GridGain's exporter leaves histogram _sum NaN; the usable pair is *TimeTotal over *Time_count.
⚠️ No probes ran during this campaign. Thread dumps cost ~7% throughput and inflate the far tail
   ~30x, so a probed run cannot be used for latency.
"""
import json, subprocess, sys, urllib.parse, urllib.request

P = "http://129.40.56.113:9090"
J = 'job="power-two/t2x8"'
G = 'job="power-gen/gridgain-demo-data-generator"'
W = "10m"

# rung -> (start UTC epoch); each scored run is 900s, so evaluate at start+880 over a 10m window
import datetime as dt
def ep(s):
    return int(dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp())

RUNGS = [
    ("w10",  0.10, ep("2026-12-08T19:50:15Z")),
    ("w25",  0.25, ep("2026-12-08T20:08:54Z")),
    ("w50",  0.50, ep("2026-12-08T20:25:30Z")),
    ("w75",  0.75, ep("2026-12-08T20:42:10Z")),
    ("w100", 1.00, ep("2026-12-08T20:58:51Z")),
]

def q(expr, at):
    url = P + "/api/v1/query?" + urllib.parse.urlencode({"query": expr, "time": at})
    with urllib.request.urlopen(url, timeout=30) as r:
        d = json.load(r)
    res = d["data"]["result"]
    return float(res[0]["value"][1]) if res else float("nan")

rows = []
for name, frac, start in RUNGS:
    at = start + 880
    rows.append(dict(
        name=name, frac=frac,
        putps = q(f'sum(rate(data_generator_op_count_total{{{G},op="put"}}[{W}]))', at),
        getps = q(f'sum(rate(data_generator_op_count_total{{{G},op="get"}}[{W}]))', at),
        cput  = q(f'sum(rate(data_generator_op_latency_nanoseconds_sum{{{G},op="put"}}[{W}]))'
                  f'/sum(rate(data_generator_op_latency_nanoseconds_count{{{G},op="put"}}[{W}]))/1e6', at),
        cget  = q(f'sum(rate(data_generator_op_latency_nanoseconds_sum{{{G},op="get"}}[{W}]))'
                  f'/sum(rate(data_generator_op_latency_nanoseconds_count{{{G},op="get"}}[{W}]))/1e6', at),
        sput  = q(f'sum(rate(cache_customer_PutTimeTotal{{{J}}}[{W}]))'
                  f'/sum(rate(cache_customer_PutTime_count{{{J}}}[{W}]))/1e6', at),
        sget  = q(f'sum(rate(cache_customer_GetTimeTotal{{{J}}}[{W}]))'
                  f'/sum(rate(cache_customer_GetTime_count{{{J}}}[{W}]))/1e6', at),
        srvput= q(f'sum(rate(cache_customer_CachePuts{{{J}}}[{W}]))', at),
    ))

print(f"{'mix':>5} {'total/s':>10} {'put/s':>9} {'get/s':>9} "
      f"{'cl put':>8} {'cl get':>8} {'srv put':>8} {'srv get':>8} {'WAL/node':>9}")
print("-"*86)
for r in rows:
    tot = r["putps"] + r["getps"]
    wal = r["srvput"] / 2          # puts land twice (backups=1), spread over 2 nodes
    print(f"{r['name']:>5} {tot:10,.0f} {r['putps']:9,.0f} {r['getps']:9,.0f} "
          f"{r['cput']:8.3f} {r['cget']:8.3f} {r['sput']:8.3f} {r['sget']:8.4f} {wal:9,.0f}")

print()
print("DISCRIMINATOR 1 -- the read path, which shares every resource with the write path.")
print("  Reads use the same CPUs, stripes, sockets, JVM and collector. If the constraint were any")
print("  of those, read service time would rise with load too.")
print(f"  {'mix':>5} {'get/s':>9} {'server get ms':>14}")
for r in rows:
    if r["getps"] == r["getps"] and r["getps"] > 0:     # skip the all-write point
        print(f"  {r['name']:>5} {r['getps']:9,.0f} {r['sget']:14.4f}")

# DISCRIMINATOR 2 -- fit the single-server residence time W = S/(1 - lambda/mu).
# Linearised: 1/W = 1/S - lambda/(S*mu), so 1/W against the PUT rate should be a straight line
# if (and only if) writes queue for one shared resource.
lam = [r["putps"] for r in rows]
Wv  = [r["sput"]  for r in rows]
inv = [1.0 / w for w in Wv]
n   = len(lam)
mx, my = sum(lam) / n, sum(inv) / n
slope = sum((x - mx) * (y - my) for x, y in zip(lam, inv)) / sum((x - mx) ** 2 for x in lam)
icept = my - slope * mx
S, mu = 1.0 / icept, -1.0 / ((1.0 / icept) * slope)
ss_t = sum((y - my) ** 2 for y in inv)
ss_r = sum((y - (icept + slope * x)) ** 2 for x, y in zip(lam, inv))

print()
print("DISCRIMINATOR 2 -- is put time the residence time of a single saturating server?")
print(f"  intrinsic service time S  = {S:.3f} ms")
print(f"  saturation capacity   mu  = {mu:,.0f} puts/s per node")
print(f"  R^2 (1/W linear in rate)  = {1 - ss_r / ss_t:.4f}")
print(f"  {'mix':>5} {'put/s':>9} {'rho':>6} {'W pred':>8} {'W obs':>8} {'err':>7}")
for r, x, w in zip(rows, lam, Wv):
    pred = S / (1 - x / mu)
    print(f"  {r['name']:>5} {x:9,.0f} {x / mu:6.3f} {pred:8.3f} {w:8.3f} {(pred - w) / w * 100:6.1f}%")
print()
print("  ⚠️ The LINEARISED fit is excellent, but per-point error reaches ~22% at the top two")
print("  rungs. Treat mu as 'order 120k puts/s per node', not a calibrated constant: close to")
print("  saturation the single-server form is an approximation and the residual is structured.")
