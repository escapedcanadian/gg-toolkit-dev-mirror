#!/bin/bash
# Per-operation time budget at two rungs. c1 (6 in flight) is effectively queue-free, so the
# difference between the rungs separates INTRINSIC service time from QUEUEING.
#
# ⚠️ Every query scoped to job="power-two/t2x8": the lab Prometheus also serves pilot-a2.
# ⚠️ Histogram _sum is NaN in GridGain's exporter; the usable pair is the *TimeTotal counter
#    over the *Time_count counter.
set -u
P=http://129.40.56.113:9090
J='job="power-two/t2x8"'
G='job="power-gen/gridgain-demo-data-generator"'
W=8m

pq(){ curl -s -m 30 --get "$P/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$2" \
 | python3 -c "
import json,sys
d=json.load(sys.stdin); r=d['data']['result']
print(f\"{float(r[0]['value'][1]):.4f}\" if r else 'nan')"; }

row(){ # label  time
  local lab=$1 T=$2
  local cput cget sput sget rput rget
  cput=$(pq "sum(rate(data_generator_op_latency_nanoseconds_sum{$G,op=\"put\"}[$W]))/sum(rate(data_generator_op_latency_nanoseconds_count{$G,op=\"put\"}[$W]))/1e6" "$T")
  cget=$(pq "sum(rate(data_generator_op_latency_nanoseconds_sum{$G,op=\"get\"}[$W]))/sum(rate(data_generator_op_latency_nanoseconds_count{$G,op=\"get\"}[$W]))/1e6" "$T")
  sput=$(pq "sum(rate(cache_customer_PutTimeTotal{$J}[$W]))/sum(rate(cache_customer_PutTime_count{$J}[$W]))/1e6" "$T")
  sget=$(pq "sum(rate(cache_customer_GetTimeTotal{$J}[$W]))/sum(rate(cache_customer_GetTime_count{$J}[$W]))/1e6" "$T")
  rput=$(pq "sum(rate(data_generator_op_count_total{$G,op=\"put\"}[$W]))" "$T")
  rget=$(pq "sum(rate(data_generator_op_count_total{$G,op=\"get\"}[$W]))" "$T")
  python3 - "$lab" "$cput" "$cget" "$sput" "$sget" "$rput" "$rget" <<'PY'
import sys
lab,cput,cget,sput,sget,rput,rget = sys.argv[1:8]
f=lambda x: float(x) if x!='nan' else float('nan')
cput,cget,sput,sget,rput,rget = map(f,(cput,cget,sput,sget,rput,rget))
print(f"\n==== {lab} ====")
print(f"  rate: {rput:,.0f} put/s + {rget:,.0f} get/s = {rput+rget:,.0f} ops/s")
print(f"  {'':24}{'PUT':>10} {'GET':>10}")
print(f"  {'client-observed (ms)':24}{cput:10.3f} {cget:10.3f}")
print(f"  {'server cache op (ms)':24}{sput:10.3f} {sget:10.3f}")
print(f"  {'outside the cache op':24}{cput-sput:10.3f} {cget-sget:10.3f}")
print(f"  server share of latency  {sput/cput*100:9.1f}% {sget/cget*100:9.1f}%")
PY
}

# c1  ran 17:39-17:54Z ; c48 ran 17:55-18:10Z  (run ids 20261208T...)
row "c1   -- 6 operations in flight"   "$(date -u -j -f '%Y-%m-%d %H:%M:%S' '2026-12-08 17:53:00' +%s)"
row "c48  -- 288 operations in flight" "$(date -u -j -f '%Y-%m-%d %H:%M:%S' '2026-12-08 18:09:00' +%s)"
