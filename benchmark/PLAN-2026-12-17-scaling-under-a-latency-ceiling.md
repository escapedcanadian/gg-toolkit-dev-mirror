# How much throughput does a cluster gain per machine added, at a latency ceiling the reader chooses?

Every scaling figure this project has published answers a narrower question than the one people ask.
The ladders ran all arms at the same fixed rungs and reported throughput at matched offered load, or
at whatever rung happened to be each arm's best. Nobody ever swept one cluster size to its own
maximum and then did the same for the next size up.

That matters more than it sounds, because **the scaling factor is a function of the latency bound you
hold.** Read off the December node ladder at the highest rung that stays under a write-tail ceiling:

| PUT p99.9 ceiling | 4 cores | 16 cores | apparent gain |
|---|---|---|---|
| 1.5 ms | 44k | 91k | 2.08x |
| 5 ms | 92k | 137k | 1.48x |
| none (peak) | 116k | 159k | 1.36x |

The published 1.36x is the worst case — the number you get when latency does not matter at all. Those
rungs are 2x apart, so none of those magnitudes can be quoted; the bracket on the 3 ms row runs from
0.99x to 1.99x. **The direction is trustworthy and the numbers are not.** This campaign exists to
replace them.

**Deliverable:** one latency-versus-throughput curve per cluster size, read and write measured
separately, so a reader picks their own p99.9 or p99.99 ceiling and reads four maxima off four
curves.

---

## The lab

Run `scratchpad/labcheck.sh verify` before anything else. IBM reconfigures this frame without notice
and odd behaviour is an infrastructure change until proven otherwise.

| role | hosts | why |
|---|---|---|
| servers | vm05-08 (.116-.119) | **1 physical core each**, 14 GiB, local NVMe |
| clients | vm01-03 (.124/.120/.115) | 8 cores each — 24 client cores against at most 4 server cores |
| monitor | vm04 (.113) | Prometheus + Kafka, x86 |

**This is the first rig on which node scaling is clean.** Each server node is a whole independent
machine with its own core, memory and NIC, so sublinearity cannot be blamed on shared cores or on
stripe oversubscription — the confound that sat under every earlier node result, including the
December ladder that packed eight nodes onto one machine.

⚠️ vm05-08 have **no second device** and **no vPMEM**. WAL and page store share one NVMe. That is
worth roughly -10% peak and much of the far tail against a split layout, and it is held identical
across every size here, so it costs absolute level and not the scaling answer. Do not compare any
number from this campaign against a vm01-03 figure measured with a split WAL.

---

## The design

### Sizes

| arm | nodes | server cores | copies | role |
|---|---|---|---|---|
| S1 | 1 | 1 | 1 (`backups: 0`) | **reference only** |
| S2 | 2 | 2 | 2 | ladder starts here |
| S3 | 3 | 3 | 2 | |
| S4 | 4 | 4 | 2 | |

**The replicated ladder starts at two nodes, and that is not a choice.** One node has nowhere to put
the second copy, so a single node cannot hold two copies of every partition. S1 therefore runs
unreplicated and is a labelled reference for what replication costs — never a per-node rate, and
never the first point of a scaling line. This repeats an error the report already carries a warning
about: a single node once measured 91% of what four LPARs achieved, purely because it was doing
strictly less work per operation.

### One core per node throughout

Node count and core count move together, so this measures *cluster* scaling, not core scaling. It
cannot separate "more JVMs" from "more cores" — the December equal-cores control already did that
separately and found four fat nodes beating sixteen thin ones by 27%. Keep the two questions apart.

### Rungs priced per core, with the process count equal to the core count

Set generator processes **P = total server cores**. Then in-flight = concurrency x P, and
**concurrency is exactly operations in flight per physical core**. Every size is swept over the same
intensity range, which is what makes the curves comparable.

| rung | c = ops per core | S2 in flight | S3 | S4 |
|---|---|---|---|---|
| 1 | 1 | 2 | 3 | 4 |
| 2 | 2 | 4 | 6 | 8 |
| 3 | 3 | 6 | 9 | 12 |
| 4 | 4 | 8 | 12 | 16 |
| 5 | 6 | 12 | 18 | 24 |
| 6 | 9 | 18 | 27 | 36 |
| 7 | 12 | 24 | 36 | 48 |
| 8 | 18 | 36 | 54 | 72 |
| 9 | 24 | 48 | 72 | 96 |

Nine rungs at about 1.4x spacing, against the 2x of the December ladders — that is the whole point,
since 2x spacing is what made the SLO brackets useless. The knee sits at 3 ops per core, so rungs 1-3
are below it, rung 3 is on it, and rungs 6-9 are well past the turnover. **Every ladder must run
until throughput turns over.** Two of the four December arms never did, which is why their published
peaks are lower bounds compared against other arms' measured peaks.

### Workloads

Read-only (`w0`) and write-only (`w100`), as separate ladders. A 50/50 run finds a point where both
are constrained and answers neither question. Reads never touch the second copy; writes always pay
for it, so the two scale for different reasons and must be read apart.

**Prep — eleven rung files are missing.** `ops-bounded/` holds c1, c2, c4, c8, c16 and c48 in both
mixes, plus c24w0. The rung set above also needs c3, c6, c9, c12 and c18 in both mixes, and c24w100.

