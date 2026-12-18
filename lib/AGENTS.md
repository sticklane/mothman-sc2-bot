# Mothman SC2 Bot Code Layering & Architectural Rules (`lib/`)

These rules govern all production bot code under `lib/` (and its entrypoints under `bots/` and `sim/`). Every change must preserve strict downward dependency flow, single-authority ownership, pro-data/physics generality, and Gate 0.5 compliance.

---

## 1. Strict 5-Layer Architecture (Downward DAG Only)

Lower layers MUST NOT depend on higher layers. Cross-layer shortcuts, duplicated scans, and parallel authority paths are forbidden.

### Layer 0: Wire Protocol & Action Governor
- **Modules:** `lib/sc2-protobuf-ws.rkt`
- **Owns:** SC2 protobuf observation/action encode and decode, live game-data capability parsing (including `CloakState=4` `CloakedAllied` and SC2 `4.10` vs. `5.0+` ability/upgrade availability), spam/backoff deduplication, and continuous value/cost APM governing under a single max-APM cap.
- **Rules:**
  - **Zero hardcoded APM thresholds or tier ceilings** (`HARDCODED_APM_TIERS=0`). Action prioritization must use continuous value-per-event-cost scheduling and live EMA reserve, never fixed tier percentages or static token floors.
  - Keep wire-governor and translation hot paths `O(K log K)` or better (never `O(K^2)` selection loops over per-frame candidate lists).
  - Never place macro, build-order, or opponent/map-specific strategy logic in Layer 0.
  - Preserve each transport's chosen escape point through mixed camera and minimap orders. Retain normal squad batching for formation moves. Test opposing escapes in one squad at the wire, including an unchanged shared target and a limited offscreen budget.
  - Reserve minimap starts within a step. Commit cooldowns and reset route counters only for matching emitted orders. Test a rejected move, the next free slot and the cooldown after success.
  - Preserve producer preference when a budget admits only part of a training batch. Test repeated and out-of-order tags through raw commands. Choose safe local worker vacancies among equally accessible Larvae in Layer 2.
  - Each funded train consumes one raw command per production slot, including one per Larva. Price each command before admission, including a Reactor follow-up. Test the wire output with limited events and a partly bound group. Offline action summaries can expand one selection into several rows.
  - Test local orders and both clicks of a remote transfer under sustained camera contention. Only a continuous request for the same idle worker and destination can earn a delayed visit. Restart the wait after selection and preserve fixation, dwell, emergency priorities and the budget for a return jump.

### Layer 1: Unified Frame Perception Layer
- **Modules:** `lib/perception/frame-perception.rkt` (`#lang racket/base`, leaf module), `lib/perception/frame-perception-typed.rkt` (`#lang typed/racket/base`, zero-chaperone `#:opaque FramePerception` facade)
- **Owns:** A **single `O(N)` pass per game frame** producing one immutable `frame-perception` snapshot:
  - Pre-classified ally/enemy unit and building partitions (`ally-combat-units`, `ally-workers`, `ally-queens`, `ally-spellcasters`, `ally-detectors`, `ally-transports`, `ally-injured-transfuse`, `ally-ths`, `enemy-combat-units`, `enemy-detectors`, `enemy-cloaked-or-burrowed`, `enemy-ths`, etc.).
  - `O(1)` counts by symbol (`ally-counts`, `ally-in-prog-counts`, `ally-total-counts`, `enemy-counts`), tag lookup maps (`ally-by-tag`, `enemy-by-tag`), `ally-army-supply`, `has-home-economy-base?`, and structural `cache-signature`.
  - Pre-indexed `4.0t` fixnum-keyed spatial grids (`ally-ground-grid`, `ally-all-grid`, `enemy-ground-grid`, `enemy-all-grid`) and shared spatial queries (`fp-grid-for-each-within`, `fp-grid-count-within`, `fp-grid-nearest`, `fp-grid-cluster-score`, memoized `fp-enemy-splash-safe?`).
  - Canonical home-perimeter threat signals (`enemy-near-th-{14,26,38,40}?`, `enemies-within-38-of-th`, `nearest-enemy-to-own-th-dist`).
