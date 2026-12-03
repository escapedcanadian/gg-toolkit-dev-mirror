# ---------------------------------------------------------------------------------------------
# PHASE 1 OF SETTLING THE RECOMMENDED CONFIG: the JVM levers, re-measured on the collector that
# actually won.
#
#   ARMS_FILE=arms-partune.sh ./gcvm25.sh screen
#
# WHY THIS EXISTS. Nearly every JVM result we hold was measured on OpenJ9, and we have just
# replaced OpenJ9 with HotSpot Parallel. The biggest JVM lever ever found on this workload was the
# OpenJ9 NURSERY: -Xmn1g gave 5.5x on p99.9 across the whole ladder and survived 90 minutes. Under
# Parallel we have run exactly one generation sizing -- the default. Shipping that without trying
# the direct analogue would be leaving the largest known lever untouched on the winning collector.
#
# Reference, from the six-arm screen on 8.10.2 (one 900 s run, same base):
#   PAR17  79,598 ops/s   p99  0.625   p99.9  1.269   p99.99  4.763
#
# ⚠️ READ p99.99 WITH THE BRACKET, NOT ALONE. PBASE opens and PBASE2 closes. In the last campaign
# two identical OpenJ9 arms read 9.935 and 13.479 -- 36% apart -- while p99.9 moved 1.8%. Whatever
# gap PBASE2 shows is this campaign's far-tail noise floor, and a result inside it is a tie.
#
# ⚠️ HOTSPOT VERIFIES ITSELF IN A WAY OPENJ9 DID NOT. An unrecognised -XX flag stops HotSpot from
# starting, so an arm with a typo aborts at start_nodes instead of quietly measuring the baseline
# under a new name. That is exactly what bit the OpenJ9 pretouch/THP arms, where bogus flags were
# accepted and the result had to be verified by effect. Stage 1 still checks the command line.
#
# ⚠️ -Xmn HAS NO EFFECT STRING TO GREP, so effect-log is "" for every arm here. Its proof is in
# the analysis: a bigger young generation must sharply REDUCE the young-collection count per
# bucket. If an -Xmn arm's collection count matches PBASE's, the flag did not take and the arm is
# void -- check that before believing any number from it.
#
# RULED OUT, not merely deferred:
#   walMode=BACKGROUND  -- worth +21.7% and composes with vPMEM, and it is STILL OFF THE TABLE.
#                          Decided 2026-12-03: the recommended config and every headline number
#                          use fully durable settings. BACKGROUND acknowledges a write before the
#                          WAL record is forced to the device, so a crash can lose committed data.
#                          Do not add it to this or any later phase, and do not quote the existing
#                          BACKGROUND measurements as a recommendation. The vPMEM/DAX MEMORY-MAPPED
#                          WAL in the base is a different thing and costs no durability; it stays.
#
# HELD BACK for later phases, deliberately:
#   nodes x cores       -- the topology re-measure. Every result we have, including "4 nodes x 2
#                          cores over two machines, +16%", ran with -Xgcthreads1, which we now
#                          know was catastrophic. Needs redeploys; it is its own phase.
#   the soak            -- the first full collection. Must run LAST, on the settled config: change
#                          the heap or the nursery and the fill rate changes and it is void.
# ---------------------------------------------------------------------------------------------

CAMPAIGN_TITLE="PARALLEL TUNING, PHASE 1: THE JVM LEVERS ON THE WINNING COLLECTOR"
OUT="$(dirname "$0")/partune-out"

PAR="-XX:+UseParallelGC -XX:ParallelGCThreads=8"

campaign_arms(){
#    name    vm   flags                                              effect-a         effect-b  effect-log  note
arm  PBASE   hs  "-Xms4g -Xmx4g $PAR"                                "Using Parallel"  ""  ""  "the screen's winner, unchanged -- opens the bracket and is the number every other arm is judged against"
arm  PMN1G   hs  "-Xms4g -Xmx4g $PAR -Xmn1g"                         "Using Parallel"  ""  ""  "the direct analogue of the single biggest JVM lever we ever found: -Xmn1g was worth 5.5x on OpenJ9 p99.9. Untried on Parallel"
arm  PMN2G   hs  "-Xms4g -Xmx4g $PAR -Xmn2g"                         "Using Parallel"  ""  ""  "half the heap as young. On OpenJ9 bigger was monotonically better, so this asks whether that holds or turns over"
arm  PMN512  hs  "-Xms4g -Xmx4g $PAR -Xmn512m"                       "Using Parallel"  ""  ""  "the DOWNWARD control. On OpenJ9 halving the nursery made p99.9 2.2x worse. If this arm does NOT degrade, -Xmn is not the lever here and the whole direction is wrong"
arm  PGCT16  hs  "-Xms4g -Xmx4g -XX:+UseParallelGC -XX:ParallelGCThreads=16"  "Using Parallel"  ""  ""  "8 was chosen as PHYSICAL cores, but each JVM sees 16 logical CPUs at SMT=8. On OpenJ9 this knob owned p99.99, so the physical-core choice is assumed, not measured, on HotSpot"
arm  PPRE    hs  "-Xms4g -Xmx4g $PAR -XX:+AlwaysPreTouch"            "Using Parallel"  ""  ""  "pretouch was rejected on OpenJ9, but OpenJ9 ACCEPTS BOGUS -XX FLAGS, so that rejection may have measured nothing. On HotSpot the flag is real and a typo would stop startup"
arm  PHEAP8  hs  "-Xms8g -Xmx8g $PAR"                                "Using Parallel"  ""  ""  "default sizing at 8 GiB against PBASE's 4 GiB, so heap alone moves. Also roughly doubles time-to-first-full-collection, which is the open release-blocker question"
arm  PBASE2  hs  "-Xms4g -Xmx4g $PAR"                                "Using Parallel"  ""  ""  "PBASE again, closing the bracket. Its gap to PBASE is this campaign's noise floor -- quote it beside every p99.99 above"
}
