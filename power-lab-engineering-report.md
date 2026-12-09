# GridGain 8 on IBM Power11 — Engineering Findings

**Thread stalls, barrier attribution, and one unconditional cost on the WAL path.**

Analysis performed by David Brown (david.brown@mariadb.com)

December 2026

Platform — GridGain 8.10.2, Red Hat OpenJDK 25.0.5, Parallel GC

2 × Power11 LPAR, 8 physical cores / SMT 8 / 64 logical CPUs, RHEL 9.8 ppc64le

---

## Summary

This report covers code-level findings from performance work on GridGain 8 on IBM Power11. It is
not a results report — throughput numbers appear only where they carry an argument.

**Three things we would like engineering to look at**, in priority order:

1. **`DataStorageMetricsImpl.onWalRecordLogged` pays its cost unconditionally.** The class carries a
   `metricsEnabled` flag, the getters consult it, and the write-path method does not. Calling
   `disableMetrics()` silences the readout while every WAL record still performs three shared
   metric updates, two of them CAS loops on `AtomicLongArray` cells shared across all stripe
   threads. On this platform that instrumentation accounts for nearly as much barrier traffic as
   the WAL write it instruments. We believe this is a bug, and it is the one finding here with an
   obvious fix.

2. **Pool sizes derive from `Runtime.availableProcessors()`**, which on SMT 8 reports 64 logical
   CPUs for 8 physical cores. Default sizing produced 638 threads per node — 80 per physical core —
   and a throughput collapse past 64 operations in flight. Sizing pools to physical cores removed
   the knee entirely and gave 3.66× at 384 in flight.

3. **Barrier traffic on the write path is dominated by free-list and page-lock operations**, not by
   the WAL write itself. Attribution is in §3.

**And one characterisation that frames all of the above:** at its ceiling this cluster is
latency-bound with *nothing* saturated. Not CPU, not memory bandwidth, not the network, not a lock,
not a thread pool. We have eliminated each by measurement (§6). Operations spend their time waiting
on something that is not a contended resource.

---

## Platform and method

Two-node cluster, one node per LPAR, 8 physical cores each. Single `Customer` cache, integer key,
**1 KB values**, `backups: 1`, `FULL_SYNC`, native persistence on, WAL memory-mapped on vPMEM/DAX,
4 GiB heap, Parallel GC with `ParallelGCThreads=8`. Key space bounded at 2,000,000, uniform.

Load is generated from a third LPAR as 6 client processes; "operations in flight" throughout means
client concurrency × 6 processes. Each measurement is a 900 s window after a discarded 300 s
warm-up. Repeat points on the same deployment reproduce within 0.07 %.

**Every number below is measured on this hardware.** Where a finding comes from an earlier campaign
it is dated. GridGain 8.9.33 → 8.10.2 and Java 17 → 25 were both measured performance-neutral on
this lab (six-arm bracketed screen, December 2026), so earlier findings carry forward.

Hardware counters are POWER completion-stall events read with `perf stat`. **The POWER PMU holds
only four events at once**; a fifth makes `perf` time-share and scale the counts up from as little
as 40 % of the interval while still printing whole integers. Every group quoted here reads 100 %
enabled.

---

## 1. The stalls are synchronisation barriers, not memory

Low IPC on this workload (0.35–0.37 on an 8-issue core) invites a memory-stall explanation. The
completion-stall counters partition the cycles directly and refute it. One deployment, two load
levels; both nodes agree within ~1 percentage point.

| stall cause | 6 in flight | 288 in flight |
|---|---|---|
| `pm_cmpl_stall_hwsync` — heavyweight barrier | 27.1 % | 25.2 % |
| `pm_cmpl_stall_stcx` — store-conditional / CAS | 5.5 % | 5.9 % |
| `pm_cmpl_stall_lwsync` | 1.3 % | 1.3 % |
| **synchronisation subtotal** | **33.9 %** | **32.4 %** |
| `dmiss` L2/L3 + L3-miss | 7.0 % | 10.8 % |
| IPC | 0.370 | 0.365 |

Synchronisation is ahead of the entire memory hierarchy by 3–5×. The memory share does grow with
load, but from a small base and without saturating.

The sync share **does not grow with load**. That is the interesting part: it behaves as a fixed
per-operation tax — a serialised code path — rather than lock contention, which would climb with
concurrency.

---

## 2. Nothing is saturated, and nothing is blocked

30 × `jcmd Thread.print -l` per load level at 4 s intervals, both nodes, ~432 threads per dump, at
288 operations in flight.

- **BLOCKED: 0 observations out of 12,965.** No monitor contention at either load level. Parking is
  on `AbstractQueuedSynchronizer$ConditionObject` (68 %) — waiting for a signal — with only 4.5 %
  on `ReentrantLock$NonfairSync`.