- **Rules:**
  - `build-frame-perception` MUST be called **once per frame** at runtime step entry and passed/consumed across L2, L3, and L4 (`PERCEPTION_WIRED=OK`).
  - **No redundant per-frame raw-list scans:** Do not write new `O(N^2)` radius scans, bespoke spatial grids, or repeated `(count (lambda ...) ally-units)` loops in L2/L3/L4 when Layer 1 exposes (or can cleanly expose) that signal. If a new per-frame signal is needed by multiple consumers, add it once in Layer 1.
  - For a blocked town hall, check for a connected approach around its footprint. Distinguish a clear line from a disconnected path. Test an open perimeter, a guarded detour and an isolated base through worker and crawler orders.
  - Measure enemy motion by tag between visible observations in Layer 1. Check moving threats against worker travel time across terrain turns. Test a closing attacker, a retreat, stale vision and the orders after a crossing clears.
  - When a group's center is unwalkable, anchor the route at the nearest reachable member in Layer 1. Test the issued moves with a guarded crossing and again after it opens.
  - Use the same ground distances and corner rules for approaches between any two bases. Cache terrain by map and destination. Recheck weapons on every segment against the current frame. Test a guarded detour away from the starting base and a changed crossing.
  - Use grounded units for terrain height. Flying allies can provide vision. Flight altitude cannot establish a ramp or clear a hold. Test mixed defenders, actual high ground and airborne spotters through both staging and engagement orders.
  - Track delayed impacts once in perception. Test the gap between the last marker and damage, overlapping impacts, expiry and scenario reset for both worker and squad consumers.
  - Normalize active buffs in Layer 1 for all consumers, including typed tactics. Check numeric IDs against live game data and test both symbols and raw IDs through activation, expiration and a different effect on the same target.
  - Track moving spells by tag across visible frames in Layer 1. Use observed displacement and bound projections by speed and remaining lifetime. Test first sight, turns, loss of vision and rewinds. Check that squad and worker exits survive selection and batching within the normal camera and action limits.
  - Attribute reveals by alliance and coverage in Layer 1. Use the live effect radius or spell specification. A hostile scan can expose our units but cannot confirm an enemy base is empty. Test both sides, partial coverage, movement and expiry, including reused squad verdicts.
  - Typed Racket modules MUST consume Layer 1 through `frame-perception-typed.rkt` (`#:opaque`) so typed/untyped boundaries incur zero chaperone overhead.
  - Keep `frame-perception.rkt` a leaf module (only `racket/base`, `racket/flonum`, `racket/fixnum`, `racket/vector`; zero cyclic requires).

### Layer 1.5: Opponent World Model (OWM Belief Layer)
- **Modules:** `lib/opponent-world-model.rkt`
- **Owns:** 7-dimensional fog-of-war opponent inference (bases, gases, workers, income/unaccounted spend, production/imminent supply, army/threat, upgrades) exposed via `owm-control-signals`.
- **Rules:**
  - Keep recent confirmed contacts separate from visible targets. Carry the same nearby support through breach sizing, muster, simulation and cache invalidation. Test a cleared sighting, expiry, a small raid and a direct base attack.
  - All 7 dimensions must remain actively wired into L2/L3/L4 control decisions (`OWM_WIRED=7/7`).
  - Do not duplicate opponent-economy or tech-timing inference ad-hoc inside macro or tactical modules; read `owm-control-signals`.

