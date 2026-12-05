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
# THE HYPOTHESIS, and why it genuinely could go either way. Halving the interval halves the pages
# per checkpoint, so each write burst is smaller -- but there are twice as many. If the tail cost
# scales with the SIZE of the burst, shorter wins. If it is a fixed cost per checkpoint, shorter
# loses. Our own data has an example of each, so neither direction is the safe bet.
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
arm  CK60     hs  "$PH8"  "Using Parallel"  ""  ""  "three times as often, a third of the pages each. Wins only if the tail cost scales with the SIZE of the write burst rather than per checkpoint"  "checkpointFrequency=60000"
arm  CK360    hs  "$PH8"  "Using Parallel"  ""  ""  "the UPWARD control: half as often, twice the pages. If neither this nor CK60 moves the tail, the interval is not a lever and the residue is elsewhere in the WAL path"  "checkpointFrequency=360000"
arm  CKBASE2  hs  "$PH8"  "Using Parallel"  ""  ""  "CKBASE again, closing the bracket. Its gap to CKBASE is this campaign's noise floor -- quote it beside every number above"                "checkpointFrequency=180000"
}