- **`sys-stripe` is starved, not saturated.** 3.7 of 8 threads RUNNABLE, and 62 % of those sit in
  `StripeConcurrentQueue.take` — the spin before parking on an empty queue. Real work runs on
  **~1.4 of 8 stripe threads.** Stripes are evenly balanced (40–57 % each); there is no hot stripe.
- **67 of 256 `client-connector` threads are inside `GridFutureAdapter.get0`** at any instant,
  against 1.1 at 6 in flight. The work is in flight, not queued, and the connector pool is not a
  limit either.

85–87 % of all in-GridGain waiting at the ceiling resolves to one call site:

```
GridDhtAtomicCache.put0:621 -> GridFutureAdapter.get() -> park
   (inside ClientListenerNioListener.onMessage)
```

⚠️ **A methodological note that cost us a day:** `RUNNABLE` does not mean working. NIO selector
threads in `epoll_wait` and stripe threads spinning in `take` both report RUNNABLE while doing
nothing — 64 NIO workers read 100 % RUNNABLE at 6 operations in flight. Only per-thread `cpu=`
differencing settles it. Per-thread CPU found in 30 seconds what six concurrency ladders could not.

⚠️ **Thread dumps are not free.** 30 `Thread.print` calls over ~430 threads cost ~7 % throughput
and inflated the far tail ~30×. No latency in this report comes from a probed run.

---

## 3. Barrier attribution: what grows with writes

§1 established that a quarter of all cycles go to `hwsync`. It cannot say which code issues them.
We sampled `pm_cmpl_stall_hwsync` with `perf record` and resolved it to Java frames via
`jcmd Compiler.perfmap`, at **two write mixes on one deployment**, 288 operations in flight both
times, 60 s per sample, both nodes averaged. ~84 % of samples attributed.

**The single largest consumer is not an answer.** `StripedExecutor$StripeConcurrentQueue.take` owns
**39–41 % of all barriers at every mix** — and it is an idle stripe thread polling an empty queue.
Across a mix change that costs 56 % of throughput it moves +2.4 pp. Reporting absolute share would
make it the headline; it is not load-bearing. Only the read-versus-write difference separates *big*
from *load-bearing*.

Share of `hwsync` samples, 10 % writes → 100 % writes, in percentage points:

| group | delta | read | write |
|---|---|---|---|
| free-list / page locks | **+3.92** | 4.26 | 8.17 |
| WAL write path | **+3.34** | 0.43 | 3.77 |
| **WAL metrics — instrumentation only** | **+2.76** | 0.85 | 3.62 |
| cache update path | +2.54 | 0.14 | 2.69 |
| stripe spin (not work) | +2.42 | 38.88 | 41.30 |

Largest individual contributors in the top two groups: `PagesList.takeEmptyPage`,
`AbstractFreeList.getBucketCache`, `PagesList.put`, `PageMemoryImpl.postWriteLockPage`,
`PageMemoryImpl.beforeReleaseWrite`, `OffheapReadWriteLock.writeUnlock`;
`SegmentedRingByteBuffer.offer0`, `FileWriteHandleImpl.addRecord`, `FileWriteAheadLogManager.log`,
`PageHandler.isWalDeltaRecordNeeded`.

The result we did not expect is the third row, and it has its own section.

---

## 4. `DataStorageMetricsImpl` pays unconditionally — we believe this is a bug

`DataStorageMetricsImpl.onWalRecordLogged` is the **single largest growing symbol** in the
differential: 0.85 % → 3.62 % of barriers, a 4.3× increase, as the write fraction goes from 10 % to
100 %. It does no work for the write.

Disassembled from the jar the cluster actually ran (`ignite-core-8.10.2.jar`), not from upstream
source:

```
public void onWalRecordLogged(long);
   0: aload_0
   1: getfield      #39   // Field walLoggingRate:L.../impl/HitRateMetric;
   4: invokevirtual #452  // Method .../HitRateMetric.increment:()V
   7: aload_0
   8: getfield      #332  // Field walWrittenBytes:L.../impl/LongAdderMetric;
  11: lload_1
  12: invokevirtual #455  // Method .../LongAdderMetric.add:(J)V
  15: aload_0
  16: getfield      #47   // Field walWritingRate:L.../impl/HitRateMetric;
  19: lload_1
  20: invokevirtual #458  // Method .../HitRateMetric.add:(J)V
  23: return
```

