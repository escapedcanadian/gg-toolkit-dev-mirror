#!/bin/bash
# Samples the data-region metrics that decide whether degradation is page thrashing.
# Written because the evidence was destroyed by a teardown last time: the question is what these
# look like at the DEGRADED end, not the fresh one.
set -u
P="http://129.40.56.113:9090/api/v1/query"
echo "epoch,allocated_bytes,physical_bytes,fill_factor,replace_rate,dirty_pages"
while true; do
  v() { curl -s -m 10 --data-urlencode "query=$1" "$P" 2>/dev/null | python3 -c "
import json,sys
try:
  r=json.load(sys.stdin)['data']['result']; print(r[0]['value'][1] if r else '')
except Exception: print('')"; }
  printf '%s,%s,%s,%s,%s,%s\n' "$(date +%s)" \
    "$(v 'max(io_dataregion_default_TotalAllocatedSize)')" \
    "$(v 'max(io_dataregion_default_PhysicalMemorySize)')" \
    "$(v 'max(io_dataregion_default_PagesFillFactor)')" \
    "$(v 'max(io_dataregion_default_PagesReplaceRate)')" \
    "$(v 'max(io_dataregion_default_DirtyPages)')"
  sleep 30
done