### Layer 2: Declarative Game Plan, Pro Baselines & Single-Authority Escrow
- **Modules:** `lib/plan/pro-curves.rkt`, `lib/plan/macro-game-plan.rkt`, `lib/econ/escrow-engine.rkt`, `lib/plan/worker-saturation-policy.rkt`, `lib/priority-macro-brain.rkt`, `lib/build-orders/cheese.rkt`
- **Owns:** Declaring *what* we want (pro-backed matchup curves, target composition weights, tech DAG roots, game conditions) and letting the **Escrow Engine** decide *when* to spend, save, expand, or pull gas workers using time-horizon slack `(T_fund, M_slack, G_slack)` and flow-balanced gas (`G*`).
- **Rules:**
  - Before assigning routine abilities, check the unit's observed order against the live threat it is responding to. Keep an approaching defender committed while its target threatens a base. Test target loss, a stale order and the return to routine duties.
  - **One response per situation.** When several controllers act on the same evidence, define one Layer 2 decision over the shared frame and OWM. Keep predicted threats distinct from observed units. Test both the trigger and the release of the response through the complete macro step.
  - Pass the complete macro result to worker saturation. A refill can raise priority within the planned gas vacancy. It cannot raise the target. Test a partial gas pull across worker and time boundaries, a lost command, a stalled geyser and the return to full staffing.
  - Keep a pending gather target stable while the worker waits for camera access and the patch remains safe and competitive. Revalidate the route, vacancy and target each step. Only an admitted command starts the cooldown or changes a mining assignment. Test fluctuating patch occupancy and a lost target.
  - Check add-on safety at the pad for planning, issue and relocation. A recent loss closes that pad to both add-on types. Keep ordinary training available. Test fire that reaches only the pad, lost vision, a safe alternative, and reopening after the danger clears.
  - Resolve training by physical slot across all orders in a frame. Respect observed occupancy, add-on readiness and exclusive building claims. Test full, partial and idle Reactors, a shared producer across requests, a stale observation and a budget that buys one unit.
  - Time a builder’s departure against the first matching reservation at the head of the ledger. Discount the departing miner from forecast income. Test short and long walks with the same bank and reduced mining.
  - Use one air deficit across early purchases, ordinary training and surplus spending. Require a confirmed threat to advance a funded counter ahead of upgrades. Test release after coverage and production scaling over repeated steps.
  - Apply the same worker policy before and after combat purchases. Recheck remaining funds, queue availability and existing commitments in the ledger at each pass. Test repeated calls and the producer slots needed for morphs.
  - An idle heavy production queue can claim the next minerals only when the active composition has a unit with ready prerequisites, gas, supply and a usable slot. Test low gas with the same queue open and busy. Preserve the ability to save minerals when gas is ready.
  - When a unit can train on several producer types, apply the same affordability and priority checks on each pass. Test that opening another queue cannot reduce the filled deficit when the budget, reservations and competing orders stay the same.
  - When the opening reserves an expansion, check worker continuity through the same ledger. Count workers in production and keep an affordable expansion eligible. Test staffing, emergency defense, free supply, producer availability and the end of the saving window.
  - Protect required combat units before exposing morph slots in the ledger. Eggs count toward future production only. Deduplicate pending commands and visible orders by parent tag. Test the last protected parent, a surplus batch, a stale observation, completion and timeout.
  - Keep technology equivalence separate from physical production slots in live play and simulation. An upgraded producer may retain research without being eligible to repeat its own morph. Test both forms idle, busy and reserved.
  - Research is unique per upgrade. Enforce this in the ledger for previews, commitments and reservations across all producers. Pruning a request releases its claim.
  - When dividing contested production, calculate the available batch through the ledger. Extra slots or larvae alone cannot fund an order. Test the same threatened position with a single slot, surplus slots, and a competing reservation.
  - Count a gas site as occupied after losing its dropoff, but only plan routine crews at a completed grounded hall. Limit replacement workers by observed mineral slots, accessible gas and construction progress. Test depletion, incomplete observations, a lifted hall and a rebuilt base through the ledger.
  - Rank expansion sites by remaining mineral lines within the same safety tier. Preserve fogged sites and the last small safe line. Check the builder destination after a base loss.
  - Treat replacement of lost mineral capacity separately from discretionary base growth. Count mineral slots independently of live gas sites. Check the remaining mineable value, available funds, pending builds and home safety before giving a replacement priority.
  - Construction and relocation must use the same expansion safety evidence. Scope sightings to the current game, update from visible units through the shared frame grid, and test both recent danger and expiry through emitted commands.
  - Check the approach to a distant defense from a surviving base, then check the actual worker route after placement. Apply the same route check to fresh construction and replacements before claiming a builder. Test a covered crossing, a local crew and a route that clears.
  - Share one relocation decision between depletion and evacuation. A structure can use its own landing reservation. Other claims still block it. Start the landing timeout on the first emitted order and recheck safety until touchdown.
  - Share mineral line vacancies across evacuation, idle recovery and routine transfers within each frame. Reserve space as batches are proposed and persist only confirmed orders. Keep a safe evacuation option when no jobs remain.
  - Rank mineral donors by spare capacity. Check routes per worker before filling the batch. Test both source orders, an unavailable first choice and delivery through camera fixation. Only admitted transfers can start a cooldown.
  - Recheck the route after worker ownership changes. When a base falls, keep a return pending until a safe route opens, even if only one hall remains. Test emitted orders before and after the route clears.
  - Reserve mineral vacancies only for workers with a safe route. Test split groups under changing observation order and a blocked first choice with an open second line. Verify admission under competing camera bids.
  - Publish the hall that completes an evacuation cooldown. Saturation must reopen that line without a second cooldown once clear. Preserve independent hazards, recent damage and other halls. Verify actual Gather targets.
  - Use the same weapon eligibility for mineral pressure, evacuation and safe destinations. Check both the inner mineral line and the outer siege perimeter. Test a harmless flyover, ground fire and a possible drop through issued worker orders.
  - When a confirmed crisis puts research in competition with a defender, check that the defender can actually be trained. Cover both research and its optional prerequisite buildings. Keep research available when the defender lacks a producer or the budget covers both.
  - Before promoting or reserving research for a planned composition, use the same production feasibility check at both entry points. Test a budget that funds the first beneficiary alone and one that funds both.
  - Route optional power coverage through the existing supply request. Retain safe supply placement during a block or a recent raid. Test the issued build command before and after danger expires.
  - Live play and simulation pass pending supply in points from Depots, Pylons and Overlords only. The supply governor accounts for town hall completion separately. Test an active supply block with a provider in progress and an expansion under construction.
  - Check the same local threats before funding a morph and selecting its parent. A fighter that must stay mobile still counts toward defense. Test a threatened parent, a safe reserve, a pending morph and the return of capacity after the fight.
  - **One composition target.** Apply eligibility before upgrade scoring, parent production and morph requests. Test both missing parents and available parents, plus a case where the unit remains desirable.
  - **One owner for refunds.** Use `ledger-prune!` to drop requests and `ledger-retain-orders!` to reduce a funded batch. Keep balance, reservation and committed-order setters private to `lib/macro/resource-ledger.rkt`. Cancellation must restore coupled slots and preserve deadlines for unchanged reservations.
  - **Single spending authority:** All macro spending decisions flow through the declarative plan and `escrow-engine.rkt`.
  - **Forbidden:**
    - Do NOT add `#:bypass-escrow?` flags or `*-ignores-*-escrow?` overrides. If a priority item fails to fund on time, fix its declarative goal priority, tech prerequisite DAG, or escrow slack/flow math.
    - Do NOT add duplicate gas-pull valves or static bank-threshold gas ladders outside `escrow-engine.rkt` and `worker-saturation-policy.rkt`.
    - Do NOT perform direct side-channel mineral/gas steals in `bot-runtime.rkt` that bypass the macro decision and escrow engine.
  - Always couple gas demand to mineral-feasible burn (`eff-g-burn-H`) and non-additive `max` escrow floors so mineral-starved banks neither starve early tech nor spiral into gas-rich/mineral-starved (`GRM`) deadlocks.