Three shared metric updates per WAL record. `HitRateMetric` delegates to
`AbstractIntervalMetric$AbstractIntervalMetricImpl.update`, which CASes two `AtomicLongArray`
fields — `lastValTimes` and `taggedVals`. On POWER an `AtomicLongArray` update compiles to an
`lwarx`/`stwcx` loop with a trailing `hwsync`, and these cells are shared by every stripe thread on
the node. That is cross-core cache-line transfer on the hottest path in the system.

**The cost cannot be switched off.** The class carries a `metricsEnabled` field. The getters
consult it:

```
public float getWalLoggingRate();
   0: aload_0
   1: getfield  metricsEnabled : Z
   4: ifne 9
   7: fconst_0
   8: freturn          // returns 0.0f when metrics are disabled
```

`onWalRecordLogged` contains **zero** references to `metricsEnabled`. So `disableMetrics()` makes
the readout report zero while the write path keeps paying in full. An operator who disables data
storage metrics to recover throughput gets no throughput back and loses their instrumentation.

Call path, from the sampled stacks:

```
StripedExecutor$Stripe.body
  -> GridCacheIoManager.processMessage
  -> GridDhtAtomicCache.processDhtAtomicUpdateRequest   (the backup update)
  -> GridCacheOffheapManager / CacheDataStoreImpl
  -> BPlusTree.invoke
  -> ... -> DataStorageMetricsImpl.onWalRecordLogged
```

**What we are claiming and what we are not.** We are claiming that this instrumentation is
unconditional, that it is on the per-WAL-record path, that it contends on cache lines shared across
stripe threads, and that on this platform it accounts for barrier traffic comparable to the WAL
write itself. We are **not** claiming a throughput figure for removing it — the stacks put these
updates on the stripe threads rather than on the single WAL writer, so this is contention rather
than serialisation, and we have no way to A/B it without a patched build.

**That is our first ask:** either honour `metricsEnabled` on the write path, or tell us why the flag
exists if it cannot reduce cost. We would also be glad to run a patched build and report the
number.

---

## 5. Write capacity is a per-node put rate, not an ops/s figure

Five points at fixed concurrency (288 in flight), varying only the put/get split. No probes — thread
dumps would have invalidated the latencies.

| mix | total ops/s | put/s | server put ms | get/s | server get ms |
|---|---|---|---|---|---|
| 10 % w | 264,072 | 26,409 | 0.223 | 237,663 | 0.0119 |
| 25 % w | 253,151 | 63,283 | 0.363 | 189,868 | 0.0132 |
| 50 % w | 214,826 | 107,398 | 1.029 | 107,428 | 0.0142 |
| 75 % w | 149,565 | 112,173 | 1.918 | 37,392 | 0.0144 |
| 100 % w | 117,284 | 117,284 | 1.899 | — | — |

**Put rate saturates near ~117 k/s per node.** From 50 % to 100 % writes the put rate rises 9 %
while total throughput falls 45 %. Writes are pinned; reads get crowded out. Fitting single-server
residence time `W = S/(1−λ/μ)` gives `S` = 0.178 ms and `μ` ≈ 127 k puts/s, R² = 0.996 linearised —
but per-point error reaches 22 % at the top rungs, so treat `μ` as *order* 120 k, not calibrated.

**Reads never degrade, and that is the control that matters.** Server get time moves 0.0119 →
0.0144 ms (21 %) while the read rate swings 6.4× and the write rate 4.4×. Reads share the same
CPUs, stripes, sockets, JVM and collector. If CPU, stripes, network or GC were the constraint,
reads would degrade too. They do not.

This also refutes a per-operation `FULL_SYNC`-ack explanation, which predicts roughly flat put
latency across mixes. Observed spread is 8.6×, driven by write *rate* alone.

**Consequence for benchmarking:** a 50/50 benchmark is exercising the write path at ~85 %
utilisation, which is why its tail looks bad. Quote GG8 write capacity per node in puts/s; the
ops/s figure depends entirely on the read fraction and is not a property of the cluster.

---

## 6. Pool sizing against logical CPUs (October 2026, 8.9.33)

Ignite derives **every** pool size from `Runtime.availableProcessors()`, and the JVM sizes GC
workers the same way. Power presents 64 logical CPUs from 8 physical cores, so each node ran **638
threads on 8 cores — 80 per physical core** (Intel 20, Graviton 10).

Defaults per node: `client-connector` 256, `grid-nio-worker` 68, `data-streamer` 64, GC Worker 63,
`sys-stripe` 64, plus the rest.

| in flight | default | pools sized to cores | gain |
|---|---|---|---|
| 64 | 174,030 @ 0.87 ms | 191,974 @ 0.77 ms | 1.10× |
| 128 | 152,437 @ 7.30 ms | 192,482 @ 2.39 ms | 1.26× |
| 256 | 97,421 @ 45.98 ms | 204,289 @ 10.47 ms | 2.10× |
| 384 | 57,101 @ 102.53 ms | **209,180 @ 19.24 ms** | **3.66×** |

