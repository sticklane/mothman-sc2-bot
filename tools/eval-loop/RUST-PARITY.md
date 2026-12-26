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

## What the drills showed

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
Conversion and warp-ins are separate actions. The controller still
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
