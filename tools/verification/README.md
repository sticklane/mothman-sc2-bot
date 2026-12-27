# Controller contracts

Run `bash tools/verification/verify.sh` inside an isolated test snapshot.
Every checker runs even if an earlier one fails. The interrupted move,
Lock On and worker withdrawal models describe experiments. The script reports their disagreements and
treats a broken proof as a failure. Add `--strict` to require production
agreement with all three experiments.

Follow one command through the controller when a drill fails.

1. Record what the squad asked for, which tags were selected and what went out.
2. Check which timers, targets or reservations changed before the next observation.
3. Reduce an impossible transition to a controller test that fails on the old build.
4. Prove the rule over the relevant state and inputs. Compare executable
   predictions with the production functions, including denied and partial orders.
5. Replay identical observations to find the first changed command.
   Use fresh paired drills to measure whether that command helped.

A proof about the order history cannot say when to stop covering a retreat.
Keep observations of actual movement, shots and survival separate from
controller bookkeeping.

## When a construction job ends

Run `lean BuilderReuse.lean` from this directory. The proof requires a
single SCV order with the construction ability of a living, grounded,
completed allied building. A target tag takes precedence over an exact
center. A lowered Depot still witnesses the original Depot order.

The [Rust checks](../../crates/mothman/tests/builder_reuse_contract.rs)
exercise 4,800 combinations through the production and supply observers.
They also cover a conflicting tag and point, a wounded builder under fire
and overlapping construction. The proof covers completion evidence.
Safety, placement, command admission and income are separate checks.

## Saving for upcoming purchases

From `tools/verification`, run `lean Escrow.lean`. For each resource,
[Escrow.lean](Escrow.lean) proves the minimum balance to hold now is the
largest shortfall across the ordered deadlines. Both spending and income
are cumulative. Later income cannot cover an earlier bill. The proof also
covers a bank already below the hold. An order using none of that resource
can proceed without increasing the shortfall.

[Rust tests](../../crates/mothman/tests/economy.rs) compare the calculation
to direct payment at two deadlines over 20,250 small cases. The planner
supplies the order, income estimates and deadlines. The proof uses natural
numbers and assumes those inputs are correct. Producer availability, SC2
receipts and how well the bot chooses its goals are separate checks.

## Forecasting supply for shared production

From `tools/verification`, run `lean Supply.lean`. The proof covers the
gas and slot limits for substituting advanced units in a predicted round.
The Larva partition also checks that one Overlord, the missing Drones
that fit, and both types of army order use each forecast slot once.
It assumes the arithmetic fits in a Rust `u32`. It does not predict the
arrival of Larva, minerals or supply.

For independent queues, the same file checks when the next base stays
unaffordable as the bank rises to the supply price. The test includes
the equality boundary and saturating addition. It assumes a fixed income
estimate for one worker cycle. The planner updates that estimate each frame.

`lean --run Supply.lean` emits 3,125 cases with columns for slots, basic
supply, advanced supply, gas, cost and total demand. The Rust test
`advanced_orders_replace_exactly_one_funded_slot_each` checks the same
grid against one purchase at a time. The opening tests also check
partially trained units, worker goals, tech, gas and expansion reserves.

## When a deployed gun covers a retreat

At loop 92 of a three-front drill, the enemy Tank disappeared from vision.
Our squad stayed in retreat. The deployed Tank could hit the visible
enemy Marine, so a covering volley turned all seven withdrawing Marines
toward it. None were in range. Six received another Move at loop 100.

[Screen.lean](Screen.lean) separates eligibility from batching. In this
branch a withdrawing ground shooter can join the volley only when ready
and in reach. The gun gets its own order. The main army suppresses a
separate click for a lone ordinary escort. That last step explains 18
differences in an initial 256-case comparison that assumed every
eligible unit would receive a command.