### Layer 3: Unified Operation Controller
- Judge a scout's exit from observed pursuit and progress. A busy mineral line can be safe. Test converging workers, ordinary mining, lost vision and a blocked route. Only a Move to the intended waypoint confirms dispatch.
- Check convoy cohesion before launch. Once the group is moving, recheck its observed destination and route before recalling a stretched column. Test crossing the launch threshold in both directions, a blocked route, split orders and a home breach.
- When staging between bases, compare ground travel to both. A nearby third under construction can share coverage with the natural while the first two bases are staffed. Recheck staffing, actual foundations, occupancy and threats before reusing a route or squad order. Test emitted orders across arrival, cancellation, completion, a disconnected route, an emptied line and a new attack.
- Recheck a regroup point against the current threat before reusing it. Preserve the original hold deadline when the point changes. Only count cover that can help now. Test lost power, spent energy, a second breach, and both camera paths.
- Check the first ground approach to a retreat or regroup point under fire, even for reinforcements. Validate the rounded step against live terrain and nearby weapons. Test a cliff, a blocking army, a clear route and a changing front through issued orders.
- Rank simultaneous base attacks once. Carry the highest priority reachable attack through the force estimate and both camera paths. Micro may engage another attacker in weapon range. Test emitted commands with the squad on and off screen and after the primary wave clears. Recheck the same attacks after the miners leave. Bound the number of workers at immediate risk by the attackers that can target them, accounting for area damage and loaded drops.
- For openings that require a group to assemble, let the build declare the required producer and the launch condition. Count supply within reinforcement range of the required unit. Keep the safe forward rally separate from the retreat anchor. Test issued orders with staggered arrivals, an unsafe route and a home breach. A production posture or units near an enemy base cannot authorize an early launch.
- **Live squad ownership** belongs to `lib/tactics/squad-registry.rkt`. Only the registry accesses the mutable ownership and assignment time tables in production. Use `squad-registry-owner-of` or `squad-registry-raiding?` to query a tag. Pass narrowly scoped predicates to lower layers.
- Use the same per-unit arrival check when forming a forward squad and merging reinforcements into combat. Centroids and spread describe the group. Only fighters in range can count toward an arriving wave. At an outer base, measure local strength against the attack position. Test reinforcements near the leading defenders before and after they reach the fight. Test a distant outlier, a partial wave and the eventual arrival of the same units.
- When a threat invalidates a squad assignment, apply the same eligibility rule to existing members and new dispatches before evaluating the response. Exercise the transition in a running tactics engine, including release after the threat clears and a control where the unit cannot help.
- **Modules:** `lib/tactics/tactics-engine.rkt`, `lib/tactics/squad-registry.rkt`, `lib/tactics/combat-sim.rkt`
- **Owns:** Single authoritative army operational mode (`defend-home`, `pre-arc-hold`, `regroup-stage`, `flank-rotate`, `commit-push`, `retreat-regroup`), consuming Layer 1 `frame-perception`, Layer 1.5 `owm-control-signals`, and combat evaluation.
- **Rules:**
  - When a distant retreat route is blocked, check local shelter before sending a squad along the edge of the map. Test the rounded click with a clear approach, a wall, a contested hall and a reopened route.
  - Compare projected survival and withdrawal losses before sending defenders back into contact. Nominal army cost alone cannot reopen a losing fight. Test equal cost with healthy and injured defenders, including a last stand.
  - Route army intent through `step-tactics-engine!` and its squad assignments. Keep the operation controller as the sole authority for runtime army posture. Telemetry must never decide posture.
  - If a temporary combat effect changes a verdict, read it from the current perception frame for both sides and invalidate every cache that can reuse the verdict. Test activation, partial coverage and expiry with otherwise identical armies.
  - Do NOT introduce parallel ad-hoc hold/retreat booleans in `bot-runtime.rkt`.
  - Own-territory defense (`<= 38t` of any owned TownHall, with `112f` recent-home-threat holdover) must never emit `'retreat-regroup`. Keep `(pair? own-th-pts)` guards intact for isolated Arena drills.

