# Mothman Rust bots

This crate runs the standard and rush profiles for all three races and
Random. It also runs offline comparisons, paired SC2 defense drills,
native openings with up to five simultaneous fights and full games.
Racket v2 and Version C are historical controls.

Start with the [current combat results](../../tools/eval-loop/COMBAT-RESULTS.md)
and [pro training instructions](../../tools/eval-loop/PRO-MICRO.md).
The default build uses the deterministic controller. Local model features
use the same command scheduler and APM limits.

## What runs where

* `world` decodes raw observation, game data and map responses. Enemy fog
  snapshots and blips are excluded. `perception` indexes a borrowed frame
  in four-tile cells. The runtime shares this index between assigned groups.
* `defense` proposes shots, recovery moves, hazard escapes and pursuit.
  `tactics` checks an observed recovery path. A routine squad proposal
  cannot interrupt recovery. An escape or ready shot can. The policy is
  responsible for proving readiness to itself before requesting an override.
* `runtime` combines the groups with external proposals. `scheduler` admits
  commands through `arbitration`. Camera moves and reserved purchases
  (training, morphs, research and construction) bypass every rolling
  limit. Production still needs resources, a valid actor, permission
  to interrupt recovery and an SC2 receipt. Movement, mining, combat
  and support abilities still spend budget when emitted. `actions`
  encodes SC2 protobufs and validates replies.
  A Phoenix lift removes the affected actor from command selection until
  the buff clears, even if its old orders remain visible. Only an accepted
  primary updates history. A delayed error can clear a
  uniquely attributable primary when its order is no longer visible.
  Repeated attempts with the same tag and ability remain ambiguous.
* `transport` manages a loopback SC2 WebSocket connection. `LocalGame`
  creates a local game, joins it under player vision and handles action,
  observation and step requests. Debug unit creation is for drills only.
  `camera` cycles through town halls and visible clusters independently
  of command selections. It uses raw positions without an edge clamp.
* `economy` reserves physical production slots and settles admitted work
  against minerals, gas and half-supply. Worker production matches
  Larvae or grounded town halls to orders and prices them from game data.
  Construction shares the same ledger and reserves a builder. The cost
  of a Zerg building excludes the consumed Drone's purchase price.
  The caller supplies strategic targets, protected budgets, safety flags
  and any commands still awaiting confirmation.
  Production and supply construction prefer a nearby eligible worker
  outside the gas line. If none is available, the closest eligible worker
  can still build. A known gas worker left idle with gas can resume its job
  at the original extractor. An active order, reservation or pending
  gather prevents that recovery.
* `features`, `neural` and `owm` port the Goal Cortex inputs, its forward
  pass, and the opponent predictor with its physical decoder. Tests export
  the existing trained parameters from Racket. `OwmObservation` maps
  typed scouting evidence to the 32 network inputs, including the causal
  estimate of resources still unaccounted for. `predict_observation`
  evaluates these inputs and applies direct evidence. Belief reconciliation
  blends scouting, economic and combat evidence with the network prediction.
  `EnemyWorkerHistory` tracks sightings under player vision, discounts old
  evidence and distinguishes likely Drone morphs from confirmed deaths.
  `EnemyStructureHistory` remembers buildings across fog, reconciles
  related forms and distinguishes reported deaths from structures missing
  under direct vision. The opening projects both histories into scouting
  inputs. Missing expansion coordinates leave the enemy base count unknown.
  Visible army value covers paid contacts seen at the end of the drill.
  Contacts without a known price are counted separately. Military contact
  age remains unknown until the first sighting. Transports count toward
  investment without refreshing this clock.
* `OwmContactHistory` tracks conventional combat investment by tag through
  2,464 loops after the last direct sighting. A confirmed death removes the
  tag. Reentry refreshes one record. The predictor receives that aggregate
  separately from the currently visible force. This gives the model no
  target position or permission to attack through fog. Cargo, Phoenix
  verification, special morph prices and the transfer of expired costs
  into sunk investment remain incomplete. So do snapshot ingestion, tech
  inference and live strategic directives. Both visible and remembered
  contacts use the active SC2 build's prices. Local 4.10 prices for
  Cyclones, Immortals, Queens and Motherships differ from the Racket
  tech graph. Compare costs within the same build.

## Test and replay

From the repository root, set `CAPTURE` to a saved drill directory with
`timeline.json`, and set `PYTHONPATH` to include the SC2 Python client.
Use an isolated Racket bytecode directory outside the repository.

```bash
export ARENA="$HOME/sc2-local-arena"
export CAPTURE="$ARENA/eval-loop/runtime/checks/dive-2005"
export CARGO_TARGET_DIR="$ARENA/rust-build"
export PYTHONPATH="$ARENA/pylibs:tools:tools/eval-loop"
export MOTHMAN_TIMELINE="$CAPTURE/timeline.json"
export MOTHMAN_DEFENSE_CAPTURE="$CAPTURE"
export MOTHMAN_WORKER_GAME_DATA="$ARENA/eval-loop/runtime/checks/shroud-1741/data/data.pb"
export MOTHMAN_WEAPON_DATA="$MOTHMAN_WORKER_GAME_DATA"
export TMPDIR="$(mktemp -d "$ARENA/racket-test.XXXXXXXX")"
export PLTCOMPILEDROOTS="$TMPDIR:"
cargo fmt --manifest-path crates/mothman/Cargo.toml --check
cargo clippy --locked --manifest-path crates/mothman/Cargo.toml --all-targets -- -D warnings
cargo test --locked --manifest-path crates/mothman/Cargo.toml -- --include-ignored
python3 -B -m unittest test_branch_drill test_drill_orders test_rust_dispatch test_native_opening test_raid_comparison test_front_comparison \
    test_mine_formations test_engagement_comparison test_study_formations test_mine_contact_formations
cargo xtask proposals "$MOTHMAN_TIMELINE" "$CAPTURE/timelineresume392.json"
cargo xtask benchmark "$MOTHMAN_TIMELINE"
cargo xtask replay --first-divergence "$MOTHMAN_TIMELINE" \
    "$CAPTURE/timelinesplit389.json" "$CAPTURE/timelineresume392.json"
```

Use `cargo xtask contacts PATH` to check whether a capture exercises army
memory. It scans every supplied observation, including pre-fight frames.
`with_unseen` counts frames with a remembered combat tag outside current
sight. `unseen_only` counts the subset with no current army contacts.
The first such memory record in each game includes the tick, visible
investment and retained total. Counts depend on capture frequency.

The default Cargo tests are portable. The full suite above runs the optional
Python, Racket and capture comparisons. The benchmark times protobuf decoding
and defense planning separately, excluding disk I/O. It does not measure a
full match. Replay checks the original requests against the proxy, then
applies Rust recovery exclusions to previously funded home-defense attacks.
All other commands come from the original trace. It compares every frame
to the revised controller, exits nonzero on differences and reports the
first change per game when requested. Later observations are fixed even
when the two controllers disagree. The eight historical captures still
show differences in targeting, follow-up movements and offscreen protection.

Use `proposals` to compare fresh Rust orders before scheduling. It gives
Rust every active allied Adept, Stalker and Immortal in the capture. The
recorded controller has its own assignments. Read the active-frame counts
separately from shared idle frames. Attack diagnostics group missed
actor-target pairs by range, cooldown, current orders and Rust's choice.
Use paired drills to measure playing strength separately.

## Proof checks