⚠️ `make-ops.sh` varies `concurrency` only and writes `c<N>.yaml`, so **one invocation cannot produce
the mix suffix**. Run it twice — once against a read-only base, once against a write-only base, into
separate output directories — then rename into the `c<N>w<M>.yaml` convention. The two bases differ
in exactly two lines, the `put:`/`get:` weights (`0.0`/`1.0` against `1.0`/`0.0`). It also refuses a
base inside its own output directory, for good reason: that once truncated the base mid-loop and
generated every later level from an empty file, producing runs that behaved nothing like their label.

---

## Fixed configuration, identical in every arm

* GridGain 8, HotSpot 25 + ParallelGC, the settled JVM flags from the December campaigns
* **Two copies of every partition** (`backups: 1`, FULL_SYNC) on S2-S4; `backups: 0` on S1 only
* persistence ON, WAL and page store on the single NVMe (`/data`)
* 1 KB values, 2M bounded key space, preloaded so every read is a hit
* `striped` = 1 (one physical core per node), other CPU-bound pools to core scale
* `host_cpu_allocation: whole_cores` so each node gets its core as a whole core
* 15-minute runs, last 12 minutes measured, one run per point, discarded warm-up per ladder

### ⚠️ The licence expires 2026-12-31

Ten working days from the date of this plan. A GG8 licence past expiry self-kills at 120 minutes
while still reporting ACTIVE, which looks exactly like a mid-ladder cluster failure. Check the expiry
before Stage 0 and do not start a ladder that cannot finish inside it.

### Client fleet — verify, do not assume

At the top rung S4 should reach roughly 120,000 server-ops/s, which is about 60,000 client writes/s
with two copies. At the measured ~7 us of client cost per operation that is well under one core of
the 24 available. The client has nonetheless been the busiest machine in this lab on past ladders, so
**read the `ccore` column on every point** rather than relying on this arithmetic.

---

## Stages

### Stage 0 — Pilot. Half a day. Do not skip.

S2, write-only, rungs 1, 3 and 9. Confirms: `verify_cores` passes with one whole core per node on the
small LPARs; the generator drives the intended in-flight from P=2 processes; throughput turns over by
rung 9; and a repeat of **rung 9** lands within 3%.

Abort the campaign and re-plan if the turnover is not reached by rung 9 — the rung set is wrong and
every later ladder would inherit it.

### Stages 1-3 — The ladders. About two lab days.

Per size S2, S3, S4: write-only ladder, then read-only ladder, with a **teardown and redeploy between
sizes**. Six ladders, nine rungs each.

### Stage 4 — The unreplicated reference. Two hours.

S1, both workloads, rungs 1, 3, 6, 9 and 12 only. Enough to price replication, not enough to be
mistaken for a scaling point.

### Stage 5 — Report.

One chart per workload: throughput on x, p99.9 on y, one line per cluster size, log y. The reader
draws a horizontal line at their ceiling and reads four throughputs off it. Add the p99.99 pair as a
second figure rather than a second axis — never two y-scales on one chart.

---

## ⚠️ Protocol change: the drift control repeats the HEAVIEST rung

Every recent campaign repeated its *lightest* rung as the drift control, and the December ones came
back at 0.2-0.9%. That is reassuring and it is not evidence. A ladder is known to have drifted -9.8%
end to end while p50 through p99 reproduced to within 1% and only p99.9 moved — the light rungs read
clean while the heavy rungs were being eaten.

So: **repeat the heaviest rung at the end of each ladder.** Drift over ~3% means the later points are
discarded, not quoted. A teardown and redeploy clears the condition, which is why one is mandatory
between sizes.

Two further traps, both previously paid for:

* `bench.sh` exits 0 on discarded runs. Verify the artefact, never the exit code.
* Stale generator processes survive teardown and poison the next point. Never trust `pgrep -f`;
  confirm the fleet is down before each ladder.

---

## Instrumentation, per point

Client ops/s; GET and PUT p50/p90/p99/p99.9/p99.99/max separately; `core N@X` for every server and
`ccore` for every client; checkpoint count; miss rate; rows written. Rebuild the generator from main
before the campaign — a stale archive reads as a slow cluster.

---

## What each outcome would mean

* **Gain near 2x at a tight ceiling, falling toward 1.3x unbounded** — confirms the December hint and
  gives the report a defensible "it scales if you hold a latency bound" story.
* **Flat gain across all ceilings** — the December pattern was an artefact of 2x rung spacing, and the
  honest answer is the single sublinear figure already published.
* **Writes scale worse than reads** — expected, because every write pays for the second copy; the size
  of the gap prices replication as a function of cluster size for the first time.
* **S2 to S4 under 1.5x at every ceiling** — then the coordination term grows with node count on
  independent machines, which is a much stronger claim than anything measured so far, and the one
  most worth checking twice before publishing.

---

## What this plan cannot answer

* **Scaling past four machines.** Four 1-core LPARs is the whole rig. Anything beyond S4 means packing
  nodes onto shared machines and is a different experiment.
* **More JVMs versus more cores.** Held together on purpose; already measured separately.
* **Anything about a split WAL device.** vm05-08 have one device and no vPMEM.
* **Absolute numbers comparable with the report's vm01-03 ladders.** Different machines, different
  storage layout. This campaign is internally consistent and externally only a shape.