### Layer 4: Tactical Micro, Positioning, Spellcasters & Transports

- Preserve each detector's assigned patrol point through selection and wire output, including when its squad fights. Check that reveal and weapon coverage overlap along the actual flight path, including the rounded minimap order. Test replacements and frames with no spare clicks.
- **Modules:** `lib/tactics/concave-positioning.rkt`, `lib/tactics/unit-mode-micro.rkt`, `lib/tactics/pro-spellcaster-micro.rkt`, `lib/tactics/transport-drop-micro.rkt`, `lib/tactics/mode-and-stealth-safety.rkt`, `lib/tactics/multiprong-coordinator.rkt`, `lib/plan/nydus.rkt`, `lib/plan/map-elements-and-experiments.rkt`
- **Owns:** Pure tactical execution (concave/pre-arc/ramp positioning, unit modes, spellcasting, transport/Nydus drops, multiprong harass).
- **Rules:**
  - Consume Layer 1 `frame-perception` (via optional `#:perception [fp #f]` for backward-compatible standalone tests) and the Layer 3 squad views.
  - Check delayed area spells against allied approaches as well as current positions. Include issued point and unit orders from outside the caster group. Recheck adjusted clicks and test that a rejected shot leaves the caster free for a safe target.
  - Share caster roles between squad micro, control groups and army selection. Test mixed attacks on and off camera, including the rounded escort destination after a group is split.
  - Check weapon eligibility per member before a direct attack consumes the squad's order budget. A mixed selection can contain units that cannot hit the chosen target. Preserve legal shots at targets vulnerable to both air and ground weapons.
  - Carry a rooted unit's current squad objective through mode changes. Verify release with and without control groups, continued local fire, and a camera visit when repeated orders leave its observed mode unchanged.
  - Validate every worker in an escape batch against the exact and rounded clicks. Never reinsert rejected workers when a fallback fails. Recheck confirmed moves when a path becomes dangerous and test that a clear route restores movement.
  - Check each new and retained worker attack against its own approach to the nearest attacker. Include visible ranged support that can reach the contact point during the walk or first attack cycle. Test a screened melee unit, direct contact by one worker, reinforcement beyond the defense perimeter and the resulting attack and recall orders.
  - Use the combat forecast's standoff distances and upgraded weapon ranges during staging. Test the smallest long-range standoff, mixed ranges, cooldowns and a single command slot. A nearby target cannot authorize the whole squad to pursue.
  - Keep a defensive muster in force across camera changes. When defenders transfer to the main army, preserve staging through a projected wipe if withdrawal would spare more value. Contact permits ready defenders to fire in place. A single forward unit cannot start a surround or advance the reserves. Test both sides of weapon reach, a mixed line, a single order slot and an explicit commitment.
  - An engaged target can still be out of range. Check the current weapon and both unit radii before locking a windup. Test a mixed line, a fleeing target, lost vision, an incompatible weapon and post-shot protection through retreat orders.
  - When holding distance, use the same range and readiness checks to form the firing group and issue its volley. Test an escort already in range, one outside range and a mixed group on cooldown. For caster approaches, a reserved target can still fire at the next caster.
  - Keep reservations separate from confirmed orders. A proposal may reserve a worker. Only a matching emitted order can update the confirmed frame and destination together. Recheck current orders and hazards before retaining a route. Test lost contact, a safe route reopening and a new threat closing the active route through the live command path.
  - Count confirmed repair orders and pending crew assignments by worker and target across group and individual casts. Test workers still walking outside the camera, a changed order, evacuation, exposed structures and a free slot after a worker leaves.
  - Check the same weapon range and live hazards on both sides of the camera boundary. Test a retreat with only the escorts in view, an uncovered retreat, an expiring mode commitment and an immediate escape.
  - Use observed speed buffs for flight safety. Retain checks along the shorter route and verify that an expired buff stops extending the prediction.
  - Recheck both the observed flight and the proposed destination against the same weapon coverage. Check pickup approaches before claiming passengers. Test a loaded ship before it takes damage, a threat revealed in transit, a clear return flight and a mixed group on both camera paths.
  - A shifted Recall point must preserve the entire original group, pass the same safety and operational checks, and update the captured tags used after emission. Test an extra unit between centers and a blocked shift.
  - Compare weapon reach before pursuing support units. Test an available shot on a guard, visible cargo, an in-range transport and an unguarded approach.
  - Check transport survival before a passenger claim or a group order. A ship that cannot safely pick up a unit must leave it available to another ship. Respect an active unload and check issued orders on both sides of the camera boundary, including an empty ship and a partial unload.
  - Apply the emergency unload threshold before every new pickup or approach. Damage to a transport alone cannot justify loading a healthy passenger. Test raid extraction, shuttles and drops with empty and loaded ships.
  - Use the same transport eligibility checks before a passenger requests rescue, a ship reserves a pickup or staging replaces a move. Test an active tether outside weapon range, an ongoing unload and a second carrier that can accept the passenger.
  - Route loaded emergency flights through the existing retreat budget on the assigned control group. Verify both a withheld click and the first permitted retreat.
  - Plan pickups once per fleet. Honor the same passenger claims for approaches and loads across all rescue candidates. An idle ship does not trigger a second independent evaluation. Test two ships with one and two passengers.
  - Never make macro/economy spend decisions inside Layer 4.
  - Recheck each worker's route before returning it to mining, including a short walk and the last remaining base. Test a covered patch, a safe alternative and resumption after threats clear in both tactical release and idle recovery.
