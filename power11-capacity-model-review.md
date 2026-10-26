# Review: *1M KV ops/sec on GridGain 8 — Power11 vs Intel*

A response to Óscar Herrera's capacity model, from the GridGain demo-toolkit lab.

**Short version:** the model's framing is better than ours, and we can fill its central placeholder
further than it assumes — because the Power11 measurements it calls unmeasured already exist. What
those measurements say is that the 1M target is roughly 3× away on the configuration the deck
proposes, and that the single metric the whole comparison rests on cannot be obtained the way the
benchmark plan would obtain it.

---

## What the model gets right

Three things, and they are not small.

**Core-µs per server-op is the correct comparison metric.** It normalises away core count, so it
compares *platforms* rather than configurations. Every number our lab has produced is a throughput
figure tied to one machine shape, which is exactly what cannot be carried from a 9080-HEU to an
S1122. We never measured CPU cost per operation at all, on any platform.

**`server-ops = reads + writes × (1 + backups)` is the right denominator**, and the N-1 column is
discipline we did not apply. Several of our published figures would look different beside their own
node-down case.

**The model is honest about what is placeholder-driven.** The "Confidence: low–medium" slide and the
"Inputs to close" list are doing real work, and this review is mostly an attempt to close six of
those inputs from data already in hand.

---

## Three corrections

**1. "Unmeasured — no GridGain result on Power11 yet" is not the case.**

The lab machines *are* Power11: `IBM,9080-HEU`, pvr 0082 0200, three dedicated LPARs of 8 cores at
SMT8, 61.7 GiB each, RHEL 9.8 ppc64le, GridGain 8.9.33 on Semeru/OpenJ9. `power-lab-report.md` is a
finished report on exactly the deck's core count, and five further campaigns ran in October.

**2. Benchmark step 1 cannot be executed as written.**

"Yardstick atomic get/put" — `yardstick-gridgain` depends on `gridgain-fabric` 6.6.9-p1 from 2016,
i.e. GridGain **6**. It does not build against 8.9.x. Two routes do work: GridGain's own YCSB fork
(`github.com/gridgain/YCSB`, proven end-to-end against 8.9.33 on 2026-09-30 — note the
`ignite-binding` jar must be on the *server* classpath or 100% of updates fail silently), or the
toolkit's own generator, which is what produced everything below.

**3. The thread-pool note is the largest single effect we have measured, not a tuning detail.**

The deck says pools "default to max(8, cores the JVM sees): 64 per pool on SMT8 Power vs 16 on the
Xeon. Size them explicitly on both." That is correct and considerably understated. Measured on the
Power lab, 384 operations in flight, 50/50, persistence on:

| `stripedPoolSize` | ops/s | p99 |
|---|---:|---:|
| **8** (= physical cores) | **250,161** | 13.7 ms |
| 16 | 230,580 | 17.5 ms |
| 32 | 99,080 | 54.3 ms |
| 64 (the default) | 31,302 | 144.9 ms |

**8.0× between the default and the optimum**, and every doubling past the optimum roughly halves
throughput while multiplying p99. The optimum is one thread per *physical* core, i.e.
`availableProcessors() / SMT width`. On an SMT8 LPAR the default lands three doublings out.

---

## The arithmetic, on the deck's own configuration

`power-lab-report.md` measured **three** Power11 LPARs at 8 cores each — 24 cores, the deck's
configuration — at 50/50, `backups: 1`, `FULL_SYNC`, 32 GiB region, **persistence off**:

| | Measured | Deck's requirement |
|---|---:|---:|
| Best practical operating point | **304,789 ops/s** @ 3.09 ms mean | 1,000,000 ops/s |
| Highest measured | 313,499 ops/s @ 6.15 ms | — |
| server-ops/s (× 1.5 at 50/50) | **457,184** | 1,500,000 |
| per physical core | **19,049 server-ops/s/core** | 65,000–89,000 |

**The target is 3.3× away, measured with persistence off where the deck's configuration has it on.**

Two things to weigh against that before treating it as a verdict. In the deck's favour: the servers
sat at roughly 27% of their logical CPUs at that point, so there is real headroom the run did not
reach — the load came from a single driver machine and the limit was almost certainly the client.
Against it: see the payload section immediately below, which moves the number the other way and
probably by more.

The reason this matters is not scoreboard-keeping. The deck asks "which platform reaches 1M?" Our
data suggests the more likely answer is "neither, at 24 cores" — which is a **sizing** question with
a different shape of answer, and a much cheaper thing to establish before a frame is booked than
after.