Run `racket tools/verification/check-screen.rkt` in a test snapshot.
It checks the target and exact tags against the live squad planner for
all 1,458 combinations of six Marines (idle, withdrawing while reloading
or withdrawing ready) and two target distances. The proof covers
selection in the model. The comparison assumes one visible ground
target, no hazard, enough budget and a deployed Tank in range.
With several enemies, eligibility to shoot one does not guarantee
the final focus target is in reach. Check actual orders and subsequent
weapon cooldowns in the drill before inferring a shot.

## When a shot interrupts a retreat

In a three-Adept drill two defenders moved at loop 152, attacked at 160
and requested the same move at 168. The camera stayed on the fight and
the batcher had 68 events left. The old destination was still in the
duplicate filter. Both defenders kept attacking.

[Interrupt.lean](Interrupt.lean) models one repeat inside the duplicate
window. An immediate attack changes the active order for each selected
unit. A queued or denied click preserves it. A fresh attempt still needs
event budget and must pass the live order check. The proof assumes the
action was admitted by the batcher. Actual game acceptance and movement
are separate observations.

Run `racket tools/verification/check-interrupt.rkt --strict` in a test
snapshot. The checker exercises both move, attack, move and attack, move,
attack across 256 cases. It varies selection overlap, queueing, budget
at the middle and final clicks, and whether the live order already
matches. At c232a278 five cases missed a move. They cover all the tested
overlapping selections with an immediate paid shot, an available retry
and no matching live order. These cases do not estimate game frequency.

Clearing the old point on a paid shot and invalidating its exact
signature for the affected tags brought all 256 cases into agreement.
In two 960-loop worker raids the guards then moved 47 and 15 times
instead of 26 and 11. Surviving workers dropped from 8 to 7 and 14 to 12.
Keep this contract experimental until the tactics controller can choose
when to stand and fire. Reproduce with `tools/eval-loop/branch_drill.py`
using `--adepts 3 --shade --from-release --guard-start front --horizon 960`
and seeds 1873013 and 1155284125. Add `--guards-first` to measure
survival when the enemy focuses the defenders.

## Squad withdrawal

A Roach squad sees a second base four frames after starting a retreat from sieged tanks. In the old controller the alternate target could override the withdrawal in retreat mode. In commit mode the withdrawal won. With the same observations the squad switched every four frames and reset its state timer each time.

The registry now decides whether to release the withdrawal before choosing a mode. The alternate route can release an existing withdrawal outside the siege clearance distance when stealth, tank assembly, caster retreat and loss trends allow it. A fresh collapse can still start a withdrawal. The controller regression in [w40-squad-cohesion-test.rkt](../../tests/w40-squad-cohesion-test.rkt) varies distance, tank count and reserves. It checks state and entry time, then moves one squad clear and checks which base it attacks. The existing cannon test guards against trapping a squad in retreat.

## Check a change

From the repository root, with Racket and Lean installed, run

```sh
racket tools/verification/check-squad.rkt
```

Elan reads the version in [lean-toolchain](lean-toolchain). The checker reads the Racket forms in [squad-registry.rkt](../../lib/tactics/squad-registry.rkt), compares the generated section of [Squad.lean](Squad.lean) and invokes Lean with warnings treated as errors. If a change is intentional, run

```sh
racket tools/verification/check-squad.rkt --refresh
jj diff tools/verification/Squad.lean
racket tools/verification/check-squad.rkt
```

Review any new predicate and its mapping in the reader. Refresh only regenerates the definitions. Preserve a failing example in the production controller tests. After the project audit, run the regression in an isolated test snapshot with

```sh
bash tools/racket-lane-test.sh withdrawal --raco-test tests/w40-squad-cohesion-test.rkt
```

## What the proof covers