Throughput goes from peaking at 64 and falling to a third, to rising monotonically with no knee.

Sizing used: `striped: 16`, `system: 16`, `public: 8`, `query: 8`, `data_streamer: 8`,
`rebalance: 4`, `-Xgcthreads8`. 638 → 219 threads. **`client_connector` must stay at 256** — it is
I/O-bound, each thin-client request holds a thread across the synchronous replica round trip, so
cutting it to core scale caps throughput at (threads / latency), below the existing peak.

Diagnostic signature: up to 99 runnable threads against ~50 % idle CPU, `b`=0, `wa`=0, 211 k context
switches/s. High run queue + idle CPU + no I/O wait.

**Second ask:** on SMT platforms, `availableProcessors()` is the wrong basis for a default. We would
suggest sizing compute pools against physical cores where the platform exposes them, or at minimum
documenting the override as required on SMT ≥ 4. Also note `grid-nio-worker` (68) remains unexposed
for tuning.

---

## What we ruled out

Each of these was eliminated by measurement at the ceiling, not by argument:

| candidate | measurement |
|---|---|
| CPU | servers consume 22–31 % of allocated cores and never more; busiest single thread 43 % |
| memory bandwidth / cache | 7–11 % of cycles vs 32–34 % for synchronisation; does not saturate |
| network | 22 % of measured link capability. ⚠️ `ethtool` reports `Speed: 1000Mb/s` on `ibmveth` and that label is **nominal and wrong** — iperf3 measures ~3,800 Mb/s per direction. Believing the label puts this at 80 %+ and inverts the conclusion. **Measure the link, never read it.** |
| lock contention | 0 BLOCKED observations out of 12,965 |
| thread pools | `client-connector` 67 of 256 in use; `sys-stripe` 1.4 of 8 doing work |
| GC | reads do not degrade while writes saturate, though both share the collector |
| the write path as such | a read-only control (no WAL, no backup, no ack) still plateaus, at *lower* CPU |
| SMT level | SMT=1 collapsed throughput 53× while IPC *rose*; SMT=4 is free below the knee and −10 % above it |

The last row is worth stating plainly: **SMT is load-bearing on this platform.** IPC rising while
throughput collapses is the clearest single piece of evidence that these cores are waiting on
coordination, not executing inefficiently.

---

## What we would like from engineering

1. **`DataStorageMetricsImpl.onWalRecordLogged` and `metricsEnabled`** (§4). Is the omission
   intentional? If not, we would like it honoured on the write path. We will run a patched build
   and report the delta.
2. **Pool defaults on SMT platforms** (§6). Guidance, or a sizing basis that is not
   `availableProcessors()`.
3. **Free-list and page-lock barrier traffic** (§3) is the largest growing group and we have not
   taken it further than attribution. If there is known work here, or a configuration that changes
   free-list striping, we would like to test it.
4. **A read on §2's characterisation.** We find no saturated resource and a fixed per-operation
   synchronisation tax that does not grow with load. If there is a known serialised stage in the
   atomic update path on the backup side that would explain it, we are looking in the wrong place
   and would welcome the correction.

We are happy to re-run any of this. The lab is stable, reproducibility on repeat points is 0.07 %,
and every campaign is scripted.

---

## Reproducing this

Harness is in the `gridgain-demo-toolkit-dev` benchmark directory.

| what | how |
|---|---|
| hardware counters | `bench.sh`, `LAB_PERF_EVENTS` as `;`-separated four-event groups, run back-to-back |
| thread-state sampling | `bench.sh`, `LAB_JSTACK_N` / `LAB_JSTACK_EVERY`; analysis in `threadstats.py`, `threadcause.py` |
| per-thread CPU | `threadcpu.py`, differencing `cpu=` between consecutive dumps |
| barrier attribution | `bench.sh`, `LAB_PERFREC_SECS` / `LAB_PERFREC_EVENT`; differential in `barrierdiff.py` |
| write-mix ladder | `ops-bounded/c48w{10,25,50,75,100}.yaml`; analysis in `writemix.py` |

Two traps worth repeating, because both produced results that looked correct:

- **`perf report` prints a call-graph tree per symbol.** Capping it with `head -N` captured three
  symbols — ~46 % of samples — and read as a complete ranking. Use `--no-call-graph` on the flat
  report, and check coverage by summing the percentages.
- **Match probes positively.** A `pgrep -f 'ignite.jar'` matched the probe's own shell and produced
  30 empty samples, which looks exactly like "nothing was waiting". Match on
  `java.lang.Thread.State`, and verify the process via `/proc/PID/exe`.