Use [Anthropic Rattle](https://github.com/anthropics/rattle/tree/3237c1496bb7566637d2bacf51c67d8c984d4e56)
revision 3237c1496bb7566637d2bacf51c67d8c984d4e56. Point `ANTT_ROOT` at the
checkout's `antt` directory. Build the two tools with its pinned nightly.

```bash
(cd "$ANTT_ROOT" && cargo build --locked --release -p antt -p antt-core)
export PATH="${CARGO_TARGET_DIR:-$ANTT_ROOT/target}/release:$PATH"
cargo xtask verify
```

The AnTT spending proof covers one proposed purchase and one future commitment.
Given at least the forecast income by the deadline, the price is affordable
now and the remaining bank plus income covers that commitment. Eight Rust
comparisons exercise the boundary cases. This does not establish the
accuracy of the forecast, producer availability or the time a defender
can fight. The opening planner can start a worker while a production
building is under construction. It protects the next defender, gas site
and expansion at the observed completion time. Only current minerals
can pay for that worker.

For several commitments, [escrow](src/economy/escrow.rs) computes the
balance needed now for each deadline, accounting for income only once.
The [ledger](src/economy.rs) applies that protection to purchase
previews and reservations. A worker request can protect a higher priority
order for just that request. Holds for all remaining orders last until
the next observation. Receipts charge only accepted commands. See the
[multi-deadline proof](../../tools/verification/README.md#saving-for-upcoming-purchases).

The checker creates a fresh project, checks the AnTT proofs and asks
`antt-core` to recheck with the native natural number extension. The
decision, acknowledgement, release, queue, reload and supply checks cover each
combination of inputs to those finite Rust functions. The reload proof
rules out a recovery step when a weapon is ready or the unit is committed
to another action. For deployed tanks, the AnTT comparison requires
a reachable armed alternative with strictly lower estimated exposure.
Sixteen Rust comparisons include equal exposure and the u32 upper bound.
This check assumes accurate inputs. It cannot predict where a unit will
be when a shot lands. The supply model
requires acceptance, an observed start and an increase in capacity, in
order. The first combat order also needs an accepted receipt and observed
production before completion. A single Zergling leaves a pair unfinished.
The checker compares the model with 176 generated Rust transitions across
four phases, including invalid counts and duplicate receipts. The caller
must associate observations with the right order. Release applies per unit. An
unsent or rejected withdrawal leaves that unit under control. The window
lemmas assume that
prior usage respects its cap and the batch fits the remaining allowance. The budget lemmas assume a funded reservation and a valid
subset receipt. They establish natural-number conservation under these
assumptions. Rust receipt validation, the surrounding scheduler, tactical
facts, foreign code and the final binary do not have machine-checked proofs.

### Rattle contracts for individual decisions

With the same checkout, build the Rattle compiler following its bootstrap
instructions. Leave the sibling AnTT and x86 model directories in place.
Use Bazel 9.3.1 and a dedicated external work directory. The first run
downloads build dependencies and checks the standard library.

```bash
python3 -B -m unittest discover -s crates/mothman/proof -p test_rattle.py
python3 -B crates/mothman/proof/rattle.py "$ANTT_ROOT/../rattle" "$ARENA/rattle-orders" --cache "$ARENA/rattle-cache"
```

Keep `--cache` fixed across trials, even when the proof workspace changes.
Each cache holds one Bazel output tree. Runs sharing a cache take turns.
Keep the generated source and the build log for each trial. The Bazel
links in older workspaces can point to the newest build.

Pass `--bazel` with an absolute executable path if needed. The script
extracts Rust functions whose syntax is shared with Rattle
and adds totality and result contracts to an external Rattle library.
The regrouping contract checks when an undersized front can release
its guards to assemble another wave. A threat to a mining base gives
defense priority. A separate contract checks guard eligibility.
The observed units, routes and outcomes need SC2 tests.
The mineral defense contract requires a close melee approach near an active
patch with no overlapping hazard at the target.
The expansion contract requires a defense force, enough workers, no
active opening and no threat signal for a third or later base.
For a deployed Tank, the retargeting check forbids changing targets
while reloading, interrupting a queue or replacing a non-attack order.
The contracts also cover permission to append a queued command, accepted withdrawal,
movement while reloading, safer splash targeting and permission for a
ready, empty-handed miner to join a fight on a safe route while free of
an active mineral escape. They also check that repeat training still
respects pending and claimed orders and that worker demand waits until
the observed population, including orders, accounts for previous receipts.
Two additional contracts check the conditions for limiting a Drone batch
and for requesting a guard when a Drone purchase is denied.
A tenth checks admission for a brief worker attack when a guard has
engaged the same target and the miner can survive the projected volley.
The eleventh checks that an assault continues with surviving forces and
requires a fresh group to assemble after a wipe. The twelfth checks
the decision to save minerals for advanced production. It requires an
idle eligible producer, enough gas and enough remaining half-supply.
Two contracts cover expansion. The first checks staffing, safety, a free
builder, policy approval and the bank. The second permits releasing a
claim after failure or builder death only in the absence of a pending
or completed expansion. The caller matches SC2 errors to unit and ability.
The ordinary ledger still checks minerals and settles the purchase.
One contract retains a detected intrusion across gaps in vision until
friendly army supply appears. Another requires a survivable volley and
no overlapping hazard before a moving miner can ignore recent damage.
A stationary miner must also have the shield buffer. The proxy cleanup
contract only releases unplaced builds assigned to a proxy site. A separate
contract checks that a parallel purchase needs a ready step, a blocked
supply provider, funding for both and no previous claim.
A separate contract limits saving to an eligible, defended expansion
inside the reserve window while short of minerals and outside an opening.
The early Pool contract keeps a warning until peaceful evidence clears it.
These last two contracts check the decisions given the inputs. Tests cover
the timing arithmetic and recognition of the sightings.
The recall contract requires an idle unit or an owned outbound order,
a compatible weapon and no local engagement. Rust tests check how the
caller recognizes one accepted route and excludes queues and changed targets.
The targeting contract checks when a unit may keep aiming through a reload.
Its inputs include visibility, weapon reach and relative health with shields.
The coordination contract checks that the current target has strictly more
support from other attackers. Rust tests cover how the caller counts them.
The contact contract requires a live tag and a sighting within the inclusive
age limit. The integration test compares the resulting army value with the
live Racket predictor through reentry, a death and expiry.
Five contracts cover the 12 Pool opening. They check when to continue
a wave, admit reinforcements, switch to defense, lift the worker cap
and allow the model to defer a replacement Drone.
Three more check when to approach a defender, end a raid and retain a
worker target. Only the existing worker target can qualify for retention
with a follow-up queued. The intercept option requires a single order.
Another contract checks that breaking a chase requires an attack on a
mobile unit, no shared target and no queued follow-up. It assumes the
caller supplied those facts. It does not check movement distance or timing.
Two more check the conditions for choosing an automatic 12 Pool and
for keeping a group on its current objective. They assume the declared
opponent race, group support and damage estimates are correct.
The expansion guard contract permits a rally order only for a capable,
idle unit outside local combat that has yet to arrive at the rally point.
Two more contracts check when to defer extra production capacity and when
a powered producer can receive Chrono Boost. The caller still has to verify
the opening goal, the target order, Nexus energy and same-frame claims.
Two further contracts check whether to resume an idle gas job and whether
an unthreatened expansion can supply enough capacity to defer a Pylon.
The caller checks job ownership, cargo, progress and actual prices.
The Pulsar Beam contract requires funding, a reachable target, an
inactive beam and an Oracle free of incompatible orders. The caller
reads these conditions from the current observation.
The withdrawal contract checks that the force expects a loss, has no
immediate shot or nearby cover and has a survivor able to escape under
the speed and damage estimates.
A drill must still check which enemies SC2 actually made visible,
what damage the group can deliver and which orders the scheduler admitted.
The extractor fails on missing or ambiguous functions and nested blocks.

The contracts apply to the extracted Rattle functions. They assume the
caller correctly derived the inputs, including target reach and estimated
splash. They do not prove the Rust compiler, the ladder executable, the
scheduler as a whole or any improvement in combat outcomes.

## Complete native games

Use a small number of full games to check transfer from drills. The local
player runs with ordinary player vision. It creates a single computer
opponent and plays until SC2 reports a result or the loop limit is reached.
No debug spawns, restarts or scripted income enter this path. Keep the
frozen executable, report and optional replay in the arena directory.

```bash
ARENA="$HOME/sc2-local-arena"
RUN=$(mktemp -d "$ARENA/native-match.XXXXXX")
export CARGO_TARGET_DIR="$ARENA/native-target"
cargo +nightly-2026-08-15 build --release --locked --bin matchplay \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl
cp "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/matchplay" "$RUN/"
python3 -B tools/eval-loop/native_match.py "$RUN/matchplay" \
    --race Zerg --opponent Protoss --difficulty 1 --seed 647 \
    --caps 540 260 900 --map PersephoneAIE_v4.SC2Map --loop-limit 20160 \
    --replay "$RUN/game.SC2Replay" > "$RUN/game.json"
python3 -B tools/eval-loop/native_match_review.py "$RUN/game.json"
```

The launcher accepts Terran, Protoss, Zerg or Random for either side.
Difficulty 1 is Very Easy. Limit is an unfinished game. The review accepts
completed duels only and checks the replay hash, actual races, outcomes
for both players and terminal loop. Use its loss and damage records to
locate bursts of casualties in both wins and losses. The replay filename
must be new and its parent must exist under the arena.

The default plan mines one base, produces Marines, Zealots or Zergling
pairs and uses a Queen for defense and injections. It shares placement,
mining recovery, resource claims and action receipts with the drills.
An idle producer can train while a separate producer is busy. A standing
force attacks after assembling four army supply. It uses visible targets,
remembered structures and possible starting positions. The report includes
production receipts, SC2 errors, contact time, army counts and bank samples
every 448 loops. An inject order and an observed timer are counted separately.

Use `--counterattack` to test closing on a ranged defender when the army
could hit an unarmed structure but has no armed target in reach. The
approach must be short, walkable and clear of known hazards. Compare
casualties and mining at the same clock as well as the final outcome.
The default keeps the original target selection.

This is a local baseline. It lacks upgrades, management beyond two bases,
adaptive builds, full neural strategy control and AI Arena packaging.
A win against a computer opponent establishes no ladder rating.

### Play two Rust builds against one another

Run both players and both SC2 processes in a single network-isolated
container. The host creates the two-player game, then sends a readiness
message before joining. The guest only joins. Both use the ladder port
layout and the same player-vision loop as the computer matches.

```bash
python3 -B tools/eval-loop/native_duel.py "$RUN/matchplay" \
    --host-race Terran --guest-race Protoss --map AcropolisAIE.SC2Map \
    --seed 789 --gas --loop-limit 5600 --study-from 3700 \
    --replay "$RUN/duel.SC2Replay" > "$RUN/duel.json"
python3 -B tools/eval-loop/duel_review.py "$RUN/duel.json"
```

The executable plays both sides unless you supply another frozen native
build with `--guest-binary PATH`. The guest must support the same flags.
The launcher checks player IDs, races, clocks, requested options and both
binary hashes. Only the host saves the replay. The audit reads its lobby
seed, checks the participants and reports both sides' losses. A limit
result is unfinished. For a finished match it checks both player reports
against the recorded outcome.

Use `--host-cohesion` to change only the host. The comparison command in
the support drill below also accepts two duel reports. Multiplayer SC2
may choose a new lobby seed and swap starts despite identical requests.
The comparison rejects different lobby seeds and checks both players
through the first changed order. Treat other duels as independent games.

This guest is for local, stepped games. It requires an explicit race and
caps, accepts loopback ladder addresses and ignores opponent metadata.
An AI Arena entry still needs a profile, its policy and budgets, a tested
archive launcher and all existing release checks.

### Test a reserve against a recorded Reaper attack

Use a defender's player-vision capture, with observations every four loops
from game start. The miner records each visible enemy Reaper tag once and
rotates its first position around the natural using the line from the main
to the natural. Supply both Nexus positions in the target SC2 map's raw
coordinates. Check the sidecar for distant scouts and implausible spawns.
Earlier arrivals, health, cooldowns, terrain access and subsequent player
orders cannot be recovered from those first sightings.

For the lower left start on Ley Lines AIE v3, use the following from the
repository root. Set `CAPTURE` to the observation directory. Build
`matchplay` and `raider` for the same Linux container and freeze both in
`RUN` under the local arena. Use fresh output paths for every run.

```sh
python3 -B tools/eval-loop/raid_waves.py "$CAPTURE" "$RUN/reapers.json" \
    --end 6000 --home 42.5 40.5 --natural 40.5 69.5
python3 -B tools/eval-loop/raid_defense_drill.py "$RUN/reapers.json" \
    "$RUN/matchplay" "$RUN/defense" --raider "$RUN/raider" \
    --seed 789 --caps 540 260 900 --limit 6800
python3 -B tools/eval-loop/raid_defense_review.py \
    "$RUN/defense/control.json" "$RUN/defense/candidate.json"
```

The host plays its gas expansion. The candidate also uses
`--guard-expansion`. As the army departs, the operations layer reserves
idle mobile ground attackers with at least four tiles of range until
the reserve reaches the departure supply threshold. It stages them on
the enemy side of the natural. Local combat still controls engaged units.
The reserve leaves opening Zealots available for attack. It commits before
contact and has no access to the raid script. Supply placement now uses
the same stable, completed town hall as production placement.

The local guest adds three stationary Siege Tanks at its own base to keep
the drill running. It creates Reapers with debug commands and orders them
toward the natural. Add `--focus` to prioritize reachable Pylons, Nexuses
and Probes in that order. The guest has no normal production or economy.
Review Probe and Nexus losses, defender presence and collection through
the same loop. Global trades include losses to the tanks. A held base does
not establish a win. Omit `--raider` and use the `siege` host binary to
let SC2's computer control the spawned units. Check for actual contact.

The launcher discards reversed starts at loop zero for up to eight attempts
per arm. Check the recorded lobby seeds, the first changed order, observation
drift, site contact and the cutoff before attributing an outcome to the
guard. Treat different lobbies as independent runs. The guest and reserve
are local experiments and are disabled on the ladder.

### Diagnose a late or ineffective reserve

Choose one of these switches on `raid_defense_drill.py` to keep guards in
both runs and change a single policy in the candidate. Use a new output
directory for each comparison.

* `--early-pair` defers adding a third production site when two sites can
  train, tech is ready and gas and supply cover an advanced unit. It leaves
  worker priority intact. The opening goal ends on the second accepted
  advanced train order. Inspect completions separately.
* `--boost-pair` asks a Protoss Nexus to accelerate the first two advanced
  train orders. Only an observed front order on its powered Gateway qualifies.
  The caster needs 50 energy and no other claim this frame. The normal
  scheduler charges the cast. Check the accepted command and the target buff
  on the next observation before attributing an earlier completion to it.
* `--guard-step` gives the reserve a separate combat group. It can yield
  ground during weapon recovery in a losing exchange. The remaining army
  keeps its objective. Check guard survival, exposure of the mineral line,
  Probe losses and later mining even when the defenders kill more attackers.
* `--natural-battery` moves the next scheduled Pylon to the natural when
  a second Nexus is visible and needs power. The planner tries that supply
  turn once and falls back to ordinary placement if no site works. It
  spends 100 minerals from the normal production budget for a Shield
  Battery after power and Cybernetics Core completion. This can change
  Gateway and Stalker timings. An accepted Battery order ends the attempt,
  even if interrupted. No rebuild is scheduled.
* Add `--pylon-control` to that experiment to give the control the same
  Pylon policy. Inspect actual coordinates and timing in both reports.
  Without that flag the control keeps its usual supply placement.
* Use `--natural-battery --escort-battery` in a separate pair to keep the
  Pylon and Battery plans in both arms. After the first reserve forms,
  idle ranged replacements near home can move toward the threatened
  Battery with a partner or a ranged defender already in recharge range.
  The local controller can defer firing for the final approach when a
  visible volley appears survivable. A hazard still takes priority.
  The move must have been accepted and remain the sole observed order.
  Protection ends on arrival, loss of power or energy, or after 224 loops.
  The site check tests the endpoint. Terrain and enemies can still block
  the route. This switch is incompatible with `--pylon-control`.
* Add `--pair-supply` to a natural Battery pair to test deferring a
  routine Pylon after the Battery order and before the second Stalker
  order. The candidate needs room for a Stalker now and a Nexus at least
  95% complete with sufficient supply on completion. A visible enemy
  within 14.5 tiles cancels the deferral. Only observed supply can be spent.
  Both arms keep the Battery and any requested escort.
* Add `--pair-budget` to that comparison to keep the supply policy in
  both arms. The candidate can delay a Probe after Stalker order one or
  three if buying both would exceed minerals or supply. This requires
  two powered completed Gateways, tech, gas and room for the Stalker.
  Compare worker income as well as each pair's arrival and survival.

* Use `--natural-battery --escort-battery --pair-supply --split-fire` to
  compare target assignment in the army group. All selected support and
  production flags stay the same on both sides. Only the candidate limits
  volleys. Units still making a protected approach keep their escort
  orders. The army policy also applies away from the natural once active.

For the first 448 loops after contact, `battery_review.py` reports
`reaper_volleys` at the natural. Inspect cases where multiple Stalkers
show a cooldown rise within eight loops while targeting the same visible
Reaper with at most 13 health and shields. The threshold reflects a
single unupgraded shot in this drill. The sampled target can change
between observations. Compare accepted orders and actual losses as well.
A cooldown rise alone cannot prove a hit or unnecessary shot.

In a Battery study, `pair_timeline.py` reports `production_timing` for
up to four accepted Stalker orders. Each four-loop observation before
the next order can show several constraints at once. Use the combinations
to count samples once. Missing observations of the economy are reported
separately. An open Gateway and enough resources alone cannot establish
why the scheduler chose another order. Check the accepted purchases,
gas carriers and the replay before attributing a delay.

```sh
python3 -B tools/eval-loop/raid_defense_drill.py "$RUN/reapers.json" \
    "$RUN/matchplay" "$RUN/support" --raider "$RUN/raider" \
    --seed 818 --limit 6800 --natural-battery --pylon-control --shift-loops -224
python3 -B tools/eval-loop/battery_review.py \
    "$RUN/support/control.json" "$RUN/support/candidate.json"
```

Battery energy can already be positive during construction. Check the
tracker-confirmed readings and power samples before interpreting energy
drops. The trace cannot identify individual recharge recipients. Compare
the first 448 loops of guard coverage with the full replay loss timeline
to catch a later collapse when replacements arrive outside recharge range.
Use `stalker_approaches` to check each replacement's first three distinct
accepted orders, closest observed distance, entry tick and first drop in
combined health and shields before entry. A missing observation alone
cannot establish that a unit died. Compare recorded lobby seeds before
attributing a change in arrival time to the route.

To stress the same approach ten seconds earlier at Faster speed, add
`--shift-loops -224`. This shifts all spawns together in both arms. The
original evidence stays in the sidecar. Keep shifted tests separate from
runs at recorded times.

```sh
python3 -B tools/eval-loop/raid_defense_drill.py "$RUN/reapers.json" \
    "$RUN/matchplay" "$RUN/boost" --raider "$RUN/raider" \
    --seed 789 --limit 6800 --boost-pair --shift-loops -224
python3 -B tools/eval-loop/pair_timeline.py \
    "$RUN/boost/control.json" "$RUN/boost/candidate.json"
```

The timeline compares accepted orders with the first two Stalkers seen,
their arrival within 14 tiles of the expansion and their presence at first
visible Reaper contact there. These sightings do not establish which
Gateway produced which tag. Buff observations and cast receipts come
from the local player. Check replay tracker deaths before diagnosing a
retreat or a missing unit.

### Reproduce an attack on a base

Run `tools/eval-loop/construction_losses.py` on a flat replay folder to find
repeated enemy kills of unfinished structures. Defaults group the same type
within six tiles and twenty seconds. Review Terran add-ons separately.
A nearby restart can belong to a different parent.

Use a native report and its saved replay to select a player and interval.
The example takes the host of a duel on a map that reproduces its start.
Omit `--player host` for a computer match. Pick a window with one completed
town hall at the beginning. Run from the repository root with the arena
and build directories above.

```bash
export PYTHONPATH="$ARENA/pylibs:tools:tools/eval-loop"
export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python
cargo +nightly-2026-08-15 build --release --locked --bin siege \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl
cp "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/siege" "$RUN/"
python3 -B tools/eval-loop/siege_drill.py mine "$RUN/duel.json" 6384 7552 \
    --player host --radius 14 > "$RUN/waves.json"
for mode in ordinary response
do
    opts=()
    if [ "$mode" = response ]; then opts+=(--recall); fi
    python3 -B tools/eval-loop/siege_drill.py run "$RUN/waves.json" \
        "$RUN/siege" "$RUN/$mode" --limit 9632 "${opts[@]}"
    python3 -B tools/eval-loop/siege_review.py \
        "$RUN/$mode/baseline.json" "$RUN/$mode/shelter.json"
done
python3 -B tools/eval-loop/siege_review.py --recall \
    "$RUN/ordinary/baseline.json" "$RUN/response/baseline.json"
```

Mining verifies map and replay hashes and samples player vision every four
loops. It records the first local appearance of each mobile enemy with a
ground weapon. The separate `siege` executable spawns fresh units at those
relative positions in a computer game. Health, previous orders, economic
state and enemy decisions can all differ from the source. Use new output
directories for a nearby start (`--offset 1.5` shifts the attack along Y),
additional defenders (`--guards 48 6`), or a later cutoff.

The two arms compare ordinary construction with sites screened for visible
weapon reach and exposure along a straight builder route. SC2 returns path
lengths, so actual detours can cross danger. Optional recall applies to both
arms. A visible attacker in reach of a home building can redirect idle
defenders and accepted outbound attack moves. Local combat takes priority.
The review checks the first changed command, observations and casualties.
Check the last common clock, remaining town hall health and worker count,
then follow survivors through the next exchange. A limit is inconclusive.

To separate the effect of a standing guard from a mid-fight recall, run
the same drill with the following switches. Both arms enable recall and
use ordinary placement. The second arm withholds one departure group's
worth of supply from outbound routes. The army controller retains these
units for local combat. The first command difference can precede the
attack, so the review checks for a reduced outbound order and identical
observations through that order. Compare the forces present at contact.

```bash
python3 -B tools/eval-loop/siege_drill.py run "$RUN/waves.json" \
    "$RUN/siege" "$RUN/home" --limit 11648 --recall --reserve
python3 -B tools/eval-loop/siege_review.py --reserve \
    "$RUN/home/baseline.json" "$RUN/home/reserve.json"
```

### Test rapid target changes

The steady-fire experiment lets a unit keep aiming during a reload if
its current target remains visible, armed, in reach and lower in combined
health and shields than the proposed replacement. Ready fire and hazard
escapes still take priority. This is an experiment in the combat controller.
The ordinary player and packaged guests keep their existing policy.

```bash
python3 -B tools/eval-loop/siege_drill.py run "$RUN/waves.json" \
    "$RUN/siege" "$RUN/aim" --limit 11648 --offset 1.5 --recall --reserve --steady
python3 -B tools/eval-loop/siege_review.py --steady \
    "$RUN/aim/baseline.json" "$RUN/aim/steady.json"
for arm in baseline steady
do
    python3 -B tools/eval-loop/target_switches.py "$RUN/aim/$arm.json" \
        --start 6384 --end 6552 --output "$RUN/aim/$arm-switches.json"
done
```

With `--steady`, both arms use the requested recall and reserve settings.
The first changed order must remove a target switch during a reload.
For matched follow-up, pass the same repeated `--actor TAG` and `--enemy TAG`
arguments in both arms after checking identities. By default the tool
selects the actors involved in each run's switch attempts and their command
groups. Those sets can differ. A cooldown increase relative to expected
decay suggests a shot. It cannot identify which hit caused an HP change.
Check the replay for deaths and follow the encounter until the base recovers
or falls. To test the same policy in pro formations, use
`study_formations.py --alternative steady-fire` with the inputs below.

Use `--alternative coordinated-fire` to check whether keeping aim splits
a squad's fire. During a reload the unit keeps its weaker target only when
more of its squadmates already attack that target than the replacement.
Count a squadmate once and only within weapon reach. Lifted units and
ground units escaping an impact zone provide no support. Equal counts
use the ordinary focus decision. Compare several seeds, inspect each
front and check whether extra kills persist beyond the first cutoff.

### Research speed during ordinary Zerg production

Gas openings can buy Metabolic Boost when Zerglings and Roaches are
alive, both resources are on hand and the expansion planner is not
saving. The 12 Pool keeps its book supply trigger and may save minerals
after collecting the gas. Both modes use the game's upgrade cost and
the same ledger, idle Spawning Pool selection and retry logic. A receipt
holds the slot briefly. Only a visible research order or a completed
upgrade counts toward the opening transition.

When reviewing a change, compare the first Roach, Drone and army
production, expansion timing and worker losses at equal clocks. Check
the replay upgrade against the reported completion. Faster movement can
cost enough production to lose a fight elsewhere.

### Run the native rush opening

The same controller reads a goal for the race of our first town hall.
It caps workers, prioritizes supply and production, and assembles the
first wave from completed units. An accepted launch returns the economy
to ordinary gas and expansion goals. A timeout at loop 4704 also releases
the economy if the first attack could not launch. Check the exit reason
in the Rust report before scoring a rush.

| Race | Worker cap | Production sites | First attack |
|---|---:|---:|---|
| Protoss | 14 | 2 | 4 Zealots |
| Terran | 14 | 2 | 6 Marines |
| Zerg | 12 | 1 | 10 Zerglings |

Build each archive from the matching base profile. The R suffix
identifies the native rush cohort. The C suffix remains the Racket
cheese control.

```bash
for race in P T Z X; do
    python3 -B crates/mothman/tools/native_archive.py --binary "$RUN/matchplay" \
        --profile-source "ladder/Mothman-$race.zip" --output-dir "$RUN/rush" \
        --name "Mothman-${race}R" --rush-goal --gas --expand
done
```

### Audit a ZvP 12 Pool opening

The local Zerg host can try the 12 Pool against a Protoss guest. The
opening uses the ordinary spending ledger. Regenerate the embedded book
from the Racket build after changing its steps. The exporter rejects
unsupported changes. A normal Rust build reads the checked-in JSON.

```bash
ARENA="$HOME/sc2-local-arena"
RUN=$(mktemp -d "$ARENA/pool.XXXXXX")
export CARGO_TARGET_DIR="$ARENA/native-target"
racket crates/mothman/tools/export-pool.rkt > "$RUN/pool.json"
cmp "$RUN/pool.json" crates/mothman/src/bin/matchplay/pool.json
cargo +nightly-2026-08-15 build --release --locked --bin matchplay --bin siege \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl
cp "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/"{matchplay,siege} "$RUN/"
python3 -B tools/eval-loop/native_duel.py "$RUN/matchplay" \
    --host-race Zerg --guest-race Protoss --map AcropolisAIE.SC2Map \
    --seed 1155284125 --loop-limit 8400 --timeout 300 --caps 540 260 900 \
    --gas --expand --host-twelve-pool --replay "$RUN/attack.SC2Replay" > "$RUN/attack.json"
python3 -B tools/eval-loop/pool_review.py "$RUN/attack.json" --require-launch
python3 -B tools/eval-loop/pool_pressure.py "$RUN/siege" "$RUN/pressure"
```

Repeat the duel without `--host-twelve-pool` using new output paths and
omit `--require-launch` for the control. Check starting locations in the
reviews before comparing results. A shared seed can still give different
starts. Compare the first eligible replay loop with the first accepted
wave order. Only live Zerglings count toward the launch. The 14 Drone cap
can stay in effect after the opening ends. Check `worker_cap_release`
separately from `opening_exit`.

The separate siege drills test a worker rush, a cannon rush, an unsafe
natural and a later attack. Each checks new visible units and the exit
decision. If terrain displaces the late wave, inspect the observations
and rerun with `--case rush --late-offset DX DY` in a new directory.
These tests cover the decision to leave the opening. The native fallback
uses ordinary Zerg production and has only a subset of the Racket threat
detectors and follow-up builds. Ladder profiles still use Racket.

### Test reinforcement timing

By default, replacements can follow any surviving Zergling. In the
experiment, once SC2 accepts an outbound order for a member of a new
group, its peers can follow even if the scheduler split their orders.
Fresh units must reach the opening supply threshold together. This rule
only applies while the wave policy is active. Local combat and home
defense still see the whole army.

Use the frozen executable above. Run both drills against a computer so
the lobby seed is reproducible.

```bash
for arm in base batch; do
    extra=()
    if [ "$arm" = batch ]; then extra+=(--batch-waves); fi
    python3 -B tools/eval-loop/native_match.py "$RUN/matchplay" \
        --race Zerg --opponent Protoss --difficulty 7 --seed 1155284125 \
        --map AcropolisAIE.SC2Map --loop-limit 6000 --caps 540 260 900 \
        --gas --expand --twelve-pool "${extra[@]}" --study-from 2120 \
        --replay "$RUN/$arm.SC2Replay" > "$RUN/$arm.json"
done
python3 -B tools/eval-loop/batch_review.py "$RUN/base.json" "$RUN/batch.json"
```

The comparison checks the recorded seed, starts and observation history
through the first changed order. It rejects a delay to a member of the
original wave. Review losses on both sides. Known resource values are
estimates and the end of a drill gives no winner. In a native duel use
`--host-batch-waves` with `--host-twelve-pool` for a separate transfer
check. Multiplayer lobby seeds may differ even with the same request.

### Test a raid while the opponent is mining

Use the frozen static siege binary in a new output directory. The computer
plays normally at its starting base. The drill places ten allied Zerglings,
a defending Zealot and two later Zerglings relative to that base. The
opponent controls the Probes. A worker pull is possible in this setup and
is never prescribed. The local setup checks the start location and map hash.
Only the drill reads the spawn offset. No worker or building orders come
from the fixture.

```bash
spec=tools/eval-loop/worker-pull.json
python3 -B tools/eval-loop/pull_drill.py "$spec" "$RUN/siege" "$RUN/pursue"
python3 -B tools/eval-loop/pull_drill.py "$spec" "$RUN/siege" "$RUN/step" --yield-ground
python3 -B tools/eval-loop/pull_drill.py "$spec" "$RUN/siege" "$RUN/shift" --yield-ground --dy 1
```

Each run saves its spec, both player traces, two replays and
`comparison.json`. Check the observation digest and neutral identities
through the first different command. A null match flag means there was
no command difference. The study records ordered ability IDs for allied
units with multiple orders. Review the current target and follow-up before
classifying an overwrite. Missing queue data in older traces is inconclusive.
To inspect another location or a shorter window, run the same reviewer on
a pair of native computer games.

```bash
python3 -B tools/eval-loop/pull_review.py "$RUN/step/control.json" "$RUN/step/yield.json" \
    --center 33.5 138.5 --from-tick 504 --through-tick 900
```

The computer match flags select separate experiments. `--pursue-worker`
declines a switch to an unarmed structure when the old target is a visible
worker just beyond reach, another local ally is targeting it, the path is
clear and the volley cannot confirm a structure kill. It leaves queued
orders intact. `--yield-ground` allows a short step on cooldown in a losing
exchange. A chain of nearby attackers and defenders defines one fight.
Separate fights get their own estimates and destinations. Unarmed buildings
block movement without contributing to a mobile exchange. Bunkers and
armed buildings keep the estimate conservative. The computer option allows
yielding without a recent damage requirement. In the formation drill the
operation also checks pressure. Both experiments stay off by default.

The SC2 tracker measures enemy-credited deaths by location. Income rates
cover the whole player. Player vision supplies the visible units, target
tags and town hall vitals. Losing sight of a building cannot confirm a kill.
Debug spawns require the recorded live observations for inspection. Do not
rely on replay playback alone to reconstruct them.

### Follow a retreat through the next attack

Use two native ZvP studies with the same opening through the decision
and a third on the same map from the opposite start to locate the main.
The example uses a Zergling attack at loop 3332. It places the attackers
from 64 loops earlier beside a base where the computer is still mining.

```bash
python3 -B tools/eval-loop/return_review.py "$RUN/c0.json" "$RUN/c1.json" --details > "$RUN/moves.json"
python3 -B tools/eval-loop/return_drill.py "$RUN/c0.json" "$RUN/c1.json" "$RUN/g0.json" "$RUN/return.json" \
  --decision-tick 3332 --source-tick 3268 --spawn-tick 504 --duration 576
python3 -B tools/eval-loop/pull_drill.py "$RUN/return.json" "$RUN/siege" "$RUN/return-pair" --break-chase
```

The computer controls all defenders. Check the units present at spawn.
Later starts may include an army produced during setup. This drill tests a
decision in similar terrain with fresh defenders. It cannot restore the
original orders, cooldowns or economy. Compare with the original opening.
A cooldown reset indicates a new attack cycle. Confirm damage and kills
separately. A nearby move destination alone cannot identify an overwrite.

The optional `--break-chase` experiment narrows `--yield-ground` to single
attacks on mobile targets that no local ally is attacking. It protects queued
orders and caps the step at the estimated distance the unit can travel in
half its remaining cooldown. The options are mutually exclusive. Both
are disabled by default.

### Check whether attackers should finish a town hall

Add `--finish-site` to the treatment side of a native computer match.
Hold the other flags fixed. Check the first changed order in
`pull_review.py` and look at the attackers at that site.

```bash
python3 -B tools/eval-loop/objective_capture.py "$RUN/g0.json" "$RUN/g1.json" \
  --objective-tag 4358668289 --from-tick 3556 --through-tick 3864 > "$RUN/local.json"
```

This example uses a visible natural Nexus in an Incorporeal opening.
Choose the tag and interval from the actual study when testing another
game. Each frame includes the original command batch for context.
The local unit list and retained actors are scoped to the selected site.
Recent captures also show construction progress, health and shields.
Use the replay tracker to distinguish a destroyed base from lost vision.

The operation groups attackers already in reach with a single attack on
the same unarmed town hall. It excludes units claimed by other proposals.
When workers are in reach, the operation estimates whether the group can
finish under continued fire from those workers and any escorts. Incomplete
buildings need consecutive visible observations. The estimate allows for
growth up to completion. It assumes sustained fire, stable construction
speed and no blocking. Incoming spells and future reinforcements can
invalidate the estimate. The tactical controller can still evade a hazard.
Other units stay with their previous group. The experiment defaults off.

### Check repeated tactical results

```bash
python3 -B tools/eval-loop/target_identity.py "$ARENA" --after "$FIRST_RUN_NAME" > "$RUN/exposure.json"
```

Set `FIRST_RUN_NAME` to a directory name in `eval-loop/runtime/runs`.
The audit reads completed target batches after that run, checks candidate
report hashes and counts versions of bot files, scenarios, starts and
requested seeds separately. It leaves scheduling unchanged. Matching bot
files alone cannot establish an identical game.

For changed results with matching observation offsets and recorded starting
units, compare the first 32 accepted commands when both reports include
them. Positions and unit types stand in for tags that vary across launches.
Older reports have only the first sample per ability and result. An apparent
change in the first caster can be a reordered selection. Equal samples
cannot rule out differences in repeated orders or later play.

### Check an experimental native package

```bash
python3 -B crates/mothman/tools/native_archive.py --binary "$RUN/matchplay" \
    --profile-source ladder/Mothman-T.zip --output-dir "$RUN/native" --gas --expand
zip="$RUN/native/Mothman-T.zip"
digest=$(sha256sum "$zip" | cut -d' ' -f1)
python3 -B tools/eval-loop/native_archive_smoke.py "$RUN/matchplay" "$zip" \
    --archive-sha256 "$digest" --loop-limit 6608 --timeout 240 \
    --replay "$RUN/guest.SC2Replay" > "$RUN/guest.json"
python3 -B tools/eval-loop/duel_review.py --require-economy "$RUN/guest.json"
```

The local launcher imports the race and three fair-play budgets for P, T,
X or Z. Add `--name Mothman-T2` to the build command to test the Terran
v2 launcher and set `zip` to the resulting `Mothman-T2.zip`. The same
suffix works for the other three races. A v2 alias changes the launcher
identity and keeps the chosen native policy. The experimental ZC launcher
below has a fixed opening. A separate XC experiment selects an opening
at game start. PC, TC and production C selection are still unavailable.

The offline `profiles::CheeseRouter` can select a playbook for each of the
12 identities. It accepts the rolled race, opponent race evidence, seed
inputs and profile settings. Keep a router for the whole game. If Random
reveals an incompatible race, the selection keeps its original book and
signals a fallback. Only the ZvP 12 Pool has an experimental executor.
This library does not change archive eligibility or execute any orders.

The `books` catalog contains the 18 cheese openings and 15 macro and
reactive books from the production registry. `books::transitions::evaluate`
takes an observation, scouting signals and a book lookup. It returns the
active book, ordered steps, gas pull, posture and handoff decision.
Project accepted orders that have yet to appear in the observation with
`BookWorld::with_commits`. Remove observed, rejected or cancelled orders
from that input before the next evaluation. After a fallback, cleanup
preserves placed foundations, expansions and ordinary construction.

Regenerate the catalog after editing a production book. The external
test checks its bytes, then compares the Rust decisions and step
readiness with the production Racket evaluator across all 33 books.

```bash
racket crates/mothman/tools/export-books.rkt > "$RUN/books.json"
cmp "$RUN/books.json" crates/mothman/src/books.json
cargo test --manifest-path crates/mothman/Cargo.toml --locked --test books -- --include-ignored
```

### Check a book against live production

Use a frozen local matchplay binary. A shadow book follows its own
branches until handoff and cannot issue orders. Run the same seed once
without the trace to check that observations and commands agree.

```bash
args=("$RUN/matchplay" --race Zerg --opponent Protoss --seed 789 --difficulty 1
      --caps 540 260 900 --map AcropolisAIE.SC2Map --gas --expand --twelve-pool
      --loop-limit 6000 --study-from 4)
book=zvp-12pool-ling-flood
for arm in plain shadow gas; do
    extra=()
    if [[ $arm == shadow ]]; then extra=(--shadow-book "$book"); fi
    if [[ $arm == gas ]]; then extra=(--book-gas "$book"); fi
    python3 -B tools/eval-loop/native_match.py "${args[@]}" "${extra[@]}" \
        --replay "$RUN/$arm.SC2Replay" > "$RUN/$arm.json"
done
racket crates/mothman/tools/check-books.rkt "$RUN/shadow.json" "$RUN/gas.json"
python3 -B tools/eval-loop/book_review.py "$RUN/shadow.json" --control "$RUN/plain.json"
python3 -B tools/eval-loop/book_gas_review.py "$RUN/shadow.json" "$RUN/gas.json"
```

The gas experiment uses the book to authorize a gas purchase only when
the provider has no open slot and both purchases are funded. A Drone
can start an Extractor during a Larva shortage. The existing ledger and
scheduler still approve the builder, target and price. Keep the option
off for ordinary openings until the change improves combat consistently.

For other openings omit `--twelve-pool` and pass the declared races for
the selected book. The ordinary controller keeps its own strategy.
A ready step means its trigger and prerequisites hold. Affordability
does not establish that a producer, placement or command slot is free.

`books::observation` counts player-visible units, orders, upgrades and
foundations. It corrects net production for confirmed deaths of previously
counted units. An unobserved loss or cancellation can still mask a start.
The receipt tracker projects accepted book orders until the observation
catches up or the order fails. A successful replacement clears the old
claim for that actor. The Racket checker recomputes decisions on the
normalized inputs. It does not independently reconstruct those inputs.
Current scout signals cover visible worker, cannon, pool, proxy and
one-base attack evidence. Double gas, air or cloak and footprint
blockage remain unset. Broader live building, placement, production and
attack decisions still require dedicated execution support.

The symbol catalog comes from the Racket actuator tables and a frozen
SC2 ResponseData capture. Regenerate for a patch with
`racket crates/mothman/tools/export-symbols.rkt "$MOTHMAN_WEAPON_DATA" > "$RUN/symbols.json"`.
Check the catalog against `crates/mothman/src/books/symbols.json` and
run the book tests before updating it.

Compare routing with the workflow, packaged races and Racket registry.
The runtime test also checks seed derivation and race changes around the
45-second lock. A cold production Racket load can take several minutes.

```bash
cargo test --manifest-path crates/mothman/Cargo.toml --locked --test profiles -- --include-ignored
```

### Test every pairing across sixteen bots

Choose a new directory outside the checkout for `MATRIX`. Set `ROUND` to
the four-slot comparison below and `VERIFIED` to the AI Arena readback
with the Racket v2 and cheese archive checksums. The four Rust rush
archives come from `ladder/rush`. Run from the repository root.

```bash
export PYTHONPATH="$ARENA/pylibs"
python3 -B tools/eval-loop/native_round_robin.py stage "$MATRIX" \
  --comparison "$ROUND/versus" --release-verification "$VERIFIED" \
  --rush-zips ladder/rush
python3 -B tools/run-local-sc2-arena.py --repo-dir "$MATRIX" \
  --arena-dir "$MATRIX" --roster "$ARENA/bots/roster.json" \
  --match-file "$MATRIX/matches.json" --mothman-mode zip --maps all \
  --container-runtime podman --network none --concurrency 10 \
  --schedule-order sequential --max-game-time 33600 --timeout-sec 1500 \
  --run-id all-pairs --record-archives
python3 -B tools/eval-loop/native_round_robin.py review "$MATRIX" \
  "$MATRIX/runs/all-pairs" --output "$MATRIX/review.json" \
  --remaining "$MATRIX/remaining.json"
```

The 120 games cover each pair of distinct slots once. Every bot goes
first seven or eight times. Review works during a run. Only retry the
remaining schedule after the original job stops, using a fresh run ID.
Pass both run directories to review. It rejects duplicate verified results.
Each Random game covers its actual race draw. Check starts and races
before comparing two runs with the same seed.

To verify standings for these exact archives, set `SUMMARY` to a downloaded
`all_bots_summary.json`, `RUN_ID` to the workflow run and `AT` to the
readback time with UTC offset. Account ratings include earlier uploads.
The scorecard shows new entries as unranked until they play.

```bash
python3 -B tools/eval-loop/native_standings.py --summary "$SUMMARY" \
  --archives "$MATRIX/ladder" --runtime "$ARENA/eval-loop/runtime" \
  --run-id "$RUN_ID" --at "$AT"
```

### Measure movement between shots

During a reload, a ground shooter holding a position can step away
from an armed ground opponent before taking damage. It needs
longer range, enough speed to keep pace and enough room to move at
least its radius without losing the next shot. A short move already
in progress gets the remainder of the reload before the next attack.
If nearby weapons can finish the target before the shooter falls,
the shooter holds its position.

A wounded shooter can also give ground to a faster enemy or aircraft
when a healthier combat unit is in range to cover it. The shooter must
outrange the threat and currently be within its reach. Check the direct
escape and then adjacent angles. Aim just outside the enemy weapon
circle, leaving a half-radius margin where possible. The step must fit
within the existing short movement limit. A unit can delay its next shot
during this maneuver. Health and shields show current wounds, but they
do not identify who fired the last shot. SC2 handles moving blockers.

When the shooter is the only friendly unit in the local exchange,
it can instead use its full range advantage during a reload if it is
already in reach and sustained fire predicts a loss or tie. The step
is bounded by movement speed times remaining cooldown, up to 4.4 tiles.
Acceleration, turning and pathing can make the actual move shorter.
Unknown damage cannot authorize this solo move. If only a Pulsar Beam
can hit the defender, the estimate allows an immediate shot and uses
the visible energy to bound the remaining fire. This assumes no energy
recharge during the exchange.

An automatic attack in SC2 can leave two observed orders even when
the bot sent no queue. The runtime records accepted appends per unit
until a new primary command succeeds or the unit dies. On defense,
an explicit follow-up protects the queue through reloading and aiming.
An immediate hazard can still interrupt. Without a known append,
a local attack can interrupt an attack-move or leave a return point
within one body diameter. Longer queues, other targets, distant moves
and casts still block the step. Without dispatch history all second
orders block the step. Rattle checks the permission in `may_resume`.

The exchange estimate assumes sustained fire using the observed weapon types
and excludes distant reinforcements. Unknown damage leaves the range,
movement and safety checks in control.

The movement stays within weapon range of the observed target position.
It must clear terrain, structures and known hazards without ending
deeper in another enemy's range. It costs a regular order. Rattle checks
the range, speed, cover, solo risk, commitment and reload decision in `can_kite`. Rust
tests cover nearby support, target continuity, pathing and crossfire.
Use the drills below to measure how those decisions play out in SC2.

Recreate the six Marines and three Zealots from the first contact in
game 10 of the Acropolis round robin. The drill uses their positions
at loop 4304. SC2 supplies fresh units and health. The opponent is a
scripted local client. Both sides of the comparison use the same raider.

```bash
for case in road-nw road-se roadplus-nw roadraid-nw stalkers-se roaches-nw sweep-se equal-nw; do
  python3 -B tools/eval-loop/reload_drill.py "$ARENA" "$RUN/raider" \
    "$CONTROL/matchplay" "$RUN/matchplay" "$RUN/drills" "$case"
done
```

Use a fresh output directory under the arena for each repetition. The
suffix selects the starting corner. Roadplus adds a Stalker. Roadraid
places two extra Zealots near the mining base 56 loops after contact starts.
Other cases swap the squads to test speed, reach and numbers. Both arms end at loop
480 and save the trace and replay. Use `--loops 1344` to follow the
next production cycle. Add `--start 896` to move both fights later in
the opening. Deaths are grouped by the closer location, the town hall
or the initial squad position. This split works for the two fixed
locations in this drill. Check the timing of the first move,
cooldown rises, losses on both sides, charged events, worker orders and
minerals collected. Check the supply and worker snapshots when a surviving
unit could prevent another worker from starting. Cooldown rises approximate
shots by the original squad. A move during reload can have other causes. Unit values estimate resource losses.
Repeat both arms because identical seeds can give different fights.

For each squad fight, compare `first_front_exchange.kill_after` with
`loss_after`. Both count loops from squad spawn. Equal values mean a
simultaneous trade. A null value means no such death was observed.
At home, `defense.first_worker_targets` counts how many workers were
assigned to each target on the first accepted defense attack frame.
For example, [3, 3] means a split across two targets. An empty list
means no attack, and null means the target was unavailable.

For each death in the replay, `exchanges` shows the last observation
strictly before it, up to four loops earlier. Compare enemy health
plus shields and the number of local friendly units targeting each
enemy in their first order. A target can stay selected during reload.
Use the count to check targeting. It cannot establish which shots landed.
Tags identify units within one game.
A missing sample or unavailable target counts appear as null. An empty
enemy list means no enemy was observed there. Only the replay confirms
deaths. Check the home and front exchanges separately during a raid.

### Isolate worker defense during a second fight

Use the same two Zealots near a mining town hall in all three cases.
The first has only workers. The second adds a squad elsewhere so it
consumes supply. The third adds enemies beside that squad. The home
raid arrives at loop 96 in each game. Try both starts and repeat with
`--start 896` after early production.

```bash
for case in home-nw reserve-nw roadraid-nw home-se reserve-se roadraid-se; do
  python3 -B tools/eval-loop/reload_drill.py "$ARENA" "$RUN/raider" \
    "$CONTROL/matchplay" "$RUN/matchplay" "$RUN/mining" "$case" --loops 1344
done
```

Compare the home losses in `window` through 440 loops after the squad
spawns. The reserve can travel across the map and fire later in the
game. The reviewer rejects reserve fire inside that window and reports
the first observed weapon cooldown. Treat full runs as follow-up evidence.

Use `probes` or `drones` in place of `home` to change the worker race.
Use `single` for one Zealot or `lings` for six Zerglings. Compare worker
losses, survivors, home kills and minerals over the same interval.
A high kill count on the road can hide a lost mining base.

The defense record includes the first accepted attack and the number
of distinct workers sent by mineral support. Scheduler omissions count
tag decisions after the visible raid. An empty object means the scheduler
dropped none. Null means the trace lacks coverage. A worker withheld by
the planner, including a builder reserved for production, never reaches
the scheduler. Check rejected commands separately.

When a raider disappears, check the next observation for an attack
on another threat at the mineral line. Workers already assigned to
defend can switch together when exactly one threat remains within
their safe intercept distance. With multiple threats the group planner
allocates workers. A brief assist ends after one swing. Other
controllers can take over by issuing a new order. Compare
workers left and minerals gathered through loop 1344 as well as
the first kill. A defense can fail after the first attacker dies.

### Defend a mining expansion during an attack

Match 5228135 on Incorporeal had six Reapers at the natural while our
Reaper was across the map. The drills use the same map and side.
The guest starts as Zerg and gets one attack-move per raider.
It does not model Reaper grenades, deliberate focus fire or kiting.
The bot assigns seven new SCVs to real patches at the second Command
Center. The drill checks all seven accepted gather orders before the raid.
The starting positions, reinforcement timing and health are approximations.

Use frozen static Linux binaries in a fresh directory under the arena.
Build the guest with the same target as matchplay and the raider source
from this revision.

```bash
for case in line light side parallel crossfire mix; do
  python3 -B tools/eval-loop/expansion_raid.py "$ARENA" "$RUN/control" \
    "$RUN/candidate" "$RUN/raider" "$RUN/$case" "$case"
done
```

Compare line with parallel to see how a distant attack changes defense.
Light halves the Reapers. Side shifts the entry point. Crossfire and mix
put Roaches and Ravagers on opposite sides of the route to the main.
Count SCV and Marine deaths, minerals collected and charged events
together. Use the lowest observed Hatchery health and attackers still
forward to check what happened to pressure elsewhere. An unseen Hatchery
has no health reading. Each multiplayer lobby has its own random seed.
The candidate also feeds the control identical observations until their
first different request. A difference in deaths alone can come from the
lobby even with identical requests.

The `distant_focus` report follows the original attackers from loop 168.
It counts each unit whose observed attack target changed after a successful
order, grouped by the two target types. A return requires the same unit
to switch back to the original enemy tag within eight loops. Check that
both enemies stayed visible and compare the trades before treating a
switch as a mistake. A group command can change several units at once.

When ranking unarmed targets, the controller checks the same weapon,
armor and shield data used to split a volley. It gives lower priority
to a target that would survive and take only minimum damage from every
hit. Armed enemies keep priority. The Rattle check covers the decision
to defer a shot. The damage calculation has separate unit tests.

The default worker defense can send a miner to another completed base
after a hit or a potentially lethal volley with a visible ranged threat
in reach. The direct segments to both the base and patch must open the
distance from attackers and avoid entering another visible weapon range.
SC2 chooses the actual path. A cliff or a moving attacker can still make
that route unsafe. The worker keeps mining if no such refuge is available
unless another defense applies.

### Keep mining through an Oracle raid

In the local Persephone game with replay hash starting edfcaed1, our
Stalker was at (93,97) at loop 4800. Thssprtssbt's Oracle killed the
first Probe at loop 4927. It was at (34,149) by loop 5040. The game
had a forward Robotics Facility and a Shield Battery at home. The
drill keeps the Stalker position, map, side and mineral line. It uses
the starting economy, omits those buildings and accelerates the attack.

Use the frozen matchplay and raider binaries described above. Each
invocation needs a new output directory. Use the same guest for both.

```bash
for build in control candidate; do
  python3 -B tools/eval-loop/beam_defense.py "$ARENA" "$RUN/$build" \
    "$RUN/raider" "$RUN/beam-$build" forward --rush
done
```

Try `home` and `ramp` to move the Stalker. The `four` case starts a
group near the Nexus based on four Stalkers observed at loop 6000
in SKillous's Alcyone game aedd9746. They are free to leave before
the attack, so check their orders too. Use `patrol` for four Marines
near home and `marines` or `spearhead` for four Marines or four Stalkers
far away. Try `probes`, `scvs` and `drones` to remove support. Add
`--flank` to approach from the side. Omit `--rush` for the standard
build goal. Add `--shadow "$RUN/control"` on the candidate to locate
the first different request on identical observations.

The guest confirms Pulsar Beam from its buff before issuing one
attack-move. It uses SC2's targeting and starting energy. The live
opponent can choose targets and bring more energy. SC2 can report
zero weapon range for an active beam. The controller uses the visible
buff and the beam range from the game constants. Miners can move away
while carrying cargo. Idle workers skip routes through the beam until
the route clears. The pathing check covers the destination and tests
straight segments against visible threats. SC2 chooses the actual path.

Review workers lost, total minerals collected, workers assigned by
loop and charged events together. Move counts cover workers with an
observed order target before the attack. A worker assigned to a patch
can still be on the way back to it. Compare several starts because
the multiplayer seed varies.

Run `patrol --rush` to keep four Marines near the mineral line during
the raid. Change `patrol` to `trio` or `reinforced` for three or five
Marines at the same location. Repeat with `--flank`. In `reload_steps`,
compare requested distance to the observed displacement from the order
to the next cooldown rise. A later move, disappearance or end of the drill can cut
the observation short. A missing rise gives no evidence of a shot. The
range fields measure center-to-center distance to the visible Oracle.
Cooldown rises alone cannot identify the target or confirm damage.

Add `--workers` to have the Oracle select visible workers after
its initial approach. It keeps its target while visible and alive.
The guest reports accepted target orders in `worker_targets`, with
the loop, Oracle tag and victim tag. Check deaths separately. Use both
this mode and the default attack-move. A Stalker can survive a pursuit
while failing to protect the workers against direct attacks.

Compare `four`, `split`, `split-ramp` and `home` from both approaches.
Before weapon range, a miner can move if it is the closest worker and
the visible beam carrier is flying directly toward it. The bot uses two
observations at most four loops apart and looks ahead up to two normal
game seconds. It only makes this early move if the nearby anti-air
force can win the estimated exchange. Each defender must be close to
both the worker and its base. Workers already in range keep their
emergency exit.

Check `worker_recovery` alongside casualties and minerals collected.
It follows workers with a unit target at the start of the raid and an
accepted Move afterward, keeping those present in the final sample.
`stationary_untargeted_loops` measures the final uninterrupted time
at the same coordinates with no unit target after the last Move. A
point order also has no unit target. Review long stops, especially past
the local mining radius of 14.5 tiles from home. In group moves the game
can place workers beyond the requested destination.

`visible_beam` reports the first and last positive beam observations
and transitions to inactive. The energy range uses only consecutive
active samples four loops apart for the same Oracle. In the Persephone
drills that cost was 0.359375 energy, or 1.4375 per normal game second.
Recheck that measurement after a patch. A gap in vision or an older
trace without energy samples cannot establish that the beam turned off.

For split defenses, compare `split` with `split-ramp` for two Stalkers.
Use `reserve --rush` and `reserve-ramp --rush` for three Marines and
one reinforcement. Swap `reserve` for `cyclone` to change the fourth
unit. Repeat each from both directions. Check how many defenders leave
before the raid, when each receives an order and when it can actually
shoot. Orders can precede arrival by hundreds of loops on this map.

Clem had a Marine and Cyclone near his main on Amphion (6a0cdbd8).
Cure killed an Oracle with a burrowed Widow Mine on Alcyone (b56ab4e0).
A Viking was nearby in a later sample. Both games were in 2024.
The squads here test those combinations at synthetic positions.
Compare `mine`, `viking`, `mine-viking` and `mobile-mine` with
`--rush`. The last case starts the mine unburrowed. SC2 supplies
the mine's automatic fire when burrowed. The drill does not issue
burrow orders. The regular production plan still chooses its own units.

`by_kind` separates the original defenders by their unit type at spawn.
`oracle_killer` comes from the replay tracker. A missing record does
not establish survival beyond the drill. Cooldown traces can miss
automatic abilities such as a mine shot.

The support report tracks the original squad by tag. It records accepted
attack orders within 14.5 tiles of home, the first observed local weapon
cooldown and crossings onto the enemy half of the map. Compare the first
crossing loop and the number crossing without a home order. A crossing
measures progress along the attack route. It says nothing about damage
at the far end. The replay supplies the Oracle death loop and losses.

For visible air attacks on working bases, operations ranks nearby mobile
anti-air by estimated travel time to the mineral line. It counts defenders
already fighting or returning first. It can redirect idle units and its
own accepted outbound routes if the group can clear the raid before the
first predicted loss. SC2 spreads group destinations around their center,
so a returning formation counts within the normal arrival radius. The
estimate assumes continuous focused fire and omits travel delays, terrain,
upgrades and healing. A confirmed beam with missing weapon data uses the
SC2 profile of 15 damage plus 7 against Light per 0.8601074 game seconds.

### Approach a screened Siege Tank

These Acropolis drills use the Tank, screening Marine and two approaching
Marines from loop 6960 of a local Mothman-TR versus Mothman-TC game.
Units start at full health. Support and alternate formations are synthetic.
The opponent uses SC2 auto attacks. The default host uses its regular
opening. Add `--rush-goal` to use the ladder rush policy on both builds.
Their opening flags must agree for a comparison.

* `gunpair` adds two trailing Marines.
* `gunopen` removes the Tank from that setup.
* `gunrelief` adds two more Marines 128 loops after the first four.
* `gunwave` sends twelve trailing Marines with the initial pair.
* `gunroad`, `gunridge`, `gunpass`, `gunlow` and `gunhigh` move that formation
  to different terrain on the same map.
* `gunraid` and `gunridgefight` add six Zerglings at the mineral line
  56 loops into `gunwave` and `gunridge`, respectively. Check home worker
  deaths and minerals alongside the separate front losses.
* `gunstalkers` and `gunroaches` use five Stalkers or seven Roaches
  on the ridge with a Protoss or Zerg host.

Use `-se` for the recorded side and `-nw` for the mirror. The bot considers
a flank when it estimates that the squad can beat a deployed Tank but
may lose someone before reaching firing range. If terrain blocks the
direct approach, half the squad can take a clear side route. The bot
checks each member's path before issuing one group attack order.
Check the first different request to see whether the intervention ran.

```bash
python3 -B tools/eval-loop/reload_drill.py "$ARENA" "$RUN/raider" \
  "$CONTROL/matchplay" "$RUN/matchplay" "$RUN/guns" gunwave-se --shadow
python3 -B tools/eval-loop/raid_divergence.py \
  "$RUN/guns/control/gunwave-se.json" "$RUN/guns/candidate/gunwave-se.json"
```

Compare the Tank death loop, Marine losses, and charged events. The
`artillery` report separates first player contact from visibility of the
Tank's terrain cell. A lethal volley counts deaths credited to one
deployed Tank in a single loop. Shots without kills are absent.

### Compare two builds on the same observations

The seed sent to SC2 can differ from the seed recorded in a multiplayer
replay. Even when units spawn in identical positions, the first weapon
cooldowns can differ before the squad receives a different command.

Run both host builds inside one offline container with `--shadow`. Each
build gets the same SC2 replies until their requests differ. Only the
host talks to the engine through the local relay. At the first different
request the relay stops the other process and records both requests and
the last observation tick. A placement query or camera move can differ
before any combat command. Read the requests before interpreting a change.
The drill repeats with the roles reversed in a second lobby.

```bash
python3 -B tools/eval-loop/reload_drill.py "$ARENA" "$RUN/raider" \
  "$CONTROL/matchplay" "$RUN/matchplay" "$RUN/compare" roadlings-nw \
  --loops 1344 --start 40 --shadow
python3 -B tools/eval-loop/raid_divergence.py \
  "$RUN/compare/control/roadlings-nw.json" \
  "$RUN/compare/candidate/roadlings-nw.json"
```

The comparison also accepts existing paired raid captures without a
shadow. Keep the matching raid files and original replays. The report
checks the builds used as shadows, scenario, opponent and replay evidence.
It lists lobby seeds, actual losses, and the first difference in unit
tags, sides, types, positions, health plus shields or cooldowns separately
for home and front. It compares local unit commands including acceptance
and queueing. These summaries omit hidden state and camera movement.
Only the shadow requests share identical input. The two final scores
still come from independent lobbies. Repeat with unchanged builds
to measure variance before drawing conclusions about combat outcomes.

### Check whether the defenders get a swing

An assigned worker blocked behind another melee unit can hit a raider
already in range if the original target is beyond reach. To keep focus
on weakened enemies, the alternative must have at most the original
target's remaining health plus shields. This only applies to ready
weapons on an active, unqueued defense assignment. It preserves brief
assists and the worker's original patch. The runtime waits for acceptance
before recording a switch.

Compare `defense.worker_contact.initial_workers` with `first_swings`.
The latter records the first observed cooldown rise for each member
strictly before the first home death, or through the end of the drill
if nobody died there. A swing can be against a different target.
`redirects` records accepted changes between visible enemies throughout
the raid, with both distances measured before the command. Null means
the trace lacks target information. Neither an accepted command nor a
cooldown rise proves damage. Check replay deaths and units left alive.

Run `roadlings-nw` with `--start 440` to catch a Zergling wave while
the squad fights elsewhere. Repeat with `roadraid-nw` to check that
defenders can still finish a wounded Zealot. Use a fresh output folder
for each repeat.

### Check when a wounded defender steps out of a fight

The mineral line controller can release an assigned attacker after a hit
while its weapon is reloading. It checks for a mineral patch on the same
line with a safe approach past visible weapons and hazards. It leaves a
ready attack or another controller's order alone. A miner can rejoin
if the walk to melee range covers the remaining cooldown. Route estimates
use the observed positions and unit speeds per 16 game loops. A moving
target or another unit in the way can change the actual arrival time.

Send six Zerglings against each worker type. The last case adds the
recorded Marine and Zealot fight on the road. Change the start time
to test how the response depends on the mining cycle.

```bash
for start in 40 80; do
  for raid in lings probelings dronelings roadlings; do
    for side in nw se; do
      python3 -B tools/eval-loop/reload_drill.py "$ARENA" "$RUN/raider" \
        "$CONTROL/matchplay" "$RUN/matchplay" "$RUN/line-$start" \
        "$raid-$side" --loops 1344 --start "$start"
    done
  done
done
```

The same raid can catch miners at different points on their routes.
Compare `defense.initial_worker_distances` first. It lists each local
worker's distance in tiles to the closest raider at the first visible
sample, measured center to center. Equal nearest distances alone do
not establish equivalent formations.

Each entry in `defense.worker_reloads` records an accepted Gather
from a worker that just took damage while on cooldown with a visible
enemy targeted. The next observed rise in that worker's cooldown
indicates a swing, even if it attacked someone else. Null means
the trace did not show another swing during continuous observation.
Count distinct workers separately, since one worker can leave more
than once. Check replay deaths, mineral income, actions charged and
the other fight alongside this timing.

### Check a worker's route to a supply site

A Terran replay showed eight attempts to place a Depot at (137, 37).
SC2 accepted the footprint and later reported that the worker could
not reach it. Depots, Pylons, batteries and sheltered buildings now
check worker paths in a batch and keep the first reachable site in
the plan's preferred order. The next observation can reopen a route.

The following drills isolate that choice on Acropolis. Static Turrets
or Cannons stand in for occupied tiles without increasing the supply
cap. Moving one blocker one tile opens a gap. The raid variant adds
two Zerglings at loop 392. The northwest start mirrors the layout,
but the planner may prefer a different site there.

```bash
for case in depotclosed-se depotopen-se depotraid-se depotclosed-nw \
            pylonclosed-se pylonopen-se pylonraid-se pylonclosed-nw; do
  python3 -B tools/eval-loop/reload_drill.py "$ARENA" "$RUN/raider" \
    "$CONTROL/matchplay" "$RUN/matchplay" "$RUN/access" "$case" --loops 1024
done
```

Compare the first order, number of attempts, matching foundation,
worker count and supply cap at the cutoff. An accepted order can
still fail while the worker is walking. The early layout isolates
access and does not recreate the original midgame economy.

### Check construction during builder travel

For ordinary home production the planner asks SC2 for the chosen
worker's route to each legal site in one batch. A shorter walk gives
raiders less time to occupy the site. Ties keep the original order.
Town halls retain their resource line centering. Explicit shelter plans
still prefer positions outside observed enemy reach.

```bash
for trial in home:856 probes:808 drones:704 roadraid:896; do
  for corner in nw se; do
    python3 -B tools/eval-loop/reload_drill.py "$ARENA" "$RUN/raider" \
      "$CONTROL/matchplay" "$RUN/matchplay" "$RUN/builds" "${trial%:*}-$corner" \
      --loops 1344 --start "${trial#*:}" --track-build
  done
done
```

The start sets the remote spawn time. Raiders appear 56 loops later.
Compare the first Barracks, Gateway or Spawning Pool foundation at the
ordered position. A null foundation means none was seen before the cutoff.
The `present_at_cutoff` field checks that same foundation tag on the
last frame. A replacement gets no survival credit. A null value means
construction never started. Score workers and mined minerals separately.
Delay runs from the first accepted command, including any retries. The
review records when an enemy center enters the three by three site.
This is a position check. Unit radii and path obstructions can affect
construction even when that check is clear. Only construction review
retains delayed invalid location and unreachable target errors for the
selected structure. All other command errors still fail review.

### Regroup after losing the front

Run the same drill on the parent and candidate binaries. A forward group
meets Lurkers and Hydralisks. Half a replacement wave starts at home.
The other half arrives at loop 440. Look at the first accepted long attack
order and worker casualties, then check that the group leaves when ready.
A forward survivor can keep fighting while replacements assemble.

```bash
for army in marines lings zealots stalkers roaches; do
  for raid in quiet attack; do
    extra=()
    if [[ "$raid" == attack ]]; then extra=(--raid 6); fi
    python3 -B tools/eval-loop/lurker_drill.py "$RUN/matchplay" "$ARENA" \
      "$RUN/$army-$raid" "$army" --raider "$RUN/raider" --regroup "${extra[@]}"
  done
done
```

Use a fresh output directory and add `--map TorchesAIE_v4.SC2Map` for
the second map. The raid hits at loop 248. The quiet control checks the
first departure through loop 716. Check `result.json` alongside the
replay and `trial.json` for each start. The drill places the units directly.
Use match replays to check whether production delivers them in time.

### Play all four Rust v1 packages against recorded Racket v2 controls

Use a frozen static `matchplay` and the arena with the recorded release.
The default check runs all four slots to loop 1024. Use `full` for a game
ending at victory, defeat or loop 33600. Both modes enable support tech
and the support wait. Each invocation creates its own directory under
`eval-loop/runtime/checks` and runs the eight archives in four offline
games. Tracked ZIPs and AI Arena entries stay unchanged.

```bash
bash tools/eval-loop/native-side-by-side.sh "$ARENA" "$RUN/matchplay"
bash tools/eval-loop/native-side-by-side.sh "$ARENA" "$RUN/matchplay" full
```

To check a single Rust candidate against all three fixed Racket races,
append its slot name. This runs three games in parallel. Choose
`Mothman-P`, `Mothman-T`, `Mothman-Z` or `Mothman-X`. For Random,
use the actual draw in each replay when comparing results.

```bash
bash tools/eval-loop/native-side-by-side.sh "$ARENA" "$RUN/matchplay" full Mothman-Z
```

For this mode, `review.json` indexes games by opponent. Recheck with
`native_round_review.py "$ROUND/versus/runs/comparison" --candidate Mothman-Z`.
It verifies both races, the selected Rust archive, each opposing archive
and all three client exits. This schedule cannot satisfy the four-slot
launch check. A seed can produce different starting positions on a repeat.

The script calls `stage_native_v1.py` and `stage_comparison.py` to verify
the Racket v1 sources and reconstruct v2 from the recorded release.
It saves `review.json` and fails if any Rust terminal report is missing
or disagrees with the replay. The proxy passes the loop limit to the
native client. A capped game tests shutdown and has no winner.
A clean run verifies packaging and participation. Review trades and
decisive results separately before switching any live slot.

For a diagnostic review of an older run, set `ROUND` to its printed
directory and use the following command. Check `rust_exit_verified`
for each slot.

```bash
PYTHONPATH="$ARENA/pylibs" python3 -B tools/eval-loop/native_round_review.py "$ROUND/versus/runs/comparison"
```

The review expects all four scheduled games and checks the staged map,
schedule and archive hashes. It checks the replay names, actual races,
commands from both players, clock and outcome. A crash, missing game or
replay mismatch stops the report. If the controller reports one loop
past the replay, a decisive result also needs a matching final Rust log
with the replay clock, player, race and outcome. Both clocks appear in
the report. The manifest records the files on disk.
It cannot attest which process ran on a remote server.

To compare two rounds, pass the previous run as `--baseline` to
`native_round_review.py`. The review checks the actual Rust payloads,
control hashes, launch settings, map, seeds and game limit. Different
spawn positions and Random race draws remain in the report as
unmatched games. A missing or invalid final Rust report also excludes
the pair, even if the controller saved the replay at the time limit. Compare trades through the earlier first Rust worker
loss, the 11200-loop drill cutoff and the earlier game end. A shared
schedule does not guarantee the same opening or enemy response.

For each Rust slot, read `before_rust_worker_loss` to separate the opening
from the final economic collapse. It counts priced and unpriced deaths
strictly before the first Rust worker loss, or through the end if no worker
died. The production counts include new workers after loop zero and
all completed town halls through that interval, including the starting
hall. Replacements and extra Hatcheries count even at the same base.
The forward subset uses straight-line distance to both starting
town halls. Check the replay before blaming an attack order. A defensive
fight at a forward base can also end up in that subset.

Read `runs/comparison/results.json` under the comparison directory. A
tie at the cap is a censored result. Check the actual race rolled by
each Random player. The proxy times the interval from observation to
the next action or step request. That interval includes protocol and
query costs. Compare those timings separately from game outcomes.
The root ladder archives remain Racket sources for v2 and cheese.
The Rust deployment uses separate single-slot plans described below.

### Test a second production line

Append `--support-tech` to **both** staging commands above. Use fresh
output directories for each trial. This enables Immortals for Protoss
and Siege Tanks for Terran. Random follows its actual race. The Zerg
package keeps its original options. Check the replay for a completed
facility, an attached Tech Lab for Terran, the first trained unit and
its participation in combat. A successful launch alone establishes
none of these. Compare casualties at the same game loop and check spawn
locations. A repeated seed can still produce a different Random matchup.

For a two-front drill, put the static `siege` executable in `RUN`.
The allied Tanks start near home. A second Marine attack tests whether
the army leaves too soon. Repeat with `--reserve`, `--recall`, or both
and fresh paths. Compare worker and Tank survival, enemy deaths and
the positions of the Tanks at loop 904. The `support_tech.transitions`
counter counts accepted commands, including commands to groups.
Check unit forms in the study frames for completed transformations.
In this drill the first units are spawned, so the reported first unit
time says nothing about production speed.

```bash
python3 -B tools/eval-loop/native_match.py "$RUN/siege" \
    --arena-dir "$ARENA" --map AcropolisAIE.SC2Map --seed 6792 \
    --race Terran --opponent Terran --difficulty 1 --caps 540 260 900 \
    --loop-limit 1500 --gas --expand --support-tech --study-from 4 \
    --siege-waves tools/eval-loop/tank_contacts.json \
    --replay "$RUN/contact.SC2Replay" > "$RUN/contact.json"
```

### Compare the first departure

The experiment holds the first melee group while longer-ranged support
is in production or expected from a working gas and tech path. Local
defense continues. Specialized waves, reserves and expansion guards
keep their own launch rules. Use `--wait-for-support` on both staging
commands to enable it independently of `--support-tech`.

The paired drill runner freezes the opponent, opening settings, map,
seed and executable within each pair. It records two replays and
reports. The case suffix describes the opposing spawn. Use a fresh
output directory for each invocation.

```bash
python3 -B tools/eval-loop/departure_drill.py "$RUN/siege" screen-nw \
    "$RUN/screen-nw" --arena-dir "$ARENA" --caps 540 260 900
python3 -B tools/eval-loop/departure_review.py \
    "$RUN/screen-nw/baseline.json" "$RUN/screen-nw/trial.json"
```

On AcropolisAIE, `screen` approximates the two Stalkers and Sentry facing
the first Zealots in the Rust versus Racket replays. `light` adds a
Zealot instead. `reinforced` adds a second pair of Stalkers.
`immortals` adds the later Immortal arrivals to the original defense.
`queens` exercises a Zergling attack against Queens and Roaches.
`factory` brings in a Reaper, Hellion and sieged Tank in TvT.
`crossfire` combines the original front with two Zealots at the home
mineral line at loop 5448. A wave with `"home": true` uses the player's
initial base as its origin even when the others use the opponent's start.
Each has `-nw` and `-se` variants. The built-in opponent still produces
its own units. The drill recreates a local encounter in a running economy.

Run `crossfire-nw` and `crossfire-se` with and without `--shelter` in
separate directories. Each pair fixes worker shelter in both games and
varies only the first departure. Home casualties cover the radius around
our main from the first raid through the end. The economy fields cover
both bases over the whole game. Positive `extra_workers_lost_at_home`
means the delayed departure lost more workers. Check minerals collected,
final worker count and buildings lost even if the forward trade improves.

Inspect the first changed order and departure composition. A null
change means the option never affected commands. Local net trade counts
known casualty costs within 18 tiles of the first injected defense for
896 loops starting at the first local death. Incomplete windows have
no local score. Whole-map net trade covers the complete fixed interval.
Both subtract our losses from enemy losses and list unpriced units.
A positive delta favors the trial. Compare worker deaths, expansion
time and absolute results too. Repeated runs of one start and defense
count as one distinct situation.

### Check the next fight after a defender dies

In an ordinary assault the operations controller remembers visible armed
defenders for one observation. A confirmed death lets the nearby ground
group reconsider the attack. It can move back toward the nearest owned
base if it faces a losing exchange, has no immediate shot or nearby
surviving support, and at least one member is expected to survive a
volley. Each withdrawing unit must match or exceed the visible pursuers'
base speeds. Terrain, creep, upgrades and temporary speed effects can
change the actual outcome. The controller checks the destination against
visible weapon ranges. It does not predict safety along the entire path.

Only a previously accepted army attack can be interrupted. A subsequent
accepted queue, move or order from another controller relinquishes that
permission. SC2 can show an additional order during target acquisition
even after an unqueued attack. The scheduler still prioritizes immediate
combat and hazard avoidance. Regrouping ends when normal control resumes.

Compare two frozen siege binaries from the same map and start. Put each
in its own directory under the arena, then use a fresh output folder.

```bash
python3 -B tools/eval-loop/departure_drill.py "$RUN/after/siege" pursuit-nw \
    "$RUN/pursuit" --baseline-binary "$RUN/before/siege" --arena-dir "$ARENA" \
    --caps 540 260 900 --loop-limit 10800
python3 -B tools/eval-loop/breakoff_review.py \
    "$RUN/pursuit/baseline.json" "$RUN/pursuit/trial.json" --window 448
```

With `--baseline-binary`, both arms wait for support. The PvZ pursuit
cases put Zerglings outside Queens and reinforce with Roaches. Reverse
the spawn and shift the last wave by 224 loops in either direction with
`--last-wave-offset`. Repeat the two Stalker waves in `reinforced`, the
late Immortals and the simultaneous home raids in `crossfire`.

The comparison checks settings, observation and command history up to
the changed order, plus replay hashes, starting bases and deaths through
that loop. It reports which affected tags are still observed 224 loops
later by default. If either game ends early, the shorter game bounds the
survival check and trade comparison. Each result keeps its own end time.
Check both outcomes and the next exchange before treating a temporary
improvement as evidence for the change. A missing tag could be loaded
into a transport. Only the replay death list counts as a casualty.

### Compare production decisions during an attack

When Terran support tech is enabled, a pending or completed Factory
protects the gas cost of the next Tank from replacement Reapers. Marines
can still train. A threat at home releases this reservation. The ledger
still decides which orders can be paid for.

```bash
python3 -B tools/eval-loop/departure_drill.py "$RUN/after/siege" factory-se \
    "$RUN/factory-se" --baseline-binary "$RUN/before/siege" --arena-dir "$ARENA" \
    --caps 540 260 900 --production --loop-limit 11000
```

Use `--production` on either the paired runner or `breakoff_review.py`
to isolate the first change to a production order. An army change on
that same frame invalidates the comparison. The report separates the
order time from observed facility, Tech Lab and first support unit times.
A missing time means the milestone was absent through the shared endpoint.

Repeat on both starts. The `mobile` cases omit the enemy Tank. The
`raid` cases add two Reapers at home during the attack. On `factory`,
shift the enemy Tank by 896 loops in each direction with
`--last-wave-offset`. Inspect both worker losses and the later fight.
The shorter opening drill can end before the first friendly Tank engages.

### Reproduce three waves approaching burrowed Lurkers

Use a frozen local `siege` build. The Acropolis drill sends three groups
toward three burrowed Lurkers and four Hydralisks. The optional Overseer
starts near the defenders. The player receives ordinary SC2 observations.
The controller runs the opening concurrently. The setup uses the approach
from the Rust ZvZ loss and compresses the reinforcement schedule.
Opponents can move and unburrow.

```bash
for army in lings roaches; do
    PYTHONPATH="$ARENA/pylibs" python3 -B tools/eval-loop/lurker_drill.py "$RUN/siege" "$ARENA" "$RUN/$army" "$army"
    PYTHONPATH="$ARENA/pylibs" python3 -B tools/eval-loop/lurker_drill.py "$RUN/siege" "$ARENA" "$RUN/${army}_eye" "$army" --overseer
done
```

Read each `result.json` alongside `trial.json` and `game.SC2Replay`.
A spine frame contains a hostile effect in player vision. It can have
several spikes from one shot. Burrowed Lurker frames count unit
observations separately. Neither count establishes continuous detection.
Compare losses within each army type. The two compositions have different
costs and the Overseer adds value of its own.

### Hold the defense in place while testing an approach

For an opponent that issues no orders, freeze both local binaries in
`$RUN` under `$ARENA`. The guest sets up the units and SC2 controls their
automatic attacks. The host runs ordinary `matchplay`.

```bash
PYTHONPATH="$ARENA/pylibs" python3 -B tools/eval-loop/lurker_drill.py \
    "$RUN/matchplay" "$ARENA" "$RUN/front" lings --raider "$RUN/raider" --limit 1120
```

Use a new output folder each time. Try lings, zealots, roaches, marines
or stalkers. Vary one factor per comparison. Use `--lurkers 0` for a clear
route, 1 for a single Lurker or 3 for the full defense. Use `--slow` to
space out arrivals, `--wide` to change the approach, `--overseer` to add
detection or `--raid` to spawn four hostile Zerglings at home at loop 144.
The default cutoff is 704 loops. A limit result leaves the outcome open.
Compare unique arrivals within 15 map units of the enemy main, deaths and
objective damage together. A force that stays home can have few deaths.

The operations controller infers a firing position from a complete line
of nine observed hostile spikes. It remembers each position for 24 loops
after the last sighting. Overlapping fire away from home can redirect
idle melee reinforcements and those following the controller's own march.
During an assault, a melee-only army also skips covered visible units
when choosing a new strategic target. It can still fight them locally.
Home recalls and direct structure objectives remain available.
The pathing grid helps choose a waypoint. SC2 still decides the route
between orders. The Rattle check covers the decision to consider a detour.
Path clearance, command acceptance and arrival need separate tests.

### Measure what happens at home during an assault

Use the same binary, clock and enemy setup for both trials. The second
trial moves four units from the second attack wave to the home base.
It keeps both the total army size and reinforcement times fixed.

```bash
for reserve in 0 4; do
    PYTHONPATH="$ARENA/pylibs" python3 -B tools/eval-loop/lurker_drill.py \
        "$RUN/matchplay" "$ARENA" "$RUN/raid-$reserve" lings \
        --raider "$RUN/raider" --raid 8 --reserve "$reserve" --limit 1120
done
```

Try 2, 4, 6 or 8 raiders. In `result.json`, compare `home_response`,
`arrived`, `minerals_collected` and both sides' losses. Count a recall
when an accepted army attack order sends a unit more than 24 units
from home to a point within 14 of the hall. Only later observed entry
counts as arrival. Assignment checkpoints can miss short interruptions
and do not measure mineral income. An early victory shortens exposure.

The operations controller considers each completed base separately.
It estimates the endurance of eligible local workers and guards against
visible melee attackers. If they need help it counts its own attack
routes already headed there before assigning idle reinforcements.
Unsupported encounters fall back to the existing strategic planner.
The estimates omit pathing, blocking and upgrades. The tactical controller
can mobilize nearby miners, respect builder reservations and existing
queues, and return acknowledged attackers to their patches after contact.

### Test a reserve before a raid is visible

The second wave normally arrives at the same time as the raid. Use
`--reserve-wave 1` to make defenders available at loop 40, before any
attackers appear at home. The player decides where they go. Run this
pair on both Acropolis and Torches. Use a new output folder per build.

```bash
for map in AcropolisAIE.SC2Map TorchesAIE_v4.SC2Map; do
    for mode in clear raid; do
        extra=()
        if [[ $mode == raid ]]; then extra=(--raid 8); fi
        PYTHONPATH="$ARENA/pylibs" python3 -B tools/eval-loop/lurker_drill.py \
            "$RUN/matchplay" "$ARENA" "$RUN/$map-$mode" lings \
            --raider "$RUN/raider" --map "$map" --reserve 4 --reserve-wave 1 \
            --raid-tick 144 --limit 1120 "${extra[@]}"
    done
done
```

Try 248 or 440 for a later raid. The same checkpoint applies to controls.
The `reserve` section of `result.json` tracks newly observed local tags
through the scheduled raid loop. A slow unit can still be nearby after
it was ordered to leave. Compare `long_attack_orders` with `retained_tags`.
The section appears only when the defenders spawn before the checkpoint.
The maps have different geometry. Compare builds within the same scenario.

When at least four army supply is more than two home radii away, the
ordinary operations planner can keep a local group at a staffed base.
It fills that group with idle ground attackers until it reaches four
supply or runs out of eligible units. Existing guards can stay through a
drop in forward strength. They rejoin the normal planning pool when the
forward force is gone. The rally point follows the observed mineral arc.
An active raid, an explicit assault wave and the separate expansion guard
policy take precedence. The drill supplies units at fixed times. Full games
test whether ordinary production supplies them in time.

### Check the approach to a Liberator zone

A ground unit without anti-air can pause a strategic attack when
its observed movement would take it into a visible enemy Defender
Zone. A stopped unit waits near that zone until it clears. Active
escape orders, attack targets and queues retain control. A Tank
inside the zone can unsiege even with a ground enemy in range.
The controller knows only the effects currently visible to our player.

Use two frozen static `matchplay` builds with zone tracing and the same
`raider` binary for both. The guest spawns three Tanks for the host
and deploys a Liberator. A second guest attack is optional. Only the
guest receives the script. The ordinary Terran host runs with gas,
expansion, support tech and the opening support wait.

```bash
python3 -B tools/eval-loop/liberator_drill.py inner \
    "$RUN/before/matchplay" "$RUN/after/matchplay" "$RUN/raider" \
    "$RUN/inner-raid" --arena "$ARENA" --raid --release 384
```

Use a fresh directory for each pair. The `first` case uses the deployment
point from the recorded TvT attack. Terrain may route the force around
it. Check `path`, `outer`, `inner`, `center`, `close` and `reverse` for
other approaches. The `moving` case adds a ground encounter before
the zone. Compare the original Tanks' health at release, all Tank
deaths at loop 704, worker deaths, minerals and accepted attack orders
after release. A resumed order alone cannot establish safe passage.

For the next exchange, add `--limit 1060 --sentries 2 --orbital`.
The guest places zero to three deployed Tanks at its base and optionally
gives the host an Orbital Command. Compare first raw contact, first
visible terrain under enemy artillery, accepted scans and losses on
both sides. The minimum observed Command Center health only covers
frames with vision. Use zero defenders to check for unnecessary scans.

In ordinary play with `--support-tech`, Terran funds an Orbital after
the first Tank is ordered and enemy Tanks are observed. It keeps enough
minerals for another Tank.
The controller can scan a fogged artillery contact in siege range.
It only issues direct attacks with vision and preserves existing shots
into groups. Use a paid opening to assess the economic cost separately.

The report checks the active effect from player vision, replay hashes
and each spawn. If `state_drift_through_change` has a loop number, the
observations differ at or before the first changed unit command. Treat
those comparisons as repeated scenarios. Repeat both builds before
drawing conclusions about a particular command.

### Deploy the four v1 packages together

Use four plans staged from the same verified Racket roster.
`python3 -B -m tools.native_deploy deploy-v1` checks the packages and
their rollbacks offline. Dispatch `deploy-v1` or `rollback-v1` on main
using the native action input. The job reads back the roster after
each change and stops on an unrelated change. Retrying skips slots
already in the requested state. Sync the release with the same action
and exact main commit after success.

The separate `register-rush` action creates missing native rush entries
in competition 38 and checks existing identities and hashes before
activation. It will not replace a different upload. Run
`python3 -B -m tools.native_register --check` to validate all four
tracked archives in `ladder/rush` offline. The status readback covers
the twelve pre-existing entries and four rush entries.

### Refresh the eight Rust entries

Use `tools.native_refresh` once the four standard and four rush entries
already run Rust. Keep a verified copy of all 16 current ZIPs in
`BEFORE` and the matching competition 38 ratings snapshot in `RATINGS`.
Build one static Linux executable at `SOURCE`, the full gameplay commit.
Replace only the Rust ZIPs in a separate copy called `AFTER`. Preserve
each launcher's profile, race, flags and caps.

Run eight local ZIP games with `--record-archives` and at least 8064
loops. Put each Rust entry first against its same-race Racket control,
pairing standard with v2 and rush with C. Use the same settings as the
round robin above. Keep the replays in the run directory. Staging checks
the exact packages and replays, reports delayed action errors and tests
both versions of all eight launchers.

```bash
PYTHONPATH="$ARENA/pylibs" python3 -B -m tools.native_refresh stage \
  "$SOURCE" "$RATINGS" "$BEFORE" "$AFTER" "$RESULTS_JSON" "$RUN/refresh"
cp -r "$RUN/refresh/." ladder/refresh/
action="refresh-${SOURCE:0:12}"
python3 -B -m tools.native_refresh check "$action"
```

Review the plan and include the candidate and previous ZIPs on main.
The nested packages require a manual dispatch. To restore the previous
Rust versions use `restore-` with the same 12 digits. The workflow checks
all 16 slots before and after the operation. Each upload changes only
one ZIP. After an interruption, the same action skips entries already
at the requested version. A different checksum stops the release.

```bash
gh workflow run deploy-aiarena.yml --ref main -f native_action="$action" \
  -f request_matches=0 -f activate_competition=false
```

Fetch fresh standings and verify them against the requested ZIPs as
above. Use that new snapshot for `READBACK`. The release service keeps
its 12 original slots, Racket benchmark and separate source checksums.
The ratings snapshot tracks all 16 slots.

```bash
python3 -B -m tools.native_refresh sync "$action" "$READBACK" \
  "$ARENA/eval-loop/runtime/release"
```

### Rehearse an independent v1 change

Use one numeric v1 ID, its exact previous Racket archive and a complete
competition 38 snapshot from the release verifier. The ID mapping is
1458 Zerg, 1459 Terran, 1460 Protoss and 1461 Random. A shared ZIP in
the working tree may already contain a different v2 candidate. Staging
rejects a rollback package whose checksum differs from the named entry.

```bash
python3 -B crates/mothman/tools/stage_native_rollout.py stage \
    "$RUN/slots" 1458 "$PRIOR_ZIP" "$RATINGS" "$RUN/plan-z"
python3 -B crates/mothman/tools/stage_native_rollout.py check \
    "$RUN/plan-z" "$RATINGS"
```

The plan pins one native ZIP, one rollback ZIP and all 12 previous
checksums. The check reports the single selected path and expected
roster. For reversal, pass `--rollback` with a fresh verified snapshot
of the post-change roster. A changed control invalidates that plan.
Both commands run offline. They do not upload or authorize promotion.

### Run one independent v1 trial

The release workflow uses the shared Racket archives as long as
`ladder/native` is absent. Once a reviewed plan is tracked under
`ladder/native/1458/`, the Racket publisher leaves **all four** v1
entries alone. A successful v2 review can still advance the local
Racket benchmark. Both upload workflows reject native archives in
the shared source paths. The normal Racket workflow rejects any
request including v1 while reserved, including the default all.

Stage only the selected plan directory with its original and native
archives after the local tests and transfer review. Do not copy a
Rust ZIP over a root Racket archive. The nested plan does not trigger
an upload on push. For a qualified trial on main, run
`python3 -B -m tools.native_deploy deploy-1458` to test the package,
rollback and shared builds without credentials. The separate
`native_action` input on `deploy-aiarena.yml` accepts `deploy-1458`
or `rollback-1458` and similarly for IDs 1459 through 1461. It takes
precedence over all other inputs. It never requests matches, creates
entries or changes participation.

The job checks the competition roster, sends at most one PATCH and
reads the roster again. It checks the other eleven timestamps as well
as hashes. A retry checks whether the desired package is already
installed. After success, record a new all-slot snapshot under the
release lock from the matching main checkout.

```bash
python3 -B -m tools.native_deploy sync "$ARENA/eval-loop/runtime/release" "$MAIN_SHA" deploy-1458
```

Use the rollback action in both places when reverting. If another
verified release changed the controls, update the plan with
`stage_native_rollout.py refresh PLAN RATINGS` and review its diff
before committing it. The selected slot must still match one of
the two original archives. Retain the reservation until all Rust
slots have been restored and checked. No live operation is required
to run simultaneous comparisons locally.

### Select an individual package

Use `--ladder-bot-id` in place of `--name` to select a v1 or v2 entry.
For example, ID 1508 selects X2. Omitting `--profile-source` in that mode
uses the matching tracked base archive. Unknown and Version C IDs fail.
The manifest and launcher dry run record the chosen ID. This selects the
package identity and budgets. It does not reproduce v2 strategy or upload
anything to the ladder.
Run the extracted named launcher with `--dry-run` to check the bundled
digests and read its profile without starting SC2. The default smoke runs
1,024 loops on loopback with gas and expansion disabled in the default
package. The example enables both for the guest alone. The review matches
second base completion and the first gas unit to replay events within the
four-loop observation interval. It also checks that the reported gas income
follows completion of the gas building. A terminal result before the
requested cap fails this startup test.

To exercise the packaged guest through game end, run a separate check.
The two players and the saved replay must agree on the outcome. Omit
`--require-economy` for packages without gas and expansion enabled.

```bash
python3 -B tools/eval-loop/native_archive_smoke.py "$RUN/matchplay" "$zip" \
    --archive-sha256 "$digest" --terminal --require-economy --timeout 600 \
    --replay "$RUN/terminal.SC2Replay" > "$RUN/terminal.json"
```

### Verify a fixed ZC opening as the managed guest

This local package uses the Zerg budget and the explicit 12 Pool book.
It runs that opening regardless of opponent. The smoke test supplies a
Protoss host and checks the guest's accepted orders. The second command
after packaging checks replay evidence for Pool construction and the
number of live Zerglings when the first wave departed.

```bash
python3 -B crates/mothman/tools/native_archive.py --binary "$RUN/matchplay" \
    --profile-source ladder/Mothman-Z.zip --output-dir "$RUN/native" \
    --name Mothman-ZC --cheese-profile zvp-12pool-ling-flood --gas --expand
zip="$RUN/native/Mothman-ZC.zip"
digest=$(sha256sum "$zip" | cut -d' ' -f1)
python3 -B tools/eval-loop/native_archive_smoke.py "$RUN/matchplay" "$zip" \
    --archive-sha256 "$digest" --experimental-12-pool --map AcropolisAIE.SC2Map \
    --replay "$RUN/zc.SC2Replay" > "$RUN/zc.json"
python3 -B tools/eval-loop/pool_review.py "$RUN/zc.json" --player guest --require-launch
```

To check the experimental XC selector, start a Random guest and declare
the host race. The first friendly town hall resolves the guest race. The
only special opening available is 12 Pool when Zerg faces a declared
Protoss opponent. The guest uses the standard gas and expansion plan
for an unknown or Random opponent and all other matchups. The protocol
decoder ignores the opponent's actual race. It never consumes the
opponent ID as race evidence.

```bash
python3 -B crates/mothman/tools/native_archive.py --binary "$RUN/matchplay" \
    --profile-source ladder/Mothman-X.zip --output-dir "$RUN/native" \
    --name Mothman-XC --cheese-profile auto --gas --expand
zip="$RUN/native/Mothman-XC.zip"
digest=$(sha256sum "$zip" | cut -d' ' -f1)
python3 -B tools/eval-loop/native_archive_smoke.py "$RUN/matchplay" "$zip" \
    --archive-sha256 "$digest" --xc-against Protoss --seed 790 \
    --replay "$RUN/xc.SC2Replay" > "$RUN/xc.json"
```

Check `guest.race`, `guest.opponent_requested` and `xc_selection` for each run.
The same seed can draw a different race. The smoke requires an accepted
Pool order at 12 supply and a subsequent Zergling wave when selected.
The fallback check rejects evidence of an activated cheese opening.

The production profile policies, cheese variants and full release checks
are still required before deployment.

### Check gas collection and the first technology transition

Use `--gas` for one productive gas structure after the first production
site completes. Once the field empties, the structure still counts for
technology. The shared economy planner can reserve another standard geyser
at an owned base through the same ledger. A pending build or any productive
field prevents a duplicate. The player can
train Reapers at Barracks, Stalkers at powered Gateways after a powered
Cybernetics Core, and Roaches from Larvae after a Roach Warren. These
combat units join the existing operation. These recipes exercise
the production path. They have no matchup selection or upgrades yet.

```bash
python3 -B tools/eval-loop/native_match.py "$RUN/matchplay" \
    --race Protoss --opponent Terran --seed 3428 --difficulty 1 \
    --caps 540 260 900 --map MagannathaAIE_v2.SC2Map --loop-limit 5600 \
    --gas --replay "$RUN/tech.SC2Replay" > "$RUN/tech.json"
python3 -B tools/eval-loop/gas_review.py "$RUN/tech.json"
```

Run this check on an unfinished opening long enough for a completed unit.
It checks the replay hash and owner, building completion, first income,
three assigned gas workers at peak, command errors and the first observed
unit against its replay birth. Orders can outnumber births at the cutoff.
Income and assignment counts come from player observations. A worker can
be inside the structure and absent from the raw unit list. Checkpoints
report visible and hidden workers separately. The builder may start
harvesting automatically, so the planner accounts for that assignment
before transferring mineral workers. Compare worker damage, production
and later trade alongside first contact. A faster attack can leave fewer
reinforcements.

### Compare the second mineral line with and without neural advice

Use the same seed, game limit, map and binary. Freeze weights once using
the source revision of a clean checkout. Keep this model directory for
both match play and opening experiments.

```bash
python3 -B crates/mothman/tools/freeze_models.py "$RUN/models" --source-revision "$REV"
args=("$RUN/matchplay" --seed 4128 --race Terran --opponent Protoss --difficulty 1
      --caps 540 260 900 --map IncorporealAIE_v4.SC2Map --loop-limit 6608 --gas --expand)
python3 -B tools/eval-loop/native_match.py "${args[@]}" \
    --replay "$RUN/fixed.SC2Replay" > "$RUN/fixed.json"
python3 -B tools/eval-loop/native_match.py "${args[@]}" --models "$RUN/models" \
    --replay "$RUN/net.SC2Replay" > "$RUN/net.json"
python3 -B tools/eval-loop/expansion_review.py "$RUN/fixed.json" "$RUN/net.json"
```

The fixed plan waits for production, the first base's worker target, a
safe home and the actual purchase price. Worker count includes an estimate
for workers inside a completed gas structure. SC2 checks footprints and
path distances from an idle or empty-handed mineral worker. The controller
compares the best legal center of each resource line. A missing or zero
distance cannot authorize a trip. The game can still block a builder later.
After an accepted order the planner waits for a builder order or foundation.
A failed placement can retry after 24 loops. A confirmed builder death
before construction delays another attempt for 224 loops. The two-base
audit rejects errors, retries and later expansions even if a hall finishes.
Use the growth drill below when another purchase fits before the cutoff.

A surplus worker can switch to a completed expansion each step. Transfers
check nearby visible threats along a straight corridor. Terrain can change
the actual route. Compare local mineral assignments after excluding workers
in transit, total workers, income and estimated trades at the same cutoff.
An assignment alone does not establish a completed mining trip.

With `--models`, a fully funded second base follows the same physical
checks as the fixed plan. When minerals fall short, the planner estimates
the wait from current income and compares it with the Racket expansion
reserve window. A defended base can defer routine army production inside
that window. A threat, a lost builder opportunity, an active opening or
a change in the model can release the hold on the next observation.
Supply, core technology, workers and the first defenders keep priority.
There is no accumulated income credit. Only the real bank can pay.

A live model remembers an armed home intrusion until friendly army supply
is positive. This prevents a momentary break in contact from authorizing
a new base before the first defenders exist. Supply can be away from home,
so the check alone cannot establish that the mineral line is defended.

Schema 2 bundles add `potential.bin` with 750 parameters. The Rust model
computes the five shadow prices from the same normalized goal inputs used
by Racket. The expansion forecast consumes the army price. Schema 1 keeps
the original activation projection for old captures. Comparisons require
matching bundle hashes. Agreement on price does not imply agreement on
production or army orders.

To audit the actual advice, repeat the run with a study. The strategy
history starts at loop zero even when unit capture begins later.
The independent Racket calculation checks the network outputs. The Python
review compares checkpoint advice with the forecast at its recorded loop
and scores estimates against the linked replay.

```bash
python3 -B tools/eval-loop/native_match.py "${args[@]}" --models "$RUN/models" --study-from 4 \
    --replay "$RUN/study.SC2Replay" > "$RUN/study.json"
racket crates/mothman/tools/check-strategy.rkt "$RUN/study.json"
python3 -B tools/eval-loop/strategy_review.py "$RUN/study.json"
```

### Compare later expansions under pressure

With `--expand`, a completed second hall no longer ends planning. One
new hall can be in progress. A later base can start within eight workers
of the current target while production continues. The planner waits for
a fighting force, a safe home and the end of an opening commitment.
Placement excludes occupied resource lines and checks visible threats,
including hazards on the straight approach. SC2 checks buildability
and path length. A winding path can still cross a threat.

The standard army holds up to about twelve supply near the natural
while growing beyond two bases. Guards can be melee or ranged and
finish existing orders. Extra Gateways or Barracks require busy
production and enough workers. Zerg favors training the next Queen at
the hall farthest from its existing Queens.

Build the static `matchplay` and `siege` executables for both revisions.
Use separate directories under the arena. Each pair plays a mirror on
Acropolis against difficulty 5 for 11200 loops. Terran and Protoss use
support tech and wait for the first support unit. The optional raid
adds two hostile Reapers near home at loop 6480.

```bash
python3 -B tools/eval-loop/growth_drill.py run "$RUN/old" "$RUN/new" \
    "$RUN/tvt-raid" --race Terran --seed 6793 --raid
python3 -B tools/eval-loop/growth_drill.py review \
    "$RUN/tvt-raid/before/trial.json" "$RUN/tvt-raid/after/trial.json"
```

Run both with and without the raid. Change the seed and check the
actual starts. Add `--opponent Terran` for a different opponent race
and `--wait-for-support` to enable that departure setting for Zerg.
Pass `--army` on run or review to require an army order as the first
change. The default checks production. Both require matching starts
and observations up to that order. A complete pair reports worker
losses, local assignments, completed and lost halls, rejected orders,
delayed errors and estimated trade. Orders include retries. If a game
ends early, the report checks the terminal result against the replay,
scores trades only through the shared clock and omits economy samples.

A forward attack can run into stronger local defenders while much of
the army is still moving. The operation estimates which attackers can
help before the leader falls, using weapon range, straight-line travel
and the visible engagement. A stronger nearby wave can continue.
Otherwise the operation can stage idle arrivals or its own single
attack-moves outside visible weapon range. The existing recall rule
protects ongoing fights. Queued orders and orders from other controllers
remain intact. This estimate does not account for future fog reveals
or the time needed to path around terrain.

### Test mineral defense during an expansion

Use an isolated run directory under the arena with a frozen siege binary
and model bundle. This example creates one Zealot per wave near the main.
The first run uses the standard response to melee raids. The second
substitutes the experimental contact policy, which also considers ranged
attackers and limits worker intercepts to a short approach. A worker already moving when hit may continue if observed health
and shields cover the next visible volley. Hazards and explicit focus
can still trigger an escape. The scheduler protects reserved builders
and tracks accepted worker orders. This is a local opt-in experiment.

```bash
python3 -B -c 'import json; print(json.dumps([dict(tick=1924+184*i, ally=False, kind=73, count=1, dx=6, dy=1) for i in range(5)]))' > "$RUN/waves.json"
args=("$RUN/siege" --map UltraloveAIE_v2.SC2Map --race Random --opponent Protoss
      --seed 790 --difficulty 1 --caps 540 260 900 --loop-limit 6608
      --expand --gas --study-from 4 --models "$RUN/models" --siege-waves "$RUN/waves.json")
python3 -B tools/eval-loop/native_match.py "${args[@]}" --replay "$RUN/base.SC2Replay" > "$RUN/base.json"
python3 -B tools/eval-loop/native_match.py "${args[@]}" --mineral-support --replay "$RUN/help.SC2Replay" > "$RUN/help.json"
racket crates/mothman/tools/check-strategy.rkt "$RUN/base.json"
racket crates/mothman/tools/check-strategy.rkt "$RUN/help.json"
python3 -B tools/eval-loop/expansion_pressure.py "$RUN/base.json" "$RUN/help.json"
```

The comparison verifies the shared settings and replay evidence, then
identifies the first changed command. It also accepts a shadow-model
control paired with a live model. Use `matched_losses` for losses through
the earlier ending. Compare both results and ending ticks separately.
Fewer dead workers can coincide with an earlier defeat. Economy samples
come from the last checkpoint of each run. Local assignments exclude
workers in transit. Check rejected orders and delayed errors before
interpreting a difference.

### Observe live strategy without changing orders

Use the frozen weights and binary above. The observer sees the player's
view before each purchase decision, even without an expansion site or
after a second base completes. It also supports the Zerg 12 Pool.
Select at most one model mode. The expansion experiment uses `--models`.
The observation mode uses `--shadow-models`. A separate 12 Pool
experiment uses `--reinforce-models` to influence a Larva purchase.

```bash
args=("$RUN/matchplay" --race Zerg --opponent Protoss --seed 1155284125
      --caps 540 260 900 --difficulty 7 --map AcropolisAIE.SC2Map
      --loop-limit 4200 --gas --expand --twelve-pool --study-from 4)
python3 -B tools/eval-loop/native_match.py "${args[@]}" > "$RUN/control.json"
python3 -B tools/eval-loop/native_match.py "${args[@]}" --shadow-models "$RUN/models" > "$RUN/shadow.json"
racket crates/mothman/tools/check-strategy.rkt "$RUN/shadow.json"
python3 -B - "$RUN/control.json" "$RUN/shadow.json" <<'PYTHON'
import json, sys
from pathlib import Path
control, shadow = [json.loads(Path(p).read_text()) for p in sys.argv[1:]]
for key in ("strategy", "model_sha256", "shadow_models"):
    del shadow[key]
if shadow != control:
    sys.exit("Check the first difference in study frames before comparing policies")
PYTHON
```

The launcher checks model hashes and one record per four-loop decision.
The oracle recomputes opponent predictions from recorded features and
direct evidence, then goal activations and spending shares from the
recorded goal inputs. The six shares cover workers, expansion, army,
primary production, tech and upgrades in that order. Agreement tests the
forward passes. Feature quality and actual prediction accuracy still
need independent observations. Keep these captures short since the report
stores all decision rows in memory. Ladder mode has no observer flag.

### Compare estimates with the replay and test reinforcements

For short local runs the observer uses workers assigned to mineral lines
and gas, pending production capacity, estimated resource drain and the
active opening. Full mining capacity depends on ready bases and gas sites.
The worker cap controls cheese commitment separately. The nominal opening
deadline comes from the playbook. The live Racket bot can shorten that
deadline according to opening viability. The Rust experiment uses the
nominal deadline and clears the feature on an opening exit.

Expansion, observation and reinforcement use the same matchplay predictor.
Early aggression records the strongest supported signal from an early Pool,
a worker rush, proxy structures, one-base double gas or multiple Reapers.
The natural is an estimated resource line. Ambiguous starts disable
opponent-spawn geometry checks. Survey-dependent gas cases and timing from
previously empty building sites remain outside this implementation.

Visible workers and buildings can identify the opposing race. The
observer matches remembered town halls to resource lines mapped at the
start. Until scouted, the race is unknown even if a test launcher chose it.
The raw network predictions remain in `prediction`. The army value passed
to the spending model is the larger of unweighted predicted investment
and recently observed investment. Retained contacts include visible units.
A death or expiry removes a contact. Unobserved deaths can inflate this
estimate. Both model inputs and outputs are recorded.

Use new output paths. Keep the replay linked to the JSON and run both
arms from one frozen binary with the same model files.

```bash
args=("$RUN/matchplay" --race Zerg --opponent Protoss --seed 1155284125
      --caps 540 260 900 --difficulty 7 --map AcropolisAIE.SC2Map
      --loop-limit 5200 --gas --expand --twelve-pool --study-from 4)
for mode in shadow reinforce; do
    python3 -B tools/eval-loop/native_match.py "${args[@]}" "--$mode-models" "$RUN/models" \
        --replay "$RUN/$mode.SC2Replay" > "$RUN/$mode-match.json" || break
    racket crates/mothman/tools/check-strategy.rkt "$RUN/$mode-match.json" || break
done
python3 -B tools/eval-loop/strategy_review.py "$RUN/shadow-match.json"
python3 -B tools/eval-loop/reinforcement_review.py "$RUN/shadow-match.json" "$RUN/reinforce-match.json"
```

The oracle recomputes income from recorded assignments, checks eleven
economic and race inputs, then checks the model outputs. The offline
review checks the replay hash, players, result and cutoff. It scores
worker and town hall predictions against tracker lifetimes. Army values
use SC2 Active Forces as a proxy only on exact shared loops. Its unit
scope can differ from the model. Compare signed and absolute error after
contact, including the subset without visible valued combat units.
The largest miss includes its replay loop. Adjacent observations from
one game are correlated.

The reinforcement arm tests maintaining full commitment after reaching
the worker cap when one worker is missing, the first wave is paid for,
the quota has room and no home threat is detected. If army share exceeds
worker share, the ordinary production ledger can choose a Zergling pair
before replacing a Drone. Supply, Queen and research priorities remain.
The paired review checks observations through the first command change
and requires the same Larva to receive the two different accepted orders.
Compare the subsequent births, launch, losses and mining. Known replacement
values exclude lost mining time, partial damage and unpriced units.
This mode stays off for ordinary games and ladder launches.

### Check support during the first assault

Add `--cohesion` to one arm of an otherwise identical match. Faster units
can follow a slower ally on a long approach, or use short attack waypoints
near the objective. Local combat and accepted nonstrategic orders keep
priority. A surviving unit may still lose its support during the fight.
Check the first joint volley and later casualties separately.

```bash
args=("$RUN/matchplay" --seed 789 --race Terran --opponent Zerg --difficulty 1
      --caps 540 260 900 --map AcropolisAIE.SC2Map --loop-limit 5600 --gas --study-from 3700)
python3 -B tools/eval-loop/native_match.py "${args[@]}" \
    --replay "$RUN/solo.SC2Replay" > "$RUN/solo.json"
python3 -B tools/eval-loop/native_match.py "${args[@]}" --cohesion \
    --replay "$RUN/group.SC2Replay" > "$RUN/group.json"
python3 -B tools/eval-loop/cohesion_review.py "$RUN/solo.json" "$RUN/group.json" \
    --fast 49 --support 48
```

Repeat the unit flags for other compositions. The comparison checks
matching observations through the first changed army command. A rising
cooldown suggests a shot. The current order target may differ from the
unit hit. Review distances, action cost and both sides' losses together.

### Replay an assault with three target choices

Start from a baseline match report and its original replay. The miner
lists local deaths on the opponent's half of the map, including kills
during wins. The first casualty anchors a ten-tile area. Each suggested
window spans up to 448 loops with about 160 loops of lead time. Windows
can overlap. They miss interactions without casualties. Use observed
orders to narrow a window or move its start before the relevant decision.

For the Persephone example above, inspect the Gateway attack around
(37, 40). Run from the repository root with the replay tools installed.

```bash
python3 -B tools/eval-loop/assault_study.py "$RUN/game.json"
python3 -B tools/eval-loop/assault_drill.py "$RUN/game.json" \
    "$RUN/matchplay" "$RUN/gateway" 5376 5824 --jobs 3
python3 -B tools/eval-loop/assault_study.py "$RUN/game.json" \
    --runs "$RUN/gateway" --xy 37 40
```

Each run starts from loop zero. The same binary runs ordinary production,
mining, camera and combat. At the specified loop one run keeps the default
policy, one uses `--counterattack`, and one uses `--detachment`. The latter
sends at most one new attacker per uncovered ranged defender per planning
step. It credits a nearby ally already engaging or a ready attacker in
range. Others retain normal target selection. A possible shot can still
go to a different enemy. Keep both alternatives experimental.

The comparison requires matching settings, a common end loop and the
original local deaths in the control. Each alternative must match the
control's observations, commands and SC2 responses through the observation
before its first changed army order. The trace uses same-build diagnostic
hashes of decoded observations. SC2 can reassign neutral object tags. We
count those differences separately and compare the other neutral fields,
including location and remaining resources. Orders retain exact tags.

The first changed order lists actor and target samples as tag, enemy flag,
unit type, x, y, life plus shields, weapon cooldown and current target tag.
Command triples give ability, target and immediate result code. A missing
triple means no new army command for that actor. A null change tick means
the alternative did not change orders. Trade estimates subtract known
friendly replacement costs from enemy costs. Check unpriced losses,
worker deaths and structure kill times alongside trade. The report uses
the interval after the start observation through the cutoff. A tied
trade can hide a delayed production kill or a surviving worker. The
timeline samples all changed actors across runs at 224-loop intervals
and at the cutoff, with cumulative trade and worker kills minus worker
losses. Follow local fights past the first exchange before choosing a
policy.

## Native opening and simultaneous fights

The host launcher starts SC2 and the frozen binary inside an isolated
container. Rust handles the entire game connection and worker purchase.
The smoke drill checks that one additional worker completes. The temporary
unit spawns consume supply, so the game starts worker production before
deploying the encounters. Each site gets two Marines, Hydralisks or Adepts
according to the starting race, against three Reapers under SC2 control.
The encounters run until worker completion. This drill measures opening
execution and short combat, without a full build order or ladder opponent.

```bash
export RUN="$(mktemp -d "$ARENA/opening.XXXXXXXX")"
cargo +nightly-2026-08-15 build --locked --release --bin opening \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl
cp "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/opening" "$RUN/opening"
for race in Terran Zerg Protoss Random
do
    drill=(cargo xtask drill opening "$RUN/opening" --seed 789 --race "$race" --caps 540 260 900)
    "${drill[@]}" --first-supply > "$RUN/$race-supply.json"
    "${drill[@]}" --first-production --recover-workers > "$RUN/$race-production.json"
    "${drill[@]}" --first-army --recover-workers > "$RUN/$race-army.json"
    "${drill[@]}" --fronts 5 > "$RUN/$race-all.json"
    for site in 1 2 3 4 5
    do
        "${drill[@]}" --fronts 5 --active-site "$site" > "$RUN/$race-$site.json"
    done
    python3 -B tools/eval-loop/front_comparison.py "$RUN/$race-all.json" "$RUN/$race-"[1-5].json
done
```

Use `--first-supply` to follow the first supply step in the checked-in
macro builds. Zerg starts an Overlord at 13 supply. Protoss and Terran
start a Pylon or Depot at 14. The game checks candidate home sites away
from the mineral line in one placement query. This drill tests legal
construction and spending. Wall design, placement for later buildings and
recovery after cancellation remain open. It stops when the observed cap
has grown and a worker beyond the starting cap has completed. The report
separates the order receipt, first observed egg or foundation and cap
increase. Run this with a normal starting army because debug spawns
consume supply.

Use `--first-production` to include the first 16-supply production
building in the standard openings. This option includes first supply
and continues worker production to the cap that first provider unlocked.
It waits for a completed Barracks, Gateway or second Hatchery and checks
that worker orders reconcile with the live count after Drone consumption.
The `first_production` record separates acceptance, a matching builder
order when observed, the foundation and its completion. A missing Drone
alone cannot establish a start.

The placement search checks three-tile home footprints for Protoss and
Terran. Zerg tests half-tile centers near a separate mineral line with gas.
SC2 validates the actual placements. This drill ends after the building
and worker checks. It does not play the rest of the opening or reproduce
a matchup-specific wall, proxy or cheese plan.

Use `--first-army` for a longer run through one Marine, one Zealot or
two Zerglings. It reserves room under the first increased cap and waits
for 22 SCVs, 21 Probes or 21 Drones. Zerg starts a Spawning Pool on home
creep at 17 supply after starting the Hatchery. Both consumed Drones must
be replaced. The producer and required tech must be fully built. Workers
and combat orders share the same ledger and Zerg Larvae. The report
records the producer, price, receipt, observed order and completed batch.
The drill exercises production mechanics without gas, upgrades or a
matchup-specific build. Use normal starting units for all three milestones.

Use `--second-army` to continue from that checkpoint until the next combat
batch and one more worker complete. The second batch counts each new unit
tag once. The first batch stays in the report. A provider is ordered only
when the combined cost exceeds the observed free supply. For example, the
extra Hatchery can leave Zerg enough room to skip another Overlord.

```bash
cargo xtask drill opening "$RUN/opening" --seed 789 --race Random \
    --caps 540 260 900 --second-army > "$RUN/second.json"
```

Check `second_cycle` for the starting headroom, worker receipt and tag,
provider if needed, and combat receipt, observation and new tags. This
mode enables idle worker recovery. On its own, it runs without combat.
It deliberately fills the first cap to test recovery from a supply block.
The stop condition is a production test and supplies no strategic targets
for a ladder game.

### Production exits

In matchplay, a busy Gateway or Robotics Facility with a blocked side
can rally new units to a clear edge. The controller checks terrain,
building foundations and resource obstacles along four short paths.
It leaves the existing rally alone when all sides are open or none has
a clear path. A production order for that building takes priority.
The scheduler charges the rally like any other command. An accepted
target suppresses repeats until the preferred exit changes.

Compare frozen binaries with `tools/eval-loop/mobility_drill.py` using
`--cases p7 t4 t5 t6 --cutoff 11200`. Look for ability 3673 in the command
trace. Compare `departure_delays` in the report alongside first shots and
worker losses.
The edge check cannot establish that a unit has a path out of the whole
base. Later construction and unit collisions can still block movement.

### Forecast the second supply purchase

With `--second-army --forecast-supply`, a completed production structure
and an observed first batch allow the planner to look ahead. It adds the
cost in supply of workers still to order, one more worker and the next
combat batch. A provider already paid for stays attached to the next
cycle, including while the builder is walking. The new cap becomes
spendable only when observed.

```bash
trial=(cargo xtask drill opening "$RUN/opening" --seed 789 --race Terran --caps 540 260 900 --second-army)
"${trial[@]}" > "$RUN/normal.json"
"${trial[@]}" --forecast-supply > "$RUN/forecast.json"
python3 -B tools/eval-loop/supply_comparison.py "$RUN/normal.json" "$RUN/forecast.json"
```

Positive loop savings mean an earlier milestone. Compare the first
checkpoint too, so an opening delay stays visible. The two games end
at different times. Final banks do not measure mining efficiency here.
For a raid, use the same forecast setting on both sides. Changing a
builder's path before contact can change worker spacing and enemy starts.

For a paired mining test, run `--first-supply --observe-until 1400` with
and without `--recover-workers` on the same seed. Compare minerals at the
fixed cutoff, idle worker intervals sampled every four loops, accepted
gather orders and worker completion times. This tests returning idle
workers to minerals after construction. A Drone becoming a structure
leaves no worker to redirect.

Omit both flags for just the worker and camera check. Use `--fronts 1 --site 2`
to spawn only the second site. Removing other units can change starting
positions, health and auto-targets. For an attention comparison, keep the
full roster and use `--active-site` to let SC2 handle the other fights.
The comparison requires matching initial tags, locations, health, cooldowns,
race, budget, binary, seed and completion loop. It reports the first differing
order, observed cooldown and confirmed deaths. Missing contacts can leave
enemy deaths unconfirmed. A cooldown is evidence of firing. A missing new
order alone cannot establish that a group was ignored.

The opening calls `Runtime::step_traced` to capture the actual proposals,
eligible selections, admitted tags and per-tag omission reasons. Keep
normal scheduling on `step` when traces are unnecessary. Compare those
records with observed weapon cooldowns and orders. Automatic fire can
continue for several observations without a new command.

## Defend a working mineral line

Use `--raid UNIT_TYPE COUNT` by itself to continue from the completed opening for
448 loops. Only the one to five attackers are spawned. The real workers
keep mining, the first combat units defend, and no further units are
purchased. This tests a sudden incursion at the line. Approach scouting,
reinforcements and the opponent's micro are outside this drill.

Run each policy in a fresh local game. The control keeps SC2 automatic
behavior, worker recovery and the free camera tour. For example, to test
two Zerglings against a naturally produced Zealot, use the frozen binary
from the opening example.

```bash
for policy in passive defend
do
    cargo xtask drill opening "$RUN/opening" --seed 789 --race Protoss \
        --caps 540 260 900 --recover-workers --raid 105 2 --policy "$policy" \
        > "$RUN/raid-$policy.json"
done
python3 -B tools/eval-loop/raid_comparison.py "$RUN/raid-passive.json" "$RUN/raid-defend.json"
```

To measure the effect of pulling workers, use the same command with
`for policy in defend assist` and compare `raid-defend.json` first and
`raid-assist.json` second. For a Reaper approaching from outside the
workers' collision circles, pass `--raid 49 1 --approach` to both arms.
Use `--map MagannathaAIE_v2.SC2Map` to select another installed map.
An approach trial requires a positive observed gap at first contact.
If construction blocks the nearest start, the drill checks the rest
of the same mineral line for open ground at the same worker clearance.

### Keep producing under attack

Combine `--second-army` and `--raid` to run both controllers for 1,344 loops
after the first opening checkpoint. The horizon is fixed even if a guard dies
or a production goal is missed. Run both arms on the same frozen binary.

```bash
for policy in defend assist
do
    cargo xtask drill opening "$RUN/opening" --seed 647 --race Terran \
        --map PersephoneAIE_v4.SC2Map --caps 540 260 900 --policy "$policy" \
        --second-army --raid 49 1 --approach > "$RUN/production-$policy.json"
done
python3 -B tools/eval-loop/raid_comparison.py "$RUN/production-defend.json" "$RUN/production-assist.json"
```

Each side tries to gain one worker and train one fresh combat batch. Only a
confirmed worker death opens a replacement slot. The supply, army, worker
and support orders use the same scheduler. Compare the army receipt and
completion loops against losses. A casualty can free enough supply to let
the next batch start early. The production report separates trained guards
from those still alive at the end. The worker exposure totals follow the
original mining group. The income counters include reinforcements.

The comparison checks the binary, map digest, settings, pre-raid state,
first contact and initial unit samples. It subtracts the first policy's
outcomes from the second's. Look at worker and guard deaths, raiders killed, time
to first guard shot, and actual minerals collected across the whole player.
A disappearance alone cannot confirm a kill. Missing collection counters
leave income unknown. The bank change is reported separately. The worker
activity estimate holds each observation for the next four loops.

In `assist`, a miner taking damage can gather from another local patch
if the route clears visible weapons. A worker at full health can stay on
minerals when its shields exceed a full volley from all visible weapons in
range, no direct target order is visible and no ground hazard overlaps it.
This uses base weapon damage and known bonuses. Enemy upgrades and hidden
orders can change the actual danger. When guards project a losing first
exchange, ready workers can attack from melee range or a short step away.
The controller takes the nearest workers until the estimated first kill
precedes or ties the first loss. It leaves queued orders intact and only
recalls an attack it saw accepted. Mining and combat share a command budget.

Inspect `raid.support_orders` alongside `raid.samples`. Each sample has
a tick, guards, visible attackers and workers. Unit rows give tag, position,
health, shields, weapon cooldown and first visible order. Enemy orders and
cooldowns can be absent or zero even as friendly units take damage.
Use friendly health changes to check the exchange. They cannot identify
the shooter by themselves.

Idle mobile ground guards may intercept a visible enemy with a weapon in
reach of a friendly worker. A short step remains preferable on open ground.
If a structure blocks the step and there are no observed hazards, a point
attack lets SC2 route to the fight without following a retreating target.
The intercept respects active casts, queued commands and existing point
attacks. Ready shots and emergency escapes still have priority.

### Test yielding ground under pressure

Pair a raid using `--policy assist` with the same setup using
`--policy assist-skirmish`. Both arms let workers help. The second allows
guards under pressure to step back while reloading if the exchange looks
unfavorable. Inspect `first_guard_order_change`, then compare worker deaths,
mining, guard survival and known kills. An empty order list in one arm
means it gave no new guard command on that loop.

### Test a brief worker attack

Use `--policy assist` in both arms and add `--contact-assist` to the
second. If the normal pull cannot win the projected first exchange, an
idle weapon can still fire from a mineral patch. This requires an active
guard attacking the same raider in range, an adjacent target and enough
life for a visible volley. Workers taking damage, carrying minerals,
following a queue or escaping stay out. Only accepted attacks can be
recalled. The controller requests a return to mining after a cooldown
starts, cover is lost or the target moves away. It leaves the resulting
gather order alone until the worker changes tasks or needs an escape.

Run `raid_comparison.py` with the original assist arm first. Inspect
`first_support_order_change` and compare `worker_attack_assignments`
with `worker_attacks_with_cooldown_rise`. A single command can include
several workers. The second count tracks at most one cooldown rise per
worker assignment while monitoring its order. It shows evidence of a
swing. Damage to the intended target needs separate evidence. A missing
sample interval leaves this count unknown. Raiders that leave vision
without a death event appear under `raiders_unaccounted_for`.

### Compare a Queen purchase and Spawning Pool timing

Use a fixed raid loop to compare Zerg openings. Otherwise a Queen trial
waits for the Queen to finish before spawning the attackers. That changes
the time available to mine and prepare. The following three runs use the
same seed, attack, tactics and clock.

```bash
args=("$RUN/opening" --race Zerg --seed 789 --map AcropolisAIE.SC2Map
      --caps 540 260 900 --second-army --raid 49 3 --approach
      --policy assist --raid-at 3104)
python3 -B tools/eval-loop/native_opening.py "${args[@]}" > "$RUN/lings.json"
python3 -B tools/eval-loop/native_opening.py "${args[@]}" --queen > "$RUN/hatch.json"
python3 -B tools/eval-loop/native_opening.py "${args[@]}" --queen --pool-first > "$RUN/pool.json"
python3 -B tools/eval-loop/raid_comparison.py --compare-queen "$RUN/lings.json" "$RUN/hatch.json"
python3 -B tools/eval-loop/raid_comparison.py --compare-queen "$RUN/hatch.json" "$RUN/pool.json"
```

`--raid-at` accepts a positive multiple of four through 4096. The drill
fails if the opening cannot meet that time. It keeps the first Ling pair
complete and holds the second cycle until the scheduled attack. A paid
Queen may still be training in the town hall. The Pool-first arm can
start the raid with the second Hatchery under construction. Both must
finish by the end. The first Overlord order precedes a Pool at the
starting supply cap in this arm. The expansion still targets 16 supply.
A Queen and a Ling pair share the resource ledger and train at separate
producers. The Queen takes two supply that would otherwise go to Drones.
The ledger accounts for a half point occupied by a lone surviving Ling.

The comparator accepts one opening change per pair. For each Queen
arm it splits worker deaths into losses before completion, while the
Queen was observed alive, after her death and unknown. A missing sample
during her lifetime or a death on her first or last transition tick
leaves the order of events uncertain. Presence alone says nothing about
whether she was in range. Check the reported Queen price for each map.

Compare initial and final workers, bank, income during the raid, guard
losses and building completion times. Production changes the opening
roster, starting minerals and spawn geometry. The build comparison allows
those differences and checks the shared scenario. A tactical comparison
requires the same opening and first contact. These short raids use the
local SC2 build and automatically controlled enemies. They do not measure
late-game costs of delaying the expansion, Queen injections or enemy micro.

### Check which Drone purchases compete with defense

Freeze the trained weights from the checkout used for the comparison.
Use a fresh directory outside the repository and the same native binary
for all three arms. Set `REV` to the source commit ID reported by
`jj log -r main --no-graph -T commit_id` for a clean checkout of main.

```bash
mkdir -p "$RUN/plain" "$RUN/trace" "$RUN/response"
python3 -B crates/mothman/tools/freeze_models.py "$RUN/models" --source-revision "$REV"
args=("$RUN/opening" --seed 789 --race Zerg --map AcropolisAIE.SC2Map
      --caps 540 260 900 --second-army --raid 49 2 --approach --policy defend)
python3 -B tools/eval-loop/native_opening.py "${args[@]}" > "$RUN/plain/raid.json"
args+=(--shadow-models "$RUN/models")
python3 -B tools/eval-loop/native_opening.py "${args[@]}" > "$RUN/trace/raid.json"
python3 -B crates/mothman/tools/check_larva.py --controls "$RUN/plain" "$RUN/trace/raid.json"
python3 -B tools/eval-loop/native_opening.py "${args[@]}" --respond-to-deficit > "$RUN/response/raid.json"
python3 -B tools/eval-loop/raid_comparison.py "$RUN/trace/raid.json" "$RUN/response/raid.json"
```

The trace uses a separate ledger before the first purchase every four
loops after the opening checkpoint. The checker verifies that gameplay
reports match the controls and reloads the matching model set from the checkout.
For each frame it sends Racket the normalized features, effective workers
including observed orders, threat floors, open slots, quota and bank.
Racket recomputes the worker and army activations, their flow weights,
the worker share and the affordable Drone count using the production
governor expressions and ledger. The checker also verifies the base
quota against the reference share. It reports the first accepted Drone
purchase that the first pass would have reduced.

A zero quota can still leave room for workers after combat spending.
The response experiment requests another guard batch only when the
first pass denies an affordable Drone, both army value and supply are
below their floors, a guard batch fits and at least 16 Drones are alive.
Eggs count toward future demand. They cannot mine yet. Previous training
must have finished. The order goes through the same resource and command limits.
Check `deficit_reinforcements` for receipts and completions. Compare
survivors and income over the same horizon, including unspent resources.

These tests cover a local opening. The opponent estimate precedes full
belief reconciliation. The safety calculation uses visible pressure at
home. It lacks the full fog, build and posture inputs. Other reservations,
composition overrides and later worker purchases can change the ladder
decision. The Racket comparison starts at the recorded inputs.

## Compare local engagement choices

Use the same frozen binary, seed, roster and observation window for each
choice. The default `defend` policy uses the tactical controller.
`passive` leaves the group on automatic behavior. `withdraw` attempts a
single retreat. `volley-exit` waits for cooldown evidence from every
surviving defender before attempting it. `assess` estimates the time to
exhaust each side assuming sustained focused fire from its starting force.
It uses health, shields, armor, attacks, weapon period and bonuses from
the current match. It checks which units are in range separately and
keeps fighting if those units have at least an even exchange. It abstains
on stationary weapons and missing attack profiles. This estimate omits
movement, healing, spells, upgrades, deaths during the exchange and
the value of holding ground.

For deployed tanks, `defend` estimates friendly ground units caught in
the three splash rings used by the local unit tester. A full hit counts
as four quarter hits. A tank can redirect from the original focus target
to a strictly safer armed enemy in range. Other shooters keep their
assignments. Equally safe targets favor an existing attack, then the
lowest tag. Automatic fire and movement can still cause friendly losses.
Use `--alternative focus-fire` to compare the previous group targeting.
Here a negative adjusted trade delta favors the new default.

The experimental `split-fire` policy directs an estimated lethal volley
at each target, assigning remaining ready shooters to other targets. It
prefers to keep current attacks. Among equally committed shooters, it
uses units without another target in reach first. That leaves flexible
shooters for the next target. The estimate uses base armor, shields, weapon
bonuses and hits per attack. Ambiguous weapon data leaves the usual focus
group intact. Projectiles in flight, splash, healing, upgrades and orders
that the scheduler might drop can all change the result. Compare actual
admitted tags and deaths during the first exchange as well as final scores.

When a trace includes intended targets, the verifier checks them against
the actual commands, including point targets and orders with no target.
Each site reports `denied_unit_attack_followup` for fully omitted attempts
by actor and target. An existing order may already match. A cooldown
increase within eight loops suggests a shot, without identifying its target.
Missing follow-up observations are counted separately.

Two optional policies reassess the fight each observation. `skirmish`
permits a short step during reload if the group is losing and has just
taken damage or lost a unit. It checks the path and preserves other work.
`reinforce` tries to move idle support toward a threatened ally. Measure
the effect on friendly losses and enemy kills as well as the first shot.

For the retreat policies the drill grants permission to yield the location. Only units whose exit
order SC2 accepted are released to finish that move and then act on their
own. There is no return-to-duty rule in this experiment. Keep these
choices out of live base defense until tested with actual objectives.

```bash
for mode in defend passive withdraw volley-exit assess
do
    cargo xtask drill opening "$RUN/opening" --seed 789 --race Terran \
        --caps 540 260 900 --fronts 5 --forces 2 3 --gap 7 \
        --observe-until 560 --policy "$mode" > "$RUN/choice-$mode.json"
done
python3 -B tools/eval-loop/engagement_comparison.py "$RUN"/choice-*.json
```

The gap is requested center spacing before collision resolution.
The comparison checks actual starting positions, health and cooldowns.
Inspect survival, elapsed loops alive, issued orders, killed value,
resource losses and damage separately. SC2 score counters are per player.
Only tag evidence localizes deaths to a site. Disappearance alone leaves
an attacker unaccounted for.

## Replay formations

Extract small early encounters from the reviewed tracker cache. Both
commands accept all nine ordered matchups and default to TvT. The first
race is ours. The second identifies the replay opponents whose units we
spawn. The SC2 computer still starts with a random race. The local drill
requires walkable, buildable terrain across the bounding box of the
formation and center. Elevations must agree where SC2 supplies a terrain
grid. This reduces accidental high ground and hidden units. Missing units still
invalidate the paired trial. To read raw
replays, add `--pack DIRECTORY` to the miner. Only replays indexed in
the reviewed cache qualify. Use separate directories for each sample.

```bash
python3 -B tools/eval-loop/mine_formations.py "$RUN/formations" --matchup PvZ
python3 -B tools/eval-loop/study_formations.py "$RUN/opening" \
    "$RUN/formations" "$RUN/study" --matchup PvZ --seed 789 --fronts 1 --caps 540 260 900 \
    --observe-until 560 --jobs 3 --chunk-size 6 --timeout 280
```

For a guarded Protoss natural, extract the first frame with at least
two Stalkers and three visible Reapers within 14 tiles of the Nexus.
Use `--tick` to inspect a particular observation instead. The report
digest, original positions, health plus shields, cooldowns and recorded
orders stay in the fixture. Each drill starts with fresh units. It tests
the same relative geometry in both arms without the Nexus, Battery,
original map, upgrades, damage or reinforcements.

```bash
python3 -B tools/eval-loop/raid_formations.py "$RUN/raids" \
    "$RUN/raid/control.json" "$RUN/raid/candidate.json" --patch 4.10.0
for sites in 1 3 5
do
    for policy in split-fire skip-duplicates
    do
        python3 -B tools/eval-loop/study_formations.py "$RUN/opening" \
            "$RUN/raids" "$RUN/$sites-$policy" --matchup PvT --seed 789 \
            --fronts "$sites" --caps 540 260 900 --observe-until 400 \
            --alternative "$policy"
    done
done
```

Each site repeats the same formation. All sites share one scheduler.
The alternatives independently test redirecting estimated surplus shots
and omitting actors already attacking the intended unit. The latter can
preserve queued orders when another actor still needs the command.
The Oracle can request Pulsar Beam against a ground target in reach.
The planner waits for the weapon buff before assigning an attack and
can switch the beam off after ground targets leave the immediate area.

Schema 2 pairs compare player observation digests every four loops
from zero through the first different combat command at any site.
Setup, earlier actions and camera and production commands at the
intervention must agree. All sent actions require successful replies.
If orders never change, matching extends through the terminal observation.
See `matched_prefix` and `first_changed_sites` for the common interval
and every site that changed on that loop. When comparing separate
policy studies, also check that the fixture, configuration and
`defend_history_sha256` match apart from the selected alternative.
Digests compare decoded player
observations within a frozen binary and ignore neutral tag churn.
A previous study without this evidence needs a rebuilt opening binary
and a fresh run. Older reports can still be compared with
`engagement_comparison.py` at the lower `front_samples` coverage level.

For a recorded bot encounter, set `CONTACTS` to the trial's
`contacts.jsonl.gz` and `MATCH` to a unique substring of the game log path.
Supply the verified game patch and the matching game data. For example,
to center two fights on the same type of deployed Tank, run

```bash
PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python python3 -B tools/eval-loop/mine_contact_formations.py \
    "$CONTACTS" "$MOTHMAN_WEAPON_DATA" --out "$RUN/contact" --log-match "$MATCH" \
    --from-loop 16800 --through-loop 17471 --matchup TvT --patch 4.10.0 --anchor-kind 32
python3 -B tools/eval-loop/study_formations.py "$RUN/opening" "$RUN/contact" "$RUN/control" \
    --matchup TvT --seed 789 --fronts 1 --caps 540 260 900 --observe-until 560 \
    --alternative passive --chunk-size 2 --jobs 1 --timeout 240
```

The default radii of 8 and 10 tiles can sample the same event twice.
Keep them together when splitting training and evaluation games. The
contact miner preserves fractional offsets for up to 64 units per side.
Inspect the exclusions in the fixture before drawing conclusions about
missing support or structures.

Each formation records relative coordinates, both rosters, replay key,
side, loop and patch. Tracker coordinates are rounded and sampling is
sparse. Local games recreate the formation on open terrain with fresh
units. They cannot recover prior damage, orders, fog, tech or terrain
from a tracker sample. Each batch reuses an SC2 connection and restarts
the game with a fresh runtime for each policy. An incomplete visible
roster fails the pair. Review the failed cases in `summary.json` before
using any aggregate. Alternatives include `assess` (default), `skirmish`,
`reinforce`, `split-fire`, `skip-duplicates`, `focus-fire`, `steady-fire`, `coordinated-fire`,
`passive` and the raid experiments below.

Use `net_trade_including_friendly_fire` for new studies. It subtracts
ordinary losses and friendly fire from enemy resources destroyed. SC2
can record deaths from friendly fire separately. The original `net_trade`
excludes those deaths and remains available for historical comparisons.
Check the sample counts. A missing counter excludes that pair from the
corresponding metric. Both deltas compare the alternative against defend,
value gas and minerals equally and omit the value of holding ground.
Positive values favor the alternative. Rerunning the same command reuses
saved results.
Use `--retry-errors` after correcting a transient problem. Pass a single
fixture with `--formation FILE` to the opening drill to isolate a case.

### Test an attack on a defended building

From the repository root, use a frozen opening binary as above. The first
command finds Zergling and Zealot positions recorded on the same loop near
a standing Nexus in training replays. It includes construction and follows
nearby casualties for 515 loops. A building removal with no enemy credit
can be a cancellation. Sparse samples cannot establish intent or prove
that no fight occurred.

```bash
PLAY="$ARENA/eval-loop/runtime/play"
python3 -B tools/eval-loop/fortified_contacts.py "$PLAY" "$RUN/contacts" \
    --fixtures "$RUN/pro"
python3 -B tools/eval-loop/study_formations.py "$RUN/opening" "$RUN/pro" \
    "$RUN/assessed" --matchup ZvP --alternative assess-raid --seed 817 \
    --fronts 3 --caps 540 260 900 --observe-until 560 --jobs 3 --chunk-size 3
```

The exporter takes the first usable completed encounter per game and
each usable construction encounter. It keeps nearby supported ground
units and records omissions. Check the recorded initial coordinates for
displacements. Each front repeats the same formation on separate terrain.
A tracker-derived fixture starts with a full, completed Nexus.

For the player observation that prompted the test, set `CAPTURE` to
`$ARENA/eval-loop/runtime/checks/pool-0314/v5/transfer.json`. This is
a local duel report with observations at loops 3320 and 3420. Generate
the two starting positions and seven variants, then compare the policies.

```bash
python3 -B tools/eval-loop/fortified_formations.py "$CAPTURE" "$RUN/local" --finish
for policy in intercept stop-on-loss break-off assess-raid; do
    python3 -B tools/eval-loop/study_formations.py "$RUN/opening" "$RUN/local" \
        "$RUN/$policy" --matchup ZvP --alternative "$policy" --seed 789 \
        --fronts 3 --caps 540 260 900 --observe-until 560 --jobs 3 --chunk-size 3
done
```

* `intercept` lets a unit leave a building attack to help a wounded ally
  against a nearby defender. A lethal volley keeps priority. This experiment
  is also available as `native_match.py --intercept`.
* `break-off` orders a retreat when the group has lost a unit without
  a confirmed kill, a defender can hit the group and a ready volley
  cannot finish the structure. `stop-on-loss` tests the same trigger and
  route eligibility with a Stop command instead.
* `assess-raid` also checks sustained damage to the building and the
  time to kill a defender relative to the next friendly loss. The latter
  estimate counts only shooters in reach of each victim. Both estimates
  omit cooldown phase, upgrades, spells, healing and future movement.

The three exit experiments release only acknowledged actors to normal SC2
behavior. The comparison checks recorded front observations through the
first changed order and verifies a local unanswered loss at the exit.
The opening harness can lower life and shields for the one enemy structure
in each lane. The finish fixtures request two life and one shield and check
the next observation before issuing commands. SC2 can regenerate a fraction
of a shield point. The initial sample records the actual value.

### Check the minimum range of a deployed tank

SC2 can shift debug spawns to clear nearby obstacles. Inspect the initial
coordinates in each saved batch for actual distances. A single tank and
a stationary or in-range target isolate rejected attack orders. On game
build 75689 these fixtures exposed `TargetIsTooClose` for commands that
passed a two-tile center check. The controller now needs two clear tiles
between the collision circles. Run this check with the same binary and
environment as the replay study.

```bash
python3 -B - "$RUN/range" <<'PYTHON'
from pathlib import Path
import json, sys
folder = Path(sys.argv[1])
folder.mkdir(exist_ok=True)
for kind in (32, 48):
    for offset in (2.0, 2.5, 3.0, 3.125, 3.25, 3.5, 3.75):
        key = f"range-{kind}-{int(offset * 1000)}"
        trial = dict(key=key, tick=4, side=1, patch="4.10.0", matchup="TvT",
                     units=[[1, 32, 0, 0], [2, kind, offset, 0]])
        (folder / (key + ".json")).write_text(json.dumps(trial))
PYTHON
python3 -B tools/eval-loop/study_formations.py "$RUN/opening" "$RUN/range" "$RUN/ranges" \
    --matchup TvT --caps 540 260 900 --seed 789 --fronts 1 --observe-until 304 \
    --chunk-size 5 --jobs 3 --timeout 240 --alternative passive
```

## Paired live defense

Use an immutable Racket snapshot for both sides. Build a static experiment
binary outside the source tree. Give every build its own run directory.

```bash
export BASE="$ARENA/snapshots/sentry-0239/core-game-guard396"
export RUN="$(mktemp -d "$ARENA/guards.XXXXXXXX")"
rustup target add --toolchain nightly-2026-08-15 x86_64-unknown-linux-musl
cargo +nightly-2026-08-15 build --locked --release --bin guards \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl
cp "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/guards" "$RUN/guards"
cargo xtask drill reaper-defense "$BASE" "$BASE" --rust-guards "$RUN/guards" \
    --keep-guard-spells --seed 789 --reapers 7 --flank --split \
    --horizon 560 --from-release > "$RUN/flank.json"
cargo xtask compare "$RUN/flank.json"
```

In the example above the Python harness controls the game, scripted raiders and action transport.
Racket controls worker orders on both sides. The candidate assigns Adepts
to Rust, except on ticks where the optional spell flag retains a Racket
Shade cast. Without that flag the Rust guards do not cast. This tests
unconstrained guard decisions, outside the combined scheduler. Count the
requests as well as survival. Restart verification checks initial state,
actions and resulting observations. The comparison rejects mismatched
builds, duplicate starts, failed restarts and rejected commands. A missing
enemy can be out of vision. Count confirmed deaths using SC2 events and
report the number of trials that supplied those events.

## Send the combined orders through Rust

Build the dispatch binary and run the same fixture. These rates come from
the default pro fairplay profile in the Racket bot.

```bash
cargo +nightly-2026-08-15 build --locked --release --bin dispatch \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl
cp "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/dispatch" "$RUN/dispatch"
cargo xtask drill reaper-defense "$BASE" "$BASE" --rust-guards "$RUN/dispatch" \
    --dispatch-caps 540 260 900 --keep-guard-spells --check-stale-target \
    --seed 1155284125 --reapers 7 --flank --split --from-release \
    --horizon 560 > "$RUN/dispatch.json"
cargo xtask compare "$RUN/dispatch.json"
```

The Rust process reads each raw observation from release onward. It plans
defense, combines those proposals with the already admitted Racket worker
and spell orders, and schedules a single batch. For this experiment each
group costs one event and has equal value. The rolling Rust windows start
empty at release. The existing Racket controllers also saw the setup frames.
Python checks each outgoing selection and relays the encoded Rust request
unchanged. Both arms send the scripted raiders separately on the same loop.
Only the original candidate trajectory uses the live dispatcher. Restarts
play back recorded actions and require matching states and results.

Add `--rust-socket` to run all WebSocket exchanges through the Rust
client, including setup and restarts. Python still drives the paired
experiment. The native opening above uses no Python in its game loop.

The optional stale target check runs after scoring, using a new dispatcher
and a worker that survived. It tries to attack a confirmed dead Reaper,
then issues a move. The check reports the two result codes separately. If
no dead target or worker exists, the check reports that it was unavailable.
Only a rejection followed by success qualifies as verified.

Before promotion, integrate live macro and belief updates, check
simultaneous assaults with competing macro spending, and cover all nine matchups, Random,
variant and cheese profiles. Retain the existing release gates and verify
all twelve live entries before retiring any Racket implementation.