- For every ordinary field mode, a forced withdrawal rules out commit. This holds across any finite sequence of ticks where withdrawal stays active. A retreat stays a retreat unless the outnumbered defense rule takes priority.
- The proof checks both sides of the decision. An eligible, exposed, unrecovered squad with an active withdrawal inside the siege boundary stays back during minimum dwell under ordinary defense. A clear redirect can commit from retreat when the recommendation agrees and higher priority defenses are inactive.
- The model extracts the release and latch conditions and the leading rules for each of four modes. Lower priority choices can return any mode. Time, distances, recovery, recommendation and the prior latch are inputs. The proof assumes the reader translates these expressions correctly. It excludes earlier role and endgame overrides, timer persistence, command delivery and the tactical quality of a choice. The Racket tests exercise concrete observations and persistence.

## Camera rotation

Run `racket tools/verification/check-camera.rkt` to check [Camera.lean](Camera.lean). The reader checks the budget predicate and the minute length against their Racket forms. The correspondence between these forms and the Lean definitions is manually reviewed.

At 62 jumps per minute the scheduler allows ten jumps in the initial burst, sets aside four for emergencies and replenishes one every 28 game loops. For every stretch ending with a proposed jump, count both endpoints. The amount above the burst must fit the elapsed time at the sustained rate. The history covers the last minute. If an emergency or another kind of jump exceeded this pace, the next field transfer can resume after one full interval. The existing hard cap, visibility, priority and dwell rules still apply.

The proof shows that either admission path preserves the bound on each previously compliant stretch, starting from one jump. This leaves at least four slots in a minute of paced rotations. Other kinds of jumps can spend the reserve. The proof also bounds how long this gate alone can hold a request after the last jump. It does not prove that any particular bid wins.

[Field exchange tests](../../tests/field-exchanges-test.rkt) exercise the scheduler over three minutes of two to five concurrent fights, with and without pending work, balanced and unequal priorities, and a burst of emergency visits. They check both camera gaps and time between visits to each individual location.

## Lock On and command delivery

The production planner can start a Cyclone tether and its full cooldown when it proposes a cast. In the smallest example, the bot proposes Lock On against target 31. The command never leaves the planner. The tracker immediately reports target 31 with 135 loops of cooldown. That can change the next movement order on another camera visit.

Run the comparison in a test snapshot with Racket and Lean. The first command reports differences. The second exits with a failure on any difference. Until the tracker changes, expect the strict check to fail.

```sh
racket tools/verification/check-lock.rkt
racket tools/verification/check-lock.rkt --strict
```

[LockOn.lean](LockOn.lean) defines the proposed contract for one caster and one requested target.

| Current state | Evidence | Next state |
| --- | --- | --- |
| Any | Planner proposes a cast | Unchanged |
| Idle | Already firing on a marked target | Watch, suppress a redundant cast |
| Any | Caster and target in final Lock On command | Pending |
| Pending | Intact contact, target mark and matching engagement or attack order, 1 to 8 loops after emission | Active |
| Pending | Broken contact or 36 loops elapsed | Idle |
| Watch | Lost mark or broken contact | Idle |
| Active | Lost mark or broken contact | Cooling, keep any remaining cooldown |

Lean proves that no sequence of proposals, automatic fire and observations can start a tether or its cooldown from idle without emission. It checks the confirmation window, pending timeout and release on lost contact. Cooling represents a record with its target cleared. The model abstracts away countdown arithmetic, camera selection and later reuse of the caster. The 8 and 36 loop windows are trial parameters.

[The checker](check-lock.rkt) asks Lean for expected results and actually calls the Racket planner, observation update and tracker. It varies time, emission, target mark, caster death and four order or engagement patterns. Each case starts fresh. The emitted cases can call a tracker implementation that exports `record-cyclone-lock-issued!` with tracker, actor tag, target tag and frame. Without that hook, the two paths are indistinguishable to the current planner. This comparison covers observable state after one observation. It cannot establish equivalence for every trace.