---

## ⚠️ The payload is tens of bytes, not 1 KB — and this qualifies every number above

Slide 9 lists key/value as "16 B / 1 KB serialized (placeholders – largest single driver)". It is
right that this is the largest single driver, and our figures were produced on a payload nothing like
it. The generator's data model is two columns: a sequence `id` and a datafaker `name.fullName` — an
integer key and a name string of roughly fifteen characters.

The report's own instrumentation corroborates that independently. At 304,789 ops/s the network peaked
at **76 Mbps**, i.e. 9.5 MB/s. The report does not separate client traffic from backup replication, so
this gives a range rather than a figure: if 76 Mbps is the whole estate's traffic the average message
is about **31 bytes**; if it is per-node across three nodes it is about **93 bytes**. Either end of
that range is one to one-and-a-half orders of magnitude below the deck's 1 KB value plus ~100 B
protocol overhead.

The deck's own network slide reaches the same place from the other direction: it projects 3.3 Gbps per
node at 1M ops/s, which scaled down to 304,789 ops/s would be roughly 1 Gbps — against the 76 Mbps we
actually saw.

Serialization, memory bandwidth, WAL volume and backup traffic all scale with value size, so **a 1 KB
workload will cost more core-µs per server-op than ours did, not less.** The 3.3× shortfall should be
read as a floor, and closing this one input is a precondition for comparing the two bodies of work at
all.

This is also a fair criticism of our own work: `power-lab-report.md` leads with a conditions section
and does not state the payload size anywhere. The deck at least flags it as the dominant placeholder.

---

## ⚠️ Core-µs cannot be measured the way the plan would measure it

This is the most consequential point in the review, and it applies equally to our own data.

The budget formula is `nodes × cores × 10⁶ × util ÷ server-ops` with `cores = 8` — **physical cores**.
But every CPU figure our lab has recorded, and everything `top`, `mpstat` or `node_cpu_seconds_total`
will give you on an SMT8 LPAR, is **percent of 64 logical CPUs**. Our report says "the servers sit at
roughly 27% of their logical CPUs", about 17 of 64.

Eight hardware threads saturated on one core is not eight cores of work, so that figure **cannot be
converted into core-µs at all**. Our flagship report has the throughput and not the metric. Dividing
by 64 overstates the capacity available; dividing by 8 overstates the capacity consumed; the truth is
between, and the gap is up to 8× — larger than the entire Power-versus-Intel question.

The deck's own evidence says the same thing. The rPerf citation on slide 16, ST 79.9 → SMT8 292.9 on
an 8-core module, is **3.7×**, not 8×. And our CPU-cap experiment agrees independently: halving the
LPAR's logical CPUs from 64 to 32 cost only **23%** of throughput (219,388 → 168,265), not 50%.

**The fix is `lparstat`'s `physc` — physical processors consumed.** PURR/SPURR accounting exists on
Power precisely because Linux's per-thread view is wrong under SMT. Sample it for the whole run and
`core-µs = physc × 10⁶ ÷ server-ops/s` becomes a real measurement rather than an inference. On x86 the
same ambiguity exists with Hyper-Threading but is four times smaller; running **HT off** for the
reference arm removes it entirely, which is a good reason to keep the deck's step 3.

Without this, the benchmark produces a number that looks like core-µs and is not one.

---

## What our three-way comparison does and does not settle

We ran Power, Intel and ARM in October. Normalised per physical core, medians at 384 operations in
flight, PT10M runs:

| Arm | ops/s | Physical cores | ops/s per core | `striped` |
|---|---:|---:|---:|---:|
| Power11, 2 × 8-core LPAR (SMT8) | 179,370 | 16 | **11,211** | 16 |
| Intel `m8id.16xlarge` × 2 (HT) | 294,294 | 64 | 4,598 | 64 |
| ARM Graviton × 2 (no SMT) | 433,197 | 128 | 3,384 | 128 |

Read naively this is a strong result for the deck's thesis: Power is **2.4× Intel and 3.3× ARM per
physical core**, and it was handicapped — `striped: 16` is twice its own measured optimum, worth
somewhere between 8.5% and 29%.

