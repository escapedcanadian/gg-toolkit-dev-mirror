#!/usr/bin/env python3
"""Set the demo config to one rung of the arm-A LPAR ladder.

A rung is "N one-core LPARs, one GridGain node on each". Three things must agree or the assembler
refuses the cluster: the number of ENABLED hosts in `power-small`, the `nodes` on the `small-gg8`
template, and which cluster and generator are enabled.

    nodes == enabled-host-count x host_nodes_per_host

Getting that wrong is not a silent miscount — the assembler names it — but the three edits live in
three different sections of a 1,000-line file, and doing them by hand three times is how a rung
ends up measuring a topology nobody intended.

⚠️ Edits the config IN PLACE. It is gitignored and may hold secrets, so there is no backup here;
take one yourself if you care about the current state.

⚠️ **Rung 1 is not the same workload as the others.** The cache is configured `backups: 1`, and a
one-node cluster has nowhere to put the backup — so every write completes against the primary
alone, with no replica write and no round trip waiting on it. Rung 1 therefore does strictly less
work per write than rungs 2-4, and a per-LPAR comparison against it is not like-for-like. It is
still worth measuring: the three measured rungs fit T ~= 5,766 + 13,460 x N, which predicts about
19,200 ops/s at N=1, and whether the real figure lands on that line or well above it is exactly
what separates "a fixed coordination cost" from "replication is the cost".

Usage:  set-lpar-rung.py <config.yaml> <1|2|3|4>
"""
import io
import re
import sys

# vm05-vm08 are the four one-core LPARs of `power-small`, in the order a rung fills them.
RUNG_HOSTS = ["vm05", "vm06", "vm07", "vm08"]

# Exactly one cluster and one generator are enabled for this ladder; everything else is another arm.
ARM_A_CLUSTER = "pilot-a2"
OTHER_CLUSTERS = ["pilot-b4", "pilot-a2x2", "pilot-c4"]
ARM_A_GENERATOR = "pilot-load"
OTHER_GENERATORS = ["pilot-load-b", "pilot-load-big"]


def set_flag(text, name, disabled):
    """Set `disabled:` on the top-level entry `name`, wherever in the file it is."""
    pat = re.compile(r'(^  ' + re.escape(name) + r':\n)(.*?)(?=^  [a-zA-Z0-9_-]+:$|\Z)', re.S | re.M)
    m = pat.search(text)
    if not m:
        raise SystemExit(f"no entry named '{name}' in the config")
    body = m.group(2)
    want = "true" if disabled else "false"
    if re.search(r'^(\s+)disabled:\s*\S+', body, re.M):
        body = re.sub(r'^(\s+)disabled:\s*\S+', lambda s: f"{s.group(1)}disabled: {want}", body, count=1, flags=re.M)
    else:
        indent = re.match(r'^(\s+)', body).group(1)
        body = f"{indent}disabled: {want}\n" + body
    return text[:m.start(2)] + body + text[m.end(2):]


def set_nodes(text, template, nodes):
    pat = re.compile(r'(^  ' + re.escape(template) + r':\n)(.*?)(?=^  [a-zA-Z0-9_-]+:$|\Z)', re.S | re.M)
    m = pat.search(text)
    if not m:
        raise SystemExit(f"no cluster template named '{template}'")
    body = m.group(2)
    if not re.search(r'^(\s+)nodes:\s*\d+', body, re.M):
        raise SystemExit(f"template '{template}' declares no `nodes`")
    body = re.sub(r'^(\s+)nodes:\s*\d+', lambda s: f"{s.group(1)}nodes: {nodes}", body, count=1, flags=re.M)
    return text[:m.start(2)] + body + text[m.end(2):]


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    path, rung = sys.argv[1], int(sys.argv[2])
    if rung not in (1, 2, 3, 4):
        sys.exit("rung must be 1, 2, 3 or 4 — power-small has four one-core LPARs")

    s = io.open(path, encoding="utf-8").read()

    for i, host in enumerate(RUNG_HOSTS):
        s = set_flag(s, host, disabled=(i >= rung))
    s = set_nodes(s, "small-gg8", rung)

    s = set_flag(s, ARM_A_CLUSTER, disabled=False)
    for c in OTHER_CLUSTERS:
        s = set_flag(s, c, disabled=True)
    s = set_flag(s, ARM_A_GENERATOR, disabled=False)
    for g in OTHER_GENERATORS:
        s = set_flag(s, g, disabled=True)

    io.open(path, "w", encoding="utf-8").write(s)
    on = ", ".join(RUNG_HOSTS[:rung])
    print(f"rung {rung}: hosts {on} enabled, small-gg8 nodes={rung}, "
          f"cluster {ARM_A_CLUSTER}, generator {ARM_A_GENERATOR}")


main()
