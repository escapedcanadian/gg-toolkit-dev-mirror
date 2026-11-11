#!/bin/bash
# Runs the two remaining arms back to back, unattended.
#   1. pilot-a2x2 — 4 nodes on TWO machines (2 each). Discriminates "boundary" from "contention".
#   2. pilot-c4   — 4 nodes on ONE machine with TWO cores each. Stage 3, cores per JVM.
# Each arm: deploy, warm-up discard, ladder, repeat-first-point, teardown.
set -u
P=/Users/davidbrown/Code/DemoGradleProject/gridgain-demo-toolkit-dev
C=src/main/resources/demo-config-lpar-pilot.yaml
O=build/gridgain/out-lpar
S=/private/tmp/claude-502/-Users-davidbrown-Code-DemoGradleProject-gridgain-demo-toolkit-dev/de41320e-f631-4c83-86e3-74398f879552/scratchpad

say(){ echo; echo "######## $* ########"; date -u +'%Y-%m-%dT%H:%M:%SZ'; }

require_clean() {   # $@ = hosts that must have no GridGain node running
  for h in "$@"; do
    n=$(ssh -i ~/.ssh/gridgain-demo -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
          root@"$h" 'ps -eo comm | awk "\$1==\"java\"" | wc -l' 2>/dev/null | tr -d ' ')
    if [ "${n:-x}" != "0" ]; then
      echo "ABORT: $h still has $n java process(es); a deploy here would fail on BindException." >&2
      exit 1
    fi
  done
  echo "  verified clean: $*"
}


cd "$P" || exit 1

require_clean 129.40.56.124 129.40.56.120

say "ARM A2x2 — deploy infrastructure, cluster, generator"
./gradlew deployInfrastructure -PinfraName=power-two -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | grep -E "✅ Infrastructure|❌" | tail -2
./gradlew deployInfrastructure -PinfraName=power-gen  -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | grep -E "✅ Infrastructure|❌" | tail -1
# the node_exporter fix is NOT in the template; reapply to any machine that needs it
for h in 129.40.56.124 129.40.56.120; do
  ssh -i ~/.ssh/gridgain-demo -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@$h \
    'U=$(systemctl list-units --no-legend "gg-node-exporter-*" | awk "{print \$1}" | head -1 | sed "s/\.service//")
     [ -n "$U" ] && { mkdir -p /etc/systemd/system/$U.service.d
     printf "[Service]\nExecStart=\nExecStart=/opt/gridgain-demo/metrics/current/node_exporter --web.listen-address=0.0.0.0:9100 --no-collector.fibrechannel\n" > /etc/systemd/system/$U.service.d/zz-no-fibrechannel.conf
     systemctl daemon-reload; systemctl reset-failed $U; systemctl restart $U; }' 2>/dev/null
done
./gradlew deployCluster -PclusterName=pilot-a2x2 -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | grep -E "✅ Cluster|❌" | tail -2
./gradlew deployDataGenerator -PgeneratorName=pilot-load-big -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | grep -E "✅ Data generator|❌" | tail -1

say "ARM A2x2 — ladder"
cd benchmark
sed -e 's|^LAB_SERVERS=.*|LAB_SERVERS="129.40.56.124 129.40.56.120"|' \
    -e 's|^LAB_CLIENTS=.*|LAB_CLIENTS="129.40.56.115"|' \
    -e 's|^LAB_ALL_HOSTS=.*|LAB_ALL_HOSTS="129.40.56.124 129.40.56.120 129.40.56.115 129.40.56.113"|' \
    -e 's|^LAB_CLUSTER=.*|LAB_CLUSTER="pilot-a2x2"|' \
    -e 's|^LAB_ELEMENTS=.*|LAB_ELEMENTS="pilot-load-big"|' \
    -e 's|^LAB_CONTROL=.*|LAB_CONTROL="/opt/gridgain-demo/pilot-a2x2/dist/current/bin/control.sh"|' \
    lab.env.lpar-pilot > lab.env.lpar-a2x2
bash sweep-lpar.sh lab.env.lpar-a2x2 "A2x2" 2 4 8 16
cd "$P"

say "ARM A2x2 — teardown"
./gradlew teardownDataGenerator -PdataGeneratorName=pilot-load-big -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | tail -1
./gradlew teardownCluster -PclusterName=pilot-a2x2 -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | tail -1

require_clean 129.40.56.124 129.40.56.120

say "ARM C — switch vm02 out of the server role, enable pilot-c4"
python3 - <<'EOF'
import re
p="src/main/resources/demo-config-lpar-pilot.yaml"; s=open(p).read()
s=re.sub(r'(  vm02:\n)(\s+)disabled: false', r'\1\2disabled: true', s, count=1)   # vm01 alone
s=re.sub(r'(  pilot-a2x2:\n)(\s+)disabled: false', r'\1\2disabled: true', s, count=1)
s=re.sub(r'(  pilot-c4:\n)(\s+)disabled: true',  r'\1\2disabled: false', s, count=1)
s=s.replace('    target_cluster: pilot-a2x2','    target_cluster: pilot-c4',1)
open(p,'w').write(s)
EOF
./gradlew validateDemoConfiguration -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | grep -E "✅ All|🙈" | tail -2
./gradlew deployInfrastructure -PinfraName=power-two -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | grep -E "✅ Infrastructure|❌" | tail -1
./gradlew deployCluster -PclusterName=pilot-c4 -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | grep -E "✅ Cluster|⚠️|❌" | tail -3
./gradlew deployDataGenerator -PgeneratorName=pilot-load-big -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | grep -E "✅ Data generator|❌" | tail -1

say "ARM C — licence check (4 x 16 logical = 64, exactly the cap)"
ssh -i ~/.ssh/gridgain-demo -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@129.40.56.124 \
  'journalctl -u gridgain-pilot-c4-0 --since -10min --no-pager 2>/dev/null | grep -icE "licen.*(exceed|violat)" | sed "s/^/  licence violation lines: /"' 2>/dev/null

say "ARM C — ladder"
cd benchmark
sed -e 's|^LAB_SERVERS=.*|LAB_SERVERS="129.40.56.124"|' \
    -e 's|^LAB_CLIENTS=.*|LAB_CLIENTS="129.40.56.115"|' \
    -e 's|^LAB_ALL_HOSTS=.*|LAB_ALL_HOSTS="129.40.56.124 129.40.56.115 129.40.56.113"|' \
    -e 's|^LAB_CLUSTER=.*|LAB_CLUSTER="pilot-c4"|' \
    -e 's|^LAB_ELEMENTS=.*|LAB_ELEMENTS="pilot-load-big"|' \
    -e 's|^LAB_CONTROL=.*|LAB_CONTROL="/opt/gridgain-demo/pilot-c4/dist/current/bin/control.sh"|' \
    lab.env.lpar-pilot > lab.env.lpar-c4
bash sweep-lpar.sh lab.env.lpar-c4 "C4" 2 4 8 16
cd "$P"

say "ALL DONE — tearing down, leaving the lab quiet"
./gradlew teardownDataGenerator -PdataGeneratorName=pilot-load-big -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | tail -1
./gradlew teardownCluster -PclusterName=pilot-c4 -PdemoConfigFile=$C -PdemoOutputDirectory=$O 2>&1 | tail -1