- Rank evacuation destinations from current hazards and each worker's confirmed active order. A partial selection must not erase other workers' progress. Test interruptions at both ends of the selection, a fully interrupted group and a new threat on the active route.
  - Request emergency camera attention at the threatened units along a visible projectile path. Verify actual clicks after fixation and release when the danger clears. At a wall, distinguish a delayed blast from persistent damage and keep other projectiles separate.
  - Recheck observed transfers between bases when a visible enemy covers the crossing. Include long-range fire before the worker leaves the source. Test Gather and Move orders after dispatch, safe parallel routes and local miners. Use the same terrain and weapon checks as saturation.
  - Recheck stranded workers independently of their original hall. A pending return can wait while a worker dodges. Give each tag one movement owner and commit only the emitted destination. Test a lost hall, an unsafe crossing, an outward order, a blocked flank and the return to mining.
  - Check a shared escape route from each worker before dispatch. Keep confirmed safe moves when the new crossing is exposed. Split the exposed flank into a second batch when possible. Test both flanks and interrupted orders through issued moves.
  - End evacuation per worker at the safe receiving line even while the origin is threatened. Test arrivals beside outer mineral patches, workers still moving and a second attack. Verify that saturation regains control through an emitted Gather order.
  - Once a wave reaches a worker, compare its supporting force with local cover before the first casualty. Test the same lead group with and without support and outside weapon range.
  - Evaluate retreat safety for each combat role. Test an air interceptor with retreating ground units and a detector against both ground-only fire and an anti-air escort.
  - Check packed workers for area damage before granting or renewing defense leases. Share the warning with idle workers and mineral walks. Preserve ordinary mining pairs and planned evacuation routes. Test a visible launcher separately from an active projectile.
  - Check whether a lone attacker can catch or kill a miner before calling for a full evacuation. Test injured workers, reinforcements, splash and a recent casualty.
  - Check the escape route and shelter for hostile workers already in pursuit. Measure progress from confirmed departures. Do not alternate between failed shelters while a worker is stuck. Test renewed movement, a distant scout and a rejected order.
  - When every exit is covered, check nearby shelter. Preserve a confirmed shelter while it stays safe. Test a small change in attacker position, an interrupted order, a short mining shuttle and a direct attack on the shelter.
  - Close mineral and gas jobs together during evacuation. Recheck sheltered workers for a clear route to a working line. Test a blocked crossing, its reopening and the return to mining while the original attack continues.
  - Let mineral defense decide whether an evacuation has a walking route. Route worker and army Recall through the same caster selection priority, cooldown and command filter. A camera request leaves workers free to move. Reserve passengers for the cast batch and start the stun only on a matching emitted command. Test a partial group, a withheld cast and mining after landing.
  - At an admitted evacuation destination, check idle workers behind the hall as well as those near live patches. Keep workers in transit under defense control. Test a withheld move and a different destination.
  - Always gate version-specific SC2 abilities (`4.10` vs. `5.0+`, e.g. Interference Matrix, Microbial Shroud) against live game data; never spam channeled/unload/toggle orders without channel-lock cooldowns.