The planner at 79d919f30d48 disagreed in 218 of 224 constructed cases, including all 112 dropped proposals. These cases deliberately stress the boundary. They do not measure incidence in games. An experimental implementation agreed on all cases. Across 13 paired multi-front drills with matched starts, it improved accepted manual casts from 6 to 13 out of 29 attempts per build. It won 33 of 52 positions against 34 for control. The sample includes repeated starts. Keep the experimental movement and suppression changes out of play until tested separately.

A target mark does not identify its owner. In 793 archived manual requests with follow-up observations, 66 of 94 accepted casts and none of 699 rejected ones had both a matching caster and a marked target within the next two four-loop observations. Check direct action results before relying on this proxy. A missing observation can hide a successful cast.

## What to borrow from Anthropic

[Anthropic and Theorem](https://www.anthropic.com/research/formal-verification)
turned executable fuzz tests into safety specifications. Rocq checked the
proofs against a model of compiled RISC-V programs and Linux. Their
[appendix](https://assets.claude.com/6867eadf760258fa8b42a504600cd3c036d16358.pdf)
spells out the assumptions. [Rattle](https://github.com/anthropics/rattle)
is a separate language with preconditions and postconditions in AnTT.
Its authors warn against production use.

Keep Racket in charge of the bot and [Lean](https://lean-lang.org/doc/reference/latest/ValidatingProofs/)
in charge of proofs about small state machines. Start with a failing
sequence from a test or replay. State which observations the controller
can trust. Feed the same sequence to the model and production functions.
Compare outputs and persistent state after every step. Save the first
disagreement, including the preceding state. Check whether a missing
rule belongs in the model or the controller before changing play.

## From camera choice to the next retry

Run `racket tools/verification/check-delivery.rkt` inside the test
snapshot. [Delivery.lean](Delivery.lean) tracks one actor's army key,
spare key and retry timestamp. [The driver](check-delivery.rkt) applies
the model to four Tanks sharing a controller and a hotkey with a Marine.
It calls the real camera scheduler, selection batcher, outgoing command
recorder and Tank timer update. The input is a mode request, even on
ticks where normal tactical planning would wait.

| Event | Rule to check |
| --- | --- |
| Camera jumps | Use the fixated view before the jump to select new actors. |
| Army box changes | An excluded Tank can still belong to a saved wing. |
| A spare key is saved | Its new members must be visible members of the local army box. |
| Engineering Bay takes key 8 | A remote Tank with no other key loses access immediately. |
| Tank disappears | Drop both bindings. Keep the last attempt time. |
| Partial selection | Only requested Tanks in the outgoing mode command advance their timers. |

At loop 172 with no Tanks initially bound and the camera starting at
90, 90, Tank 3 left group 1 but stayed on key 8. A single flag for group
membership would miss why a later remote command is legal. The proof
covers any sequence of unseen ticks from an unbound state and any
sequence of denied orders. It also checks death, exclusion, remote
eligibility and timer advancement.

The driver tries both deployment directions, all 16 initial Tank
subsets and both camera origins, with and without an Engineering Bay
appearing at the first site. These 128 histories of 32 ticks give
16,384 actor checks. In one run, 960 batches split and 32 offscreen
actor orders relied solely on a spare key. The Bay took the only key
away from a remote Tank on 16 requests. The checks require examples
of each path.

In the paired example at loop 188 the camera is elsewhere. Tank 3
receives the order if key 8 still holds the wing. When the Bay claims
that key, the same request omits Tank 3 and preserves its retry time.
Both histories pause requests for Tank 3 from loops 172 through 184.
Without the pause, duplicate suppression hid a deliberately broken
selection check in which the controller trusted the previous binding.

To test the checker in disposable copies, let a camera jump authorize
destination actors, save a whole army as a local wing, accept the previous tick's
binding after the Bay takes the key, or update the retry timer for every
proposal. Each change must fail.

The driver observes which boxes were saved and which orders survived
the budget. It checks eligibility against the prior state and reads the
outgoing actor list independently of the receipt cache. It allows the
controller to withhold legal orders. This does not establish that every
eligible actor gets a turn. The observed Tank mode stays fixed.
The only building reassignment in the driver is key 8. It does not
verify Tab costs, SC2 acceptance or combat quality.

### Next contracts

1. Track the active subgroup and Tab cost when production and an army
   order compete for a limited number of actions in the same tick.
2. Separate emission, SC2 acceptance and observed effect for Lock On.
   Match actor, ability and target. Preserve a dropped request and an
   accepted cast with a missing follow-up observation as separate tests.
3. Check starvation under a stated supply of free action slots and a
   bound on competing emergencies. A repeating state with a pending
   request is a useful counterexample. Replay it with the live budget
   before changing priorities.

Use pro comparisons and paired drills for questions like whether a
Tank should keep covering a retreat. A safety proof can rule out credit
for an order that never left the bot. It cannot rank tactical choices.

## Two mineral lines under air attack

Run `racket tools/verification/check-air.rkt` from the repository root. The checker reads the air exception from the rotation branch of the production controller. It compares all 64 combinations of six Boolean inputs with [AirRelease.lean](AirRelease.lean). Changed branch shapes and unknown predicates stop the check.

The first sighting can trigger evacuation. A hit on the town hall can then justify returning workers if the aircraft is safe to wait out and there is no safer transfer. While an evacuation is active, a recent worker hit or an unresolved threat count blocks this exception for as many observations as either condition persists. A known single attacker and healthy workers allow release when the other conditions hold. A worker hit alone does not establish which unit was targeted because an attack can bounce.

A separate branch keeps the raid active. After the first group response interval, it reassesses each miner even if the aircraft has stopped firing. With no safer transfer available, an eligible miner can return while the others keep their reservations. The checker combines the two production guards for the base and worker and compares 2,048 input combinations. The proof rules out this return for an unresolved threat count, an early retry, an identified target, unavailable weapon timing or a potentially lethal sequence. The damage estimate includes a ready volley and subsequent shots over the group and individual retry intervals.

The proofs cover the two permissions independently. They assume the sensor values, common guards and reservation bookkeeping are correct. Other release paths, projected damage, movement estimates, command execution and income are outside the proof. [Controller tests](../../tests/mineral-melee-breach-test.rkt) exercise all three races through evacuation, release and another dive, including a second attacker leaving vision. Check paired SC2 drills for hall focus, worker focus and a change of target. Inspect worker losses even when the net income threshold passes.

## Return to mining after an escape

A delayed camera visit can find a worker idle after its Move finishes.
Run `racket tools/verification/check-deposit.rkt` in a test snapshot.
[Deposit.lean](Deposit.lean) models a worker with two possible mineral
patches. Both approaches are clear. Only the nearer patch has a shooter
covering the return to the hall.

The model proves that stopping cannot turn a rejected trip into an ordinary
mining assignment. A safe alternative wins over an emergency mineral walk.
That exception requires an idle worker, no safe alternative and an exit from
every shooter covering the return leg.

[The comparison](check-deposit.rkt) runs the Racket planner on 160 scenes
with five health values, two orders, two optional patches and two optional
Stalkers. It checks the actual Gather target or absence of an order. The
same Gather command can start an escape or a mining trip. These checks
cannot distinguish the two by command alone. The assumptions about damage,
geometry and visibility are specific to the fixture. Recheck camera timing,
delivery and subsequent exposure in recorded observations and SC2 drills.

## When a squad spends a minimap click

A camera move may leave a selected group unavailable for one or more steps. The planner can reserve its click immediately to avoid proposing it twice. Once the attention controller finishes, a rejected proposal must leave the prior cooldown, aim and queued waypoints intact. Otherwise the group can spend its whole attack interval waiting for a command that never went out.

Run `racket tools/verification/check-minimap.rkt` from the repository root. [Minimap.lean](Minimap.lean) proves that rolling back in reverse order retains the same final snapshot as accepting only dispatched snapshots in chronological order, for any finite sequence per squad. A rejected click alone cannot change whether the next step clears the cooldown.

The checker compares the production matcher with Lean on all 256 input combinations. One overlapping actor counts as a spent group click. Ability, queue mode and point target must agree. Both coordinates must match the original point together or the minimap grid together. The checker also exercises the live reservation and rollback functions on all eight admission patterns for three proposals with and without an existing route.

[Anthropic and Theorem](https://www.anthropic.com/research/formal-verification) derived specifications from executable tests and checked proofs against modeled machine behavior. Here we model only the decision to retain a proposed snapshot. The proof assumes accurate snapshots and command matching. The Racket checks sample that connection. A dispatched command means the controller emitted it, with no guarantee SC2 accepted it or that the maneuver wins. Run the worker interception, rotation and minimap admission tests to check the camera and actual dispatch timing.

## Combat credit at simultaneous fights

The main army can occupy several places while its center lies in empty terrain. A squad-wide loss window must credit a confirmed enemy death at any of its fights exactly once. The squad also needs the first exchange when fighting begins during staging. The decision to force withdrawal remains gated by the squad state.

Run `racket tools/verification/check-exchange.rkt` in a test snapshot. [Exchange.lean](Exchange.lean) checks that an unconfirmed death, a still-present unit or a tag outside all observation areas earns zero credit. Overlap cannot multiply a kill. It also checks the staging and exchange rules for one continuous encounter with no earlier latch, expiry or strategic overrides.

The checker runs 144 cases through the tactics engine. They combine three squad layouts, three ship locations, death reports, a ship still visible, friendly losses and the transition from staging to attack. It compares the four-second damage and six-second kill totals for a full-health ship and the resulting emergency withdrawal. [Local combat tests](../../tests/local-combat-loss-test.rkt) also cover partial damage, Stim, stale positions, observer support and three to five fronts. The proofs assume correct observation areas and reported deaths. The decision still uses a squad-wide total, so a favorable fight may mask a loss elsewhere.

## Can the group keep firing after a target dies?

[Handoff.lean](Handoff.lean) models the final decision in
`keep-field-volley?`. A nonempty group in a favorable field exchange is
about to kite beyond the last ranged opponent. Each shooter must have an
attack order and be in range. If a shooter still names the previous
victim, a local kill report can bridge the gap unless its order names
a different target. Remove that report while the stale engagement
persists and the group can move again. The proof assumes the caller has
already checked the forecast, the waypoint and emergency overrides.

The model gives a counterexample to a stronger rule. When the gun is
engaged on the live opponent and its order names a different unit, the
group can still hold. The controller checks conflicting orders only
during transfer from a dead target. Check both `engaged` and `target` in
a drill trace before blaming a missed shot on that discrepancy.

Run `racket tools/verification/check-handoff.rkt` in a test snapshot.
The checker compares 1,024 pairs of decisions with the Racket function
using two Marines. It varies orders, engagement, the death report,
weapon reach, the second shooter's readiness to attack, contact count,
enemy type and destination. The second observation clears the report.
The proof covers the modeled decision for arbitrary groups. The samples
check the connection to the controller. Neither establishes that holding
will save workers or that the game produces every input combination.

## When one retreat covers two fights

In a four-front drill five Roaches were firing on three Stalkers. The
reinforcement group also included two other fights. At loop 64 the camera
left and a short group move cancelled the next volley. The destination
was close enough to bypass the check used for long moves.

Run `racket tools/verification/check-volley.rkt` in a test snapshot.
[Volley.lean](Volley.lean) models a short group move reaching the selection
filter for one ranged attacker. An independent contact can keep firing
during reload while its target remains in range and its own forecast is
favorable. A change of forecast, lost range or return to one contact lets
the next withdrawal through. The model assumes that the proposed move is
otherwise admitted. It excludes emergency overrides, rallying, point
targets, recent kills and support from another shooter in the same fight.

The checker compares 384 selections against the production filter. It
varies the order, number of contacts, both forecasts, reach, readiness,
target and withdrawal flag. [Controller tests](../../tests/field-exchanges-test.rkt)
exercise the full group and explicit disengagement. The proof cannot
establish that the forecast was right or that the group should hold
the position. Compare actual losses and objectives in paired SC2 drills.

## Why another camera visit can fail to help

In a four-front Zerg drill, an experimental retreat policy asked two
Hydralisks to move at loops 32, 40 and 48. The camera was already there.
The selection batcher denied all three requests. At loop 92 a proposed
Move covered two Roaches and a Hydralisk from another fight. The target
was about 7 and 8 map units from the Roaches and 147 from the Hydralisk
by straight line. Earlier orders covered 5, 4, 5 and 5 units. Adding
this Move would have brought the average down to 22/5, below the
required 4.6. The batcher denied it. Granting every blocked retreat
would risk moving distant units to the wrong fight.

Run `racket tools/verification/check-retreat.rkt` in a test snapshot.
[Retreat.lean](Retreat.lean) tracks the number of combat orders, total
units ordered, small orders and last small order time. It proves that
with fewer than three prior orders, any sequence of ordinary requests
for two or three fighters leaves those counters unchanged. Even one small
order in three exceeds the 32% ceiling. Waiting only helps with spacing.
Once both ratios permit the order, 48 loops since the last small order
suffice if all other checks pass.

The checker builds histories by issuing real orders to the
[selection batcher](../../lib/fairplay/selection-batcher.rkt). It compares
both decisions and all four fields after each request in 312 pairs,
including exhausted action budgets. It also reproduces the five denials
using the recorded order sizes and times. A synthetic six-unit Move at
loop 96 makes the same three-unit retry eligible at 100. This tests
recovery. Sending filler commands to meet the average would defeat the
purpose of the rule.

This contract begins after locality and selection checks. It assumes
at least eight fighters, ordinary combat Moves and no special exemptions.
The proof uses exact ratios. The checker samples production floating
point arithmetic and uses synthetic positions. It cannot tell us whether
retreat saves units. When comparing policies, record proposals and
issued orders separately and replay both controllers on both captures.

## Siege Mode and partial group selection

A Tank was outside the camera and had no hotkey at loop 140. The bot
requested Siege Mode and started the 36-loop timer even though the
attention controller withheld the order. When the camera arrived at 144
the Tank could move but the timer prevented deployment. The corrected
controller issued Siege Mode at 152 on the same recorded observations.

Withdrawal had the same failure in reverse. Two Tanks were asked to
unsiege at loop 140. Only the first was in the control group. The old
planner started both retry timers. In the
[controller test](../../tests/siege-admission-test.rkt) the second Tank
can now retry at 144 while the first waits until 156. Receiving Siege
Mode instead of Unsiege cannot consume that retry.

Run `racket tools/verification/check-siege.rkt` in a test snapshot.
[Siege.lean](Siege.lean) proves that any sequence without a matching
actor and ability leaves that Tank's modeled history alone. Given a
matching order and a monotone clock, the three modeled timers allow
deployment again after 36 loops. The line's shared leapfrog clock advances
only when at least one Tank assigned to that wave receives Unsiege.

The checker compares seven per-Tank fields and the shared clock across
1,024 cases. Each Tank has seven request paths plus no request. Each of
the four possible actor and ability pairs can be present or absent.
The model assumes one request per Tank per tick and accurate outgoing
command records. Contact observations, eligibility decisions and SC2
acceptance are outside the model. Standalone planning without the
runtime collector treats the proposed batches as issued.

## Covering a retreat after a camera switch

At loop 164 the main army was retreating. At 168 the camera visited
reinforcements. Their pass selected a main army Tank by tag but checked
the reinforcements' squad ID when deciding whether the main army was
retreating. A Marine inside minimum range triggered Unsiege even though
an enemy Tank was still trading shots from 12.4 tiles away.

Run `racket tools/verification/check-cover.rkt`. The checker reads the
view choice and two guards from the controller. It compares them with
[Cover.lean](Cover.lean) in 1,024 combinations. With an owner lookup and
a main army view, switching focus alone cannot change this hold decision.
A visible attacker in mutual range can keep the gun deployed despite a
second enemy in the blind spot. Once dwell allows release, the close
enemy alone cannot keep a retreating Tank deployed.

This model takes visibility, weapon reach and the dwell decision as
inputs. It assumes the squad view is current. It excludes later order
selection, expiry and execution. The [Tank tests](../../tests/siege-admission-test.rkt)
exercise actual ranges, cloak, fog and both camera directions.
[Squad tests](../../tests/squad-abilities-test.rkt) cover another effect
of using the correct owner. A Lurker already burrowed when tracking starts
can leave the last remote command for nearby escorts while it has a target.

## A retreat at a different fight

Five Marines and a Tank were defending against a Banshee when the main
army withdrew elsewhere. At loop 184 the camera reached the escort.
The local forecast favored fighting, but the Marines were just outside
weapon range. The old controller moved all six away. On the same inputs
the new controller targeted the Banshee with the five Marines.

The escort can take one movement beat to reach a lone visible air
attacker if the withdrawing squad is elsewhere. An evacuation, a local
withdrawal or a losing forecast still takes priority. This rule uses
the same range and weapon checks as the reinforcement rally.

Run `racket tools/verification/check-escort.rkt` in a test snapshot.
[Escort.lean](Escort.lean) models the choice to issue a targeted attack
before the first volley. It proves that a remote retreat preserves the
local decision and that nearby withdrawals, evacuation, lost vision
or excess distance rule out this attack. The checker exercises all
1,024 combinations of ten flags in a two-front Racket fixture. Only
one combination permits the attack. It checks the target and all five
attackers. The [regression test](../../tests/field-exchanges-test.rkt)
also checks the six-unit Move during an evacuation or nearby withdrawal.

This contract assumes independent contacts and no immediate shot,
artillery or hazards. It checks a tactical batch. Camera admission,
the duration of a chase after the order, and combat outcomes require
separate evidence. In particular four Marines can lose to a full-health
Banshee even when the local forecast recommends committing.

## Workers returning after a raid

In a trial controller for the three-Adept mineral defense drill, four
SCVs received Gather at loop 144. Eight loops later the planner sent a
group back to attack when the Adepts stopped outside the mineral line.

`Withdrawal.lean` models a visible ranged group at a single base with a
guard in range. Once the attackers withdraw, any number of pauses by
the same group must leave the recall intact while the base stays clear.
A new attacker cannot inherit that decision. A real threat to the base
ends it immediately. The next decision still has to pass the ordinary
worker availability and exposure checks.

`check-withdrawal.rkt` compares 256 short histories against
`worker-defense-plan`. It varies prior recall, enemy identity, outward
motion, threats to buildings, patches or another miner, a returning
worker's mining order and re-entry into the base. Each case ends with a
pause to expose stale state. The proof covers the abstract transition.
The traces sample the mapping from game observations. Both leave the
choice of defense radius, command delivery and survival to drill tests.

The live planner keeps supporting a nearby guard in seven cases where
the experiment would recall the miners. Releasing workers when the
model requires defense fails the check even without `--strict`. The
input number uses bits 0 through 7 in the order listed above. Bit 1
means the group was replaced. Each bit combination is a constructed
case, so the disagreement count cannot estimate frequency in matches.

The trial planner matched all 256 cases. In self-play the recall change
alone passed one of four drills against two of four for the original
on the same starts and seeds. With an earlier worker pull it passed
three of six against three of six and gathered 275 fewer minerals.
Keep the proposal experimental. A follow-up should distinguish a guard
that can retreat alone from one that will die if the workers leave.
