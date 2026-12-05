# ---------------------------------------------------------------------------------------------
# PHASE 2 OF SETTLING THE RECOMMENDED CONFIG: the WAL-path levers, on the settled JVM.
#
#   ARMS_FILE=arms-waltune.sh ./gcvm25.sh screen
#
# WHY THIS EXISTS. Phase 1 took the JVM as far as it goes. The far tail turned out to be GC
# scavenge pauses and the nursery/heap work bought what there was to buy, but p99.9 stopped falling
# at about 1.15-1.18 ms no matter what the JVM was told -- and a 130x shorter GC pause bought only
# 18% of it. That residue was attributed to the WAL path. These are the WAL-path knobs that cost no
# durability, so this phase asks whether the residue moves at all.
#
# The soak then settled the release blocker on top of that: Parallel's first old-generation
# collection costs ~105 ms, about 20 operations over 100 ms, and nothing over 250 ms in 3.8
# billion. So the collector question is closed and this is the last cheap lever before topology.
#
# WHAT THE SOAK HANDED THIS PHASE, which is why the checkpoint arms are not speculative:
#   - checkpoints fire at EXACTLY 180 s with reason='timeout' -- the timer governs, not dirty pages
#   - each one writes ~345,000 pages, about 1.3 GiB, roughly 22% of the 6 GiB region
#   - each one shows up as ~300 operations over 10 ms, on a visible 3-minute cycle
# So the checkpoint is a measurable tail event with a knob on it, which is the definition of a
# lever worth one campaign.
#
# ⚠️ THE OBVIOUS HYPOTHESIS IS ALREADY FALSIFIED, AND THE ARMS ARE KEPT ANYWAY. The reasoning this
# campaign was written on was: a shorter interval means fewer dirty pages per checkpoint, so a
# smaller write burst -- trading burst size against burst count. The probe that proved the knob
# works measured the page counts and they do not behave that way at all:
#
#     180 s (the soak)   pages = 345,449
#      60 s (the probe)  pages ≈ 335,000      -- a THIRD of the time, the SAME pages
#
# The dirty set SATURATES. ops-bounded/c4.yaml writes over a bounded key space, so after about a
# minute of random writes roughly 21% of the 6 GiB region is dirty and re-writing the same keys
# re-dirties pages that are already dirty. Waiting longer does not accumulate much more.
#
# So a shorter interval does NOT shrink the burst -- it just runs the same ~1.3 GiB burst three
# times as often, which is close to three times the checkpoint write amplification for no reduction
# in the thing that is supposed to hurt. The honest prediction is now that CK60 is WORSE, on
# throughput at least, and that CK360 is the arm with a chance of winning.
#
# ⚠️ That makes CK60 a FALSIFICATION ARM, not a candidate, and it is worth more than it was as a
# candidate: if CK60 comes back level on throughput, the saturation reasoning above is wrong and
# the checkpoint write is not costing what the page counts say it should. Keeping an arm whose
# prediction has flipped is how that gets found out. Deleting it would leave the new reasoning
# untested and just as unexamined as the old one.
#
# ⚠️ EVERY ARM SETS checkpointFrequency EXPLICITLY, INCLUDING THE BRACKETS AT THE DEFAULT 180000.
# The brackets could have left the property out, since 180 s IS GridGain's default and the shipped
# config names no value -- but then the comparison would confound "property present" with "property
# different", and props_apply's insert would run on some arms and not others. Stating the default
# makes every arm identical in shape and different only in the number under test.
#
# ⚠️ RUN LENGTH IS PART OF THE EXPERIMENT HERE, NOT A SETTING. 1440 s is a whole multiple of all
# three intervals: 24 checkpoints at 60 s, 8 at 180 s, 4 at 360 s. A run that held a FRACTIONAL
# number of checkpoints would score the long-interval arms on whether the run happened to catch a
# burst -- and that exact artefact has already fooled us once, when 3-minute runs held exactly one
# 180 s checkpoint and p99 turned out to be a property of the run length rather than of the config.
#
# ⚠️ READ p99.99 WITH THE BRACKET. CKBASE opens and CKBASE2 closes; the gap between them is this
# campaign's noise floor and anything inside it is a tie. Phase 1's floor was 1.4% throughput,
# 2.1% p99.9 and 1.1% p99.99 -- tight, but it was measured on a different run length.
#
# HELD BACK FROM THIS FILE ON PURPOSE:
#   walSegmentSize / walSegments
#       -- the other half of Phase 2, and NOT merely deferred for time. Changing the segment size
#          changes the on-disk WAL layout, and the existing segments were written at the current
#          size. The page store records the WAL pointer of its last checkpoint, and GG8 already
#          refuses to start against a WAL directory it cannot make sense of -- which is why
#          wal_move MOVES the WAL and never recreates it. Whether GG8 accepts a changed segment
#          size against an existing WAL is a question with a cluster on the other side of it, so it
#          gets a single deliberate probe on a stopped cluster BEFORE it gets a campaign:
#              ARMS_FILE=arms-waltune.sh ./gcvm25.sh stage CKBASE
#              # then set walSegmentSize by hand on ONE node, start it, and read the log
#          If it starts, the arms are a two-line addition to this file. If it does not, the answer
#          is that this knob is not reachable without a rebuild, which is itself worth knowing and
#          is cheaper to find out on one node than on four.
#
#   walMode=BACKGROUND
#       -- RULED OUT, not deferred. Worth +21.7% and it composes with the vPMEM WAL, and it is
#          still off the table: it acknowledges a write before the record is forced to the device,
#          so a crash can lose committed data. Every headline number uses fully durable settings.
#          The memory-mapped WAL on DAX in the base is a different thing, costs no durability, and
#          stays.
# ---------------------------------------------------------------------------------------------

