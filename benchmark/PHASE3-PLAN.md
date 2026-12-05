# Phase 3 — topology on the settled JVM

**Status:** scoped 2026-12-05, not yet built.

## Why it exists

Every topology result in the report was measured with this, straight from the `pilot-*` cluster
templates in `demo-config-lpar-pilot.yaml`:

```
host_jvm_opts: "-Xms2g -Xmx2g -XX:MaxDirectMemorySize=1g -Xgcthreads1 -DIGNITE_WAL_MMAP=false"
```

That is **all three** settled-JVM findings absent at once — one collector thread, a 2 GiB heap
instead of 8, and the memory-mapped WAL disabled. The JVM campaign then moved p99.9 from ~23 ms to
~1.2 ms, a factor of twenty.

**So the split is sharp, and it is what makes this campaign small:**

- **Throughput claims probably survive.** The settled JVM is worth only +1.9% throughput over
  OpenJ9 gencon (78,703 vs 77,267). A 2% shift does not overturn "2 cores per node is worth 1.54x"
  or "spread beats packed by 16%". Re-measuring them is low value.
- **Every tail claim is void.** Any p99.9 comparison made at 23 ms was reading the GC floor, not
  the topology. The headline casualty is *"at constant CPU, fewer fatter JVMs give better p99, more
  thinner ones better p99.9"* — which is plausibly a `-Xgcthreads1` artefact outright. One fat heap
  collected by ONE thread gives long pauses and a bad p99.9; thin heaps give short ones. With
  `ParallelGCThreads=8` per node that mechanism is gone, and the finding may simply invert.

**Phase 3 is therefore a tail campaign, not a throughput campaign.**

## The constraint that shapes it

The shipping base puts the WAL on vPMEM with DAX. `/mnt/pmem` is **1,875 MiB usable per machine**
and the default WAL is 10 x 64 MiB = 641 MiB per node, so:

| nodes per machine | WAL on pmem | fits 1,875 MiB? |
|---|---|---|
| 1 | 641 MiB | yes |
| 2 | 1,282 MiB | yes |
| 4 | 2,564 MiB | **no** |

⚠️ Decided 2026-12-05: **keep the shipping base, cap at 2 nodes per machine.** The alternative —
deploying `walSegments=4` so packed arms fit — is reachable here (Phase 2b showed the segment knob
is redeploy-only, and this campaign redeploys), but it introduces an unmeasured variable that would
need its own control. Not worth it.

**The cost of that decision, stated plainly:** two machines at 2 nodes each caps the campaign at
4 nodes, so the "more thinner JVMs" end of the p99.9 claim cannot be reached. Phase 3 tests the
claim's *direction* across a 2x change in JVM count, not its full range.

## Arms — a 2x2 factorial, not a ladder

Two machines, 8 physical cores each. Total CPU and JVM count vary independently:

| arm | nodes | cores/node | nodes/machine | total cores | pmem/machine |
|---|---|---|---|---|---|
| `T2x4` | 2 | 4 | 1 | 8 | 641 MiB |
| `T4x2` | 4 | 2 | 2 | 8 | 1,282 MiB |
| `T2x8` | 2 | 8 | 1 | 16 | 641 MiB |
| `T4x4` | 4 | 4 | 2 | 16 | 1,282 MiB |
| `T4x2B` | 4 | 2 | 2 | 8 | 1,282 MiB |

`T4x2B` repeats `T4x2` last and closes the bracket; the gap between them is the noise floor and
every number above is quoted against it. `T4x2` is the current shipping arrangement, so the
bracket also re-measures the configuration the report recommends.

**What each contrast answers:**

- `T2x4` vs `T4x2`, and `T2x8` vs `T4x4` — JVM count at constant CPU, measured twice. This is the
  claim the campaign exists for. Two budgets rather than one, so a result that only appears at one
  scale is visible as such.
- `T2x4` vs `T2x8`, and `T4x2` vs `T4x4` — core scaling at constant JVM count, which re-tests
  "3x the cores gives 1.1x" under a collector that can actually use them.

## Confounds that must be held, or the campaign measures nothing

⚠️ **Total heap must be constant, not per-node heap.** Comparing 2 nodes to 4 at "constant CPU"
while leaving `-Xmx8g` on each means the 4-node arm has twice the heap. Scale it: **2-node arms get
`-Xms16g -Xmx16g`, 4-node arms `-Xms8g -Xmx8g`.** 61 GiB per machine holds either.

⚠️ **Total data region must be constant too.** `maxSize` is 6442450944 (6 GiB) per node. At 2 nodes
that is 12 GiB of region against 24 GiB at 4 nodes — for the same dataset, so the 2-node arms would
page-replace and lose for a reason that has nothing to do with JVM count. **2-node arms need a
12 GiB region.** See `power-lab-was-disk-bound-on-8gi-region` for what this looks like when missed:
a fake concurrency curve.

⚠️ **`striped` must track PHYSICAL cores per node, not logical.** The config's own rule, and
8 beats 16 beats 64 by 8x. So `striped` = 4 / 2 / 8 / 4 across the arms above. `host_cpus_per_node`
is LOGICAL CPUs — divide by 8 at SMT=8.

⚠️ **Ops in flight must scale with total cores, or the two CPU budgets are not comparable.** The
knee is 3 operations in flight per physical core, so the 8-core arms and the 16-core arms sit at
different absolute loads. Run the ladder, not a single point, and compare at matched ops/core.

⚠️ **Licence expires 2026-12-31.** The unlimited licence installed 2026-11-11 is what lets the
core ladder pass 8 physical cores. The capped 64-CPU licence shuts nodes down after a 120-minute
grace period, with the record still reading ACTIVE.

## Harness — mostly assembled already

Nothing new is needed. Phase 3 merges two working scripts:

- `run-unattended.sh` already does deploy-infrastructure, deploy-cluster, deploy-generator, ladder,
  teardown, per arm, with a `require_clean` guard against a BindException deploy.
- `gcvm25.sh` already turns a deployed cluster into the settled one: `jdk_use`, `jvm_set`,
  `mmap_set`, `wal_move`/`wal_set`, `gclog_set`, plus `verify_cmdline` and `verify_effect`.

⚠️ The gap is that a freshly deployed cluster comes up on the config's `-Xgcthreads1` opts, because
the toolkit deploys Semeru and the settled JVM is the system HotSpot. So the settled base must be
applied AFTER each deploy and VERIFIED before any run is scored — `verify_cmdline` exists for
exactly this and must not be skipped. A Phase 3 arm that silently measured OpenJ9 would look like a
topology result.

Per-arm sequence:

1. `require_clean` on both machines
2. deploy infrastructure, cluster, generator (arm's own cluster template)
3. apply settled JVM + base; `verify_cmdline`
4. warm-up, discarded
5. `verify_effect` — collector actually in use
6. ladder
7. harvest GC logs, teardown
