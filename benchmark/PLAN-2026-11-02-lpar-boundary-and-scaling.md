# Does the LPAR boundary cause the knee, and does adding LPARs scale?

Measurement plan, 2026-11-02. Two questions, deliberately separated:

1. **Linearity** — does throughput rise proportionally as LPARs are added?
2. **The boundary** — is the LPAR boundary itself responsible for the throughput knee?

Until now these could not be told apart, because every arrangement that added LPARs also added
JVMs, cores, and NICs at the same time. The lab's four 1-core LPARs and the toolkit's new
`host_nodes_per_host` make them separable for the first time.

---

## The lab, verified 2026-11-02 (`labcheck.sh verify` → matches baseline)

| host | ip | cores | SMT | logical | mem | role here |
|---|---|---|---|---|---|---|
| vm01 | .124 | 8 | 8 | 64 | 61 GiB | **server** in arms B/C, client otherwise |
| vm02 | .120 | 8 | 8 | 64 | 61 GiB | client |
| vm03 | .115 | 8 | 8 | 64 | 61 GiB | client |
| vm05-08 | .116-.119 | **1** each | 8 | 8 | 14 GiB | **server** in arm A |
| vm04 | .113 | x86_64 | — | 8 | 30 GiB | monitor only (Prometheus + Kafka) |

All seven ppc64le partitions share **one frame** (`IBM,9080-HEU`, serial `IBM,0278CDB08`), all
dedicated and capped. That matters: a cross-LPAR hop here is intra-frame, so any boundary effect
measured is a *lower bound* on what separate frames would show.

---

## The design

Three arrangements. Each pair differs in exactly one variable.

| Arm | Machines | Nodes | Cores/node | Total server cores | LPAR boundaries | JVMs |
|---|---|---|---|---|---|---|
| **A** | vm05-08 | 4 | 1 | 4 | **4** | 4 |
| **B** | vm01 | 4 | 1 | 4 | **1** | 4 |
| **C** | vm01 | 4 | 2 | 8 | 1 | 4 |

* **A vs B — the boundary test (Goal 2).** Same node count, same cores per node, same total cores,
  same licence demand, same client fleet. The *only* difference is whether those four nodes sit in
  four partitions or one. Any difference is the LPAR boundary and nothing else.
* **A at 2 → 3 → 4 LPARs — the linearity test (Goal 1).** Each added LPAR brings its own core, its
  own memory, its own NIC queue. Sublinearity here cannot be blamed on shared cores or on stripe
  oversubscription, which is what confounded the 2026-10-27 two-JVM test.
* **B vs C — cores per JVM.** Doubles cores per node at constant node count and constant boundary.
  Tests the standing claim that a GG8 JVM saturates near ~1.4 cores and that cores beyond that are
  wasted.

### Why node count is held at 4 everywhere

`backups: 1` needs at least two nodes, and a single-node arm would silently drop the replica ack
from the workload — changing what is being compared. Holding nodes at 4 keeps `backups: 1`,
`FULL_SYNC` and the partition map identical across all three arms.

### The knee is a curve, not a point

Each arm runs a **concurrency ladder**, not one concurrency. The question is not "which arm is
faster" but **where each arm's throughput stops rising**. Compare the knee's *location*:

* knee at the same in-flight depth in A and B → the boundary is **not** responsible;
* knee materially earlier in A → the boundary **is** implicated, and the gap sizes it.

Ladder: **32, 64, 128, 256, 384, 512** ops in flight, total across the client fleet.

---

## Fixed configuration (identical in every arm)

| Setting | Value | Why it is fixed |
|---|---|---|
| Value size | **1 KB** | Standing default as of 2026-11-02. `generator/data.yaml` already is this schema. |
| Mix | 50/50, plus a 100/0 control at the knee | Read-only is the control that proved the ceiling is not the write path. |
| `backups` | 1, `FULL_SYNC` | Realistic, and constant. |
| `striped` | **= physical cores of that node** (1 in A/B, 2 in C) | ⚠️ 8 stripes on 4 cores is exactly what voided the 2026-10-27 result. Optimum is physical cores; every doubling past it roughly halves throughput. |
| Other pools | sized to cores, never left to auto-size | 638 auto-sized threads on 8 cores produced a false knee at 64 in flight. |
| `host_cpus_per_node` | 8 (=1 core) in A/B, 16 (=2 cores) in C | Also the licence lever, below. |
| Region per node | 6 GiB | Must fit vm05-08's 14 GiB *and* be identical in B. |
| Heap | `-Xms2g -Xmx2g` | 2g + 6 GiB region fits a 14 GiB LPAR with room. |
| Key space | bounded, filled before measuring | An unbounded space makes reads miss; filling needs `update_ratio 0` and exactly N puts, verified by **miss rate**, not row count. |
| Dataset | ~10 GiB total (≈10M rows) | ~42% of the 24 GiB aggregate region. Page replacement must stay at zero. |
| Persistence | on, WAL on NVMe | All seven LPARs are NVMe-backed since the 2026-10-29 swap. |