**It should not be read naively, and we are not offering it as a per-core efficiency result.** The
campaign matched the arms on *logical* CPUs — 64 each — which left them with 16, 64 and 128 *physical*
cores, an eightfold spread. At a fixed 384 operations in flight the 16-core cluster is eight times
more loaded per core than the 128-core one. Power was at its ceiling (throughput at 384 barely above
its 64-in-flight peak); Intel and ARM were still scaling linearly with no knee, i.e. nowhere near
theirs. A large machine's per-core number is low partly because it is idle.

So the honest conclusion from Stage 0 is that **existing data cannot settle the per-core question**,
and that is itself the argument for running the measurement the deck proposes. Two design
requirements fall straight out of it: scale concurrency *per core* rather than fixing it, and
instrument `physc`.

---

## Four things the plan would otherwise walk into

**The WAL slide models the drive; the constraint we found is the writer thread.** The storage
arithmetic (363 MB/s, 9.8 DWPD, ~333k flushes/s under FSYNC) stands on its own. But the busiest thread
in the JVM at saturation was `FileHandleManagerImpl$WALWriter.body` — a `GridWorker` pool of **one** at
73.9% of a core while sixteen striped threads sat uniformly at 48%, and GridGain 8 exposes **no setter
for it**. At `striped: 16` removing the WAL was worth +179% at 90% writes; repeated at `striped: 8` the
same change is worth **+2%**. The WAL was a symptom of pool misconfiguration, not an independent
ceiling. Do not tune persistence to chase throughput.

**Two levers are missing, and one is worth more than the platform choice.** Disabling C6/C6P idle
states on AWS Intel was worth **2.16× throughput and 10.8× p99** (28,370 ops/s at 12.27 ms p99 →
61,160 at 1.13 ms, 32 in flight). Measured idle-exit latency: **Intel C6P 210 µs, Power CEDE 12 µs,
Graviton no cpuidle driver at all.** A bare-metal R470 needs that BIOS work before it is measuring
GridGain rather than idle-wake. Separately, TSO/GSO/GRO on `ibmveth` took this lab from 173,094 ops/s
to **30** — SR-IOV or a dedicated adapter probably avoids it, but it is worth one `ethtool -k` check
rather than an assumption.

**P99 at these run lengths is an artifact.** GridGain 8 checkpoints every 180 s by default. A
three-minute run therefore contains exactly one checkpoint, landing at the same point every time, so
the reported p99 is "what one checkpoint did to a three-minute run" — highly reproducible and not a
steady-state property. We moved to PT10M for this reason. Note also that the checkpoint interval is
not settable from our toolkit, so run length is the only lever.

**Ascending concurrency sweeps against a growing dataset fake a curve.** The same scenario point read
110,874 ops/s early in a sweep and 71,709 re-run at the end; one configuration drifted 230,580 →
193,334 across a single afternoon as 9.9 GB of WAL archive accumulated. Reset the dataset between
points, keep arms adjacent in time, and re-run the first point last as a drift control.

---

## What we can run, and what we cannot

Our harness is already built and carries the protocol — three runs per point taking medians, a
measurement window ending five minutes in, Little's-law discard above 25%, `PagesReplaceRate` > 0
discard, quiet-estate check, repeat-first-point-last — plus HdrHistogram percentiles taken off the
metrics topic, because Prometheus's largest finite bucket is 0.01 ms and is useless here. Adding
`physc` sampling is a small change to it rather than a new benchmark.

The toolkit can express: core count per node (pinned core-major, one thread per core before a second),
every GridGain 8 pool, persistence on/off, data-region size, and load driven from several machines at
once as a fleet with disjoint key ranges — which is what our existing numbers lacked.

Four things the deck asks for that it cannot express today, in case they matter to the design:

| Wanted | Status |
|---|---|
| WAL mode LOG_ONLY vs FSYNC | no configuration key exists |
| Checkpoint frequency | no configuration key exists |
| WAL on its own device | paths are subdirectories under one data root; needs a mount outside the toolkit |
| SMT4 vs SMT8 | machine-level (`ppc64_cpu --smt=N`), only read by the toolkit |

---

## Suggested next step

The cheapest useful thing is not a new estate. It is one campaign on the existing Power11 lab with
`physc` instrumented, concurrency scaled per core, pools at one thread per physical core, and the
payload set to the deck's 1 KB so the two bodies of work are finally comparable. That produces a real
Power11 row for slide 13 and a defensible answer to whether 1M at 24 cores is reachable at all —
before anyone commits to a frame or to three R470s.

If the S1122/L1122 and the R470s do become available, the same protocol transfers unchanged, and the
lab result becomes the control that says whether the new hardware behaved as expected.
