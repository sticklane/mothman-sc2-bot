# What the Rust ladder bots actually execute

Audit of the Dec 26 release at d530e63b. Compare the entrypoints, the
orders they dispatch and the resulting replay. A catalog entry or an
offline prediction alone cannot tell us what an account played.

## Opening ownership

The Racket export matches the Rust catalog byte for byte. All 505 steps
survived across nine standard, eighteen timing or rush and six reactive
books. The live Rust profiles use narrower native policies. The general
book evaluator could describe the next step but had no general path to
reserve its cost and issue it in a standard game.

The initial supply rule covers one provider. Standard Protoss and Terran
order at 14, Zerg at 13. Keep later explicit purchases under the opening
as well. The last explicit supply triggers in the nine references are
40/52/41 for PvP/PvT/PvZ, 46 for all three Terran matchups and 47/44/50
for ZvP/ZvT/ZvZ. There are also prerequisites, parallel actions, gas
thresholds and completion conditions. The books leave many worker
orders and subsequent providers implicit.

The [local trial](SITUATION-TRAINING.md#reproduce-the-first-changed-opening-order) uses the
original provider rule, then requests the next step through the regular
ledger and scheduler. It can fill gaps in supply for upcoming purchases.
It stops at an authored handoff, danger, or the first observation above
the larger of 50 and the last supply trigger. Losing supply cannot
restart it. The Lean model in `tools/verification/Supply.lean` checks
that transition. It cannot establish execution or a zero-block opening.

## What changed in the rewrite

| Area | Evidence from the Racket path | Rust release behavior |
|---|---|---|
| Spending | `lib/macro/engine.rkt` plans competing obligations across producers. | The ledger enforces affordability and claims. Some decisions reserve ahead, others can still spend the next job's budget. |
| Production | `lib/macro/training-slots.rkt` counts Reactor lanes. The runtime swaps add-ons, relocates buildings and handles Warp Gate transitions and powered warp-ins. | An occupied queue hides a second Reactor lane. Some Labs can be built. Lift, relocation, add-on swaps and Warp Gate production have no equivalent live order path. |
| Composition | `lib/macro/counter-comp-solver.rkt` drives tech and capacity from opponent evidence. The macro engine can replace inefficient units at max supply. | Each race has a smaller fixed unit and research selection. Some scouting and support rules remain. |
| Expansion | Site selection uses sightings and past losses. Staffing considers competing sites. | Placement queries, retry, evacuation and transfers remain. Remembered danger and cross-base worker allocation are narrower. |
| Defense | `lib/tactics/tactics-engine.rkt` ranks simultaneous threats. Squad logic handles caster and transport assignments. | Local interception, retreat and selected abilities survive. Persistent multi-base allocation, spell coverage and pickup or drop decisions are narrower. |
| Learned decisions | `lib/bot-runtime.rkt` uses opponent estimates and a learned hold or push decision. | The audited native ladder launches disable learned control. The offline production advisor does not schedule orders in these games. |

The camera change was intentional. The spectator tour moves independently.
Commands still go through the scheduler with the existing production and
camera exemptions. Keep those limits in paired tests.

Follow `crates/mothman/src/bin/matchplay/player.rs` into `macro_plan.rs`,
`book_order.rs` and `book_trace.rs`. Check the producer census in
`crates/mothman/src/economy/combat_production.rs` and site eligibility in
`production_building.rs`. In the archive checks, distinguish the Racket
controls from all eight native releases.

## Which gaps the follow-up closed

The unchallenged book drill exposed a stall hidden by short tests. A pinned
Random Protoss start against Zerg stayed at 161/200 with 49,355 minerals
after 20 minutes. All 12 Gateways had converted to Warp Gates. The replay
showed zero warp-ins. The old production census kept asking for Gateways.

Rust now counts both forms as production sites. When normal lanes are
busy or gone it checks live Warp Gate abilities, filters occupied ground
and enemy reach, validates the point with SC2 and reserves the unit through
the shared ledger. Ignoring resource requirements in the query also hid
the charge cooldown in these games. Across six quiet Protoss starts, all
258 commands matched new units of the right type and position on the
following replay loop. At 200 committed supply, 252 had finished and six
were still warping in. This tests home reinforcement. It does not test
forward reinforcement or simultaneous orders to multiple warp locations.

The local opening controller also prices the next job and worker before
starting an extra army unit. It uses observed foundation progress to fit
a worker before the next unlock, including a hall morph. It protects gas
that is accruing for a ready step. The Lean escrow result checks the
funding inequality with the stated income. Actual income and builder
arrival still need SC2 tests.

Across the same 18 active starts, exact supply matches rose from 131 to
134 of 228. The revised trial crossed 50 supply in 265.00 seconds on
average. Release did so in 246.17. Completed field value at five minutes
rose from 1,072 to 1,193 minerals plus gas, below release at 1,572. This
metric includes Queens. It differs from the unit count below. First
mobile ground defense took 140.84 seconds versus 106.11 on release.
All nine ordinary Acropolis runs with the experiment off reproduced
the release host traces exactly.

All 18 unchallenged named starts maxed and all spent time capped. Average
capped time rose by 6.0 seconds relative to ordinary starts. Twelve pairs
had matching spawns and none had matching recorded multiplayer lobby
seeds. See `~/sc2-local-arena/eval-loop/runtime/checks/lanes-1049/report.md`.
The book remains a drill option. No ladder profile selects it.

## Where worker production stops

The [opening comparisons](SITUATION-TRAINING.md#test-unchallenged-macro-to-200-supply)
now include the first five minutes of the frozen production advisor corpus.
Of 1,211 verified games, 1,162 had both players tracked through five minutes.
The nine opening rules matched 146 held-out player sides and 606 training
sides. These are early build choices. Check unit mix before drawing a
conclusion about a particular producer.

The local controller starts a worker when the first safe expansion is
within one worker cycle of completion. Previously only later bases had
a staffing forecast. On two completed bases it can train workers during
an independent unit unlock followed by a building. The ledger protects
the next purchase from fallback spending. Linked jobs such as an SCV
producer morph keep their group schedule. An expansion hold leaves room
for a worker while the base remains more than one mining cycle away.

On the same 18 five-minute active starts, five Protoss runs spent
less time capped and one held steady. Total new Probes rose from 148
to 158. Sampled idle
Nexus time fell from 129.8 to 106.3 hall-seconds per run. Mean field
value across all 18 rose from 1,193 to 1,224. First mobile defense was
unchanged. The fixed 50-supply audit stayed at 134 of 228 exact orders.
A broader worker rule moved one Robo from 28 to 29 and cost 26 supply
in a ten-minute PvP run. Keep workers out of that building hold.
A PvT third Nexus counted as missing at
50 was issued at 51, earlier on the clock than its old order at 50.

Through 5:00 the median matched PvZ pro side completed 34 Probes in
21 held-out 2025/26 examples. The two trials made 26 and 27. Pros
typically put the third Pylon ahead of the third Nexus. Our order is
still reversed. In TvZ all 15 recent held-out Reaper expands produced
Hellions, while both trials committed their Factory pad to a Tech Lab
and made Tanks. An experimental Reactor implementation did start Hellions
on both maps, but aggressively prioritizing add-ons cost 5.3 supply per
Terran game across six starts. That policy was rejected.

In six ten-minute active Protoss starts, final supply improved in three,
fell in two and held steady in one. The two PvZ starts finished at 198
and 200, up from 193 and 165. One PvT start still finished at 180.
All 18 quiet book runs reached 200. None passed zero capped time.
Mean capped time rose from 47 to 50 seconds. Twelve starting locations
matched and every multiplayer seed differed.
See `~/sc2-local-arena/eval-loop/runtime/checks/flow-1121/report.md`.
These results apply to local openings. The ladder profiles are unchanged.

## What the original drills showed

On Acropolis with an idle opponent, all 36 release starts maxed. Only
the six Zerg rush starts had zero time capped. The 18 standard starts,
including pinned Random, matched 47 of 228 supply milestones. The other
49 were early, 41 late and 91 missing. The pinned starts share race
policies and should not be treated as independent games.

The first Protoss cap lasted 9.94 seconds on average but never coincided
with a funded open worker slot. Terran had 28 to 32 such loops. Zerg had
212 to 216 with Larva. In all six standard Zerg starts the Pool came before
another Drone after the first Overlord arrived. All 42 matched pro
openings issued a Drone after delivery before the first Pool foundation.
The pro sample was selected by early worker and supply orders. It does
not settle what to do under a rush.

In 18 five-minute pairs against an active difficulty-1 computer, two
map and seed combinations covered each of the nine named openings.
The score uses the last required ordinal in each step. A supply trigger
is the earliest permitted supply. A later order can be appropriate if
its prerequisites or funding are unavailable. Read the separate
frontier evidence for intent and non-supply decisions.

| Measurement | Release control | Local book trial |
|---|---:|---:|
| Exact supply matches | 49/228 | 131/228 |
| Missing by cutoff | 93 | 41 |
| Mean seconds capped | 22.06 | 25.22 |
| Mean capped seconds with a funded open slot | 10.22 | 11.55 |
| Mean seconds to exceed 50 | 246.17 | 268.01 |
| Mean supply at five minutes | 69.39 | 60.56 |
| Mean workers including orders | 35.11 | 40.50 |
| Mean field units | 18.89 | 8.78 |

Field units are completed mobile armed units excluding workers and Queens.
This count does not measure army value. Of the 131 matches, 18 came
from the original provider rule and two occurred during fallback. A
purchase can match the reference even when the controller chose it for
a different reason.

With the option off, all nine Acropolis pairs had identical observed
command streams, purchase receipts, checkpoints and five-minute outcomes.

**Keep this trial off the ladder.** It restores more orders, including
the Stargate and Oracle, Tech Lab and Stim, and Warp Gate research.
The original trial did not use converted Warp Gates. The controller still
concentrates on the first pending job. It may substitute workers while
waiting or fall back to normal spending. Lair and Reactor steps still
lack reliable execution. Check which other ready jobs could run while
protecting the next slot and payment. Require fast defenders and full
economic output as well as the zero-cap check.

The local replay evidence is under
`~/sc2-local-arena/eval-loop/runtime/checks/jobs-0949/report.md`.
The same directory contains the port audits, pro sample, purchase
receipts and first-return review. SmoothBrain split all 12 opening
workers immediately in 21 reviewed starts. In 135 of 192 pro starts
there were two or three early gathering commands. Copying either
pattern did not solve our cap problem. The frozen building advisor
predicts categories and cannot choose exact gathering assignments,
producer slots or mineral return times.