CAMPAIGN_TITLE="PARALLEL TUNING, PHASE 2: THE CHECKPOINT INTERVAL ON THE SETTLED JVM"
OUT="$(dirname "$0")/waltune-out"
LABEL_PREFIX=WALTUNE

# ⚠️ A whole multiple of 60, 180 and 360 -- see the run-length warning above.
RUN_SECS=1440
RUN_WIN=20m
# Long enough that the longest arm has completed at least one checkpoint and is in steady state
# before anything is scored. The interval itself is verified on the measured run, not here.
WARM_SECS=600
WARM_WIN=5m

# The Phase 1 winner, held constant across every arm. Only the checkpoint interval moves.
# ⚠️ Stated in full on purpose: jvm_set rebuilds node.env from the pristine snapshot and appends
# exactly this, so an arm that omitted the heap flags would quietly run on the VM's default heap.
PH8="-Xms8g -Xmx8g -XX:+UseParallelGC -XX:ParallelGCThreads=8"

campaign_arms(){
#    name     vm  flags   effect-a          effect-b  effect-log  note                                                                                     props
arm  CKBASE   hs  "$PH8"  "Using Parallel"  ""  ""  "GridGain's default interval, stated explicitly -- opens the bracket and is the number every other arm is judged against"                "checkpointFrequency=180000"
arm  CK60     hs  "$PH8"  "Using Parallel"  ""  ""  "FALSIFICATION ARM, measured to write the same ~335k pages as the 180 s baseline rather than a third of them -- so it runs the same burst three times as often. Predicted WORSE; if it ties, the saturation reasoning in the header is wrong"  "checkpointFrequency=60000"
arm  CK360    hs  "$PH8"  "Using Parallel"  ""  ""  "half as often. Now the arm most likely to WIN: if the dirty set is already saturated at 60 s it is saturated at 180 s too, so a longer interval should buy roughly half the checkpoint write amplification for the same burst"  "checkpointFrequency=360000"
arm  CKBASE2  hs  "$PH8"  "Using Parallel"  ""  ""  "CKBASE again, closing the bracket. Its gap to CKBASE is this campaign's noise floor -- quote it beside every number above"                "checkpointFrequency=180000"
}