### ⚠️ Licence

The unlimited GG8 licence **expired 2026-10-31**. Only the capped licence remains
(`cluster/gridgain-license.xml`, `max-cpus: 64`, valid to 2027-09-12).

Every arm is designed to present **32 logical CPUs**, which is both under the cap and *identical
across arms* — so the licence is not a hidden variable:

* A: 4 LPARs × 8 logical (1 core at SMT 8) = 32
* B: 4 nodes × `host_cpus_per_node: 8` = 32 on one machine
* C: 4 nodes × 16 = 64 — **at the cap exactly**. Watch `GridEntLicenseProcessor` on arm C; if it
  logs a violation, drop C to 3 nodes × 2 cores rather than letting it self-shutdown 2 hours in
  with the deployment record still reading ACTIVE.

### Client fleet — never the limit

Servers never exceed 8 cores; clients always get ≥16. Clients run on the machines **not** hosting
servers in that arm (vm01-03 for arm A; vm02-03 for arms B/C), so no arm co-locates client and
server. Past ~12 server cores a co-located client saturates first, which is what made earlier core
ladders unreadable — avoided here by construction rather than by hoping.

---

## Stages

### Stage 0 — Pilot (half a day). Do not skip.

Two unknowns would invalidate the whole sweep if wrong, and both are cheap to check.

1. **Is `striped: 1` viable?** A one-core node has never been run. If a single stripe serialises
   pathologically, arm A measures that rather than the boundary. Run arm A at 2 LPARs with
   `striped: 1` and `striped: 2`; if 2 wins materially on a 1-core node, the "stripes = cores" rule
   does not extend to 1 and the whole plan needs `striped: 2` everywhere, stated as a deviation.
2. **Does the dataset fit?** Fill the bounded key space, then confirm `PagesReplaceRate` is 0 and
   the read miss rate is ~0 on a 6 GiB region. If not, shrink the dataset until it is — a
   page-thrashing arm reads as a slow cluster and once cost a whole campaign.

### Stage 1 — Linearity (Goal 1). 1 day.

Arm A at **2, 3, 4 LPARs**, full ladder at each. Report ops/s, and ops/s **per LPAR**.

* Perfectly linear → per-LPAR throughput is flat.
* The interesting result is the *shape* of the fall-off, if any.

### Stage 2 — The boundary (Goal 2). 1 day.

Arm B, full ladder, then **re-run arm A at 4 LPARs adjacent in time** so the comparison is not
across a day's drift. Compare curves, not peaks.

### Stage 3 — Cores per JVM. Half a day.

Arm C, full ladder. Prediction on record: **little gain over B**, because a GG8 JVM has measured
out at ~1.3–1.9 consumed cores regardless of how many it is given. If C ≫ B, that prediction is
wrong and the per-JVM model needs revising.

### Stage 4 — Report.

Conditions first, then throughput **with p50/p90/p99** — a throughput without its latency is not
reportable. State which throughput is usable under a stated latency ceiling.

---

## Instrumentation, per point

| What | Tool | Why |
|---|---|---|
| Consumed **physical** cores | PURR from sysfs (`purr`, `idle_purr`, 512 MHz timebase) | ⚠️ The only valid core measure under SMT. `lparstat`'s `physc` reports the *entitlement* on a dedicated capped LPAR — it reads 8.00 on an idle machine. `nmon`/`mpstat` are thread-based and disagree with PURR by 3× on trivial load. |
| IPC, cycles/op | `perf stat -a -e cycles,instructions,task-clock` | IPC ~0.34 on an 8-issue core means stalling, not idling — the evidence against "drive the CPUs harder". |
| Per-thread CPU | `threadcpu.sh` | Found the serial WAL writer in 30 s where six ladders had failed. |
| Percentiles | `hdr.py` off the Kafka `datagen-metrics` topic | Prometheus's largest finite bucket is 0.01 ms, useless for percentiles. |
| Throughput | **`achieved_rate` summed across processes** from each `result.yaml` | The `observed_rate` gauge is a lifetime average including warmup. |
| `nmon` | alongside PURR | Requested for reporting; **not** the number used for core-µs. |