### Thin Orchestration Shell (`lib/bot-runtime.rkt`)
- **Owns ONLY:** Frame lifecycle orchestration: build `frame-perception` once -> update OWM -> run Layer 2 plan/escrow and execute approved macro actions -> run Layer 3 operation controller -> run Layer 4 tactical modules -> emit typed actions to Layer 0.
- **Monolith Shrink Rule:** Do NOT add new domain math, raw scanning loops, or policy ladders into `lib/bot-runtime.rkt` or `lib/priority-macro-brain.rkt`. Place new logic in the proper layer module and opportunistically collapse legacy overrides so monolith LOC and loop-comment counts trend downward.

---

## 2. Generality, Pro-Data & ABI Invariants

1. **Zero Opponent or Map Hardcoding (`GENERALITY_HITS=0`):** Never branch on opponent bot names, ladder handles, or specific map names inside `lib/`. Derive behavior strictly from SC2 geometry, unit/ability physics, and pro replay statistics (`tools/iteration-loop/pro_baselines.json`).
2. **No Raw Magic Frame Cutoffs (`--strict-pro-constants`):** Express time windows via `(SC2-SECONDS->FRAMES ...)` and document physics or pro-data backing for behavioral constants.
3. **Preserve Core Struct ABIs (`ABI=19/35/14/15`):** Do not change the field arity of core serialized/tested structs (`live-bot-runtime`, `opponent-world-model`, etc.). Use weak side-tables (`make-weak-hasheq`) or dedicated layer structs for new per-instance state, and clear them cleanly in reset hooks.
4. **Prose & Code Hygiene:** Keep comments and docstrings in crisp plain English with zero em dashes or en dashes (`EM_DASH=0`, `EN_DASH=0`).

---

## 3. Mandatory Verification Gate (Gate 0.5 + Gate 1)

Before submitting any change in `lib/`, `bots/`, or `sim/` for benchmarking or commit:
1. Run Gate 0.5 with strict flags:
   ```bash
   python3 tools/audit-generality-layering.py --revset @ --require-all-owm-dims --strict-pro-constants --require-perception
   ```
   Confirm `GENERALITY_HITS=0`, `HARDCODED_APM_TIERS=0`, `LAYERING_VIOLATIONS=0`, `PRO_CONST_FLAGS=0`, `OWM_WIRED=7/7`, `PERCEPTION_WIRED=OK`, `STRAY_ZO=0`, and `ABI=19/35/14/15`.
2. Compile and run unit tests using an isolated `PLTCOMPILEDROOTS=/tmp/lane_<name>_zo:` directory and delete it afterward so zero `.zo` bytecode files enter the repository.
3. Restore `data/racket_native_match_telemetry.jsonl` if touched by tests (`FINAL_TELEMETRY_DIFF=0`).