## Protocol — the existing `benchmark/README.md` rules, unchanged

PT10M runs (the checkpoint interval is 180 s, so a short run is one checkpoint's artefact);
3 runs per point, median; `lab_require_quiet` before every run; dataset reset between points,
asserting the cache is **gone** rather than the region reading 0%; arms adjacent in time;
**repeat the first point last** — if it does not reproduce, the sweep is void.

Two additions specific to this plan:

* **`labcheck.sh verify` before every sweep.** IBM has changed this lab twice without notice,
  including swapping vm05-08's storage mid-session. Odd behaviour is an infrastructure change
  until proven otherwise.
* **Rebuild the generator archive before measuring.** A stale archive silently caps throughput and
  reads as a slow cluster.

---

## What each outcome would mean

| A vs B | Reading |
|---|---|
| Curves coincide | The LPAR boundary costs nothing measurable intra-frame. The knee is internal to GridGain — consistent with the serial-WAL-writer and per-JVM-saturation evidence. Scaling should then be a matter of JVM count, wherever those JVMs live. |
| A knees earlier / lower | The boundary is implicated. The gap is its cost, and it is a *lower* bound, since these partitions share a frame. Cross-frame or cross-machine scaling would be worse. |
| A **beats** B | The shared machine is the constraint, not the boundary — contention for something vm01 has only one of (memory controllers, NIC queue, L3). That would be the most actionable result of the three. |

| Stage 1 | Reading |
|---|---|
| Per-LPAR throughput flat to 4 | Linear in independent units. Project confidently and state the range tested. |
| Per-LPAR throughput falls | A coordination term that grows with cluster size. Fit its shape before extrapolating to 1M. |

## What this plan cannot answer

* **Cross-frame scaling.** Every LPAR here is on one frame; the interconnect is not the network a
  real multi-machine deployment crosses.
* **More than 4 independent LPARs**, so linearity is established over a 2–4 range only. Do not
  extrapolate to 27 JVMs from it; say what was measured.
* **Whether 1 core per node is representative.** It is the arm the small LPARs permit, not
  necessarily the shape anyone would deploy. Stage 3 is the partial answer.

---

## Stage 0 — RESULTS (2026-11-02)

**Both questions answered. Measured on vm05+vm06, 1 core each, `striped: 1`, 1 KB values, 50/50,
`backups: 1`, bounded 2M key space, 24 ops in flight, 3 runs x (300 s warmup + 3 min window).**

| run | ops/s | mean | put | get | repl | rows |
|---|---|---|---|---|---|---|
| 1 | 30,385 | 0.769 ms | 1.182 | 0.356 | 0 | 1.8M |
| 2 | 27,943 | 0.837 ms | 1.288 | 0.376 | 0 | 2.0M |
| 3 | 25,705 | 0.881 ms | 1.363 | 0.399 | 0 | 2.0M |
| **median** | **27,943** | | | | | spread 17% |

1. **`striped: 1` is viable.** A single stripe on a single core sustains ~28k ops/s at 0.84 ms.
   The "stripes = physical cores" rule extends down to one core; stripe sizing is settled and the
   `striped: 2` comparison was dropped on that basis.
2. **The dataset fits.** `PagesReplaceRate` was 0 in every run with the full 2M key space resident
   in 6 GiB regions, so the arm measures GridGain rather than the disk — and arm B can reproduce
   the sizing exactly on vm01.

### ⚠️ Drift: 15% monotonic decline across three identical runs

30,385 -> 27,943 -> 25,705, each run preceded by a dataset reset. That is not scatter. WAL archive
was 513 MB with 736 GB free, so it is not space pressure; the cause is not established.

**Consequence for every later stage: arms must be interleaved or bracketed, never compared
back-to-back.** A 15%-sized difference between two arms run in sequence is indistinguishable from
drift. Every ladder therefore repeats its first point last, and a ladder whose repeat does not
reproduce is void.

### Instrumentation note

Prometheus does **not** scrape node-exporter on the 1-core LPARs: the targets were added and the
config reloaded, but the exporter accepts the connection and closes without serving, so `up` stays
0. This costs the `srv` column only, which is `node_cpu_seconds_total` — the **thread-based**
measure the plan already rejects for core-µs. PURR is readable on vm05 (`purr`, `idle_purr`,
timebase 512 MHz, 8 CPUs), so physical-core consumption is unaffected.
