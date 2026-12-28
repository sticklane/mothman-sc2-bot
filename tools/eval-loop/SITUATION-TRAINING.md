# How to choose and test a situation

The goal is a verified AI Arena rating of 1700 for each of the sixteen entries, including Random and cheese. Use the ladder to choose problems. Use controlled SC2 starts to isolate decisions. Verify that improvements transfer to fresh games before changing a competition bot.

## Start here

Start each iteration with a short drill that reproduces a bad decision. Check the starting formations and first orders. Change one decision or one feature of the setup, then rerun the paired drill. If the score stays flat, inspect the orders and damage before adding more games. Use a fresh full game to check whether a promising change transfers.

Before spending another batch on the same loss, [compare orders on identical observations](#did-the-change-affect-the-decision). If the intended order stays the same, check the choice of layer or change the drill.

### Which bot is improving?

Refresh the [rating curves](file:///home/sjaconette/sc2-local-arena/eval-loop/runtime/rating-trends.html) with read access to AI Arena. Keep the original 16-account readback in `runtime/ratings/51403101944.json`.

```sh
runtime="$HOME/sc2-local-arena/eval-loop/runtime"
python3 -B tools/eval-loop/rating_trends.py "$runtime"
```

Start standard Rust at each account's first Rust upload. Its rating carries forward from Racket. Start Rust rush at its seed and the Racket controls at the readback. Use game start to separate uploads, and result time to accumulate Elo. The refresh checks every final rating against the ladder. The number of games after upload describes timing only. Confirm the actual package separately before attributing a change to a release.

Read gain over five or ten rated games and subtract the preceding block's gain to see acceleration. Both require complete blocks. Review the external record and the opponents behind a swing. Self-play moves both ratings and a short streak can track a change in schedule.

### Are the bots playing and where do they spend commands?

```sh
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$arena/pylibs"
python3 -B -m arena_queue --json
out=$(mktemp -d "$arena/eval-loop/runtime/checks/pressure-XXXXXX")
python3 -B -m replay_apm --root "$arena/replay-review-867078a6" --output "$out/apm.json"
python3 -B -m order_pressure "$arena/replay-review-867078a6" "$out/apm.json"
```

The queue check reads competition 38. Exit 1 flags profiles for review.
Exit 2 means incomplete evidence. Separate creation, start and result
times when checking a release. A queued match can predate a new upload.

The replay scan locates bursts and repeated targets. Its event counts
include production. Use complete matchplay studies from loop four for
budget verification. Compare accepted purchases with `production_orders`
and all other emitted orders except camera with `charged_events`. Check
individual rolling windows and every purchase omission. Review travel,
order changes and nearby allies before calling a repeat wasted.

### Compare Rust releases

The local evaluator reads `runtime/rust-practice.json` once a minute.
Its `project` is the absolute path of the checkout with the Rust worker.
The optional `refresh` points at an absolute staging directory containing
`plan.json`, `previous/` and `candidate/`. The default is
`ladder/refresh` under the project. A staged release can be tested before
upload. Neither an edit to the working tree nor an Elo update constitutes
a new release plan.

The installed service uses the existing evaluator lock, pause and drain
controls, SC2 admission and disk guard. The default command `scheduler.py run`
only starts Rust jobs. A missing configuration or plan pauses new jobs and
reports the error until the next successful check. Historical Racket jobs
remain in the saved state. Only the explicit `run-legacy` command starts
the retired schedule.
The installed scheduler needs both `rust_lane.py` and `rust_panel.py`
from the installer. Keep the worker and scoring dependencies in the project.

#### Verify the eight Rust packages before staging

From the project root, use a fresh arena directory and the candidate ZIPs.
For a new build, set `packages` to its package directory. This example
rechecks the current staged files.

```bash
arena="$HOME/sc2-local-arena"
out="$arena/eval-loop/runtime/checks/rust-smoke-$(date +%s%N)"
packages=ladder/refresh/candidate
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
python3 -B -m tools.native_refresh smoke "$packages" "$arena/maps" "$out"
```

Each standard profile plays its Rust rush counterpart in both seats on the
same seed. Random may draw different races. The eight games check launch,
commands, action rejections, terminal results and the replay clock against
both bots' logs. A six-minute limit counts as a successful startup test.
Use `$out/runs/verified/summary.json` as the results argument to
`tools.native_refresh stage`. Staging still checks all 16 account hashes
and requires frozen control packages to stay unchanged.

#### Compare two Rust releases

For each new plan, check the exact packages, launchers, fair play caps
and per-profile policies. Run the packaged matchplay executable through
the local study interface for six game minutes or until the game ends.
The first three batches cover all eight Rust profiles on Ley Lines
against Terran, Torches against Zerg and Magannatha against Protoss.
The [fourth batch](RUST-ENTRY.md) exercises the packaged Protoss, Terran
and Zerg rush launchers across ten scenarios. A change to the tactical
harness or catalog reruns those fights without repeating the openings.

From the project root, reproduce one opening batch with a fresh output path.

```bash
arena="$HOME/sc2-local-arena"
out="$arena/eval-loop/runtime/checks/rust-pair-$(date +%s%N)"
python3 -B tools/eval-loop/rust_practice.py "$out" --refresh ladder/refresh --batch 0
```

The dashboard shows completed pairs under Rust practice. Each
`runtime/runs/*-rust` directory holds the release pins, job, replay
evidence and comparison. Check the actual Random draw, map, seed, first
changed command and both teams' losses. Within one binary, require a
matching observation digest up to the decision. Across versions the
diagnostic Rust representation can change. Compare the recorded units,
mineral bank and replay starting bases instead. This does not establish
identity of every sensor field. Replay APM and accepted unit orders
describe the full game. Charged events use the governor's own accounting.
Compare supply and trades at the shared checkpoint. A completed batch
records evidence and cannot promote a release.

#### Check the evidence for publication

After the three opening batches complete, run this from the project root.
Use the actual run directories under the arena. The release plan can
also live in a staging directory outside the repository.

```bash
python3 -B -m tools.native_refresh certify "$plan" "$batch0" "$batch1" "$batch2"
```

The local check reopens 48 game reports and their replays. It checks the
opponent, seed, map and both executable and archive hashes, then scores
again at the shared checkpoints. Read `openings.json` in the plan folder.
Look at the first changed order and the effect on both players for each
profile. Keep the raw evidence in the arena. Include the summary with the
release plan. Publication checks its link to the exact plan and all eight
profiles before upload. This verifies coverage. Review changed outcomes
and tactical drills before deciding to publish. Restoring the prior
packages remains possible without the new comparison.

For a partial release list the Rust profiles before the first 12 digits
of the source hash. For example, `refresh-pr-xr-<revision>` selects only
Protoss rush and Random rush. Use `restore-pr-xr-<revision>` to undo it.
The other accounts must match the previous release. Keep the full
eight-profile evidence and smoke the proposed mixed lineup. Verify all
16 account hashes and the unchanged timestamps on controls. Use the
actual mixed roster as the next baseline. The full candidate directory
also contains experimental packages that remain offline.

### Check defensive Blink

Replay the Acropolis fight with 12 Stalkers against 16 speed Roaches
and three Ravagers. Use fresh directories under the local arena. Run
the same packages with and without the scripted Bile casts.

```bash
arena="$HOME/sc2-local-arena"
out="$arena/eval-loop/runtime/checks/blink-$(date +%s%N)"
prior=ladder/refresh/previous/Mothman-P.zip
candidate=ladder/refresh/candidate/Mothman-P.zip
export PYTHONPATH="$PWD:$PWD/tools:$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
python3 -B tools/eval-loop/blink_drill.py "$out/quiet" "$prior" "$candidate"
python3 -B tools/eval-loop/blink_drill.py "$out/bile" "$prior" "$candidate" --dummy-ravager-bile
```

Read each `summary.json` for initial rosters, orders, observed spell
effects, survivors and estimated trade. Confirm injury and weapon
cooldown in the last player observation before each Blink. Compare
the whole formation after it fires again. Repeat close results.
Matching map, spawn and requested seed can still give different
initial attack cooldowns. See `return-1238/trace/entry.md`.

To check whether the upgrade is reachable without granting it, use
`maxout_prefix.py` for P-v-T and PR-v-T on Magannatha with
`--seed 5239143 --limit 20160 --through-limit`. Inspect the first
changed purchase, its receipt, completion, time capped below 200 and
first cast. Stopping at 200 misses the rush Council purchase.

### Replay a rush with a moving defender

Use the Random rush Terran draw against Protoss on Magannatha to test
how the attack handles a Stalker retreating behind buildings. Build
`matchplay` and `siege` from the same revision with the same release
settings. Keep their binaries with the evidence for each revision.

```bash
arena="$HOME/sc2-local-arena"
out="$arena/eval-loop/runtime/checks/$study"
python3 -B tools/eval-loop/wave_drill.py "$out/siege" "$out/matchplay" \
  "$out/waves" --arena-dir "$arena" --jobs 3
```

The unchanged game uses the normal host. The two interventions add one
Marine to the same lane at loop 4512 or 4688 with the opponent playing.
Run all three together to check the setup. The command fails if observed
units, commands or observation digests differ before the intervention
or if the extra Marine fails to appear at the next observation. Add
`--review` to check saved runs and replay hashes without launching SC2.

Inspect the surviving Stalker's tracker identity, the nearest ready
shooters and their orders. A unit disappearing into fog can still be
alive. Count kills at the same contact interval and again at the end,
including lost Marines and missed workers. The extra Marine is synthetic.
Only the unchanged game can measure the actual production schedule.
Compare a candidate against its parent and the deployed packages at the
same checkpoint in each matchup. A six-minute timeout is unresolved.

### Did reinforcements reach the enemy main?

For two saved Zerg rush games, keep the native match receipts and replays.
Compare the same seed, map, caps, starting positions, rush goal and opponent
opening. The command checks construction sites and reports timing differences.

```sh
python3 -B tools/eval-loop/rush_followup.py "$baseline" "$candidate" \
  --until 9600 --radius 17 > "$out/followup.json"
```

Choose a cutoff that both replays reached or omit it to use the shorter
game. Group by played matchup, opening and profile. Read the first
changed command alongside the last identical observation. Compare
worker losses credited to the original launch tags, other kills and
unknown attackers separately. Follow-up orders count accepted point
attacks toward the main. Arrivals count distinct later army tags observed
inside the chosen radius, including units without such an order. Reaching
that radius cannot establish a wall breach or a hit. Review later events
only while both games are observable. Each longer game's remaining kills
appear separately under `unmatched_tail_trades`.

### Test unchallenged macro to 200 supply

Use the local Rust maxout binary and a trusted directory of eight Rust
ladder ZIPs. The binary supplies the code under test. Verified archive
manifests supply the release policies and action limits. The archive
executables run their dry checks only. Keep builds and results under the
arena. Use a new output directory when the binary, map, seed or limits
change.

```sh
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks"
ladder="$checks/gunnery-1830/checked/ladder"
out="$checks/maxout-$(date +%Y%m%d-%H%M%S)"
target=x86_64-unknown-linux-musl
cargo +nightly-2026-08-15 build --offline --locked --release --bin maxout \
  --manifest-path crates/mothman/Cargo.toml --target "$target" --target-dir "$out/build"
cp "$out/build/$target/release/maxout" "$out/maxout"
python3 -B tools/eval-loop/maxout.py "$out/maxout" "$ladder" \
  "$arena/maps/AcropolisAIE.SC2Map" "$out" --seed 789 --jobs 4
```

The default matrix covers 36 cases. Each of the six fixed profiles faces
all three opponent races. X and XR each run all nine pairings with the
revealed race pinned so the draw cannot hide a build. The opponent issues
zero commands. SC2 can start its miners automatically. No resources, units
or upgrades are granted. The army stages toward the map interior on the
home side so a rush can launch and return to ordinary production. Contact,
guest disconnects and incomplete traces invalidate a drill.

Open `matrix.md` for replay and trace links, or `matrix.json` for exact
loops. A case passes when it reaches 200/200 with zero observed loops at
or above capacity below 200. The report gives the number of clean cases
and total capped time in minutes, seconds and loops. For the first block
it shows supply, start, end and duration. The command writes the reports
before returning status 1 if any case fails. Add `--report-only` to allow
blocked cases to return success when all reach 200/200. A timeout returns
status 1. Reuse the command to resume, or add `--review-only` to require
existing captures and apply the same checks. Repeat `--case T-v-Z --case XR-P-v-T`
to produce a smaller `selection.md`. Change the horizon with `--minutes`.

Use a separate directory to test the actual macro books. Each of the nine
matchups runs as the fixed race and as pinned Random. The release matrix
above remains the control. Keep the requested map, seed and time limit
identical. Use `--report-only` to collect the comparison even when a case
has a supply block. Inspect the clean count before making a release decision.

```sh
python3 -B tools/eval-loop/maxout.py "$out/maxout" "$ladder" \
  "$arena/maps/AcropolisAIE.SC2Map" "$out/books" --seed 789 --jobs 4 \
  --macro-books --report-only
python3 -B tools/eval-loop/maxout_compare.py "$out/matrix.json" \
  "$out/books/matrix.json" --macro-books > "$out/books/paired.md"
```

The comparison verifies the named opening and matches only the relevant
release profiles. Check replay starting positions and lobby seeds before
interpreting the differences. An equal requested seed can yield a different
start. Use the active prefix drill for a repeatable first changed order.

The **Build orders through 50 supply** table checks the final required
purchase count for each explicit supply milestone. Counts include the
starting units and structures, batches and multi-unit spawns. The window ends
at the first observation above 50, even if supply later falls. A run that
ends earlier leaves unobserved orders unknown. An accepted command can
still fail at the site. Review the [execution audit](RUST-PARITY.md)
before interpreting matches as evidence of intent.

Both the matrix and `maxout_compare.py` split cap time at the first
observed increase over starting capacity. The opening includes time
waiting for the first provider to finish. A later drop stays in the
later period. Each period has a ready column for the subset with funds
and a free producer. A worker must be below target. Zerg needs Larva.
An army slot and worker slot available together count once. Check the
ledger before attributing a lost order to supply. Both periods count
in full for the zero-block check.

Check **First supply order and worker timing** before tuning the later
forecast. Compare the first four accepted worker orders, supply used at
the provider order and the first capacity increase with the same opening.
The last order tick that would avoid the first block is the start of the
block minus the observed delivery time, holding later demand fixed.
A negative tick means the same worker schedule would outrun even an
immediate order with that delivery time. The bank at the deadline is
gross minerals. Check builder or Larva availability and the spending
ledger before treating it as a purchase opportunity. Multiple possible
sources for the first increase leave the result unknown.

Check **Opening supply decisions** for the handoff to forecasting. If
the deadline precedes the trigger, a faster dispatch at the same trigger
could not have prevented the block with the same production pace and
delivery time. Check the build, worker path and first receipts together.
Delaying worker orders just to avoid a full cap can cost more production.

For later blocks, open **Longest supply block after the opening**. The
matrix links the wait to a replay completion and the accepted purchase.
Subtract the order tick from the foundation tick to see how long the
builder took to start. Check the bank at the estimated deadline against
the other purchases due through the original order. An expansion can
lift the cap too. A bank large enough for a Depot can still be committed
to that expansion. Overlords match by Larva tag and have no foundation.
If used supply falls below an unchanged cap, `supply_freed` records
the drop. That interval has no new provider deadline.
Two completions in one observation or an ambiguous receipt leave the
corresponding fields unknown. Read `later_supply` in `matrix.json` for
every later block, including those that could not be attributed.

Rank the later blocks by race and supply cap with
`python3 -B tools/eval-loop/maxout_causes.py "$baseline/matrix.json"`.
Keep the individual case traces beside the matrix. Ready loops count
time with an idle producer and the gross minerals for an army unit or
needed worker. Credit loops count the subset where delaying one other
purchase could cover the entire shortfall. The search looks back one
observed delivery time before the deadline. It skips previous providers
of the same type and ambiguous or multi-actor purchases. Each interval
counts once in the total. Several abilities can cover the same interval.
This calculation freezes income, production demand, delivery time and
other debits. Confirm each proposed change in a paired drill.

In a new trace, `mineral_ledger` records the loop, remaining minerals
after accepted purchases and the explicit mineral hold for that decision.
Local affordability checks and purchases deferred by the build order
can leave no hold. The ledger resets at the next observation.

For a uniquely priced provider, `later_supply[].funding` moves its
settled debit to the estimated deadline. The margin is the lowest cash
left after all other accepted purchases and explicit holds through the
observation before the original order. A negative value shows how much
was missing. `tightest_tick` locates the smallest balance. If a later
tick can still shorten the wait, `partial_order` gives the earliest
one that covers the provider and every remaining bill. It follows the
last shortfall, which can come after the tightest tick. Subtract it
from the recorded order tick to estimate the possible advance.

For a uniquely priced structure with a known foundation,
`later_supply[].placement_timing` splits the wait into dispatch and
travel. Start at the deadline or the first affordable order after it,
keeping all recorded bills and income fixed. Preserve the observed
delay from foundation to the first sample with more capacity. The
remaining time is the builder's walk budget. A zero budget requires
immediate placement. A missing budget with a positive
`zero_walk_shortfall` means even instant placement would be late.
The report separates those cases from ones where an earlier order
alone could work or the builder would also need a shorter trip.
These estimates include observation delay. Verify the actual order,
foundation and completion in a replay before changing builder selection.

For traces with income samples, `later_supply[].cycle_balance` follows
each payment and temporary hold for one worker cycle from the deadline.
It charges the provider once, even if the original order falls inside
that window. Compare `projected_min` at the starting income rate with
`recorded_min` under observed income. Each minimum has its own tick.
`max_overestimate` compares balances at the same tick. A funded sequence
only covers those recorded bills. In a paired drill check whether earlier
supply enabled more training that competed with the next site or base.

If deferring one extra Barracks or Gateway until the original order covers every
shortfall, `defer_site` identifies that facility order. The search looks
back one observed delivery duration before the deadline and also checks
later orders. Savings only count from the tick of the deferred purchase.

These estimates assume the same income and builder travel. Test the
order change in a paired drill. Check which workers, Larva, placement
sites and subsequent army starts it actually displaced. Overlapping
windows can share the same money. Never sum them as recovered time.
Older traces without a ledger still show deadlines and gross balances.

If an intervening expansion consumed the provider money, price the two
orders together from saved Terran or Protoss receipts.

```bash
python3 -B tools/eval-loop/maxout_expansion.py "$out/matrix.json" --pylibs "$arena/pylibs"
```

The diagnostic dispatches the provider one observation before its
estimated deadline and looks for the earliest fully funded expansion
order before the provider opens new slots. It keeps the original
mineral income, other accepted debits and explicit holds through both
moved receipts. A funded result gives post-hold slack and projected
arrival using recorded builder travel. Check
`hall_orders_before_delayed_completion` for recorded purchases that
would lose access to the late hall. An empty list means no such
recorded purchases. A null list means the hall could not be
identified uniquely. Rows without a solution retain the reason.
Verify the changed build order, staffing and defense in a paired
drill. Supply unlocked after the expansion payment can still change
later spending and army or worker timing.

For a seeded pair from `maxout_prefix.py --through-contact`, pass its
`comparison.json` in place of `matrix.json`. The tool rechecks the
replays, starts and first command change. It compares the accepted
expansion by order number, its foundation and completion, and all
purchases through the later expansion order on a common clock.
Positive `order_error_loops` means the candidate paid later than
projected. A site change suppresses the error estimate and lists
orders at the original site separately. The `next_provider` comparison
uses the cap observed just before each delivery. It reports the change
in blocked time only when those limits match and the deliveries are
unique. Also check the whole run for blocks shifted to later limits.

For Zerg, open **Last Larva before a supply block**. The report uses
the first Overlord's accepted order and the observed capacity increase
to measure delivery time. An overlapping Hatchery or second Overlord
order makes that estimate unavailable. The check skips orders before
the first increase, orders without 100 minerals and traces that end
before delivery from the next observed Larva. It includes pending
supply. A pending Overlord may arrive after a different unit needs room.

Inspect `last_larva.windows` in the matrix JSON. Each row identifies
the accepted unit order, whether staffing was complete, rush status,
pending supply and the loop of the later block. Replay the first choice
on both builds. Check the displaced unit's next start, arrival and first
fight. Swapping a Drone for an Overlord changes both supply and income.
Measure the outcome in a paired drill before counting any time saved.

Compare time to 60, 100, 160 and 200 **used** supply alongside first army,
expansions, rush launch, worker count and order errors. SC2 includes units
in production. A 200 cap with less used supply is a separate milestone.
The four-loop trace distinguishes pending supply, idle worker slots at
or below the staffing goal, and 199/200 waits. Producer availability and
a mineral bank alone cannot establish that an order should have fired.
Reference books compare accepted orders in sequence. Check the first
acceptance anywhere before calling a building missing. Validate any
policy change under pressure before release.

Fresh and cached runs also decode each replay. The command stream must
show the host acting and the guest issuing no orders. Check the player
slots, final clock, guest production and combat scores before accepting
a drill. The decoder uses the arena's existing `pylibs` installation.
The one-slot column covers a gap in the capped timer. For example, a
Gateway cannot spend 187/188 supply on a Zealot. Inspect the raw bank,
pending supply, available production and the next accepted order. The
one-slot timer excludes 199/200 and cannot prove a purchase was due.
The 199 column counts the whole-supply readings at 199/200. The Half
free column counts game loops within that time when the opening ledger
had exactly half a supply point free. An older trace may lack that field.
The report counts those intervals as unknown. The zero-block check still
uses the observed cap below 200 and requires finishing at 200/200.

Read `later_supply[].harvest` in the matrix for the starting worker
assignments and active MULEs at an estimated dispatch deadline. Each
window projects the observed mineral and gas rates through one or two
worker cycles, rounded up to the observation grid. Actual collections
come from SC2's cumulative score counters. Missing or decreasing counters
leave that resource unknown. Incomplete windows are omitted.

Compare `forecast_margin` with `funding.margin` at the same deadline.
Both move the provider debit forward and keep every intervening order
and temporary hold. The forecast uses the initial rate. The recorded
balance includes refunds and other adjustments. A negative margin
means at least one bill came due too soon. A positive balance still
requires a free builder, a reachable placement and a paired drill to
check any newly enabled spending.

### Check for a unit stuck inside its producer

A paid order can still be in the queue at 100%. Look for a placement
error on the training ability at completion. Match the producer, queue
and unit birth before labeling a stall. A Depot can open after the error.
A game that ends before the expected birth cannot prove recovery.

Replay the Robotics Facility case with the local SC2 installation.
Use a fresh folder in the arena for each pair.

```sh
PYTHONPATH="$arena/pylibs" python3 -B tools/eval-loop/production_exit_drill.py \
  --sc2 "$arena/sc2-host" --out "$out/robotics-exit"
```

Both arms train the Zealot into the same gap and accept the Immortal
order. Only the second Pylon target changes. Check `result.json` for
matching starting geometry, foundations in place by the deadline, the
blocked order, the on-time birth and a westbound move out of the base.
The script returns failure if any of those checks fail. This isolates
the engine behavior. Confirm the bot's actual placement separately in
a paired opening.

### Reproduce the first changed opening order

Use two frozen builds with the pre-contact diagnostic and one set of
release policies. Build each binary with the maxout command above.
Keep the output under the arena and use an empty destination.

```sh
python3 -B tools/eval-loop/maxout_prefix.py "$baseline/maxout" "$candidate/maxout" \
  "$ladder" "$arena/maps/AcropolisAIE.SC2Map" "$out/first-TvP" \
  --case T-v-P --seed 789 --limit 7200
```

The difficulty-1 computer uses a single client. Both openings stop before
any order on the first observation of an enemy. Read `comparison.json`
at the earlier cutoff. It compares replay starting bases, four-loop
checkpoints, the first different unit command including movement, and
the first different purchase receipt. A null command means that side
issued no corresponding order on that tick. The first four accepted
worker orders expose delays that can make time at cap look better.
Check each receipt's result and follow the builder to the foundation.
Matching checkpoints only cover the recorded fields.
Read `first_policy_difference` for changes in `expansion_action`,
`workers_wanted` or `capacity`. The planner records `capacity` after
choosing whether to seek a production site. The checkpoint separately
records actual workers, accepted worker orders, committed workers and
open worker slots. `policy_evidence` requires a matching replay start
and a changed command before any difference in the other recorded
checkpoint fields, including on the command's own loop.

When purchases differ, `purchase_window` groups accepted order ticks by
ability and actor from the first changed purchase to the earlier of the
shared cutoff or 30 seconds later. Check the next start on each existing
worker and army producer alongside the supply and expansion orders.
A multi-unit receipt lists each actor. Check the replays for completions.
A change to `capacity` on the same loop can reflect a placement search
made during planning. It still fails the strict checkpoint match.

`expansion_window` follows the next accepted town hall order on each
side, including payments beyond the model interval. Compare both banks
at the earlier payment, before issuing that tick's commands. The window
counts accepted starts by ability and, when the trace includes a ledger,
totals mineral debits from the first changed receipt up to that decision.
Temporary holds do not count as spending. A positive `delay_loops` means
the candidate paid later. An absent order at the shared cutoff gives
no delay estimate. If neither side bought a base, the window is null.
Check `policy_evidence` before attributing a difference to the policy.

When continuing through contact, read `sighting_window` at the earlier
first sighting and ten game seconds later. Both sides use the same tick.
Compare visible enemies, completed army count, workers and supply. A
missing checkpoint gives a null comparison. This measures production
at first sight, which can be a scout. Check the replay for actual combat.
Compare the first 199 and 200 milestones in `outcomes` → `supply_ticks`.
Reaching both in one purchase gives the same tick for each.

The opening sets the first provider at 14 for standard Terran and
Protoss and 13 for standard Zerg. Rush and Pool orders use their own
triggers. A worker can move ahead while funding catches up. Movement
uses the action budget. Construction still needs a free worker, a valid
placement and the full cost in the ledger. Until capacity rises, a
cancelled provider can be ordered again at the scripted trigger.
The first rise ends the initial provider lock permanently. It permits
forecasting for supply the book leaves implicit. Later milestones can
still control purchases. Verify the full unchallenged run and
active opponents separately. A pre-contact result cannot pass the
200/200 or zero-block checks.

For a paired, five-minute test of a named macro opening, use a fresh
directory and the normal difficulty-1 control.

```sh
python3 -B tools/eval-loop/maxout_prefix.py "$baseline/maxout" "$candidate/maxout" \
  "$ladder" "$arena/maps/AcropolisAIE.SC2Map" "$out/book-ZvT" \
  --case Z-v-T --seed 789 --limit 6720 --through-limit \
  --candidate-book ZvT-16-HATCH-MACRO
```

The candidate must match both declared races. The local controller
prioritizes the first pending step after the initial provider. It exits
on pressure, an authored handoff, or used supply above the larger of 50
and the book's last supply trigger. Read `opening.frontier` in the
candidate outcome for the first frame each step appeared, readiness,
accepted orders and fallback counts. A fallback means normal spending
ran while the head step lacked an executable request. A selected request
still needs ledger approval and an accepted dispatch. Inspect
`host.book_trace` for that distinction. Keep first defenders, time to
the next supply milestone and worker production alongside cap time.

Compare completed units and the first mobile ground defender in saved
five-minute runs. Each input directory holds one subdirectory per pair
with both replays, traces and `comparison.json`. Use the expected digest
of each frozen executable. Repeat an arm with a second directory to cover
another map. Supply `--expect-cases 18` for all nine matchups on two maps.

```sh
python3 -B tools/eval-loop/maxout_value.py --expect-cases 9 \
  --arm release "$pairs" baseline "$release_sha256" \
  --arm trial "$pairs" candidate "$trial_sha256" > "$out/field.json"
```

Field value sums the mineral and gas costs of surviving completed fighters,
including Queens. Compare workers, technology, unfinished production and
the remaining bank separately. A higher field value alone cannot establish
better defense or a rating improvement.

To compare production windows to the professional corpus, use the paired
field file from the same experiment. The manifest comes from the frozen
advisor training and validation splits. Every replay is checked by hash.
Use the arena Python environment that runs the prefix comparison.

```sh
python3 -B tools/eval-loop/maxout_manifest.py "$arena/eval-loop/runtime" > "$out/pro.json"
python3 -B tools/eval-loop/maxout_production.py "$out/pro.json" "$out/field.json" "$out/production"
```

Open `production/report.html` or read `production/report.md`. Check the
opening match counts and unit mix first. Read the held-out 2025 and 2026
column before the older season or the training columns. A Reaper expand
can lead to either Tanks or Hellions. Use `production/local.json` and
`production/reference.json` to locate the building, unit and delivery loop
behind a long gap. At 22.4 loops per second, a minute is 1,344 loops.

The same replay calculation runs on both sides. Per-building gaps subtract
a nominal production cycle. Short windows can credit jobs started earlier,
and Chrono can raise the nominal load above 100%. Only local checkpoints
show sampled empty queues. Check both affordable idle time below the worker
target and affordable time at the target. The latter can expose a staffing
target that ignores a nearly complete expansion. Check the ledger and
accepted orders before changing priorities. For Zerg, compare Drone and
Queen output and Larva equivalents per completed hatchery-minute.

In the max-out report, compare **Opening supply decisions** with the
accepted order and first four worker starts. The trigger comes from
the active Rust opening on that observation. The first funded slot
checks gross resources and a producer before spending priorities and
placement. The intervening orders explain why this may be early. In a
12 Pool start, for example, the Pool and replacement Drone can take
precedence over the first Overlord. Check that the forecast starts
when capacity rises. Older traces lack this table. All observed cap
time still counts, even when every producer was busy.

Pass `--through-contact` to compare a later decision against the same
active computer. The contested drill records both first-contact loops and
keeps the four-loop trace until 200/200 or the loop limit. Pick a limit
past the decision and its expected effect. Before testing a change, run
the unchanged binary twice and require the same replay starting base,
recorded state and commands through the decision. Use the first changed
command and its following checkpoints to track the outcome. Use the idle
opponent matrix for the unchallenged zero-block check.

In this mode, `purchase_window.harvest` compares projected and measured
income from the first changed purchase through each complete worker
cycle inside the shared window. Older builds may lack these counters.

In these contested runs, `outcomes` follows each side to its own finish.
Check the first provider order and delivery, then the time at each cap.
Compare producer readiness, expansion and support orders, committed
workers, army counts and the first 200. A missing milestone stays null.
Check the final supply and result before averaging finish times. Compare
only minutes observed on both sides. The shared prefix still ends at the
earlier finish, and a change after contact may reflect the opponent.

Use `--through-limit` for a decision whose effects can arrive after
200 supply. Both binaries must support this mode. It includes contact,
records the first 200 even if supply drops again and continues until the
same fixed loop in both arms. The `collected` fields measure gross income
from SC2 counters over that interval. Missing or reset counters give a
null result. A control that stopped at 200 cannot be reused here.

For example, run the pair above with `--through-limit --limit 16128`
for twelve minutes. Use the two saved traces to check a particular base.
Base one is the starting hall. This example follows the fifth base for
30 seconds after completion.

```bash
PYTHONPATH=../pylibs PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python \
  python3 -B tools/eval-loop/expansion_returns.py --base 5 \
    "$out/first-TvP/baseline.json" "$out/first-TvP/candidate.json"
```

Add `--single-loop` to inspect the builder and first probable return on
each game loop. The mineral score change covers the whole player.
Multiple deposits can happen together. Compare the first local gathering
order, first probable drop-off interval
and return count alongside total income and army production. A worker
order alone cannot establish arrival. The drop-off proxy requires local
mineral gathering, new cargo, a return order to that hall and cargo loss
near it. No mineral amount is inferred from a cargo transition. A replay
that ends inside the window cannot establish a zero return count.

For another candidate on the same start, use a fresh output directory
and add `--reuse-baseline "$previous/baseline.json"`. This reuses the
saved control after checking the executable and map hashes, requested
policy, seed, cutoff, contact mode, replay hash and starting town hall.
The control replay stays available alongside the new result by hard link.
Use the same filesystem for both runs. Omit this option when measuring
repeatability or after changing the game environment.

#### Measure the complete position and macro mechanics

Use the same production reference and the two verified max-out matrices.
The quiet replay itself must still be beside its report. The roster reader
verifies both clients, damage, outcome, speed, map name, opening ID and
replay digest. It checks the saved executable and map fingerprints against
the matrix. Retain the original files for independent verification.
Run the following in the arena Python environment with PyTorch installed.
Use a fresh destination for each evaluation.

```sh
export PYTHONPATH=".:tools:tools/eval-loop:$arena/pylibs:${PYTHONPATH:-}"
reference="$out/production/reference.json"
review="$out/macro"
mkdir -p "$review"
python3 -B tools/eval-loop/maxout_pace.py "$out/books/matrix.json" "$reference" "$review/books"
python3 -B tools/eval-loop/maxout_pace.py "$out/matrix.json" "$reference" "$review/release"
python3 -B tools/eval-loop/maxout_mechanics.py --pro "$reference" --output "$review/pro.jsonl"
python3 -B tools/eval-loop/maxout_mechanics.py \
  --quiet books "$out/books/matrix.json" --quiet release "$out/matrix.json" \
  --output "$review/quiet.jsonl"
python3 -B tools/eval-loop/maxout_mechanics_report.py \
  --pro "$review/pro.jsonl" --quiet "$review/quiet.jsonl" --output "$review/mechanics.md"
python3 -B tools/eval-loop/maxout_model.py --pro "$review/pro.jsonl" \
  --quiet "$review/quiet.jsonl" --out "$review/model"
python3 -B tools/eval-loop/maxout_model.py --pro "$review/pro.jsonl" \
  --quiet "$review/quiet.jsonl" --capacity-context --out "$review/capacity"
```

In each pace report, start with the matching openings before a known
enemy kill. Scouting and pressure can still affect these sides. Read the
individual worker, base, production and army clocks in `targets.csv`.
All four must coexist in one observation to earn a core match. Full
also requires the other structures. Look for the earliest time each
side actually held the target, which can precede the sampling minute.
An unmatched roster can reflect a different composition, even if the
opening matched. Look at missing types and queue availability before
changing the plan. A lead of 10% is a configurable goal via `--lead-pct`.
It carries no statistical confidence claim. Training comparisons require
a separate output with `--split train`. Rush cases have different goals
and receive no standard opening grade.

### Teach a named opening what to produce next

Use the same frozen production reference as the pace study. The learner
reads only the 2025 and newer training sides matching the opening prefix.
It takes each side's simultaneous five-minute army, attached Tech Labs
and Orbitals, then selects the real combination covering the most training
sides in that matchup. Ties favor fewer missing units across those sides,
then a smaller roster. The audit retains the replay, side, original counts
and unsupported orders. Different tech branches still require separate
plans. A selected target does not imply the player can execute it.

```sh
python3 -B tools/eval-loop/opening_composition.py "$reference" \
  "$review/continuations.json" "$review/selected-sides.json"
cmp "$review/continuations.json" crates/mothman/src/books/continuations.json
```

To try newly trained goals, save the candidate JSON as
`crates/mothman/src/books/continuations.json` before compiling the Rust
maxout binary. Run the control and candidate with `--macro-books`, then
use `maxout_pace.py` separately on each matrix. Keep the map and seed
fixed within a comparison. Repeat on another map. The summary counts
each five-minute pro side once and requires the fixed race and pinned
Random to pass. Check the pro deadline first, then six and seven minutes.
Check the denominator too. Both local games must cover the cutoff. Use
the complete roster and worker, army, production and supply results to
check what a gain cost. A higher eventual count alone can come from a
slower max-out and more time to match.

The follow-up runs only in explicit named opening experiments. An opening
change or danger retires it. It buys through the ordinary ledger and uses
SC2's available orders for each producer. The current plan can use existing
facilities and add Tech Labs. It cannot design a different tech path. Keep
the original order trace for the opening, then use accepted purchases and
replay completions to check the follow-up. Compare the same two named
policies under pressure before considering a release.

Check `economy.md` and `context.json` for successive worker deliveries,
the roster at each new town hall foundation, losses and supply samples.
`production.html` compares delivery gaps and output per completed slot.
Only the quiet observations measure local queue occupancy directly.
A spell command, an observed effect and an available caster answer
different questions. Check `mechanics.md` for each separately. Creep
placement includes Queen and child tumors. Caster time cannot establish
energy or ability readiness. Tracker events do not measure creep area.
Local Chrono receipts include the next observed buff when available.
Professional Chrono and Scan labels use decoded attempts.

The offline network forecasts the next 30 seconds from past observations.
Use the full replay-disjoint split for training and check recent matched
validation separately. The capacity fit also observes a trailing window
of grounded production, deliveries, patch and recent losses. Compare
each head to its matchup and game clock baseline and to the fit without
mechanics context. Lower Brier error is better. A worker gap means fewer
worker completions than completed halls. An army gap means zero field
deliveries while production exists. Neither label proves an order was
affordable. The model does not choose or issue commands.

To study later cycles, extend the same replay split and keep the
opening model for comparison. Five minutes gives few opportunities to
learn Scan. Check the positive count for every ability and compare
early forecasts on the same windows before replacing a shorter fit.

```sh
python3 -B tools/eval-loop/maxout_mechanics.py --pro "$reference" \
  --pro-minutes 10 --output "$review/pro-ten.jsonl"
python3 -B tools/eval-loop/maxout_model.py --pro "$review/pro-ten.jsonl" \
  --quiet "$review/quiet.jsonl" --capacity-context --out "$review/ten"
```

Games that end before ten minutes contribute every complete 30-second
forecast window up to game end. Production features stop at the decision
loop. The weights store the last trained horizon in `through_loop`.
Saved models without this field retain the five-minute cutoff.

For a ladder comparison, give one JSONL record per external Rust game.
Pin the replay `path`, `sha`, one-based `side`, account name in `cohort`
and resolved `matchup` (for example, TvZ). Keep separate lists by release
to check transfer. The command verifies each replay digest, re-reads both
phases and writes `profiles.md` and a model input file. The reference
includes all recent held-out openings. Use the prefix comparison above
to investigate build differences.

```sh
python3 -B tools/eval-loop/maxout_ladder.py --pro "$review/pro-ten.jsonl" \
  --ladder "$ladder_pins" --out "$review/ladder"
python3 -B tools/eval-loop/maxout_model.py --weights "$review/ten/weights.json" \
  --quiet "$review/ladder/ladder.jsonl" --out "$review/ladder/forecast"
```

To replay a change, export new quiet observations, keep the old weights
beside `reference_rates.json` and `evaluation.json`. Score new runs without refitting.

```sh
python3 -B tools/eval-loop/maxout_model.py --weights "$review/capacity/weights.json" \
  --quiet "$trial/quiet.jsonl" --out "$trial/forecast"
```

Read `review.md` for specific discrepancies and suggested replay checks.
The report only ranks heads that beat the matchup and clock baseline
in the saved held-out evaluation. It requires that evaluation file.
Expansion prompts also require evidence from the training games. Match
the matchup, previous expansion starts, production before the first
expansion and credited damage in the preceding 30 seconds. If the exact
decision time is sparse, allow one adjacent window on either side. Count
each game once. A prompt needs five games with the retained professional
opening and at least three that expanded. These thresholds screen replay
reviews. They do not control the bot or establish that expanding was right.

The expansion forecast includes damage dealt and taken before the
decision. The opening label is only used to count reference games.
Check the extrapolations in `review.md` and the full `context_evidence`
in `quiet.jsonl`. Older reference files with no coverage counts cannot
support prompts. Retrain before comparing expansion recommendations.
Tracker deaths establish contact, but miss pressure without kills.

Inspect individual outcomes in `quiet.jsonl`. In `quiet_diffs.jsonl`,
check the map, patch, case, requested seed and actual spawn. A matching
requested seed need not reproduce the same lobby. Use forecast differences
to find the first missed action and check the receipt and its consequences.
Also run the paired active opening and entry drills before publishing.

### Check which defenders an opening actually produces

For a worker or gas change, run the following with two frozen siege
binaries from the respective builds and a fresh directory.

```sh
python3 -B tools/eval-loop/gas_pressure.py "$previous/siege" "$candidate/siege" \
  "$out/pressure" --early-reapers incorporeal
```

For captures from loop 4, inspect `opening_cohort` on both sides. Count
worker orders and births between the first production foundation and its
completion or destruction. Compare visible and hidden workers separately
at two minutes. Check the kinds and birth times of the first three fighters,
the time the expansion actually finishes, losses and later production.
A third Marine replaced by a Reaper can leave fewer defenders in place
even when the first two Marines finish on time. A birth does not show
where the unit fought. Check arrival on the replay before blaming timing.

### Compare supply blocks across builds

Run the same maxout matrix on each build and keep both directories. To
compare two maps, run this comparison separately for each map and seed.

```sh
python3 -B tools/eval-loop/maxout_compare.py "$baseline/matrix.json" \
  "$candidate/matrix.json" > "$candidate/supply-comparison.md"
```

This rechecks the original traces and replay hashes. It accepts completed
200/200 runs with capped time for comparison. It rejects different case
sets, policies, maps, requested seeds, horizons and incomplete runs.
Multiplayer can record different lobby seeds for the same requested
seed, even for identical binaries starting on the same side. The report
reads the host's starting position from the tracker and each recorded
lobby seed from replay initialization. Missing seed data stays unknown.
Use these runs to check coverage. For a policy comparison, check for
the changed command before any observed state difference in a seeded
computer prefix. Each group includes the corresponding
pinned Random draws. Compare capped time and
one-slot time alongside the times to 60, 100, 160 and 200. A smaller
army can stay under the cap longer. Check the actual production pace
before treating fewer blocked seconds as a gain.

Read the **Ready at cap** column to separate missing supply from missing
production. Count an idle basic producer with the minerals for one Marine,
one Zealot or a pair of Zerglings. Also count a free worker slot when the
worker target is unmet and the bank covers a worker. When both qualify,
count that interval only once. The comparison splits those cases and
shows how often Zerg had the minerals but no Larva, with and without
supply room. An idle producer can still be reserved. Check the next
accepted order before claiming a delay was recoverable.

For an overlap decision, count separate foundations or Overlord Eggs.
Check how much of the next delivery the available producers can use.
Reserve each shared Larva once and check the gas for advanced units. If
the planner uses forecast income, compare it with the actual bank just
before the first delivery. Follow the next units through their first
exchange. Less capped time can coincide with a later expansion, fewer
workers or a weaker army.

For a repeated refusal, check the
builder, requested center and nearby units at the first rejected order.
A temporary exclusion can expire while a ground unit still occupies the
site. For successful providers, compare request, foundation or Egg, and
the first actual supply credit. Counting a pending order as usable supply
would hide that delay. After a quiet improvement, check the same purchase
under pressure and follow the next combat group through contact.

### Diagnose an opening

Use the previous and candidate Rust packages for each profile. Older
cross-engine runs below are historical references. Keep controls frozen.
Each release directory holds the unmodified `runs/verified/replays` and
`cache/mothman_zip` used for those games. To compare a new Rust change,
build baseline and trial from the same crate path at the respective revisions.
Freeze each executable before changing the source. Use a distinct Cargo
target per worktree, or reuse one target for successive builds in one tree.
Reusing a target across copied manifests with matching names and timestamps
can return the previous executable. Verify that a behavioral experiment
changed the binary and the intended command.

```bash
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks"
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$arena/pylibs"
python3 -B -m opening_parity "$checks/spend-1331/release" > "$out/parity.json"
python3 -B -m gas_pressure "$baseline" "$candidate" "$out" --reapers all > "$out/openings.jsonl"
```

Use the `siege` binary for both arms. For a quick first comparison choose
`--reapers incorporeal-terran`. The six starts cover Terran, Protoss and
Zerg on Incorporeal and Persephone. They inject two, three and four Reapers
at loops 3584, 4480 and 5376 against a developing economy. This tests
defense during construction. Kosec's real trajectory and targeting are not
recreated. Both arms must agree on the observation through the first changed
command. Compare workers and army at the common tracker tick, purchase gaps,
first army, expansion and losses. Keep the three races separate.

`first_funded_gas_block` requires an observed pending production site,
an idle purchase decision and a reservation that succeeds on the observed
ledger. It does not verify eventual SC2 placement. `first_gas_frames` counts
observations before the first wave. Missing diagnostics in older binaries
are unknown. Do not treat an empty reason table as a clean bill of health.

### Test build order recovery

The local computer drill can destroy a paid foundation, remove its
construction SCV or remove three workers at loop 1344. The default run
covers all eight Rust profiles. The builder case runs on Terran draws.
Use a new output directory for each build and start. Reusing one with the
same binaries and settings rechecks the saved evidence without playing
again. A changed executable, map or seed makes the cache ineligible.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$arena/pylibs"
out=$(mktemp -d "$arena/eval-loop/runtime/checks/opening-XXXXXX")
cargo build --locked --manifest-path crates/mothman/Cargo.toml --target-dir "$out/target" --bin matchplay --bin siege
bin="$out/target/debug"
python3 -B -m opening_resilience "$bin" "$out/ley" > "$out/ley.json"
python3 -B -m opening_resilience "$bin" "$out/ley" --cases repeat > "$out/repeat.json"
python3 -B -m opening_resilience "$bin" "$out/torches" --map TorchesAIE_v4.SC2Map --seed 5233450 --opponent Zerg > "$out/torches.json"
python3 -B -m opening_resilience "$bin" "$out/ley" --profiles P Z ZR --cases tech --tick 4032 --deadline 2200 > "$out/tech.json"
```

Use `--profiles T --cases builder` for a two-game reproducer. Quiet and
disturbed games must match on race, observations and commands through the
intervention. The local `siege` executable selects observed allied tags,
then checks their deaths four loops later. The replay must confirm them.
A missing target invalidates the test. The controller receives ordinary SC2
observations. The multiplayer entry point cannot use these losses.

The common checkpoint includes unit counts by type, current health and
shields, and the resource value of known units. Enemy counts reflect vision
at that moment. Missing observations and unclassified types are explicit.
Use the composition alongside timed combat evidence. A replacement cost
alone cannot establish which army wins.

Check the first combat unit's accepted order, producer and birth, then
the next order after each interruption. In 68 archived Rust comparisons,
47 first defenders arrived later than in the quiet control. Use enemy
arrival and travel to the threatened site to decide whether that mattered.
An alternative unit can satisfy the defense even if the original order
does not resume. See `reentry-1622/defense/report.md` in the checks folder.

Set `ANTT_ROOT` to the pinned Rattle checkout's `antt` directory and put
`antt` and `antt-core` on PATH. Run `bash crates/mothman/proof/check.sh`.
The proof checks all 16 input combinations for the Rust withdrawal rule. It
assumes the defense and finishability inputs are correct. Measure those
in the [entry drills](RUST-ENTRY.md#test-whether-to-finish-a-defense).

Progress to the first accepted combat order requires sufficient net income, a legal
placement, matching observations of the building, successful receipts
and finite delays. A unit birth or a successful defense still needs to
be measured in SC2.

The default check allows 120 game seconds after the intervention. Compare
all of the following even on a pass.

* A new foundation must finish. With a lost builder the original tag must
  finish. Count a unit from that completed producer. Zerglings come from
  Larva, so count a birth after the Pool completes.
* After worker losses require three new births and the pre-loss number of
  live observed workers. A Drone can stop mining long before the tracker
  records its death. A gas worker can disappear briefly. This is the first
  observed recovery. Check mining and later checkpoints separately.
* The later test destroys a completed Core or a Pool with a completed
  Warren. Record rebuilding and subsequent Stalker or Adept, or Zergling
  or Queen births separately. A Roach can still be trained from an existing
  Warren. A missing follow-on birth makes the command exit nonzero even
  when the replacement finished. Check the intended composition.
* Recovery and birth times are seconds after the last loss. Foundation,
  first army and expansion times run from game start. First army delay
  is relative to the control. For a worker loss the two checks are
  independent. A combat birth can precede workforce recovery.
* Check `mining.minerals` and `mining.vespene` separately. Each
  `collected` list holds cumulative SC2 income in arm order. The first
  `shortfall_vs_previous` is control income minus income after one hit.
  In a repeated case the second value is income after one hit minus
  income after both. A negative value means the later arm mined more.
  A missing score or a game ending after the shared checkpoint leaves
  its income and affected comparisons null. This measures the whole
  economy, including changes to worker allocation and subsequent combat.

#### Repeat a disruption and check the next attack

The old Racket Chaos Monkey campaign could delete several things in one
game. The Rust `repeat` drill isolates a second hit. At 1:00 it removes
one Barracks, Gateway or Pool foundation. Thirty seconds later it removes
**every** observed site of that type. A rush can have several. At least
one must have started after the first hit. A different or missing target
invalidates the run. The replay must confirm both sets of deaths.

The three runs in `arms` are the control, first loss only, and both losses.
Observations and commands must match across the first two through the
first loss and across the last two through the second. Use the last two
to measure the extra cost of the second hit. The recovery clock restarts
at that hit. Production recovery requires one new completed site and a qualifying
birth. It does not establish restoration of all lost production capacity.
For a Gateway or Barracks, the construction, completion and birth must
belong to the same producer. For a Pool, check the later Zergling birth.

For rush profiles also require an accepted attack before the commitment
expires. A timeout makes `passed` false and the command exits nonzero
even if `production_recovered` is true. The JSON still contains all
cases. The `rush` rows show the first observation with the requested
number of units and the final count at launch or before timeout. A
unit seen at home can be occupied with defense. A launch can still
fail to reach the target. Inspect the replay before changing priorities.

Reproduce the three-Drone loss and follow the subsequent attack to 6:40.
Use a separate output folder per timing, attack and executable.

```bash
for tick in 1232 1344 1456
do
  python3 -B -m opening_resilience "$bin" "$out/drones-$tick" --profiles Z --cases workers --tick "$tick" --end-tick 8960 > "$out/drones-$tick.json"
done
python3 -B -m opening_resilience "$bin" "$out/raid" --profiles Z T P XR --cases workers repeat --attack reaper --end-tick 8960 > "$out/raid.json"
```

The optional attack reaches the main in **every** run, including the
control labeled `quiet`. Choose `reaper`, `two-reapers`, `lings` or `zealot`.
The two Reapers arrive together. The attack and the debug deletions are
synthetic. Use the last shared `comparison_tick` for supply, workers,
hidden workers, army count and combat. Inspect results and end times if
a game ended early. The combat rows count opposing kills separately
from debug removals and flag unpriced casualties. Check enemy workers
and town halls lost before interpreting a lead in our own supply.
Across builds, also check the first changed order with
[`route_stalls`](#compare-orders-under-the-release-limits).

For a change to first production, test attacks **before** the new defender
arrives. Use the two frozen `siege` binaries. In the early test two Reapers
arrive at loops 2368 and 3264, on three different maps. Run the later wave
test above as well. Report worker survival, defender arrival and supply
separately. These are controlled stress tests, not estimates of the chance
of meeting that attack on the ladder.

```bash
python3 -B -m gas_pressure "$baseline" "$candidate" "$out" --early-reapers all > "$out/early.jsonl"
```

### Check recovery through the next attack

Pin the Random draw before counting builder coverage. Ley Lines seed
5232806 drew Protoss and Torches seed 5233450 drew Zerg. This additional
start gave both Random profiles Terran. A different draw fails the check.

```bash
python3 -B -m opening_resilience "$bin" "$out/random-t" --profiles X XR --seed 5228800 --expect-draw Terran > "$out/random-t.json"
```

For a change to early defense, start with these four paired drills. Use
two frozen `siege` executables as above. In the Dec 25 trial the same
damage response improved later trades on Magannatha and hurt them on
Incorporeal. Include the whole set even if the first game improves.

```bash
for start in incorporeal-5229465 magannatha; do
  for wave in wide delayed; do
    name="$start-$wave-terran"
    python3 -B -m gas_pressure "$baseline" "$candidate" "$out" --foundation-raids "$name" --follow-through > "$out/$name.json" || exit 1
  done
done
```

Use `python3 -B -m gas_pressure --help` for the eight starts. The default
short drill ends at 3:45. Two Reapers approach the natural at loop 2608
in `wide` and 2800 in `delayed`. The `simultaneous` case adds one Reaper
at the main to the earlier attack. The `blind` case sends two Marauders
at 3024. Check actual vision and damage. These are injected arrivals.
The full `all` selector covers 96 cases across three standard races.

With `--follow-through` the game continues to 5:40. Read `raid_outcomes`
at 3:40 and 5:40 on **the same run**. Each checkpoint reports observed
supply and workers, base completion so far, casualties on both sides,
estimated net resource trade, repeated orders, departure delays and
frames with a budget omission. Costs exclude unpriced deaths, which
remain in the report. Positive trade means the opponent lost more.
Check opening agreement through the first changed command. An order
difference can change reinforcement timing and the next attack even
when the new base finishes earlier. Keep the executable and replay
hashes with the result. Count a repeated start only once for exposure.

### Which threats draw direct attacks?

```sh
python3 -B tools/eval-loop/target_choices.py "$orders" "$out/choices.json"
```

Use the compressed output of `role_orders.py` as `$orders`. Each row counts orders where the selected group has at least two members and the local sample has multiple enemy ground types. Check the first direct choice per game and nearby point attacks as well as repeated targeting. Examples include game, side, loop and target. A type in the sample may be out of range or obscured. Check player vision and viable approach paths before testing a change.

### Does a pro order prediction transfer to short fights?

Save each duel with `--capture-inputs` and a separate replay directory. Use the weights from `map_orders.py`. Pass one arena file per replay.

```sh
python3 -B tools/eval-loop/duel_advisor.py "$model/weights.json" "$runs"/*/*/*/arena.json > "$out/orders.json"
python3 -B tools/eval-loop/guard_focus.py "$before" "$after" "$runs"/*/*/Current-*/arena.json > "$out/focus.jsonl"
```

Check the coverage counts first. The advisor samples each starting unit still present at the beginning of a complete 90-loop window, using the player's observation before commands. It scores the first accepted move, point attack, visible enemy target, hold or Blink. A group order contributes one sample per unit. The model needs five pro games in the matching context. It pools the matchup prior across game phases because setup time in drills is arbitrary. The lane runs between the two starting bases. Other base sites are ignored here. The pro tracker samples positions sparsely and can miss nearby opponents.

### Can the model predict a change of lane?

Run the order scorer above first. Its output includes the last point order, movement over the previous 240 loops when observed, and three separate labels. Destination is the point ordered, conditional on the next order type. Arrival is the observed zone 240 loops later. Movement distinguishes crossing a zone boundary, local travel over one tile and a stationary sample. Only count arrival and movement for a tag still observed in the same unit form. If the capture step does not divide 240, those observations may be absent.

Train once using the existing pro split and evaluate the saved weights on fresh duels.

```sh
runtime="$HOME/sc2-local-arena/eval-loop/runtime"
python3 -B tools/eval-loop/motion_advisor.py --runtime "$runtime" --drills "$out/orders.json" "$out/model"
python3 -B tools/eval-loop/duel_advisor.py "$model/weights.json" "$fresh"/*/*/*/arena.json > "$out/fresh.json"
python3 -B tools/eval-loop/motion_advisor.py --frozen "$out/model/motion.json" --drills "$out/fresh.json" "$out/frozen"
```

The network predicts order and arrival separately using inputs available at observation time. Coordinates run along and across the line between spawns. A missing earlier position has its own flag. Pro replays number bases by first construction. Short duels use the two starts. Pro tracker samples can include enemies outside player vision. The model has no route or pathing grid.

Read `evaluation.json` for every eligible label, the subset supported by the frequency model (`matched`), and each matchup. Compare correct arrivals against always predicting the current zone. Count correct crossings and false crossings separately. A perfect score in an all-local fight tells us nothing about rotations. Inspect `predictions.json` by replay, tick and unit tag. An order forecast assumes an order will occur and an arrival forecast assumes the unit remains observable. Neither indicates which decision improves survival. Keep decisions offline until verified in paired drills.

Use `routes.json` to find missed rotations by matchup, origin and observed destination. It includes only units seen changing zones. Each row counts distinct replay hashes, distinct replay and tick pairs, and individual unit observations. A single group command can generate many observations. Rows with the most misses appear first. The first miss includes the unit tag and both zones for replay review. Check false crossings separately in `evaluation.json`. Predictions for later numbered bases cannot match a short duel scored using only the two starting sites.

### Do lane forecasts transfer from professional games?

For short duels, train a separate model with `--lanes`. It uses the same two starting bases when labeling current positions, previous goals and future positions. The ordinary model still numbers all observed expansions. The lane model also learns forward and sideways travel over 240 loops. It groups each component into eight-tile steps up to six steps in either direction. Missing future observations have no travel label. Training discards the extra classifier before saving, so both models take the same inputs and predict orders and arrivals.

Use a frozen earlier contact model in `$before` and a separate output directory. Capture individual duels with `duel_advisor.py` as above. Use distinct file stems for the batches.

```bash
python3 -B tools/eval-loop/motion_advisor.py --runtime "$runtime" --lanes --contact --dropout 0.35 --drills "$out/orders.json" "$out/lanes"
python3 -B tools/eval-loop/motion_advisor.py --frozen "$out/lanes/motion.json" --drills "$out/fresh.json" "$out/transfer"
python3 -B tools/eval-loop/compare_motion.py "$before" "$out/lanes/motion.json" "$out/paired.json" "$out/orders.json" "$out/fresh.json" --runtime "$runtime"
```

The comparison gives both networks the two-spawn observations, including on the validation split. Compare both with staying in the same zone. Check order accuracy independently and review routes that regressed even when total accuracy improved. Every crossing includes counts of pro training observations and distinct training games on that route for the unit types in that row. Different types can share a row. These counts describe exposure, not independent examples. The script rejects overlapping replay hashes, changes in training games and incompatible contact inputs. Predictions on drills measure agreement with the recorded bot. A paired gameplay test is still needed to assess the consequence of issuing a different order.

### Does the model recognize an attack or the choice of a specific target?

Regenerate drill features from captures with the current `duel_advisor.py`. Train on the same pro split, then reuse the frozen weights for other fights. Run with each option separately as well to isolate its effect.

```bash
python3 -B tools/eval-loop/motion_advisor.py --runtime "$runtime" --contact --dropout 0.35 --drills "$out/orders.json" "$out/contact"
python3 -B tools/eval-loop/motion_advisor.py --frozen "$out/contact/motion.json" --drills "$out/fresh.json" "$out/contact-frozen"
```

`--contact` adds the nearest enemy mobile unit type, distance in two-unit bands through 12, and counts of nearby friendly and enemy mobile units grouped as 0, 1, 2 to 3, 4 to 7 and so on. The friendly count excludes the actor. Pro tracker positions are sparse and can include unseen enemies. Drills use the starting group and visible enemies. Missing contacts can mean missing observations. Dropout randomly masks hidden activations during training only.

In `evaluation.json`, `attack` combines direct and point attack probabilities over observed orders. `direct_given_attack` scores the relative choice of a unit target among actual attack orders. It cannot identify which enemy to shoot. Both report the number above or equal to 50%, true positives at that cutoff, average precision (higher is better) and mean squared probability error (Brier score, lower is better). Compare average precision with the positive fraction in that sample. `direct_top_choice` counts correct direct orders among all order classes. Group commands can contribute many unit samples. Compare pro validation and agreement with drill commands separately. Review the highest disagreements by replay, tag and tick before testing a change to targeting.

For contact models, `contacts.json` compares direct orders among attacks with the same matchup, actor type, previous order, nearest enemy type and two-unit distance band. Only groups with at least five distinct pro training games appear. The nearest enemy may differ from the attack target. Unmatched attacks still count in the overall evaluation.

### Does recent movement help predict focus fire?

Use the contact model above as a frozen baseline. Train two small networks on the same pro attacks. One sees the existing position and motion inputs. The other also sees nearby unit density, enemy variety and the actor's orders over the preceding 336 game loops. Both estimate the probability of naming a target given that an attack will be issued. Neither chooses the victim or predicts the value of firing. Use a new output directory for training.

```bash
motion="$out/contact/motion.json"
python3 -B tools/eval-loop/focus_advisor.py "$runtime" "$motion" "$out/focus"
python3 -B tools/eval-loop/focus_drills.py "$out/focus" "$motion" "$out/duels.json" \
  --duels "$runs"/*/*/*/arena.json
python3 -B tools/eval-loop/focus_drills.py "$out/focus" "$motion" "$out/paired.json" \
  --blocked-pair "$pairs/7233541-before.json" "$pairs/7233541-after.json" \
  --blocked-pair "$pairs/7233542-before.json" "$pairs/7233542-after.json"
```

Use four-loop duel captures with starting rosters and unit data. The paired mode verifies the blocked expansion experiment and scores both arms to the same cutoff. Keep those tests separate. The replay sampling clock and short duel forecast windows differ. Drill observations can contain many more positions than sparse pro tracker events.

Read `focus/validation.json` first. Lower Brier error means better probabilities. Higher average precision means better ranking of direct attacks. Compare `units` with `player_loops`. A single group order can contribute many recipients. The second score averages their probabilities within a player and game loop and skips loops containing both choices. Several separate commands can share a loop. Check the per-replay counts under `brier_vs_motion` before generalizing a gain.

In the drill output, compare the bot's orders with `direct_probability` and the pro counts for the same matchup, actor, prior order, nearest enemy and distance band. Treat a missing match as unknown. Check the actual target and distance at issue time. For short fights, `first_event` follows the weapon through 48 loops or until the next accepted input, whichever comes first. It distinguishes repeat orders, target changes and queued inputs. `exchange` checks for a cooldown rise over 12 loops even if the actor receives a new command. A rise suggests firing. It cannot identify the victim. Losing observation censors the trace. These outcomes never enter training.

When the bot disagrees with pros, start a paired drill with the same positions. Verify the first changed input, then compare shots, survival and trade value across several starts. Keep the model advisory until an intervention improves play.

### What did the bot do after Blink?

Use the same Rust matchplay binary for both challengers. Add `--blink-assault` only to the experimental challenger. This opt-in directive uses existing Blink research. It does not change the build order. Use the four-loop duel and capture settings above and run the same map, side and seed. The canonical b06 fight tests three deployed tanks behind Marines. Use b08 as a control with Liberators. Also vary the depth of the screen and the number of guns.

The experiment requires a group under tank fire that could kill a visible gun in one predicted volley after Blink. The landing estimate clips movement to eight tiles and checks player visibility, pathing and known hazards. Blockers can displace the actual landing. Only acknowledged casters prefer tanks on later frames, and only while one is in range. Check accepted tags, actual displacement and subsequent shots in the recording.

```bash
python3 -B tools/eval-loop/focus_drills.py "$out/focus" "$motion" "$out/after-blink.json" \
  --after-order blink --duels "$runs"/*/*/*/arena.json
```

This separate sample starts at the first observation after each accepted Blink and follows just its recipients. The same option accepts move, hold, attack or target. Keep the ordinary score for comparison. A four-second window starting before the cast may see only the cast. Check that the start roster comes from the release observation. The fight snapshot may arrive after a casualty. For older recordings with an incomplete snapshot, the scorer recovers tags only if the launch force can be identified uniquely by its unit counts. Always disclose missing windows, repeat starts and group orders. Use the recipient and player loop scores together. The probability concerns a direct attack, independent of the target's identity.

### Which target would a professional choose?

Train on the replay split used by `map_orders.pro_games`. Use a new output directory and a captured SC2 Response with weapon data. Keep the generated source alongside the weights. Review runs with a single scenario, player one command log, wire observations and one replay per arena file.

```bash
python3 -B tools/eval-loop/target_advisor.py train "$runtime" "$wire/data.pb" "$out/targets"
python3 -B tools/eval-loop/target_advisor.py review "$out/targets" "$out/rank.json" "$runs"/*/*/*/arena.json
python3 -B tools/eval-loop/target_advisor.py review "$out/targets" "$out/pairs.json" "$runs"/*/*/*/arena.json --compare Current-T Candidate-T zergling baneling
```

Count one example per selected group attack. Check `coverage.json` for missing positions and `validation.json` for unrepresented choices. The first prediction distinguishes a direct attack from a point attack. The second ranks enemy types given a direct order. Score it only when the target type appears among at least two alternatives. Compare the type model with geometry and then with recent target history. Check first choices per game and cases without a known previous target against the simple repeat or support rule.

Build alternatives before reading the chosen target. For each enemy type within 12 tiles, keep the individual with the most potential shooters, breaking ties by distance. Estimate support using the weapon plane and range plus one tile for radii. Tracker locations can be up to 240 loops old. Use fixed building locations and approximate recent Blink destinations. Professional visibility, line of fire, upgrades, patch differences and cooldowns remain uncertain. Drill observations use visible enemies at command time.

In paired reviews, match scenario and seed and inspect the comparability status. Count direct choices between the named types only when both have estimated support. The suggestion considers all supported types. Check `comparison.pro_evidence` for actual pro orders including point attacks under the same matchup, dominant actor and two available types. A recommendation can extrapolate from unrelated fights. Use disagreements to select new drills. Compare outcomes with the same formation and release conditions before changing a controller. No drill labels enter training.

### Does the model's first order survive a change of controller?

Use local SC2 build 75689, the frozen model folder and the same weapon data used in training. The runner verifies both file hashes. Build the Rust tactical adapter into the external runtime directory. Set `out` to a fresh study folder outside the repository. Use the training environment with PyTorch and the SC2 protocol libraries.

```bash
export CARGO_TARGET_DIR="$runtime/cargo-shared"
cargo +nightly-2026-08-15 build --locked --offline --manifest-path crates/mothman/Cargo.toml --release --target x86_64-unknown-linux-musl --bin guards
guards="$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/guards"
home="$HOME/sc2-local-arena/sc2-host"
mkdir -p "$out/first"
for shift in -1.5 0 1.5; do
  for response in advance feint; do
    extra=()
    if [ "$response" = feint ]; then extra+=(--feint); fi
    python3 -B tools/eval-loop/first_attack.py "$home" "$out/targets" "$wire/data.pb" "$out/first/$shift-$response.json" --matchup TvZ --depth 1.5 --shift "$shift" --seed 6937 --guards "$guards" --adaptive --press "${extra[@]}"
  done
done
python3 -B tools/eval-loop/first_attack_results.py "$out/first/"*.json > "$out/first-summary.json"
```

Run each mode into a separate directory. All arms restart from identical observed positions and repeat in reverse order. The model sees a visible group without prior commands and ranks types conditional on issuing a direct attack. The choice to force a direct attack, individual target assignments and release rules are experimental interventions. The model never sees the response flag.

* Without Rust, compare attack-move, the largest estimated shooter count with distance breaking ties, and the model's preferred type. Add `--variants` for a withdrawal check and a split by nearest individual of that type. All survivors attack-move at loop 32.
* With `--guards`, compare Rust Hold from the start, handing split fire back after four loops, and three openings followed by Rust after 32 loops. Inspect the controller log. Its ticks are absolute, eight loops ahead of relative frame times.
* Add `--adaptive` to compare immediate Rust control and a four-loop handoff with two conditional handoffs. A group returns when its target disappears, dies or moves farther from all assigned shooters beyond estimated reach. The confirmed variant requires two consecutive observations of withdrawal. Both end by loop 32. This experiment withholds units from guard micro while assigned. A live implementation must preserve emergency responses.
* Use `--guards` with `--compare-types` in place of `--adaptive` to isolate target selection. Both arms split by nearest individual of the chosen type and require two observations before releasing a withdrawing target. One uses weapon support with a distance tie break, the other uses the frozen pro model.
* With `--retreat`, only visible survivors can receive a return order at loop 32. Check missing units. With `--feint`, the rear line receives a counterattack order at loop four while visible. The built-in AI can change course again. Add `--press` to repeat opposing attack orders on visible units every observation.

Compare losses, health including shields, first cooldown rise and shots by loop 32. A missing enemy is unscored until its death is confirmed. Baneling deaths include detonations. Use PvZ and ZvZ for transfer checks. The guard adapter measures local micro in isolation and lacks the live scheduler.

### Can Rust intercept Banelings without suppressing emergency orders?

Use the weapon data, model folder and Rust build from the preceding section. The experimental `--intercept-banelings` option selects between two Rust controllers at release. Both receive every observation. The frozen model supplies an independent prediction for review and never issues a command in this mode. The normal Rust policy is unchanged unless explicitly selected.

```bash
mkdir -p "$out/intercept"
for count in 1 2 3 4 6 8; do
  for response in advance feint; do
    extra=()
    if [ "$response" = feint ]; then extra+=(--feint); fi
    python3 -B tools/eval-loop/first_attack.py "$home" "$out/targets" "$wire/data.pb" "$out/intercept/$count-$response.json" --matchup TvZ --rear-count "$count" --seed 6942 --guards "$guards" --intercept-banelings --press "${extra[@]}"
  done
done
python3 -B tools/eval-loop/first_attack_results.py "$out/intercept/"*.json > "$out/intercept-summary.json"
```

The Rust controller considers the movement of visible contact explosives and the distance to weapon range. It favors a reachable threat or an existing assignment before breaking ties by proximity. Two consecutive samples without further approach end the extra priority outside range. Ordinary targeting resumes. Test a sustained withdrawal separately with `--retreat` without `--press`. Check for retreat costs, blocked routes, lopsided target assignments and losses after the first two volleys. If all defenders die, the harness stops sending inputs and keeps observing until loop 160.

While reloading against a target in range, the experimental shooter can step away by up to one stride at its catalog speed. The route must be walkable and avoid additional hazard exposure. This is routine movement. An imminent impact still takes priority.

For a four-way test, combine both flags. Compare `local` and `confirmed` to isolate the opening target type under the same handoff. Compare `native` and `intercept` to test the entire Rust change. Only `confirmed` uses the model to choose the opening type. It does not choose whether to attack, how to move or how to split fire.

```bash
mkdir -p "$out/four"
for count in 2 3 4; do
  for shift in -0.75 0.75; do
    for response in advance feint; do
      extra=()
      if [ "$response" = feint ]; then extra+=(--feint); fi
      python3 -B tools/eval-loop/first_attack.py "$home" "$out/targets" "$wire/data.pb" "$out/four/$count-$shift-$response.json" --matchup TvZ --rear-count "$count" --seed 7003 --depth 1.75 --shift "$shift" --guards "$guards" --compare-types --intercept-banelings --press "${extra[@]}" || exit 1
    done
  done
done
python3 -B tools/eval-loop/first_attack_results.py "$out/four/"*.json > "$out/four-summary.json"
```

After a nearby unit dies, the last enemy sighting can outlast vision of its tile. The scripted opponent checks map visibility before repeating pressure or returning from a retreat. The scorer keeps the original observations and requires confirmed death events.

For full scheduler checks add `--intercept-banelings` to the experimental matchplay guest only. Compare both guests from the same binary against the same opponent. Check the first accepted commands in each captured game. Report differences in release positions and visible enemy counts even when the arena seed, upgrades and starting forces agree. A drill with all passengers loaded and no accepted inputs gives no targeting evidence.

### Does movement still help under a command budget?

Build `dispatch` in a separate target directory for each source tree. Save a copy of the executable with the results. An adapter built in a shared directory across copied crates can reuse stale dependencies. Check the binary hashes before starting. The following commands use the model, weapon data and host paths from the first attack experiment.

```bash
mkdir -p "$out/scheduled"
CARGO_TARGET_DIR="$out/build" cargo +nightly-2026-08-15 build --offline --locked --release --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl --bin dispatch
cp "$out/build/x86_64-unknown-linux-musl/release/dispatch" "$out/dispatch"
python3 -B tools/eval-loop/first_attack.py "$home" "$out/targets" "$wire/data.pb" "$out/scheduled/three.json" --matchup TvZ --rear-count 3 --depth 1.5 --seed 6942 --press --dispatcher "$out/dispatch" --caps 540 260 900 --intercept-banelings
python3 -B tools/eval-loop/first_attack_results.py "$out/scheduled/"*.json
```

This mode runs the normal Hold directive and experimental interception under the Rust runtime from the first observation. The frozen neural prediction is for comparison only. The runtime receives the actual SC2 acknowledgements. Caps are APM, effective actions per minute and the five-second burst allowance expressed as a per-minute rate. Both controllers start with an empty budget history. They have no competing macro tasks. The script refuses scripted opening arms in this mode.

For mixed forces set `arena` to one captured Acropolis duel against Zerg, with the full starting forces unloaded and visible. Choose an attack point in the defender's rear. The example is for the central Medivac formation. Use `--offset DX DY` to move the enemy line. Add `--after PATH` to test another dispatcher with interception enabled.

```bash
python3 -B tools/eval-loop/scheduled_formation.py "$home" "$arena" "$out/dispatch" "$out/formation.json" --press 72 88 --caps 540 260 900
```

The restart copies requested unit types and positions. SC2 resolves collisions and assigns fresh health, facing, cooldowns and orders. Upgrades are absent. A scripted opponent repeats an attack toward the specified point while grounded defenders remain. Each trial uses a fresh runtime, and each set repeats in reverse. The runner checks the observed starting state including tags, positions, facing, cooldowns and orders. It rejects differing repeats. Keep the recorded full-bot results separate. A matching seed or list of positions alone does not verify equivalent shots. Inspect the first changed command and check actual passenger counts before attributing an outcome to transport use.


### Does naming a target cause pursuit?

Before using the matched attack counts, inspect `summary.attack_review` in the short fight scorer and the individual `at_command` records. A sample describes what the unit saw at the start of a forecast window. The actual command can arrive nearly four seconds later. Check the nearest enemy type and distance band again at that point. An attack-move can acquire a unit without a direct input. The current SC2 order and last accepted input are separate observations. A missing recent command can mean an older order is still active. The later observations are for review only. Exclude them from model inputs.

Use the local SC2 installation at build 75689. The fixture places two lines of four Roaches on Acropolis, lets both fire and sets one opponent's health. At loop 24 it compares leaving the original attack-move in place, attacking the target's position, explicitly targeting it with the closest shooter and targeting it with all four. The opponent either continues fighting or moves the target back for 32 loops before attacking again. The built-in AI can redirect the other units. The counterfire variant repeats the opposing attack every 16 loops from that point.

```bash
home="$HOME/sc2-local-arena/sc2-host"
for lane in 0 1 2 3; do
  for hp in 12 28 115; do
    for retreat in 0 1; do
      for counter in 0 1; do
        extra=()
        if [ "$retreat" = 1 ]; then extra+=(--retreat); fi
        if [ "$counter" = 1 ]; then extra+=(--counterfire); fi
        python3 -B tools/eval-loop/volley_choice.py "$home" \
          "$out/lane$lane-hp$hp-r$retreat-c$counter.json" \
          --lane "$lane" --hp "$hp" "${extra[@]}"
      done
    done
  done
done
python3 -B tools/eval-loop/volley_results.py "$out"/lane*.json > "$out/summary.json"
```

Each run restarts the engine game for every alternative, then repeats the four branches in reverse order. The runner checks observed starting states, action receipts and reproducibility of the sampled combat frames. The scorer checks responses share the same starts. Count a starting position once, regardless of repeats. A shot is inferred from a rise in weapon cooldown between observations four loops apart. Net health is the sum of enemy health lost minus friendly health lost including regeneration. An unconfirmed disappearance excludes that case from all four health totals and earns no kill credit. Compare deaths and timing separately. These scripted orders isolate one choice. Test the controller on fresh formations before promoting a change.

### Does limiting a volley improve the whole exchange?

For a longer scripted test, add `--commitment --horizon 240` to the preceding command. The target has eight loops to move before our decision. All friendly orders use the observed position at that point. Two extra branches focus the nearest two shooters or send all four and resume the original point attack 32 loops later. Times in the result are relative to the start of the observation window. Use separate outputs for each timing.

For a closed-loop test, build the Rust `guards` executable. The first controller uses Hold and the second enables `--ranged-volley` in the same binary. This uses the existing damage calculation to release surplus shooters only when the entire firing group is ranged. The trial preserves movement during reloads and the normal handling of melee and siege units. The adapter requires the binary to acknowledge the experimental setting. No ladder profile enables it.

```bash
home="$HOME/sc2-local-arena/sc2-host"
for unit in Roach Hydralisk Marine; do
  mkdir -p "$out/$unit"
  hp_values=(12 28)
  options=()
  if [ "$unit" = Roach ]; then hp_values+=(115); options+=(--commitment); fi
  for lane in 0 1 2 3; do
    for hp in "${hp_values[@]}"; do
      for retreat in 0 1; do
        extra=()
        if [ "$retreat" = 1 ]; then extra+=(--retreat); fi
        python3 -B tools/eval-loop/volley_controller.py "$home" "$guards" "$guards" \
          "$out/$unit/lane$lane-hp$hp-r$retreat.json" --unit "$unit" --lane "$lane" --hp "$hp" \
          --counterfire --horizon 240 --ranged-volley "${options[@]}" "${extra[@]}"
      done
    done
  done
  python3 -B tools/eval-loop/volley_results.py "$out/$unit"/lane*.json > "$out/$unit/summary.json"
done
```

The fixture waits for visible first impacts before setting health. The controller receives current observations every four loops, with no opponent script or future movement. Each run includes both orders of execution. Verify the first changed order before adding cases. The scorer checks for earlier differences in observed combat, verifies recorded health totals and rejects mixed controller hashes. Look at group commands as well as kills, losses and net health. The guard adapter has no shared action budget. Follow a promising result with simultaneous fights under the full scheduler. A single unit formation cannot establish ladder strength.

### Does the result hold when other fights compete for orders?

Set `opening` to the frozen Rust opening study binary, `formations` to a directory of mined contact fixtures grouped by matchup, `weights` to a frozen motion model and `out` to a fresh directory. Reuse the same command limits for both tests. The three-front test recreates a formation at three separate sites in one game.

```bash
arena="$HOME/sc2-local-arena"
for fronts in 1 3; do
  studies=()
  for matchup in TvZ PvZ ZvZ; do
    study="$out/$matchup-$fronts"
    python3 -B tools/eval-loop/study_formations.py "$opening" "$formations/$matchup" "$study" \
      --matchup "$matchup" --seed 789 --caps 540 260 900 --fronts "$fronts" \
      --observe-until 400 --alternative ranged-volley --jobs 3 --timeout 300
    studies+=("$study/summary.json")
  done
  extra=()
  if [ "$fronts" = 3 ]; then extra+=(--single-front "$out/score-1.json"); fi
  python3 -B tools/eval-loop/formation_advisor.py "$weights" "$arena/eval-loop/inputs/pro-packs" \
    "$out/score-$fronts.json" "${studies[@]}" "${extra[@]}"
done
```

Review every study error before interpreting the scores. The advisor excludes training games. It reports next orders and destination zones by matchup and unit for the pro, the same pro snapshot without history, and each controller. A forecast that matches the bot measures agreement. Compare with the source pro commands and measured outcomes before suggesting an action. A predicted direct attack does not specify how many shooters to assign.

Read `front_comparison` for identical fixtures under the same map, seed, limits and binaries. The result lists missing fixtures and changes in the sign of the trade. Each total covers the entire trial, so divide by the number of sites before comparing magnitudes. Positive trade means the experimental policy gained estimated army value relative to control. First-order timing counts each guard once. A missing first order means only the control issued one. Omission counts can include repeated proposals for the same unit. An order can arrive later because the policy chose to wait even with spare budget.

### Does a different binary change how a formation fights?

Use the same policy name, fixtures and settings with each frozen opening binary. Supply the older set of runs to `--previous`. Both sets must include a normal defense control. This compares the alternatives directly, requires identical controls, and checks observed states and previous commands across all sites through the first change. Inspect `unpaired` for excluded trials. Actor details include the observed active order and weapon cooldown. An active target may come from automatic acquisition.

```bash
python3 -B tools/eval-loop/formation_exchange.py "$new/TvZ-3/summary.json" \
  "$out/changes.json" --previous "$old/TvZ-3/summary.json"
```

### Did the loss start in the current fight or an earlier one?

Run a full opening once per policy. Then switch the experimental policy on just before the later fight, leaving earlier play intact. The local matchplay flag affects only the main army. It does not enable the policy on the ladder. This example reproduces the Terran approach to the Protoss natural. Use an empty output folder under the arena.

```bash
for arm in control 4 9984 10432 10880; do
  start=4
  extra=()
  limit=16128
  if [ "$arm" != control ]; then start=$arm; extra+=(--ranged-volley); fi
  if [ "$start" -gt 4 ]; then limit=11328; fi
  python3 -B tools/eval-loop/native_match.py "$matchplay" \
    --race Terran --opponent Protoss --difficulty 3 --map AcropolisAIE.SC2Map \
    --seed 5233444 --caps 540 260 900 --loop-limit "$limit" --timeout 330 \
    --gas --expand --support-tech --wait-for-support --study-from "$start" "${extra[@]}" \
    --replay "$out/$arm.SC2Replay" > "$out/$arm.json"
done
python3 -B tools/eval-loop/volley_transfer.py "$out/control.json" \
  "$out"/{4,9984,10432,10880}.json --start 9984 --end 11328 > "$out/transfer.json"
```

The comparison checks a common command and observation history up to the first intervention. It reports differences in neutral tags separately. Commands at the end tick cannot affect the measured interval. Trade is the value of enemy casualties minus friendly casualties across the map during the same window. Check unpriced units. A change to other commands on the first frame can indicate competition for a limited action budget. Inspect the full command lists before attributing a difference to aiming. Compare later positions even when early kills are identical.

### Can the model recognize danger at a working expansion?

Use the frozen motion weights above. Build immutable copies of the Rust matchplay and raider binaries and point `control`, `candidate` and `raider` at those copies. Use a fresh output directory. Each case starts with seven SCVs ordered to gather at a natural and a separate forward force. The guest advances on the mining line. The attack angles, sizes and reinforcement timing are synthetic.

```bash
arena="$HOME/sc2-local-arena"
runtime="$arena/eval-loop/runtime"
python3 -B tools/eval-loop/expansion_raid.py "$arena" "$control" "$candidate" "$raider" "$out" blast
# Check the first different order before adding cases.
for case in blast-side blast-inside blast-split blast-mixed; do
  python3 -B tools/eval-loop/expansion_raid.py "$arena" "$control" "$candidate" "$raider" "$out" "$case"
done
python3 -B tools/eval-loop/worker_risk.py train "$runtime" "$out/risk.json"
for arm in control candidate; do
  python3 -B tools/eval-loop/expansion_advisor.py "$motion" "$out/$arm-motion.json" "$out/$arm"/*.json
  python3 -B tools/eval-loop/worker_risk.py score "$out/risk.json" "$out/$arm-motion.json" "$out/$arm-risk.json"
done
```

The motion report starts when a visible raider comes within 12 of the expansion. It separates the original miners, forward squad and reinforcing Marines. Each window uses the next accepted combat or movement order within 90 loops. Gather and return commands have no class in the motion network. Count new gather orders separately. Score arrivals 240 loops later only for the same visible tag and form. Report the number of eligible arrivals and compare against always predicting the current zone. A dead worker cannot contribute a correct arrival.

The risk model fits regularized logistic regression on pro worker observations within 12 of an owned base and a mobile opponent. It predicts an enemy-credited kill in the following 240 loops from the matchup, worker, nearest enemy type and distance band, and local friendly and enemy counts. Compare Brier error and average precision against a distance-only fit. The model uses all qualifying tracker samples, including workers without a recorded order or later position. Exclude incomplete follow-up and units already gone on the sample loop. Tracker positions can omit nearby units and include enemies outside vision.

The drill risk score uses the first contact frame only. Include original miners with a visible mobile opponent within 12. Compare identical starting features across arms, then check all worker and army casualties, survival and staffing of the original expansion and total minerals collected. A predicted probability describes risk under observed play. It cannot estimate the benefit of a particular escape route. Keep these weights offline.

#### Does the mineral line recover after splitting?

In games 5223935, 5229484 and 5230254, player observations showed SCVs attacking Zerglings with Banelings nearby. The replay command streams include explicit SCV target orders. Compare `blast-screen`, `blast-pincer` and `blast-escort` to vary the Baneling approach and ground support behind the same leading Zerglings. Use `blast-pair`, `blast-pack` and `blast-far` to vary group size and warning time. Keep the five original attacks as controls.

The Rust line defense projects contact with the closest ground unit. A miner beside that unit can move clear, using separation from friendly positions and pending destinations to choose a path. The first unit keeps its existing behavior for that impact. It may still be exposed to a different blast. Trace the first accepted Move, the next order on each miner, losses among arriving defenders and the cost in charged events. A whole group running toward the main can draw the attack into reinforcements.

To measure recovery, sample the replay every four loops and count workers unloading mineral cargo at the original expansion. Set `vision` to a new directory. Keep the JSON reports outside the input folders.

```bash
python3 -B tools/eval-loop/expansion_mining.py stage --raid "$vision" "$out"/{control,candidate}/blast*.json
xargs -r -n 2 -P 3 podman run --rm --network none --pull=never \
  -v "$vision/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$vision/out:/out:rw" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py /input /maps /out < "$vision/jobs.txt"
python3 -B tools/eval-loop/expansion_mining.py report --raid "$vision" "$out"/{control,candidate}/blast*.json > "$out/returns.jsonl"
```

The report checks the map, replay hash, side, original hall tag and observation times. Count an unload when a loaded miner returning to that hall loses its cargo nearby on the next observation. This can miss fast transitions. Total minerals collected includes other bases. Repeat both binaries since the lobby seed and unit paths can vary.

### Do worker forecasts transfer to other maps?

Rebuild the drill reports from the recorded games to include map hashes, visible unit counts and mineral orders. Use the general motion weights for the reports. The worker network has a separate order vocabulary. After the parallel mining report below, run these checks on both arms together. You can append expansion motion reports to the input list. Use each replay once.

```bash
reports=("$out/base-models.json" "$out/clean-models.json")
export OMP_NUM_THREADS=2
python3 -B tools/eval-loop/worker_orders.py train "$runtime" "$out/workers.json"
python3 -B tools/eval-loop/worker_orders.py score "$out/workers.json" "$out/orders.json" "${reports[@]}"
python3 -B tools/eval-loop/worker_risk.py train "$runtime" "$out/context.json" --context
python3 -B tools/eval-loop/worker_transfer.py "$out/context.json" "$out/transfer.json" "${reports[@]}"
```

The worker network predicts the next observed move, attack on a point, direct enemy target, hold or mineral order and the base or lane occupied 240 loops later. A mineral order means an explicit command targeting a verified mineral field. It can be a mineral walk. Automatic gathering and cargo returns have no label. Keep unobserved commands and missing arrivals out of the respective denominators. Count workers in group commands individually. Pro selections can include units unable to execute an order. Check direct targets and crossings separately. Compare with always moving and staying in the current zone. Agreement with a bot command alone cannot tell us whether it helped.

The optional risk model adds exact separation, counts of workers and other mobile units on each side within 4 and 12, and counts by enemy type within 12. It log transforms these inputs and uses an L2 penalty of 10 selected by five training folds grouped by replay. It preserves the original risk and distance models. Older observations still work with the original weights.

For each held-out map hash, fit a single offset to each frozen model's log odds using only the other maps. Match the worker death rate there with half a positive and half a negative observation added. Include that constant forecast as a baseline. Compare Brier error within each map and across all eligible workers. At least two maps need labeled contacts. The adjusted estimates apply to the scripted drill mix. Similar layouts, command budgets and attacks can recur across folds. Never infer ladder risk or a benefit from a particular command from this check alone.

### Which worker order changes the outcome from the same start?

Use a fresh output directory outside the checkout and a local SC2 installation at build 75689. Run the commands in Bash. Point `risk` at the pro weights trained with `worker_risk.py train --context`. The first command below tests the default case. Review the selected tags, orders and the first sampled queues before running the matrix.

```bash
home="$arena/sc2-host"
script=tools/eval-loop/worker_choice.py
python3 -B "$script" "$home" "$out/pilot.json"

for item in "AcropolisAIE 6791" "PersephoneAIE_v4 8371" "IncorporealAIE_v4 1771"; do
  read -r map seed <<< "$item"
  mkdir "$out/$map"
  for race in Terran Zerg Protoss; do
    for side in -1 1; do
      for count in 0 2; do
        prefix="$out/$map/$race-$side-b$count"
        options=(--map "$map.SC2Map" --seed "$seed" --race "$race" --side "$side" --banes "$count")
        python3 -B "$script" "$home" "$prefix-through.json" "${options[@]}"
        python3 -B "$script" "$home" "$prefix-chase.json" "${options[@]}" --pursue
      done
    done
  done
done
python3 -B tools/eval-loop/worker_outcomes.py train "$risk" "$out/choice.json" \
  --train "$out"/{AcropolisAIE,PersephoneAIE_v4}/*.json \
  --test "$out"/IncorporealAIE_v4/*.json
```

The fixture starts 12 workers mining at a standard base. Four Zerglings approach from one flank, with zero or two Banelings behind them. At loop 144 the six workers nearest the front Zergling either target it, attack its position, keep mining, move toward a distant patch or gather there. After 48 more loops the surviving group receives its original mineral assignments. The scripted wave gets one attack order across the mineral line. With `--pursue`, it also attacks the nearest worker's current position every 16 loops while visible. Vanishing from vision does not establish that an enemy died.

Each order runs twice in opposite sequence. The engine restarts between trials. The runner checks the clock, command receipts, setup and sampled observations every four loops. It requires matching visible positions, orders, health, cooldowns, mineral bank and resource patches. Hidden state is unobserved. The scorer also checks the first worker order queues and rejects missing or mismatched attack pairs. Count each verified pair of attacker behaviors as one starting position.

The ridge model predicts how worker losses 240 loops later differ from the average over the five orders at that start. It gives each enemy response equal weight. Both fits use distances, enemy counts and worker type. The second also takes the mean and maximum initial pro risk for the selected workers. Each uses an L2 penalty equal to the number of training positions. Compare the loss totals against the best fixed action chosen on the training maps. Check mineral income, hall health and the number still working independently. Weights in this report only rank the scripted alternatives.

To isolate the next decision, repeat the desired cases with `--defend` into a separate folder. At the recovery tick, surviving workers focus one visible local attacker at a time and return to mining after the threat leaves. Supply the exact same cases in both groups.

```bash
python3 -B tools/eval-loop/worker_outcomes.py recovery "$out/recovery.json" \
  --gather "$out"/AcropolisAIE/*-b0-*.json --defend "$out"/counter/*.json
```

The comparison checks observations through the recovery decision for every opening response. Validate any proposed change in the full controller with the simultaneous attacks below. Use `--cases north-Terran-melee-usual main-Terran-mixed-usual` to exercise four Zerglings per site alone or with two Banelings. Swap the layouts, races and budgets to separate their effects.

### Can workers keep mining during simultaneous attacks?

Use a fresh output directory outside the repository and frozen binaries for both arms. Build the scripted raider with support for separate attack destinations. Start with one pair by appending `--cases north-Terran-blast-usual` to each Python invocation. Inspect the first changed order before running the full matrix in a new directory.

```bash
inputs=("$arena" "$control" "$candidate" "$raider" "$out")
script=tools/eval-loop/parallel_mining.py
python3 -B "$script" run "${inputs[@]}" --jobs 4
python3 -B "$script" stage "${inputs[@]}"
vision="$out/observations"
xargs -r -n 2 -P 4 podman run --rm --network none --pull=never \
  -v "$vision/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$vision/out:/out:rw" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py /input /maps /out < "$vision/jobs.txt"
python3 -B "$script" report "${inputs[@]}" --motion "$motion" --risk "$risk" > "$out/results.jsonl"
```

Each case sends five Banelings to each of two mining bases. The screen variant adds four Zerglings on each front. Compare two expansions on Persephone with a main and an expansion on Magannatha. The 36 pairs cover all three races and three command budgets. Check the usual budget separately. Budget omissions count attempts, including retries. Compare enemy-credited worker losses, halls, observed unloads at each site and total minerals. A worker missing at the last observation may have become a structure.

Use frozen weights from the motion and risk training steps above. Omit both model flags for gameplay measurements alone. The model reports in `base-models.json` and `clean-models.json` use the same first sighting loop for both arms. Check the observed inputs because paths can vary. Compare the 240-loop risk forecast with the distance-only model and the arrival forecast with staying in the same numbered base or lane. Compare order accuracy with the most common recorded order on the same eligible windows. The predictions are offline. Matching a bot order does not establish that the order was good.

Read `follow_up` for cumulative enemy kills among the same miners at 90, 240 and 540 loops from first sighting, including workers who moved away. This group includes workers with no nearby enemy at first sighting. The risk model scores only those with a local contact. Late kills use the killer tag's original unit type when the replay identifies it. Compare both attack variants before crediting an escape.

#### Were the losses already different before the command changed?

In the candidate row, read `comparison.decision_tick` from the live control running in shadow on the candidate observations. Check the actual order in the saved command trace. The two games can develop differently even with the same seed and spawn. The report compares their recorded unit samples at every step and flags the first difference. The comparison covers the recorded fields only. A difference can be as small as a unit position or tag.

`already_lost` counts enemy-credited worker deaths through the decision tick. Those observations precede the command. Compare `lost_after` across both runs and check the workers exposed at that point. These counts help diagnose timing. They cannot isolate the effect of the change if the situations already differ. A null decision tick leaves the split absent. Keep those pairs in the overall results and use them to measure run variation.

#### Do reinforcements arrive in time?

Use `--cases north-Terran-screen-usual north-Terran-relief-usual` on all three Python steps above. Both expansions are under attack and the main is available as a refuge. Repeat with Protoss and Zerg, then replace `usual` with `tight` for half the command budgets. The `main` layout attacks both available bases. This tests whether an escape order could pull workers into a second raid. Keep these cases even if neither bot changes its orders.

The optional `relief` case preserves the Baneling and Zergling attack. At loop 440 the scripted opponent creates friendly ranged defenders to the side of each town hall. Each line gets three Marines, two Stalkers or two Roaches according to race. The report verifies new tags at each site and shows their first accepted command and survivors. The forces are illustrative. Compare builds within each race. Check losses at the receiving base as well as the attacked sites, since a pursuit can cross the map.

Use `--limit 1408` on each step for a longer follow-up. The report retains the 540-loop checkpoint as well as the new endpoint 1,076 loops after sighting. On the three-base layout, `receiving_base` lists first visits by original miners and visible raiders, observed unloads, and worker kill times within 12 map units of the main. A visit does not establish pursuit. Check movements in the replay. Compare `final_workers` with map-wide kills and mineral income since new production and Drone construction can change staffing.

In the model reports, `late_orders` under each attack variant in `follow_up` groups deaths after 240 loops by killer and the victim's order in the last four-loop sample before death. Missing samples stay unknown. Gathering during an attack can be a deliberate mineral walk. Trace the destination and subsequent movement before attributing a failure to the mining controller.

### Do pro forecasts transfer from short fights to full openings?

Use the same frozen movement weights on both. The short fight scorer above saves results by matchup and unit type. The opening scorer below combines construction forecasts with unit orders and arrivals in a single report. Keep the study JSON and replay together, with the same stem. For a paired Zerg test, use a single frozen matchplay binary and a fresh output directory.

```bash
for arm in control research; do
  extra=()
  if [ "$arm" = research ]; then extra+=(--research-glial); fi
  python3 -B tools/eval-loop/native_match.py "$binary" \
    --race Zerg --opponent Terran --difficulty 3 --map AcropolisAIE.SC2Map \
    --seed 5232089 --caps 540 260 900 --loop-limit 16128 --timeout 330 \
    --gas --expand --study-from 4 "${extra[@]}" \
    --replay "$out/$arm.SC2Replay" > "$out/$arm.json"
done
python3 -B tools/eval-loop/pro_advisor_drills.py "$runtime/pro-advisor" \
  "$out/forecasts.json" "$out/control.json" "$out/research.json" --motion "$motion"
```

Point `motion` at the trained motion.json. Repeat with another set of weights on exactly the same files. Compare construction Brier scores to matchup and clock frequencies over the same half-minute windows. Lower is better. A missing comparison contributes no windows. Construction labels cover building starts. They do not grade the decision to morph or research.

For movement, compare exact arrival accuracy with staying in the current zone. Check correct crossings and false crossings, then break down orders by unit. A prediction of Move when the controller targeted an enemy is a review candidate. Inspect the sample's previous order, destination, observed movement and subsequent exchange. The contact model also reports pro attack counts from at least five games matching the matchup, actor, previous order, nearest enemy type and distance band. Count each group command once per affected unit. These observations are correlated. Tracker samples can miss enemies or include enemies the controller could not see. Use player vision before changing tactics.

The local Glial experiment buys a Lair when the surviving Roaches cover the combined mineral and gas investment, then researches speed at the Warren. Both steps require funds on hand and yield to immediate threats and core production. Verify the first changed order, common preceding digests and the accepted Lair and Glial orders. Check `stats.glial_complete` against the replay and compare time remaining, army, worker count and losses at shared ticks. The ladder parser excludes this experiment.

### Does an upgrade pay for the production it delays?

Compare the same local Rust binary with and without Stim research. Point `binary` at a built matchplay executable and `out` at a fresh check directory under the arena. The ladder does not opt into this research experiment.

For a live opponent, set `rival` to a frozen Rust matchplay executable.
Both arms use the same Terran opening. Only the host can enable research.
Check both replay spawns before scoring the pair. Keep mismatches separate.

```bash
for arm in control stim; do
  extra=()
  if [ "$arm" = stim ]; then extra+=(--host-research-stim); fi
  python3 -B tools/eval-loop/native_duel.py "$binary" \
    --guest-binary "$rival" --host-race Terran --guest-race Zerg \
    --map AcropolisAIE.SC2Map --seed 536111 --gas --expand \
    --guest-standard-opening --host-support "${extra[@]}" \
    --loop-limit 16128 --timeout 330 --replay "$out/duel-$arm.SC2Replay" \
    > "$out/duel-$arm.json"
done
```

For the built-in Protoss opponent, use the single-player runner.

```bash
for arm in control research; do
  extra=()
  if [ "$arm" = research ]; then extra+=(--research-stim); fi
  python3 -B tools/eval-loop/native_match.py "$binary" \
    --race Terran --opponent Protoss --difficulty 3 --map AcropolisAIE.SC2Map \
    --seed 5233444 --caps 540 260 900 --loop-limit 16128 --timeout 330 \
    --gas --expand --support-tech --wait-for-support "${extra[@]}" \
    --study-from 4 --replay "$out/$arm.SC2Replay" > "$out/$arm.json"
done
```

Check the first changed command and the preceding frame digests. Look for Barracks Tech Lab construction, then `stats.stim_order` and `stats.stim_complete`. The order records an accepted purchase. Completion requires the observed upgrade. Count successful ability 3675 commands separately. A single cast can cover many units. Compare the next Tank, supply, worker kills and army losses at the same tick, then check each final result. A game reaching the time limit has no verified winner. A drill with the upgrade granted only tests activation.

### Did the controller act on the suggestion?

Use `guard_focus.py` with two Rust guard binaries to check which direct assignments change on identical inputs. For a move queued immediately behind the active order, check whether the same destination remains queued, becomes active, or is absent at the next observation. A move could also have completed or changed intentionally. A cooldown increase over three updates is evidence of firing in the recorded run. Overlapping windows can observe the same shot. The evidence cannot identify the victim or say what would happen under a different order. Compare losses in paired live drills from both starting sides before adopting a suggestion.

Check `proposals.changed_frames` on captures from both controllers. Zero means the complete ordered guard proposals were identical on the supplied observations. Record the trade and mark the comparison uninformative about this controller change. Spawn positions, tag ordering and game timing can vary even across nominally paired starts.

Compare `move_events` for the same-target assignments that differ between controllers. A second move in the SC2 observation can be a return to the unit's current position after acquiring a target. Check the distance and the accepted command log first. The source field matches the destination at the log's two-decimal precision, back to the latest replacement. A primary move and an explicitly appended move carry different evidence. An unmatched destination has unknown intent. Check the observed dispatch and displacement after three updates before claiming a cancelled retreat.

For `reload_events`, pass the same before and after binaries over both arms' recordings. Read the first new move per actor during a reload. Compare its accepted flag, displacement and health change at the first observation when the initial cooldown should have expired. Subtract `ready_after` from `reset_after` to estimate extra loops until the next cooldown increase. A missing reset is distinct from a missing observation. Changes in cooldown, unit speed, enemy contact and sampling can affect timing. Count the opportunities in each arm separately and check survival in the whole fight.

### Did the unit actually have a choice of ground targets?

For Banelings and Zerglings, run the following on the separate captures for each arm.

```sh
python3 -B tools/eval-loop/duel_targets.py --threat 9 --alternative 105 --radius 2.2 "$runs"/*/*/*/arena.json > "$out/targets.jsonl"
```

Count direct assignments only where both types and the chosen ground unit were visible and within the actor's nominal reach. Check `by_target`, the prior order, cooldown, and health of the weakest threat. A point attack makes no explicit choice. The range estimate uses the raw weapon catalog, unit radii and minimum range for deployed Tanks. Terrain, buffs and upgrades can change the actual firing opportunity.

For each interval with a reported enemy death, inspect the nearby allies on the preceding observation. Overlapping areas count each ally once. Missing actors remain unknown unless SC2 confirmed death. The loss is a net health and shield decrease in the same interval. Other enemies and healing can contribute. Separate intervals with different death coverage, compare final survivors, and check for a change in proposed orders before interpreting the trade.

### Did a target die before the next shot?

Add `--trace-orders` to the previous command. The extra `orders` array follows every accepted direct assignment to a starting actor with a captured observation. It includes other target types and out-of-range orders. Compare its length with `direct` for coverage. Group commands contribute one assignment per actor, target and loop. `first` marks the actor's first recorded direct assignment. Inspect `prior`, `prior_in_ground_range`, `in_ground_range`, `cooldown` and `other_ground_targets` before the command. Ground range uses catalog weapons and collision radii. Upgrades, terrain, weapon modes and legal target restrictions can change actual reach.

Compare `death_after_loops` with `after_loops`, the first observed cooldown increase within three updates. A tie leaves the event order unknown. A cooldown increase cannot identify the victim. A missing death means no confirmed death through `death_watch_loops`. Under fog, a previously visible target may simply disappear. Use paired gameplay trials to test the cost of changing the order.

### Do small formation results transfer to crowded engagements?

```sh
python3 -B tools/eval-loop/mine_formations.py "$out/large" --review "$runtime/play" --key pro --matchup TvZ --through-loop 22000 --max-side 18
```

The default remains five units per side. Use up to 64 per side for native formation studies. Larger encounters carry the tracker source, anchor tag and sampling radius in `contact`. The miner skips a group exceeding the requested size and keeps all supported units in an accepted group. Use a fresh output directory for each selection. Group by source game before splitting training and validation. The tracker has rounded positions and incomplete rosters. Drills use new units on local terrain. Reject unmatched openings and report any incomplete spawns separately, including opponents outside starting vision.

### Should a subgroup move away while teammates fire?

Start with a JSON array of paths to distinct pro replays. Check player names, map and the opening to catch duplicate copies under different hashes. The report matches the first withdrawal of a mobile ground attacker with a nearby peer of the same type still alive at the order. Both start within 12 tiles of a sampled threat. They must be within four tiles of each other and differ by at most one tile in distance to the nearest threat of that type. A move destination must gain over one tile against the fixed snapshot. The comparison excludes peers already moving away or given a move on that loop. Peers can receive later orders. Each unit can appear once per sample. Review later movement, unequal starting exposure and the number of independent games before drawing conclusions.

```sh
python3 -B tools/eval-loop/withdrawal_pairs.py "$out/pro.json" --manifest "$out/games.json" --threat Baneling
python3 -B tools/eval-loop/mine_formations.py "$out/candidates" --review "$review" --matchup TvZ --through-loop 50000 --max-side 30 --enemy-unit Baneling
```

Choose one contact per source replay before reading drill scores. Copy the chosen formation JSON files into a fresh directory at `$fixtures`. Keep the original full formations. Repeat separately for PvZ and ZvZ. A tracker sample can omit nearby units or include hidden ones. Confirmed deaths within 240 loops measure association only. Unknown player orders stay unknown.

```sh
for fronts in 1 3
do
  python3 -B tools/eval-loop/study_formations.py "$opening" "$fixtures" "$out/withdraw-$fronts" --arena-dir "$arena" --matchup TvZ --seed 789 --caps 540 260 900 --fronts "$fronts" --observe-until 400 --alternative covered-withdrawal
  python3 -B tools/eval-loop/withdrawal_pairs.py "$out/paired-$fronts.json" --studies "$out/withdraw-$fronts/summary.json"
done
```

The local Rust alternative assigns shared blast targets first. Remaining exposed shooters can move together if at least two have a walkable route to one point that clears their footprints and avoids crossing deeper into another hazard. Projection assumes a direct approach to a stationary defender. The destination check does not guarantee arrival before impact. Keep the ladder policy unchanged when regressions or burst omissions remain unexplained.

Compare paired trade, defender deaths and omitted unit orders per trial. Inspect the excluded rows. Windows count per front, so three simultaneous copies contribute three observations but only one paired trade. The replay window starts just after the sampled loop. The drill window includes commands issued on the first observation. Later orders can change survival in both groups.

### What happened to the units whose orders changed first?

Run the same fixtures with ordinary defense as the control. Compare the original covered withdrawal, a change to firing assignments alone and the two changes together. These modes are local experiments. The new assignment rule applies only to shots against threats with a projected shared impact. After preserving existing attacks, it prefers weapons ready to fire and then defenders inside the projected blast. The withdrawal mode offers a shared escape to remaining shooters.

```sh
for policy in covered-withdrawal exposed-volley exposed-withdrawal
do
  python3 -B tools/eval-loop/study_formations.py "$opening" "$fixtures" "$out/$policy" --arena-dir "$arena" --matchup TvZ --seed 789 --caps 540 260 900 --fronts 3 --observe-until 400 --alternative "$policy"
  python3 -B tools/eval-loop/formation_exchange.py "$out/$policy/summary.json" "$out/$policy-exchange.json" --loops 24
done
```

The exchange starts at the earliest changed command anywhere. It follows only the units whose own order, destination or queue changed at that loop. Grouping changes are reported separately. Compare cooldown rises, confirmed deaths and health plus shields across the same units on both arms. A cooldown rise suggests a shot. It cannot identify the target or confirm damage. Health includes healing. A gap in observations or a short follow-up excludes that site's early measures.

Whole-drill trade and omitted unit orders include all paired trials. Check `sources` for results that reverse sign across windows or rotations of the same replay. Keep the source key identical when varying geometry. Compare matching fixture hashes and settings, and retain failed starts in the report.

### Can the model choose when to attack-move?

Use mined pro formations with a tracker anchor in the contact field, a frozen motion model and the original replay files named by SHA-256. Use a separate output folder for each number of fronts. This runs a local Rust alternative that lets idle defenders acquire targets on the way to a reachable ground enemy. It preserves ongoing orders in that branch. Siege groups, shared blast threats, air targets and observed hazards keep their ordinary handling.

```sh
for fronts in 1 3
do
  python3 -B tools/eval-loop/study_formations.py "$opening" "$fixtures" "$out/point-$fronts" --arena-dir "$arena" --matchup TvZ --seed 789 --caps 540 260 900 --fronts "$fronts" --observe-until 400 --alternative idle-attack-move
  python3 -B tools/eval-loop/formation_advisor.py "$out/contact/motion.json" "$arena/eval-loop/inputs/pro-packs" "$out/score-$fronts.json" "$out/point-$fronts/summary.json"
done
```

Review unpaired trials before interpreting scores. The evaluator excludes exact training replay hashes and checks the original formation against tracker tags and offsets. Check alternate copies of the same game separately. It scores the first movement or combat order in 90 loops and zone arrival at 240 loops where observed. The pro context uses prior positions and orders. The drill starts with unknown history and projects observed offsets onto the source map for base and lane context. No later commands enter the predictor.

Read `pro_windows` for group selections, command destinations relative to nearby enemy types at the snapshot, and confirmed deaths. Distances to a fixed opponent position do not show the path a unit took. Orders count per unit in prediction scores. Missing commands receive no accuracy credit or penalty.

Each trial contributes one trade across its fronts. The offline majority rule chooses the measured attack-move arm only when more than half of the initial control defenders receive that prediction. The remaining trials retain the control result and contribute zero change. Compare the totals against always using the alternative. Keep the one-front and parallel results separate. A positive resource change means more resources traded in our favor including a friendly fire penalty. These trials do not change ladder policy.

### Does the same withdrawal choice work in simultaneous fights?

Run the covered withdrawal study above with one and three fronts. Score both with the same frozen weights. For multiple matchups, pass all the corresponding summary files for each front count together.

```sh
python3 -B tools/eval-loop/formation_advisor.py "$out/contact/motion.json" "$arena/eval-loop/inputs/pro-packs" "$out/choice-1.json" "$out/withdraw-1/summary.json"
python3 -B tools/eval-loop/formation_advisor.py "$out/contact/motion.json" "$arena/eval-loop/inputs/pro-packs" "$out/choice-3.json" "$out/withdraw-3/summary.json" --single-front "$out/choice-1.json"
```

The model predicts the next order. A move can go in any direction. To test how useful that signal is, the evaluator chooses the measured withdrawal arm only when a strict majority of starting defenders across all sites have a move forecast. The other trials keep ordinary defense. The model never sees the trade or omitted orders. The Rust controller decides which exposed units can withdraw together.

In `covered_withdrawal`, compare the selected trade with always enabling withdrawal and the expected trade from choosing the same number of trials uniformly within each matchup and front count. All three totals are changes from ordinary defense. Omitted unit orders include retries. Read `front_comparison` for the intersection of identical formations under the same settings. A reversal requires opposite nonzero signs. Check the histories before attributing reversals to command limits. Spawn geometry can also change across sites.

Compare `pro` and `pro_no_history` in the summary to measure how much the missing history at drill start matters. Both use the exact same pro positions and labels. The second hides prior orders, travel and destination. Neither contributes votes to the drill choice.

### Do exposed units receive orders away from the threat?

Start with a JSON array of distinct pro replay paths in `$out/games.json`. Include the games behind the trials. Deduplicate alternate recordings before sampling. Reserve every evaluation fixture across patches and front counts in a single training split. Use a separate output directory per experiment.

```sh
python3 -B tools/eval-loop/withdrawal_advisor.py extract "$out/games.json" "$out/samples.json" --jobs 4
python3 -B tools/eval-loop/withdrawal_advisor.py train "$out/samples.json" "$out/model.json" "$fixtures"/pro*.json
for fronts in 1 3
do
  python3 -B tools/eval-loop/withdrawal_advisor.py score "$out/samples.json" "$out/model.json" "$out/direction-$fronts.json" "$out/withdraw-$fronts/summary.json"
done
```

Each unit with a recorded command contributes its first recognized order in the 90 loops after the tracker sample. A positive label means a move destination over one tile farther from the nearest Baneling, holding threat positions fixed. Sparse positions and selection reconstruction limit this estimate. Units without orders receive no label. Logistic regression uses unit type, distance, threat count and nearby allies. Each replay contributes equal training weight. NumPy is required for fitting.

The order report scores all eligible samples in paired source replays. Compare the mean squared probability error (`brier`, lower is better) with the constant training rate. For the separate drill test the evaluator sees only the initial control observation. It selects the recorded covered withdrawal tactic for the entire trial if any site has two defenders within four tiles of one another and six tiles of the same Baneling, both with predicted probability above half. The `geometry_only` comparison ignores probabilities. The Rust controller chooses the actual movers. The selector cannot mix the two recorded outcomes within one fight.

Check `selected_trade_without_one_game` for reliance on one source. This range drops all windows of each game in turn, keeping skipped trials at zero. A range crossing zero means the sign depends on which games are included. Keep local policy experiments separate from offline selection, particularly when testing a model that reevaluates each unit during play.

### Does matching shooters to armor help across simultaneous fights?

Use a frozen Rust `opening` binary. Select a small set from the previous export in `$fixtures` before running. Keep the same distinct game sources, horizon, seed and action caps across front counts.

```sh
for fronts in 1 3
do
  python3 -B tools/eval-loop/study_formations.py "$opening" "$fixtures" "$out/bonus-$fronts" --arena-dir "$arena" --matchup TvZ --seed 789 --caps 540 260 900 --fronts "$fronts" --observe-until 400 --alternative bonus-fire
done
```

The local `bonus-fire` alternative gives a ground shooter a preference only when a reachable armed ground unit takes more damage after base armor than the weapon normally deals before armor. It requires one unambiguous ground weapon. It leaves shared blast threats first and skips this preference in siege groups. The trial uses catalog damage and omits upgrade differences. A deployed Liberator relies on its Defender Zone for automatic fire. Spawning a deployed aircraft without a zone cannot reproduce its original damage.

Read `summary.json` for verified pairs, changed orders and omissions. Compare per-site losses in the raw batch if an extra command changes another fight. Each multi-front trial repeats the same engagement in multiple locations. Count it once. Check the same pro formation at one and three fronts separately and use different source games to test transfer.

### Can a rush still defend its workers?

Build each candidate in a new directory. Cargo can reuse another variant's library when copies of the same crate share a target directory and preserve file timestamps. The trial builder freezes the source and lockfile and records source and binary hashes. Keep all three output directories under the arena checks directory.

```sh
python3 -B tools/eval-loop/native_trial.py "$BASE_CRATE" "$OUT/base" --bin matchplay --bin siege
python3 -B tools/eval-loop/native_trial.py crates/mothman "$OUT/trial" --bin matchplay --bin siege
python3 -B tools/eval-loop/rush_breach.py "$OUT/breach" "$ARENA/maps/AcropolisAIE.SC2Map" "$OUT/base/siege" "$OUT/trial/siege"
```

Use the actual rush profile through `--rush-goal`. The separate `--twelve-pool` book owns its own opening. The breach drill adds ten opposing Zerglings at 2304, 3120 or 4096 loops in separate games. Check the initial spawn, surviving workers, Hatcheries and workers assigned to minerals. A Drone missing from the last observation may have built a structure or entered gas. Use economy losses to check damage. Compare with enemy bot replays to see whether the timing transfers to a moving attack.

For the mineral-only Zerg rush, order the Overlord by the worker cap so it leaves larvae available for the first Zerglings. Compare the first six births, first accepted departure, gas and worker losses together. Launching ten sooner left the base vulnerable in repeated trials. Twelve can leave at the old departure time.

### Did the melee screen arrive before the ranged line took damage?

Use the same tracker and command caches as the contact study. Each key needs a pair file named `pro<SHA>.json` and a gzip file named `<SHA>.gz` containing the tracker and game event arrays. The command below omits patch 5.0.16 and lists missing or unsupported games.

```sh
python3 tools/eval-loop/role_orders.py "$PLAY/players.json" "$PAIRS" "$EVENTS" "$OUT/roles.jsonl.gz" --workers 4
python3 tools/eval-loop/opponent_drills.py "$OUT/setups.json"
python3 tools/eval-loop/guard_focus.py "$BASE/guards" "$TRIAL/guards" "$DUEL/arena.json"
python3 tools/eval-loop/build_responses.py "$RUN" "$OUT/builds.json"
```

* For orders, start with a single matchup, year and role. Filter to groups of at least two. The analyzer matches an order to one sample within roughly four seconds. It requires at least half of the live selection sampled together and an opposing ground unit within 12 tiles. Recheck with all tags seen. Count nearby point attacks, direct ground targets, workers and structures separately. To study target choice, inspect the nearby alternatives and count independent games too. A move followed within 45 loops by an attack from the same selection is evidence of intent. A subgroup order breaks the chain.
* For positions, the closest opposing ground pair anchors one local sample per side per tick. A positive front distance means the melee centroid is closer to the enemy. Angular coverage measures spread around the enemy. Wing depth measures how far both outer thirds extend past the center. These measurements alone cannot establish a surround, a deliberate concave or a successful withdrawal. Check the previous and next 240-loop samples for changes in lateral width and forward displacement of at least three matching tags. Missing tags stay unscored. Nearby prior deaths provide context. Subsequent losses follow sampled tags for 90 loops. Enemy losses are shared across the two role rows.
* Compare the mass and nest variants ending in home, front, stack and split. They keep four Roaches and 27 Zerglings, with a mining base. Repeat each spawn, check actual positions, and compare the first melee weapon cooldown, ranged damage taken and survivors against a single attack-move. Use a fresh duel with `--capture-inputs` and step size four for the Rust guards comparison. It replays the starting group under Hold on recorded observations. Check reproduced assignments before attributing changes to that controller. Run SC2 separately to measure outcomes.
* For openings, pair our standard and rush profiles against the same opponent on the same seed and map. Read the spawn flag and the common cutoff before comparing starts and births. Check the opponent log for a plan switch. A delayed building can also follow worker losses or a blocked site.

### Do Zealots get Charge without stranding the opening?

In AI Arena game 5230275, Random rolled Protoss, destroyed the Terran natural and then lost all 182 Zealots without researching Charge. For a relevant pro comparison, select PvT games with Robotics started by the sixth Zealot and at least six Marines and a Tank produced during the game. Check Council construction against that Zealot, then check eventual Charge completion. This is a retrospective filter. Later enemy production cannot inform earlier orders. Keep patches separate and do not import a build clock.

Use two frozen matchplay binaries with the same map files. Run from the repository root with fresh output paths outside the checkout. The defaults cover three Terran, two Zerg and one Protoss opening at 11200 loops. For the longer Terran games, add `--cases t4 t5 t6` to both runs with new directories.

```bash
python3 -B tools/eval-loop/mobility_drill.py "$LIVE" "$RUN/control" --arena-dir "$ARENA"
python3 -B tools/eval-loop/mobility_drill.py "$CANDIDATE" "$RUN/trial" --arena-dir "$ARENA" --baseline "$LIVE" "$RUN/control"
```

Add `--review` to rescore saved traces and replays. Compare the first changed unit or building order, first Immortal, expansion orders, accepted Charge command and replay upgrade. Inspect worker losses and income separately. Short drills reject any command errors. The longer games report both rejected orders and delayed errors for review. An order can still be pending at the cutoff. Check the action ID in the reviewer when changing SC2 patches.

SC2 trade sums minerals and gas killed minus lost. The difference is omitted for unequal clocks. The common tick uses both replays up to the earlier end, values casualties with the local price table and lists missing prices. Check the battle after Charge and the outcome of longer games. Changing the Council placement can change Gateway capacity, and adding gas can shift production away from Zealots.

### Can the economy add production after the opening?

Use the same commands with `--cases t4 t5 t6 p7 z8`. The last two add a Protoss mirror on Ley Lines and Zerg on Ultralove. Compare Gateway foundations by the earlier game end. The counts include replacements and unfinished buildings. Check worker losses, what the army killed and who won. A smaller bank alone can mean lost income.

In the Torches start, the Nexus at the third base was destroyed twice. Its replacement had a lower tag than the main and no nearby Pylon. Inspect the friendly Nexus and Pylon tags and positions in the saved trace around loop 11000. The original bot stopped adding Gateways despite enough resources and busy producers. On Persephone, look beyond nine tiles of the main after the fourth Gateway. Compare the later sites with the Pylon locations.

`capacity_frames` counts observations during funded production growth with at least three completed sites. It covers the entire run. An absent counter in an old report means the build lacked instrumentation. In an instrumented report, a missing category means zero. `no_site` counts unsuccessful sheltered searches. `site_found` means a placement was available before reservation and scheduling. The other categories describe pending work, available producers, danger, worker availability or other priorities. Use the replay to confirm what actually started.

For each Zealot death, `army_near_zealot_deaths` counts friendly Zealots, Stalkers and Immortals within ten map units of the eventual loss location at the last observation at least 44 loops earlier. The victim can count. The bins summarize the whole replay. A small group can mean reinforcements arrived alone or a larger army had already died. Check the preceding orders before changing rally logic.

To check reinforcement behavior, use `--cases t5 p7 --cutoff 15680` on both arms with the same matchplay binary. Add `--cohesion` only to the second command. This tests the existing formation controller as a whole. It also changes handling of flank and retreat orders, so inspect the first order difference and the fights that follow.

Use the common tick to compare departures and arrivals. The drill tracks Zealots, Stalkers and Immortals. Each unit counts once in `crossings` when it first gets as close to the enemy start as to its own. The closest ten tiles determine whether it has no friendly peers, only peers of the same type, or at least one other type. A nearby unit can still be on the home side.

Inspect `departure_delays` by tag and order tick. The clock starts with the first accepted, unqueued move or attack toward a point or friendly unit over eight tiles away. A unit gets flagged if it stays within four tiles of its first sighting for another 672 loops (30 game seconds). Check the replay for combat, replacement orders and building gaps before concluding a unit was trapped.

### Do miners escape and resume mining?

Use the offline matchplay and raider binaries on Persephone. Start with all twelve cases at 896 loops. Repeat individual attacks at 1408 to expose late losses after the town hall falls.

```bash
python3 -B tools/eval-loop/evacuation_drill.py "$LIVE" "$RAIDER" "$OUT/base" --arena-dir "$ARENA" --jobs 3
python3 -B tools/eval-loop/evacuation_drill.py "$CANDIDATE" "$RAIDER" "$OUT/change" --arena-dir "$ARENA" --jobs 3 --shadow "$LIVE"
python3 -B tools/eval-loop/evacuation_drill.py "$CANDIDATE" "$RAIDER" "$OUT/late" --arena-dir "$ARENA" --limit 1408 --cases south first full light --jobs 3 --shadow "$LIVE"
```

Repeat the last command with the live binary, a fresh output directory and no shadow for the paired comparison. Add `--review` to rescore a saved run with the original arguments. It checks both binaries, map, starting side, spawn and attack counts, replay hash, clock and initial mining. An early victory can end a covered game before 1408 loops. Keep it separate from fixed-clock comparisons.

The first, full and south starts reproduce Marine and Marauder positions from AI Arena match 5230268 at loops 12208, 12224 and 12544. Units are fresh. The scripted Zerg guest controls the Terran attackers. All cases use natural resource fields, two working expansions with 16 original Probes each and a spare Nexus. The light case sends one Marine. The covered case adds 14 Stalkers before contact. The double case starts both groups simultaneously with the same southern attack-move destination.

Use `--cases mixed melee screened approach single pair` to isolate worker pulls. Mixed places four Ultralisks and a Hydralisk relative to the southern Nexus using positions from the Ultralove PvZ drill at loop 25200. The original Ultralisks were injured. The drill starts with full health, omits casters and air units, and lets SC2 resolve collisions. The Rust mineral support test separately checks the wounded target with and without covering fire.

Melee removes the Hydralisk. Screened adds six Immortals. Approach moves the attackers four tiles west and four north. Single and pair send one or two Zerglings. Compare the number of distinct original miners ordered to attack, the first such order and the first defensive gather. A defensive gather can be a short dodge or a return to mining. Check survival, income and the next drop-off before counting it as a successful escape.

Read `recall_casts` alongside `recall_arrivals` at each base. A cast counts when SC2 accepts the command. An arrival requires an original miner to move more than ten tiles in a single four-loop observation interval and land within ten tiles of the casting Nexus within 108 loops. This identifies likely passengers in these drills. A Probe can die before arrival or after landing. Compare `recall_survivors`, `alive_with_other_return`, total losses across the map and minerals collected at the same clock. The return count includes workers who walked. Repeat the heavy cases at 1408 loops to check for later losses. For a longer match, inspect the receiving base's patch count and assignments before the cast and after arrival.

Read each line separately. Compare the original miners alive, their Nexus and all Probe deaths across the map. A defense gather order counts once per miner. A later expansion order can send the same worker back. Reentry means passing within 12 of the starting hall after moving more than 15 away. A return trip counts when the miner targets a different Nexus within 10 of it. That is evidence of mining activity. Only the total minerals collected measure income, and new workers also contribute. Check orders after the first divergence and through the loss of vision.

### Can the guards hold the expansion while miners escape?

On Persephone, start two Zealots or three Zealots and a Stalker near the southern mining line. Each group faces four, six, eight or twelve attackers, including two Marauders. These are controlled variations on a fight from the Incorporeal t6 game. The Zerg guest scripts the Terran raid.

```bash
python3 -B tools/eval-loop/expansion_guard_drill.py "$LIVE" "$RAIDER" "$OUT/guard-base" --arena-dir "$ARENA" --jobs 3
python3 -B tools/eval-loop/expansion_guard_drill.py "$CANDIDATE" "$RAIDER" "$OUT/guard-change" --arena-dir "$ARENA" --jobs 3 --shadow "$LIVE"
```

Use `--cases two8 four8` to change guard strength against the same eight attackers. Compare the first sighting with the peak visible force. Check how many original guards were sent away before contact and then ordered back. A return order alone tells you nothing about whether they arrived in time. Check guard losses, the Nexus, surviving original miners with a return at another base and map-wide income together. Run both arms through 2016 loops (90 game seconds) or extend both with `--limit 2688`. A damaged Nexus can still fall after the guards arrive.

Use the longer run to check whether a second Nexus falls at the same site. Under `rebuilds`, `first_missing` records the first observation without the original Nexus. Each accepted build order within 12 tiles includes the number of visible Marines and Marauders nearby. Zero can mean the bot lost vision. Count distinct new Nexus tags in `foundations` and check `replacements_lost` at the end. An accepted order may never produce a foundation. A missing foundation can also mean a cancellation. Check the replay for kills and look for alternate expansion sites before crediting a recovery.

To check escape routes, follow the original miners after their first defensive gather. When two refuges qualify during a ranged attack, the bot estimates the approach from each miner's tile to the edge of each base. It prefers fewer tiles within reach of a visible ground weapon. A tie keeps the nearest eligible mineral patch. The estimate uses static terrain, so check the actual walk around buildings and any attackers that followed the workers.

Repeat the same starts on both builds. Compare the number of miners who made a return trip elsewhere with worker losses and minerals collected across the map. A long detour can save a worker and still reduce income. Repeat the simultaneous attack in `evacuation_drill.py` with `--cases double --limit 1408 --shadow "$LIVE"` to see whether the builds choose different orders on the same observations.

### Is there enough time to get everyone back to the main?

On Incorporeal the t6 expansion came under fire while the third Nexus was unfinished. The drill omits that construction site and starts 16 working Probes at the expansion. Only the main can take them at first contact. The scripted attack uses the approximate approach at loop 7540, fresh units and no later reinforcements.

```bash
python3 -B tools/eval-loop/mineral_route_drill.py "$LIVE" "$RAIDER" "$OUT/route-base" --arena-dir "$ARENA" --jobs 3
python3 -B tools/eval-loop/mineral_route_drill.py "$CANDIDATE" "$RAIDER" "$OUT/route-change" --arena-dir "$ARENA" --jobs 3 --shadow "$LIVE"
```

Compare `guard` with `left` and `right` to shift the same force four tiles across the exit. Use `open` to remove the two Zealots. The smaller raids are `light` with guards and `small` without. Repeat the same builds when collisions change the outcome.

Compare the first defensive gather with contact and check `lost_without_defensive_gather` and `lost_after_defensive_gather`. These split missing original miners by whether SC2 accepted a defensive gather before they disappeared. A gather can be a local dodge. Check the destination, `alive_with_other_return`, map-wide losses and income before calling it a successful evacuation. Extend both arms to 2688 loops for delayed losses.

### Can the raiders catch a retreating shooter?

Use the offline matchplay and raider binaries with Ultralove installed in the arena. Keep each run in a fresh directory outside the checkout.

```bash
python3 -B tools/eval-loop/pursuit_drill.py "$LIVE" "$RAIDER" "$OUT/baseline" --arena-dir "$ARENA" --limit 960 --jobs 3
python3 -B tools/eval-loop/pursuit_drill.py "$CANDIDATE" "$RAIDER" "$OUT/trial" --arena-dir "$ARENA" --limit 960 --jobs 3 --shadow "$LIVE"
```

Add `--review` to either command to check the saved inputs, observations and replays again. Use `--cases contact near far straight support` to focus on moving Hellions. The full set includes a stationary Hellion and three other ranged defenders. The guest moves during weapon reload and stops to let SC2 acquire its next target.

The first case copies the six Zerglings and Hellion positions at loop 4280 of a Rust Zerg versus Racket Terran opening. Units start fresh, without prior orders, injuries or the retreating SCV. Both debug players use Zerg bases. The two distant reinforcements count toward total losses but are excluded from the six original pursuers. Check the 480-loop outcome again at 960 loops to see if the group survives, reaches the main and kills workers. Worker kills include reinforcements. Confirm enemy deaths from replay losses. Last visible health can be stale after vision is lost.

The shadow receives the candidate's observations and shows the first change in requests. Use separate baseline games to measure outcomes. SC2 can vary between starts, so repeat regressions and check that the same decision occurred in a regular opening.

The local scheduler starts with three tactical batches per full-game batch and keeps practicing until it spends twice the previous match batch's duration or reaches one catalog pass worth of batches. An hour-long screen can otherwise dominate a day of short drills. The cap includes the targeted batch. It limits time spent repeating practice and lets regular matches rotate. This is a scheduling target. Actual time and game counts vary.

The first available practice slot on a new build runs its targeted cases. Subsequent slots advance through the rotating catalog. The counters in `runtime/status.json` are `practice_batches`, `practice_seconds`, `practice_goal_seconds` and `shard_count`. Both arms together count as one batch. Completed work survives restarts and new code. Failures back off. If one group has no eligible work, the other can run. The oldest eligible confirmation still runs first when it has waited longer than every other job.

For a four-case practice loop, see [the first Zealot against a Pool rush](#the-first-zealot-against-a-pool-rush).

For local attack orders and pro comparisons, [check tracker coverage against player vision](#check-tracker-coverage-against-player-vision).

For simultaneous combat and production, see [the pro replay drill workflow](#fight-at-several-locations-while-running-one-bot).

For targeted exposure, start with [choosing practice across games](#choose-practice-that-helps-more-than-one-game) and [the mixed Protoss attacks](#mixed-protoss-attacks). See [the range correction and stricter starting conditions](#check-the-weapon-before-pulling-a-guard-back) for the follow-up.

For worker recovery, start with [when miners can safely return](#when-can-miners-safely-return) and [two bases under attack](#two-bases-under-attack). The preceding experiment [checks a defense order against its cost](#check-a-defense-order-against-its-cost). For the earlier production investigation, [reproduce a blocked Drone order](#reproduce-a-blocked-drone-order). See [Check production at each Hatchery](#check-production-at-each-hatchery) for the earlier replay study. [From exposure to a production decision](#from-exposure-to-a-production-decision) explains why we picked it. For the earlier tactical experiment see [Why we rejected the longer escape](#why-we-rejected-the-longer-escape).

Run from the repository root on the arena host. These commands use the existing review data. The learning check requires PyTorch. It saves offline checkpoints and leaves the scheduler, release queue and deployed weights alone.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
python3 -B tools/eval-loop/situation_study.py "$arena" --batches 10 --matchups --redirects --learning
google-chrome "file://$arena/eval-loop/runtime/play/decisions/index.html#ladder-practice"
```

The first line of output is a new directory under `eval-loop/runtime/checks/situation-study-*`. Save its path with the experiment. The study takes a shared lock against the dashboard writer. A pending review means the prior refresh did not finish. Check the review job before using its output.

| File | What to inspect |
| --- | --- |
| `learning.json` | Held-out predictions, scores by entry and matchup, input digest, replay manifest and three offline checkpoints per seed |
| `curriculum.json` | Coverage gained, rematches, offline prediction error and replay links for underpracticed defenses |
| `contacts.json` | Pairs of distinct bases, sampled unit indices and positions, time of each observation, losses and kill credit |
| `redirects.json` | With `--redirects`, worker tags, old and new destinations, later deaths anywhere on the map, incomplete windows and excluded games |
| `exposure.js`, `review.js` | Exact dashboard inputs used for the coverage report. Both hashes are in the report. |

To change the period, pass `--batches 25` or `--batches 50`. For individual JSON reports on stdout, run the following commands. Both accept `--out FILE`.

```bash
decisions="$arena/eval-loop/runtime/play/decisions"
python3 -B tools/eval-loop/curriculum.py "$decisions" --batches 10
python3 -B tools/eval-loop/parallel_contacts.py "$decisions"
```

The curriculum reader can also use the saved study directory. Its links then point inside that directory, so use the original report to open live clips. Regenerating the contact search requires the matching decisions database and replay cache. The saved contacts contain the selected evidence. Keep the original replay hashes and reports when the rolling ladder sample changes.

## What to measure

1. **Novelty.** Count each detailed situation once per candidate replay in verified local pairs. A batch cannot teach itself. A new type means this bot on this game build has no earlier training example with the same matchup, role, threat, site type and phase. A new detail can also be a different opening, parallel activity or sampled force mix. Tracker sparsity can create apparent novelty.
2. **Exposure.** Hold today's ladder visits fixed while moving through the ordered local training batches. Each visit contributes once when the bot first reaches its type, context, detailed match and second distinct batch with a detailed match. These milestones overlap. The previous and latest periods show additions, not cumulative totals. A repeat can use the same opponent. This is present-day overlap, even if the ladder game preceded local practice.
3. **Learning.** Compare held-out performance on the same inputs across model checkpoints, and paired gameplay at matched starts. A visit is an opportunity to learn. Weight updates require an actual optimizer run. The offline worker-loss model's Brier score measures probability error, with lower values better. It cannot demonstrate improvement by the playing bot.

The local and ladder denominators differ. For example, a Dec 17 study found 1,485 locally novel visits in 1,982 visits over 45 games. The same ten batches added detailed matches for 72 of 14,875 ladder visits. Only two additions were among the 2,020 defenses with other activity. Optimizing raw novelty would reward many variations that do little for common ladder problems.

## How to tell whether practice is helping

Use `--learning` to ask whether recent practice helps predict another worker loss in the next 30 seconds. Compare three fits of the same small defense network.

1. Train on earlier local games.
2. Add a random sample of earlier windows with replacement.
3. Replace those extra windows with the latest training batches. Steps two and three use the same number of updates and the same initialization and shuffle for each seed.

The experiment uses the candidate in each reviewed pair. It keeps the validation split and removes any training repeat of a validation fixture, including its bot, opponent, map and seed. It excludes confirmation games and release trials. Only eligible defense windows on the arena build contribute. The training cutoff counts batches after those exclusions, so this sample can differ from the coverage report. The database is read in a separate transaction. Compare manifest and input hashes before treating two runs as identical.

Read `scores.all`, `scores.parallel`, then the entry and matchup, for example `scores["Mothman-X2/ZvT"]`. Lower Brier scores mean less probability error per window. Positive `game_mean_gain` means recent examples beat repeats when each game gets equal weight. Five seeds check sensitivity to initialization, shuffle and resampling. They share the same games. The exposure groups use the predictor's input signature, which differs from the detailed ladder match.

In `checks/situation-study-no33ck9e`, 375 recent windows from 35 games were added to 5,135 earlier windows. On 2,522 validation windows from 210 games, average Brier scores were 0.21053 earlier, 0.20626 with repeats and 0.20603 with recent examples. On parallel defenses, the game-weighted gain was negative in three of five runs. Only three validation windows had a signature first seen in the recent batches. Target missing defenses before scaling up training. The model reads tracker data and cannot directly control the live bot. Test a proposed action under player vision and verify issued orders and local outcomes before promotion.

In the Dec 18 study saved under `checks/situation-study-7lts3k18`, 43 local games over ten batches produced 1,791 situation visits. Of those, 1,303 had a new type or detail. The same batches added detailed coverage for 82 of 14,875 ladder visits. Five additions involved defense with other activity. Across the whole local history, just 44 of 2,020 such ladder visits had detailed matches, and nine had matches in two distinct batches. The contact search found 19 candidate pairs in 14 games, including 12 pairs with no worker loss. Keep those controls when collecting more examples.

For the next review, save the study directory and model identity. Compare adjacent periods against the same ladder sample using the previous and latest columns in one report. A moving ladder sample can change coverage with no new practice. Prioritize a frequent costly family with few matches over a rare variation of a familiar drill. Check the exact local forces, site, build and simultaneous demands before comparing responses.

Track three questions separately for each bot and matchup.

- **Did it encounter the problem?** Report first coverage and repeat exposure by distinct batch. Also count games and opponents. Multiple contacts in one game inform different decisions but share the game result.
- **Did it learn to predict the problem?** Save the input features available at decision time, label horizon, checkpoint and split. Compare probability error on the same unseen games before and after supervised training. Keep all contacts from a game together. If the input lacks the deciding observation, fix capture first.
- **Did it play better?** Check whether orders reached the intended units, then compare casualties, resources and time to resume work on both fronts. Verify transfer against fresh opponents. Consider reinforcement learning when multiple legal choices actually execute and their later costs can be measured. A replay only shows the action taken. Use paired starts to measure alternatives.

## Test targeted ladder practice

Run this when the archive or reviewed training batches change. Compare outputs on the same held-out games before drawing a trend.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
python3 -B tools/eval-loop/situation_study.py "$arena" --batches 10 --targeted
```

Read `targeted.json` in the printed directory. This experiment trains the worker-loss forecast offline. It leaves the bot policy, release gates and scheduler alone.

1. Start with the earlier and recent local training games together. Keep complete validation games and their local fixtures out of training. Use numbered AI Arena replays from the same SC2 build. A busy defense here excludes scouts and has another recorded contact in the preceding 30 seconds or on the same tick. See `contacts.json` to check which cases have evidence of two separate bases under attack.
2. Add the same number of windows in each arm, capped by the recent local window count and available targets. Repeat local examples, sample uniformly from busy ladder defenses, or select unfamiliar signatures. The targeted arm requires the matchup, threat, phase and main or expansion to occur in at least three training replays. It samples one example per new signature and cycles through games to limit long-game bias. Selection ignores outcomes and validation examples.
3. For each seed, use the same initialization, update count and held-out games. Read `summary["ladder/busy"]` first. Lower game-weighted Brier error means better prediction of additional worker losses within 30 seconds. Check `local/busy` and the other windows for regressions. The draw lists contain replay hash, side and case number. Use the ladder map in the file to recover match IDs.
4. Use `busy_coverage` only after scoring. It splits held-out windows into existing local matches, possible new exact matches from the entire ladder training pool, broader families only, and absent families. Exact means the same forecast inputs with age grouped by phase. It does not establish identical terrain, builds, units or orders.

In `checks/situation-study-g47fpiqg`, each of five seeds added 433 examples. The ladder training pool had 2,334 busy windows. The table gives mean error across seeds.

| Held-out busy defenses | Games | Repeat local | Uniform ladder | Targeted ladder |
| --- | ---: | ---: | ---: | ---: |
| AI Arena | 61 | 0.19777 | 0.19446 | 0.19619 |
| Local | 204 | 0.20561 | 0.20554 | 0.20519 |

Targeting beat uniform practice on the ladder in two seeds. Of 585 ladder windows, 21 already matched local training, 23 could gain an exact match, 492 shared only a broader ladder family and 49 had no such family. Keep uniform ladder practice as the comparison for the next experiment. Choose recurring families from training games alone. Within each family, compare actual forces, local terrain, build, available defenders and competing orders. Test any proposed similarity rule on fresh games. Include clean holds and losses. Score worker losses and time back to mining at both bases before changing play.

## How much supply goes to workers?

Use fixed game time as well as first max. Buying workers can reach
200 sooner even when the finished army falls behind. Compare both
players with the same map, spawn and opponent. For a late hiring change,
continue both versions through combat and beyond the first 200.

```sh
python3 -B tools/eval-loop/maxout_prefix.py "$baseline/maxout" "$candidate/maxout" \
  "$ladder" "$arena/maps/MagannathaAIE_v2.SC2Map" "$out/hiring-TvT" \
  --case T-v-T --seed 5239143 --limit 20160 --through-limit
```

Repeat on PersephoneAIE_v4 with seed 5239144 and limit 18816. Compare
the first changed order with the last common observation. Check
`outcomes` in `comparison.json`. For each arm, `workforce` samples
the first observations at or above 150, 180, 199 and 200 supply. A
missing crossing or unavailable hidden count yields null. Active workers
include those inside gas buildings. Committed workers also include
orders. Jobs include forecast vacancies. Target is the hiring limit
after the combat reserve. Earlier traces use the same count for both.

Other supply subtracts active workers from used supply, as in the pro
tracker comparison. It includes queued units and support. Check completed
field value from both replays at the same loop, plus collected resources,
worker losses and capped loops by limit. A replay with different openings
or an earlier state difference cannot establish the effect of hiring.

## Check defenses under player vision

Use the [local defense report](file:///home/sjaconette/sc2-local-arena/eval-loop/runtime/play/decisions/vision.html) to find bases that fell without worker losses. Check both wins and losses. The report links to the exact case in the replay viewer. This is a dated snapshot. The ladder review can add games between runs.

The Dec 18 run in `checks/transfer-1022/report` covers 348 games. Its 279 training games and 69 held-out games contain 3,950 complete defense windows. Of 854 grounded town hall losses at the reviewed sites, 309 had no worker loss in the same window, including 62 in wins. The table shows game-weighted Brier scores over five seeds.

| Held-out outcome | Games | Windows | Tracker | Add workers | Add forces |
| --- | ---: | ---: | ---: | ---: | ---: |
| Another worker loss | 69 | 817 | 0.16979 | 0.16350 | 0.15164 |
| Grounded town hall loss | 69 | 718 | 0.10981 | 0.10943 | 0.08925 |
| Worker loss with two visible fronts | 32 | 118 | 0.20648 | 0.19786 | 0.17141 |
| Town hall loss with two visible fronts | 32 | 118 | 0.15104 | 0.14964 | 0.10789 |

The two-base slice requires distinct visible forces and includes support units. It can overlap both the busy and other slices. The full model also had lower error on two separately indexed games in `checks/transfer-1022/check/unseen.json`. That small check verifies the frozen evaluation path. It cannot establish a change in playing strength. [The paired practice test](#compare-orders-at-simultaneous-threats) checks the actions taken and the outcomes at both sites.

### Refresh the sample

Run from the repository root. This requires the arena host, installed maps, the offline SC2 image and PyTorch. Use a new folder each time. For the initial pass omit `--reuse`. Reusing a pass checks replay identity, observer, map bytes, SC2 build and observation times. The local scheduler waits for active SC2 containers before starting new games, so reuse captures and check the queue before launching another pass.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
checks="$arena/eval-loop/runtime/checks"
previous="$checks/transfer-1022"
work=$(mktemp -d "$checks/defense.XXXXXX")
capture="$work/capture"
python3 -B tools/eval-loop/defense_vision.py "$arena" "$capture" --reuse "$previous"
xargs -r -n 4 -P 4 podman run --rm --network none \
  -v "$capture/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$capture/out:/out:rw" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py /input /maps /out < "$capture/remaining.txt"
```

Score new games with frozen weights before refitting. Skip the frozen check on the first pass or when there are no new games. The check excludes every match ID and replay hash from the previous report. A newly downloaded game can be older than the training games. Save that distinction in the handoff.

```bash
python3 -B tools/eval-loop/vision_forecast.py "$arena" "$capture" "$work/check" --frozen "$previous/report"
python3 -B tools/eval-loop/vision_forecast.py "$arena" "$capture" "$work/report"
python3 -B tools/eval-loop/vision_report.py "$arena" "$work/report"
```

### Interpret the results

- Only complete home defense windows from numbered AI Arena games on build 75689 qualify. The bot must be identified on exactly one side. Validation games keep their original split. The replay reader fails on missing captures. Unsupported builds, local drills and pro games stay outside this comparison.
- SC2 returns visible units at contact and 45 loops earlier. A mobile force includes support and transports. A missing tracker sample says nothing about whether the bot saw a force. Fog still hides enemies and the replay cannot tell us where the bot was paying attention.
- The broad busy flag counts another recent contact, which can be the same army moving between sites. The two-base filter requires two standing grounded town halls with separate visible enemy forces in the same frame. Units in overlapping 18-tile circles cannot establish a second front. The filter does not establish separate enemy orders.
- Match 5213716 illustrates why to separate outcomes. At loop 9827, Z2 had 30 Drones near its main. Marines destroyed the Lair at loop 10414. The tracker recorded no local worker deaths at contact or in the following window. Check the building and army losses before crediting a clean defense.
- Each forecast compares three fits with the same examples, initial weights and training budget. The tracker control masks the extra channels. The next arm adds visible worker counts and injuries. The full arm adds nearby forces, health, support, distance to workers and other occupied sites. The inputs still include tracker evidence, so these are offline diagnostics. Neither network controls play.
- The two targets are an additional worker death and an enemy-credited grounded town hall kill at the site within 30 seconds. The second fit requires a completed hall at contact. Lower Brier error is better. Compare `game_brier` first and check `window_brier` for sensitivity to long games. Five seeds check training variability on the same replays. Keep `windows.json` and `forecast.json` together for reproduction.

## Can we draw defenders away from a Spine Crawler?

In game 5231294 the first six Marines had full health at loop 4700. At 4704 they saw two Roaches and a Spine. Four Marines died before the first Roach. Test the formation on Ultralove with a real Spine on creep. The drill approximates Roach positions near the observed contact and lets SC2 choose their targets.

Set the same paths as for the opening army drill below. Use a frozen `raider` with Creep Tumor and Spine support.

```bash
python3 -B tools/eval-loop/static_contact.py "$live" "$raider" "$trial/base" --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/static_contact.py "$candidate" "$raider" "$trial/new" --arena-dir "$arena" --jobs 3 --shadow "$live"
```

Repeat both commands with fresh output paths and `--opening` to replace the injected Marines with the bot's own production. Pass `--review` to inspect existing outputs. Check the first changed order in the shadow trace. Compare Marine deaths, remaining health, Roach kills and Spine kills. Check both the no-Spine control and the twelve-Marine column. A retreat that saves units but prevents a favorable attack is a regression. Compare the delayed wave to the same force arriving together. Opening runs can end in an early victory against the passive base. Check build timing and placement before interpreting a change.

## Can melee reach the defenders?

Compare a rush into two Queens with the same line backed by a Spine,
three Roaches or both. Games 5234301 and 5234140 lost Zerglings and
then their first Roaches. In 5230993 and 5233890, Marines met different
defenses after a similar launch. These are controlled variations on
Ultralove. The guest spawns completed defenders on creep and leaves
them in place. The attacking bot builds and controls its own units.

```sh
for race in Zerg Protoss Terran
do
  python3 -B tools/eval-loop/rush_screen.py "$live" "$raider" "$trial/base/$race" --arena-dir "$arena" --race "$race" --limit 7168 --jobs 2
  python3 -B tools/eval-loop/rush_screen.py "$candidate" "$raider" "$trial/new/$race" --arena-dir "$arena" --race "$race" --limit 7168 --jobs 2 --shadow "$live"
done
```

Use a fresh directory per run. Add `--review` with the same inputs to
verify the recordings. First proximity requires a defender and an
attacker within 12 map units of the post in the same player observation.
It can precede the first shot. Check the accepted launch, first changed
request against the shadow, deaths on both sides over the next 30
seconds, survivors and full replay losses. A missing exchange has
insufficient coverage. A time limit leaves the winner unknown. Repeat
unchanged controls because multiplayer paths and spawns can vary.

The `renewed_attack` field follows individual attackers. A unit must
receive a move away from the post while within 12 map units, be observed
farther out and receive an attack order back within two units of the
post. Both orders must come from the army controller, be accepted and
unqueued. The count of returning units can be smaller than the group
ordered forward that tick. The nearest other fighter is a different
unit type, measured from the post. It may be on a different assignment.
The next 30 seconds count deaths across the game. A missing return
does not rule out continued combat, pursuit or a direct target order.

## Can the mineral line survive a worker rush?

Use a frozen matchplay control, candidate and raider. Set the same map, race,
opening and arrival offset in both arms. Run each arm into a fresh directory.
The shadow uses the candidate's observations. Separate control games measure
outcomes. Keep the default rush opening and repeat with `--standard`.
Use `--attacker SCV` or `--attacker Probe` to replace the Drones in both mass
waves. Use `--offset -112` or `--offset 112` to move those arrivals by five
seconds. Set `--attackers` to 5 through 16 for mass attacks (default 13).
The single-scout and two-worker controls stay fixed.

Check `rush_economy` for the first fighter and each spell without a worker.
Each entry in `zero_worker_spans` gives the first and last zero observation
and the next positive observation, if any. The corresponding entry in
`collection_after_worker_return` gives the first observed mineral increase
after the worker returned and before another wipe. A null entry means no
such deposit was seen. The counter covers the whole player, so check the
specific base if more than one could mine. Older traces without cumulative
score report sampled tracker rates instead. Leave deposit timing unknown
for those runs.

```sh
for race in Protoss Terran Zerg; do
  python3 -B tools/eval-loop/worker_intrusion.py "$candidate" "$raider" \
    "$trial/$race-pull" --arena-dir "$arena" --race "$race" --shadow "$live" \
    --jobs 3 --cases line main side pair pass
done
python3 -B tools/eval-loop/worker_walk.py "$candidate" "$raider" \
  "$trial/contact" --arena-dir "$arena" --shadow "$live" --limit 4032 \
  --jobs 2 --cases contact mineral-walk-contact
```

Check workers killed, workers still mining, minerals collected, and charged
events. A defensive clear requires removal of the whole wave with income
still active. These drills end on a clock. Repeat both arms on marginal
defenses and retain wipes. One accepted Gather may take several observations
to become active. In the contact reconstruction of 5238463, check movement
to the scheduled patch and the following attack. The two Drones may die before
their scheduled walk in the original arrival variant. Record those as zero
exposure. Only compare walking if it was observed.

## Does the army keep clearing a map after a building lifts?

Use frozen matchplay binaries and one raider built with support for
lifted Orbitals. Put the recordings outside the checkout. The baseline
and candidate play separate games. The shadow also runs the baseline
on the candidate's observations so the first changed order is visible.

```sh
for arm in live candidate; do
  extra=()
  if [ "$arm" = candidate ]; then extra+=(--shadow "$live"); fi
  for race in Protoss Terran Zerg; do
    python3 -B tools/eval-loop/cleanup_drill.py "${!arm}" "$raider" "$trial/$arm-$race-cliff" \
      --arena-dir "$arena" --race "$race" --limit 16128 --jobs 3 "${extra[@]}" \
      --cases unreachable reachable absent
  done
  for front in spine battery cannon; do
    python3 -B tools/eval-loop/regroup_drill.py "${!arm}" "$raider" "$trial/$arm-$front" \
      --front "$front" --arena-dir "$arena" --limit 9856 --jobs 3 "${extra[@]}"
  done
done
```

Use Bash. Add `--review` to read the saved recordings. For a partial
run, pass the same `--cases` to both arms. A rejected recording needs
investigation. Keep it and use a fresh directory for any rerun.

The cliff drill adapts game 5239143. A stationary Zerg base and a
Depot give the army ground targets while an Orbital starts over a
cliff, above reachable ground, or absent. Check the first sighting,
orders and actual building deaths separately. Distinguish a credited kill
from a self-removal. Check that no fighter is bought in the absent case.
The Orbital can move
after the reveal. The pocket variant places a Marine near a cliff
instead of the approach. Compare repeated orders and proposals
omitted for the effective action budget against time to victory.

## Does a returning group get a shot?

The three regroup drills above adapt games 5239762, 5238104 and
5239440. Timed reinforcements and buildings recreate local problems
against a passive guest with native targeting. Compare repeated runs
of the defended position with fewer defenses, delayed or reduced
reinforcements and an open lane. Even an open lane can have mobile
defenders. Check the recorded spawn positions and Battery energy use.

`unfired_returns` follows individual fighters through an accepted
move away, a point attack toward the site and another move away.
The attack can aim beyond the defended base. An observed weapon
cooldown increase, a different assignment, a direct attack or a gap
in observations ends the sequence. Counts are per unit. One group
command can affect several units. Some turns are useful scouting.
Compare losses, structures taken and timing before changing policy.

## When should a Terran rush retry a defended base?

Start with the two positions from AI Arena games 5228954 and 5229580. On Torches, vary the number of Shield Batteries and when the next Stalkers arrive. On Persephone, vary the timing and strength of a Queen and Roach defense. The Terran player runs its normal rush from the start. The passive Zerg guest spawns completed units and structures, including Protoss defenders on Torches. The guest does not reproduce the original opponent's economy, decisions or micro.

```sh
python3 -B tools/eval-loop/reinforcement_drill.py "$live" "$raider" "$trial/battery-base" --front battery --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/reinforcement_drill.py "$candidate" "$raider" "$trial/battery-new" --front battery --arena-dir "$arena" --shadow "$live" --jobs 3
python3 -B tools/eval-loop/reinforcement_drill.py "$live" "$raider" "$trial/creep-base" --front creep --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/reinforcement_drill.py "$candidate" "$raider" "$trial/creep-new" --front creep --arena-dir "$arena" --shadow "$live" --jobs 3
```

Use separate directories for repeats. Add `--review` to rescore a run. Check the first changed order, launches, enemy kills, battery energy spent and our losses by loop 10080. For each Marine or Reaper death, compare the number of living Marines and Reapers within eight tiles of the loss with the total on the map at the last observation before death. This count can include the casualty. A smaller death count from delaying an attack alone is inconclusive. Require progress against the defenders while retaining wins on open and lightly guarded bases. Repeat close fights even with the same seed. A two-Stalker defense produced both a win and a timeout with unchanged attacker code.

## Does the next wave survive overlapping Tank fire?

Use the two Tank fronts in `reinforcement_drill.py`. The Zerg attack on Torches uses positions observed by Mothman-ZR against Zummok in 5229909. The Terran attack on Ultralove uses Mothman-TR against t-bone in 5229213. Each guest has a Zerg starting base and scripted Terran defenders. The guest spawns sieged Tanks directly, including one near the location of a mobile Tank in 5229213. The forward line arrives early to test more than one attack. The drills measure assault decisions against these deployments. They cannot establish a full matchup win rate.

```sh
for front in zvt tvt
do
    python3 -B tools/eval-loop/reinforcement_drill.py "$live" "$raider" "$trial/$front-base" --front "$front" --arena-dir "$arena" --limit 13440 --jobs 3
    python3 -B tools/eval-loop/reinforcement_drill.py "$candidate" "$raider" "$trial/$front-new" --front "$front" --arena-dir "$arena" --limit 13440 --jobs 3 --shadow "$live"
done
```

Use `--cases open single` to check that weak defenses still fall. The open case has Marines only. The single case adds one Tank. The screen case adds a second Marine wave, and nest and deep add two and three forward Tanks respectively. Read the actual spawn cells in `tanks.placements` because SC2 separates units. Each histogram bin in `tanks.losses_by_group_size` counts deaths to sieged Tanks by how many living Marines, Reapers, Zerglings, Roaches or friendly Tanks were within eight tiles just before each loss. The separate command omission counts show when the scheduler withheld orders during the drill. Compare the full distribution with defenders killed and the time to destroy the base. Check the first differing order against the live shadow. A win with no differing order supplies no evidence for the candidate.

### Can the attack reach the Tank behind production buildings?

AI Arena game 5232940 supplied the building layout and Tank sightings on
Magannatha. Use the same Terran rush and an empty Bunker in every case.
The guest starts with a Zerg base and scripted Terran defenses. The model
therefore sees TvZ. Keep these results separate from ladder TvT.

```sh
python3 -B tools/eval-loop/reinforcement_drill.py "$live" "$raider" "$trial/fronts" \
  --front magannatha --arena-dir "$arena" --limit 10080 --jobs 3
python3 -B tools/eval-loop/pro_advisor_drills.py "$runtime/pro-advisor" \
  "$trial/motion.json" "$trial/fronts/"*.json --motion "$model/motion.json" --observed
```

The open case removes the buildings behind the Bunker. The screen case
keeps the buildings and omits the Tank. The single case combines them.
The first Tank arrives at loop 4900 because the scripted base otherwise
loses its Barracks before contact. The late case uses loop 5864, the first
sighting in the ladder replay. The pair adds a second Tank. The forward
case holds all five observed positions simultaneously, including later
positions of guns that moved in the original game. Treat it as a stress test.

Run repeats in separate directories. Compare Marine losses and Tank kills
at the same limit. A limit means the game was still in progress. Score the
same captures with each set of frozen weights. Use `--observed` to sample
the host study every 240 loops, including idle units. By default the scorer
uses sparse replay positions. Both use accepted orders from the study.
The scorer uses nearby allies when the weights specify those inputs.
Compare the order and arrival counts separately. Check the same-zone
baseline and how many orders were issued to groups. With a direct attack,
`target_type` gives the SC2 unit type ID at the order tick, or null when
unresolved. This is review evidence only. Inspect the route and weapon
range before deciding a different target would have been reachable.

## Can the rush transition to a Factory and still protect the next base?

Use the Terran rush profile. It hands off to regular production when the scheduler accepts the first launch or the rush deadline expires. Inspect the paired first command change and verify that it follows the handoff. Check the actual Factory, Tech Lab and Tank timings in the replay and the support report under `host.rush.support_tech`. Random uses the race assigned by SC2.

```sh
for front in reserve ley
do
    python3 -B tools/eval-loop/reinforcement_drill.py "$live" "$raider" "$trial/$front-base" --front "$front" --arena-dir "$arena" --jobs 3
    python3 -B tools/eval-loop/reinforcement_drill.py "$candidate" "$raider" "$trial/$front-new" --front "$front" --arena-dir "$arena" --jobs 3 --shadow "$live"
done
```

The reserve cases add pressure to the same four-Tank defense on Ultralove. Five Marines appear by the natural, the third, or both at once. The mass case uses eight at each base. Use `--front tvt --cases nest deep --limit 15120` separately to check progress on offense.

The Ley Lines cases use observed positions and force sizes from 5229394 against Necrobot-micro-test. The opponent has a second Hatchery, Queens, Zerglings, Roaches and Spine Crawlers. The quiet case omits the counterattack. The light and full cases place attackers around the third at loop 8860. These scripted units fight locally. They do not reproduce the opponent's movement between bases.

Check `raid_sites` first. Exclude an empty site from hold rates. The same town hall must occupy the site at the end for a hold, including a morph to Orbital Command. Read `expansions` for the start loop, tracker cell and completion loop of each new Command Center. Compare those entries to `base_losses` and SCVs killed before crediting a hold. A delayed third or an early victory can reduce the time exposed. Use the same clock and inspect where troops were when the raid arrived.

For each scheduled site reached before the drill ends, compare the Terran combat units within 12 map units at wave start with the first visible attacking Marine, Zergling or Roach in that area. `first_defender_tick` is the first sample with a defender there at or after `contact_tick`. Compare it with the hall loss loop. Help can arrive too late. A missing contact has no response time. Worker counts at the wave and end show local presence. Verify gathering orders before claiming mining recovered.

On Ley Lines use `probe` to check for an unnecessary cancellation under light pressure and `early` to hit a new foundation. Check `cancelled_halls` even when `base_losses` is empty. This records an accepted cancellation followed by disappearance of that tag by the next observation. It counts as a lost position. The change in mineral balance includes simultaneous income and spending. Check the completion of a replacement and any new losses at the same site.

## Can miners stop a Cannon before it fires?

Game 5231325 exposed a window between seeing a foundation and taking fire. Use the same Protoss rush opening against a scripted Zerg guest. SC2 supplies completed Pylons, a Forge and Probes through debug spawns. The guest spends mined minerals to start each Cannon with a real Probe. The game determines the path, start and completion. The third site is two tiles west of the replay position so workers fighting at the second site are less likely to block placement.

```bash
python3 -B tools/eval-loop/warp_contact.py "$live" "$raider" "$trial/control" --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/warp_contact.py "$candidate" "$raider" "$trial/new" --arena-dir "$arena" --jobs 3 --shadow "$live"
```

Use a fresh directory per run. Add `--review` to check recordings with the same binaries. Compare the first changed order, the worker tags sent to each site, completion and death loops, own losses, assigned miners and minerals collected at loop 5600. The optional 3200 cap checks the first response only. Compare single, sequential, simultaneous and offset placements with the Stalker guard. Only a recorded destruction before completion counts as denial. Incomplete surviving sites stay separate. A missing start or rejected placement invalidates the run. Report it separately. The guest has no adaptive follow-up.

To isolate the escort, use `--cases pair guard near back twice marine pack`. All seven share the same two build orders. The Stalker starts behind the first site, closer to the mineral line, farther back, or with a second Stalker. The single Marine and three Marines test response to different weapon periods and combined fire. These are controlled variations. Compare worker deaths and Gateway and Nexus survival even if the attackers destroyed both foundations. Check for a worker receiving another attack or a build order during its return to a patch. Follow the first army order to see whether the defender attacks the shooter or an unarmed Pylon.

## Can nearby guards save a second mineral line?

In game 5229646 the first Reaper came into view at the Protoss natural at loop 5096. Six were visible by 5112. Eight Probes switched to a shared mineral target at 5140 and the first died at 5158. Use the same side of Incorporeal with a scripted Terran guest. Build both matchplay and raider from the Rust crate. Use a new output directory for each arm.

```bash
python3 -B tools/eval-loop/mineral_raid.py "$live" "$raider" "$trial/control" --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/mineral_raid.py "$candidate" "$raider" "$trial/support" --arena-dir "$arena" --shadow "$live" --jobs 3
```

Each size has three starts. Compare base and workers to change the first target in weapon range while keeping the spawn fixed. Approach starts at the first sighting with the same worker priority. All attackers spawn together and the guest has tanks at home. Check the first changed order, Probe deaths across the map, survival of the original Nexus and its assigned workers at each checkpoint. A missing assignment is unknown. Zero means the base reported no assignments. Inspect the saved replay when the army took a different route or when survival changes between repeats. Use `--review` with the original arguments to rescore captures.

## Can production survive a mobile attack?

In AI Arena game 5228970 the Random rush rolled Protoss. Interceptors destroyed the Cybernetics Core at loop 11389 and eleven replacements before completion. Use a current raider executable with Carrier support. The drill starts the attack earlier on Persephone after a completed Core. It uses a passive Zerg guest with scripted units. The guest has no opponent economy or build policy comparable to that replay.

```bash
python3 -B tools/eval-loop/rebuild_drill.py "$candidate" "$raider" "$trial/rebuild" --arena-dir "$arena" --shadow "$live" --jobs 3
python3 -B tools/eval-loop/rebuild_drill.py "$candidate" "$raider" "$trial/long" --arena-dir "$arena" --shadow "$live" --limit 13440 --cases pair fleet ground --jobs 3
```

Compare the no-raid control and small patrol with two or four Carriers and eight Stalkers. Check the first changed query or order. A rejected attack on an Interceptor invalidates a run. To isolate placement, compare against the same targeting policy. Each repeated failure is an unfinished building lost after an earlier loss of the same type within six map units during the drill. A foundation still under construction at the end has no recorded outcome. Check standing production, worker losses, power and remaining bases before interpreting fewer failures as recovery.

Run `python3 -B tools/eval-loop/rebuild_survey.py "$snapshot/all_bots_summary.json"` to check completed participations against the current replay archive. The survey counts each match once and reports both perspectives when two of our bots played. Review `missing_or_ambiguous` before reporting coverage. The confirmed subset requires an enemy kill at the exact loop, building type and tracker cell for both losses. This excludes cancellations and can miss a relocated building. Use the replay to check whether rebuilding was justified.

## Does production recover after a cannon rush?

In AI Arena game 5231325, the bot saw a Cannon foundation at loop 1824. After losing its first Gateway it tried the same tile twice under fire. Run the Protoss rush opening with a current raider build that supports enemy Photon Cannons.

```bash
python3 -B tools/eval-loop/cannon_contact.py "$live" "$raider" "$trial/base" --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/cannon_contact.py "$candidate" "$raider" "$trial/new" --arena-dir "$arena" --shadow "$live" --jobs 3
```

Use `--review` to rescore existing evidence. The guest spawns completed buildings and has a passive Zerg home base. The `site` Cannons appear near their completion times. The `early` variant gives the first Cannon its full weapon at first sight. Compare with `flank`, a single Cannon and an unarmed Pylon control. SC2 can move a spawn off an occupied tile. Check the actual Cannon coordinates, opening placements and first changed query or order before comparing results.

Count unfinished losses separately from completed buildings destroyed. A later Zealot could come from another surviving Gateway. Check completion of a fresh Gateway and the surviving Nexus health as well. Add `--limit 7392` to check worker assignments after the main falls. Stopping replacement orders alone can leave production permanently idle.

## Can we keep attacking while the expansion survives a second raid?

Game 5228135 put six Reapers at our expansion while our Reaper was across the map. This drill adds a synthetic second wave at loop 600. Seven SCVs start mining at the natural. A Reaper and three Marines attack a passive Hatchery while six Marines arrive to defend at home.

```bash
python3 -B tools/eval-loop/return_raid.py "$live" "$raider" "$trial/base" --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/return_raid.py "$candidate" "$raider" "$trial/new" --arena-dir "$arena" --jobs 3 --shadow "$live"
```

Use fresh directories for repeats. Add `--review` to rescore saved runs. The `rest` control stops after one wave. Compare a smaller return (`light`), the original force (`line`), a flank (`side`) and two approaches with Roaches and Ravagers (`mix`, `crossfire`).

Check the first changed order. Count worker deaths through loop 600 and afterward separately. Survivors from the original seven, total workers and minerals help distinguish saves from reduced production. Zero assigned workers means the natural stands idle. A missing base has a null count. Compare remaining base health, Marine deaths and raiders killed with the number of attackers still forward at loop 1120. The lowest visible Hatchery health is only what we saw. Losing vision can hide damage.

## Did pulling back improve the second attack?

In game 5228832 the leading six Marines met three Stalkers, a Zealot and three Shield Batteries. The ramp drill uses our player view at loops 4800 and 4848. Both Pylons start complete. The scripted guest spawns those defenders on a passive Zerg base. It does not reproduce the opponent's production, building footprint or commands.

Use the same frozen binary paths as above and a fresh directory for each arm. Rebuild the guest with Battery telemetry. Repeat the commands with `--opening` and new output directories to play from normal Terran production through loop 8736. Add `--review` to rescore saved runs with the original binaries.

```bash
python3 -B tools/eval-loop/ramp_contact.py "$live" "$raider" "$trial/ramp-base" --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/ramp_contact.py "$candidate" "$raider" "$trial/ramp-new" --arena-dir "$arena" --jobs 3 --shadow "$live"
```

Compare `site` against `pylons` to isolate Battery support. Then compare `open` with neither structure and `even` with one Stalker alone. Short runs also compare twelve Marines together in `mass` with a second six after 236 loops in `delay`. The scorer requires power on every Battery. The sum of observed energy drops is a lower bound on expenditure because regeneration continues between samples. A zero is possible if the attackers leave without firing.

Check the first changed command and launch timing. Compare Marine deaths in the first ten seconds after seeing a Stalker with losses over the whole drill, defender kills and the end result. The arrival count includes each Marine seen within 20 tiles of the ramp once. A survivor at home contributes to total HP even if it never arrived.

## Does the first wave survive a moving defense?

In game 5228954, the first Marine reached the Torches Stalker screen at loop 4668. Six Marines were within ten map units of the nearest Stalker. Eight Marines died to Stalkers by loop 6720 without killing a defender. The drill starts the Terran bot from its normal rush opening. Stalkers spawn before contact and move toward the guest base between shots. The guest uses a Zerg base as the objective. The outcome measures a single attack.

```bash
python3 -B tools/eval-loop/rush_pursuit.py "$live" "$raider" "$trial/reference" --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/rush_pursuit.py "$candidate" "$raider" "$trial/changed" --arena-dir "$arena" --shadow "$live" --jobs 3
```

Compare pair with still to isolate movement, then check single, a five-unit shift in wide, a third Stalker present from the start and a late reinforcement. Contact uses a six-unit distance threshold. Count nearby Marines within ten units of that defender. Check actual damage, losses, Barracks construction intervals and the accepted launch in the saved traces. Keep early terminal victories separate from trials that reach the clock limit.

For changes to production, also run the defended ramp and Protoss contact drills. Check the mineral line even in a win. In the line case Zerglings enter near the workers at loop 3512. Compare the first outgoing attack with the number recalled and the Probe losses before deciding that an earlier launch helped.

## How much of the rush reaches the first fight?

In game 5231043 two Zealots chased a scout and returned to their starting positions. The other two received the launch order. The bot counted the rush as launched before anyone crossed the map.

Use frozen Linux builds of `matchplay` and `raider` and a fresh directory under the local arena. The guest needs support for the `withdraw` field. Set `arena`, `trial`, `live`, `candidate` and `raider` to the corresponding paths.

```bash
python3 -B tools/eval-loop/rush_contact.py "$live" "$raider" "$trial/base" --arena-dir "$arena" --jobs 2
python3 -B tools/eval-loop/rush_contact.py "$candidate" "$raider" "$trial/new" --arena-dir "$arena" --jobs 2 --shadow "$live"
```

Add `--review` to rescore saved runs with the same inputs. Check the first changed command in the host shadow trace. The opening receipt can undercount a wave when the scheduler splits commands. The drill counts friendly Zealots within eight tiles of the first one to come within two tiles of a Zergling near the defensive post. Missing contact gives a null tick and zero strength. Compare worker and army losses, the first Probe born from loop 3504 onward and both town halls through loop 6048 or game end.

The scout moves away without fighting. The two home raid variants place attackers near production or mining and allow them to acquire targets. The scripted defense uses twelve Zerglings as a stress test. The real defense also had Queens. Repeat the timing variants and the clear control before drawing conclusions from a change in kills.

## Can the opening army save an expansion?

In Arena game 5230246 the Terran player could see a Zergling at loop 3296. The first three Marines stood idle until the Command Center finished at 3748. The Zerglings targeted the building directly. It fell at 3798. Check those orders in the replay before substituting an attack move. When the attackers choose the builder instead, the foundation can survive with no SCV left to finish it.

Use frozen static Linux builds of `matchplay` and `raider` with the offline SC2 image. Set `arena` to the arena directory, `trial` to a fresh output directory and the other variables to the three executable paths. Keep the same raider for both arms.

```bash
for case in contact early late heavy advance advance-early pair split main
do
  python3 -B tools/eval-loop/expansion_contact.py "$arena" "$live" "$raider" "$trial/live" "$case"
  python3 -B tools/eval-loop/expansion_contact.py "$arena" "$candidate" "$raider" "$trial/candidate" "$case" --shadow "$live"
done
```

The drill runs Terran production from the initial workers on Magannatha. Only the attackers are spawned. The first four cases give every attacker a direct order against the visible town hall. The rest use attack moves, including a diversion to the main. The timing and approach are approximations. Local multiplayer starts vary even with a fixed seed.

Compare the first visible attacker, the first accepted Marine or Reaper attack order and the first command difference on identical observations. Inspect the target in the saved commands before attributing a change to defense. A hold requires the original expansion to finish and survive through loop 4480. Report unfinished sites, later replacements, deaths and command errors separately. Recheck mining and survival over a longer window before concluding the economy recovered.

### Check construction recovery and mining

Run the same paired commands with `--recovery` to extend the window to loop 5376. Include `eleven` and `heavy-late` to vary damage near completion. Use a fresh trial directory. Run the following from the repository root to verify mineral returns with fog of war enabled.

```bash
vision="$trial/vision"
python3 -B tools/eval-loop/expansion_mining.py stage "$vision" "$trial"/{live,candidate}/*.json
xargs -r -n 2 -P 3 podman run --rm --network none --pull=never \
  -v "$vision/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$vision/out:/out:rw" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py /input /maps /out < "$vision/jobs.txt"
python3 -B tools/eval-loop/expansion_mining.py report "$vision" "$trial"/{live,candidate}/*.json
```

An unload requires a mineral carrier returning to the original hall followed four loops later by the same SCV without cargo at that hall. Report sites that finished and survived separately from those that also received minerals. A lost hall may have received deliveries before it fell. Never convert the count into a mineral balance. Repairs cost resources too.

Inspect the first changed command. Ability 1 on a stalled site orders a replacement SCV to resume construction. Ability 316 orders a repair. Check whether the SCV arrived and whether health recovered. Compare the current raw contacts with the visibility of their tiles before sending another worker through the fight.

## Compare orders at simultaneous threats

Start with the saved Dec 18 run in `checks/fronts-1049`. Use **Compare orders** in the defense dashboard. **Hall fell, orders elsewhere** shows a specific failure to review. A site lost its town hall, at least one defender's first traceable order went to another threatened site and none went here. This happened in 10 of 75 held-out windows. Four of those sites subsequently received an order in the first five seconds. The bot may have been fighting already or unable to reach the site.

For a fresh study use the arena, capture and report from [the player vision pass](#refresh-the-sample). Keep the unchanged captures from that pass. The worker pass separately samples the same workers through each threat.

```bash
practice=$(mktemp -d "$arena/eval-loop/runtime/checks/fronts.XXXXXX")
python3 -B tools/eval-loop/front_orders.py "$arena" "$capture" "$practice/sites.json"
python3 -B tools/eval-loop/front_practice.py "$practice/sites.json" "$practice/study.json"
python3 -B tools/eval-loop/front_mining.py "$arena" "$practice" --stage
mine="$practice/mining"
python3 -c 'import json,sys
for game in json.load(open(sys.argv[1]))["games"]:
    print(game["mid"])' "$mine/in/contacts.json" |
  xargs -r -n 4 -P 4 podman run --rm --network none \
    -v "$mine/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$mine/out:/out:rw" \
    --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
    -B /input/observe_workers.py /input /maps /out
python3 -B tools/eval-loop/front_mining.py "$arena" "$practice"
python3 -B tools/eval-loop/vision_report.py "$arena" "$work/report" --practice "$practice"
```

### What the comparison measures

Take one contact per 30 seconds per game separately for single and simultaneous threats. A simultaneous threat needs a distinct visible enemy unit at each hall, including support units. It can be one army moving between bases. Attach nearby units and future worker deaths to the closest completed grounded hall within 18 tiles at contact. Score every threatened hall once per window. Track move, attack and smart commands with known selections for five seconds. Use the initial positions of mobile targets. An order can be superseded or fail.

Each seed divides training replays in half. Start with the first half and add 64 examples from the other half. Compare random sites, random two-site contacts, and similar two-site contacts. Draw anchors from the first half only. Both paired arms use the same race matchups. Compare both possible site assignments using worker exposure, health, army composition, proximity, air units, static defense and recent changes. Ignore outcomes and orders when matching. Sample without replacement within each arm. Single and parallel checks can overlap in time. They never cross the training and evaluation split.

Keep random practice. Across five seeds, matches were closer by our distance measure but failed to improve either prediction. Lower Brier scores are better. Scores give games equal weight. The 32 held-out games contained 158 threatened sites. The ranking check includes only frames with different outcomes at different sites.

| Held-out outcome | Random sites | Random pairs | Matched pairs |
| --- | ---: | ---: | ---: |
| Worker loss | 0.18603 | 0.18623 | 0.18670 |
| Town hall loss | 0.11863 | 0.11929 | 0.11937 |

### Choose practice that helps more than one game

Use this when another batch adds few exact matches. The earlier count of three first matches used a single site's forecast signature. A two-base fight has a different test. Both sites must match at once, in either order. A distance of zero means the measured features agree. The observation omits wall geometry, enemy intent and many other details. Keep both measurements separate.

Run this on an existing player vision capture or use the fresh study above. It only trains offline loss forecasts. Reuse the output until the games or the method change.

```bash
checks="$HOME/sc2-local-arena/eval-loop/runtime/checks"
work=$(mktemp -d "$checks/coverage.XXXXXX")
python3 -B tools/eval-loop/front_practice.py "$checks/fronts-1049/sites.json" "$work/study.json"
```

1. Split the training games into a starting set and a practice pool. For each race matchup, compare each pool fight with its closest two-base example in the starting set. Choose the example that most reduces the remaining distances in **other games** in the pool. Average over each game's fights so one long replay gets one vote. Update the distances and repeat. Outcomes, orders and validation examples stay out of selection.
2. Look in each run's `picks` at `coverage`. Start with positive gains that helped several other games. Use the match ID and tick together with `closest_improved` to inspect both scenes. When no choice improves another game the remaining slots use the shuffled order. In the first five runs, 43 of 160 selections improved examples in at least two other games, 71 improved one and 46 improved none. These are repeated draws from the same archive.
3. Compare the same number of pairs per matchup with `paired` (random) and `matched` (closest to earlier examples). Score the held-out games only after selection. The `coverage` counts for each run use complete two-site frames. Frames with no starting example in that matchup are counted separately. The forecast also scores larger fights. `uniform` trains on independent sites, so it has no pair distance.

The Dec 18 study in `checks/proxy-1142/result.json` used 32 pairs per run. Of 67 held-out two-site frames, the new selections gave 5, 19, 24, 15 and 8 a closer example. Random pairs gave 6, 22, 18, 11 and 9. Four frames lacked a starting matchup in the second run. No arm gained an exact pair. The table shows game-weighted means over the five runs. Lower Brier error and higher ranking accuracy are better.

| Outcome | Games | Random pairs | Cover more games |
| --- | ---: | ---: | ---: |
| Worker loss on concurrent fronts | 32 | 0.18623 | 0.18533 |
| Hall loss on concurrent fronts | 32 | 0.11929 | 0.11906 |
| Rank the base losing workers | 19 | 61.58% | 61.05% |
| Worker loss at a single front | 65 | 0.20479 | 0.20532 |

Keep random practice as the control. Worker forecasts improved on 16 of 32 games after averaging seeds. To test actual orders, use [the mixed Protoss attacks](#mixed-protoss-attacks) below. Check the terrain before drawing a tactical conclusion. In one separate PvT pair, replaying player observations through the same runtime assigned a Zealot to guard a gap at loop 3908 in the win. It held position at 3960. In the loss there was no guard assignment and it kept pursuing a Marauder. These fixed observations can explain an order but cannot predict what would have happened after a different one.

### Check when mining can resume

Follow the same workers at contact and at five-second intervals through 25 seconds. Missing tags cannot count as idle. Gather and return include gas. Workers can instead be building, fighting or fleeing. **Idle near minerals** requires the same idle worker within 11 tiles at both final samples, space below ideal mineral saturation and no visible enemy within 18 tiles both times. Check vision, routes, moving threats and actual commands before changing play.

The Dec 18 pass followed 779 sites in 138 games. Of 68 held-out sites with five or more workers at contact and no local worker deaths afterward, 26 had five or more workers with no observed harvest command at any check. Thirteen were in wins. Only four of all 158 held-out sites met the stricter idle and spare capacity check. These are review counts, not estimates of lost minerals.

In 5213716, 30 Drones near the Lair had no gather or return orders at all six samples. The other base still had miners. In the dense capture, none of 93 apparent openings maintained a clear shuttle to the same patch for five seconds. A single clear frame would be weak evidence for sending them back.

In 5212281 the entire tracked group of 14 attackers visibly withdrew. The earlier policy waited for the same timeout used when vision was lost. The new rule requires every unresolved attacker to be visible and moving farther from both the hall and mineral line beyond the raid perimeter. Missing or stationary units keep the ordinary interval. Saturation still checks damage, siege, mines and routes. This is a tactical release condition. The forecast has no authority over live orders.

To compare the saved observations, run this from each checkout with a separate process and temporary compile root. Use the same probe and job in both. For a different case, supply an opening observation, game info and contiguous observations every four loops from start through end using `observe_workers.py --wire`. Set the folder, player side, race, starting hall tag, start and end in the job.

```bash
probe="$PWD/tools/eval-loop/front-recovery.rktl"
job="$arena/eval-loop/runtime/checks/fronts-1049/recover.json"
(
  cache=$(mktemp -d /tmp/lane_recovery_XXXXXX)
  trap 'rm -rf "$cache"' EXIT
  export PLTCOMPILEDROOTS="$cache:"
  racket -f "$probe" < "$job"
)
```

The output shows the local workers, evacuation state, saturation hold and commands. In this test the first Gather for all 11 Drones moved from loop 15560 to 15516. This diagnostic starts with a fresh standard runtime and skips from the opening to loop 15000. Commands do not affect later observations. Validate worker survival, harvest recovery and match results in real games before promotion.

## Did anti-air arrive in time?

Run the four Oracle defenses together to separate worker evacuation from Stalker positioning. The regular solo Oracle incident includes only the first two. The other two vary the starting positions of the same two Stalkers along the approach. Use a compiled snapshot and a new output directory.

```bash
python3 -B tools/sc2-tactics-arena.py --repo-dir "$snapshot" --arena-dir "$arena" \
  --maps-dir "$arena/maps" --mode duel --opponent dummy --suite all --race all \
  --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 4827 --workers 3 \
  --scenarios "$PWD/tools/arena-scenarios.json" \
  --scenario-ids sc2-def-rd29-pvp-oracle-probe-recovery,sc2-def-oracle-paired-cover,sc2-def-oracle-nearby-stalkers,sc2-def-oracle-distant-stalkers \
  --out "$study/arena.json" --save-replays-dir "$study/replays"
```

In a seeded duel, `start_like` requests the reference scenario's observed starting town hall. An explicit start file for a comparison across builds takes precedence. Keep all played games. Compare variants only when `same_start` is true. False indicates a mismatch and null indicates missing evidence, including a reference in a different shard.

`mineral_defense_delta` subtracts the reference from the variant. Fewer workers lost and more minerals gathered are favorable. Mining uptime uses the order recorded by the game. Check the replay for the first shot, worker deaths before intercept, and whether the Oracle left or died. A held attack can still cost a mineral line. Check actual unit placement because the requested offsets can move on blocked terrain.

## When can miners safely return?

Use a training replay to choose a decision that rarely gets repeated. In 5212281 raiders visibly withdrew. An earlier Gather command on the saved frames leaves two questions open. Will workers actually mine sooner? What happens if the raiders come back while the main is still under attack?

The six synthetic drills in `tools/withdrawal.json` give Protoss, Terran and Zerg 12 workers per base. A Reaper attacks the main throughout. Three Marines attack the natural and leave at loop 56. In half the drills they return at 280. All end at 560. A stationary spotter helps the defender see the withdrawal. The spotter differs by race. Compare the same race and scenario across versions. These games isolate the decision and cannot count as exact matches to validation replays.

From the repository root, run the panel with the existing arena snapshots. The harness must include this catalog. Omit `--run` to freeze the current tree and inspect the plan. For a single drill use its exact ID in place of `all`.

```bash
arena="$HOME/sc2-local-arena"
old=candidate-c49149f149a388df51b1
new=candidate-5daf2006ba82dfee419e
plan=$(python3 -B tools/eval-loop/parallel_practice.py "$arena" \
  --baseline "$old" --withdrawal all --seed 5214327)
harness=$(python3 -c 'import json,sys,pathlib; print(pathlib.Path(json.load(open(sys.argv[1]))["snapshot"]).name)' "$plan/candidate-plan.json")
python3 -B tools/eval-loop/parallel_practice.py "$arena" --seed 5214327 \
  --baseline "$old" --candidate "$new" --harness "$harness" --withdrawal all --run
```

The run prints its directory before playing. Read `withdrawal.json` there, including the paths to both replays. Even with the same seed a spawn or a mining position may differ. The command reports an incomplete comparison in that case. Preserve both sides. Repeat with the same inputs and collect the run folders under a dedicated directory. Recompute across those runs with `python3 -B tools/eval-loop/withdrawal.py "$directory" "$old" "$new"`. It pairs observations in path order within a recorded start. Check the unmatched and excluded lists. Track how many pairs each scenario contributes. Baseline repeats reuse games to estimate variability.

The start includes map, seed, both halls, unit positions, worker orders and attack timing. The worker runner also checks the map, catalog, image and harness identity. Equal recorded starts can still diverge. Count visible Marines beyond 16 tiles separately from accepted retreat orders. Check for a Marine within 11 tiles after the return order. Visibility alone cannot tell us whether the tactical rule fired.

Track the original natural workers. Every four loops count workers within 11 tiles of the hall whose current order is mining. Integrate from loop 56 to 560. Check how often mining drops to zero after six workers resume. New captures also count these workers at the main, current mining orders anywhere and main workers mining near the natural. Older captures leave those fields unknown. A mining order can involve travel. Read both bases' worker deaths and the whole player's collected minerals alongside the order counts.

### Results on Dec 18

In `checks/withdrawal-1111/eight.json`, 72 SC2 games gave 17 matched pairs across two seeds. The other 38 games lacked a partner with the same recorded start. The candidate gathered 150 more minerals in total. Ten repeat pairs of the baseline differed by 25 minerals per pair on average in absolute terms. The candidate lost one more worker at the natural and six fewer at the main.

The next seed tested both spawns in 24 games. Seven pairs matched and ten games had no match. Both versions gathered 435 minerals in those pairs. Worker losses fell from nine to six, but natural mining time fell in six of seven pairs. In one ZvT withdrawal six Drones resumed at loop 232 instead of 324. By loop 400 all twelve had left the natural. Both games ended with 80 minerals collected. Review the orders and the other base before crediting an earlier restart.

An eight-game ZvT follow-up used the same seed and recorded worker movement between bases. Three pairs matched. In the return pair the old version lost three workers at the natural. The candidate lost three at the main. Read `routes.json` for the replay paths. In each withdrawal pair the candidate collected fewer minerals. These repeats share starts with the previous panel. Keep them separate.

Keep random practice as a control. Test predictions on fresh opponents and maps at equal practice budgets. Reserve validation for scoring. A drill can reveal an execution problem even when it adds no new validation matches. These results provide no reason to promote weights or infer a ladder gain.

### Where did the Gather order point?

A worker with an active Gather order near the natural can be walking to the main. In the ZvT example above, the replay shows all 12 natural Drones selected for Gather on main mineral patches. The orders do not identify the controller that requested them. Use `first_half_targeting_natural_loop` to see when at least six original workers were both nearby and targeting the natural. The target fields split the earlier local mining measure by destination. They include current mineral and return orders. Missing tags stay unknown. Older streams lack destination data and cannot pair with new captures. Neither measure proves delivery.

In a separate policy test, the opening recovery shortcut sent idle workers from two available lines to a single patch. This was reproducible with either hall listed first. It applied in the first two minutes, including the artificial start of these drills. We tried routing idle workers individually once two halls were ready. A second version retained immediate retries and batched compatible workers at each destination. We rejected both.

| Test on Acropolis | Matched pairs | Minerals before and after | Worker deaths before and after |
| --- | ---: | ---: | ---: |
| Individual routing | 8 | 690 to 465 | 12 to 10 |
| Preserve opening batches | 6 | 505 to 415 | 12 to 14 |
| Preserve batches on another seed | 3 | 160 to 95 | 3 to 7 |

The first two comparisons reuse controls. Their matched subsets differ. Keep the totals separate. See `checks/return-1127/{games,batch,fresh}.json` for the comparisons and paths to the recorded starts and replays. In 320 ladder replays with recorded defense sites, 53 showed a second completed hall by two minutes. Only 13 contained a decoded mineral Gather with a known selection in that early two-hall window. Those selections contained one or two workers. A missing selection is inconclusive. Before changing the opening again, verify the issued order's source in real games and test the same two-base situation later in the game.

## Two bases under attack

### Check when mining actually restarts

Start both sides of a two-base comparison with the same arena runner. The runner waits until the first 15 seconds have passed before spawning workers. The bot protects its initial patch assignments through loop 336. Running two mature lines during the opening can make a returning worker wait for that lock to expire. A later configured setup still takes precedence. Compare actual release loops, mining orders and positions. Keep earlier runs separate.

For each starting workforce, compare local and transferred workers in the two_base results. A pickup means a worker gained mineral cargo near the patches. A delivery requires consecutive observations of that load through a Return order targeting the working hall at the pickup site, then an empty worker beside that hall as collected minerals increase. The first_loop values are measured from combat release. A missing worker, a gap in observations or an unknown return target can hide a real delivery. Keep the game score for total mineral income. Older captures can lack delivery counts.

In the Dec 22 guarded crossing check, all workers started mining. Stopping one empty Probe at a full natural after combat release exposed a failure to choose another patch when the path to the vacant main was guarded. With the change the Probe delivered four local loads during the 25-second exercise. Both builds delivered three at the main with the crossing clear. This controlled check is separate from the ordinary raid pool. See checks/guarded-1842/report.md for the matched captures and limitations.

### Why this is the next experiment

In the Dec 18 study `checks/situation-study-2iw7b4ek`, 1,248 of 1,673 visits across 39 local games had a new type or detail. The same ten batches added detailed matches for only five ladder defenses with concurrent activity. In the full local history, just 46 of 2,122 such ladder visits had a detailed match and nine had matches in two or more batches. High novelty alone would give us little reason to practice this common weakness.

Use four checks in order.

1. **Find exposure gaps** in `curriculum.json`. Hold the population fixed and compare how many visits gained coverage. Record the game build, bot, matchup, opening, site and other demands. Compare a pro response only when the local threat and available options are similar.
2. **Inspect outcomes** in `contacts.json` and `redirects.json`. Review successes and failures together. A contact can look clean when the workers die a screen away.
3. **Check execution** in a paired drill. If a sensible order fails to reach the intended units, fix the layer that changed it. More examples of the same failed execution could train the model to avoid a valid choice.
4. **Measure transfer** on unused starts and in fresh games. Save the frozen identities, study path, accepted and excluded pairs, per-base losses, mining uptime and replay orders. Keep the original cases as regression tests. Use [the decision table](#decide-what-changes-next) to choose between engine work, prediction and policy training.

### Follow the workers after they leave

A worker can escape a sampled contact and die on the way to safety. Count local losses at the contact, then follow the selected workers by full tag anywhere on the map. Keep these measurements separate because they can include the same death. The replay shows the click and later position samples. It cannot tell us which tactical decision caused a death.

The Dec 18 study `checks/situation-study-2iw7b4ek` found 21 pairs of contacts in 15 ladder games. Fourteen pairs had zero local worker loss. In Z2 game 5213310 all four contacts showed zero. Yet 22 Drones received three different destinations at loops 17061, 17109 and 17157. Fifteen died within 30 seconds of the third order. Check their route before labeling this defense successful. Also inspect XC game 5211630, where 14 workers changed destinations and all survived the follow-up windows.

Rebuild just this part of a saved study using the arena and Python path above.

```bash
checks="$arena/eval-loop/runtime/checks"
study="$checks/situation-study-2iw7b4ek"
work=$(mktemp -d "$checks/follow-workers.XXXXXX")
python3 -B tools/eval-loop/worker_redirects.py "$arena" "$study" --out "$work/redirects.json"
```

On the verified local build, the reader checks Move orders anywhere from 10 seconds before to 30 seconds after a contact. A group has at least five workers. A redirect means an individual worker's next decoded Move destination changed by at least 18 tiles within 10 seconds of a group Move. The worker can be alone on that next order. Unknown selections can hide intervening commands.

| Population | Distinct workers within games | Killed within 30s of first qualifying order | Killed within 30s of any qualifying order |
| --- | ---: | ---: | ---: |
| Group moves | 265 | 15 | 46 |
| Redirects | 59 | 13 | 34 |

The two rows overlap. Repeated orders extend the observed time at risk. Report both follow-ups and the number of games. In this sample all 34 redirect deaths came from just three games. Only count complete windows. Check `excluded` and `incomplete_moves` before comparing studies. Replay hashes, player side, command availability and build matter. These records are useful for finding cases. They do not establish that changing destination is harmful.

### Check which build will play

Read `eval-loop/runtime/release/status.json` on the arena host. Remaining drill time counts completed batches. The scheduler can still choose more drills or a confirmation after that minimum.

While a coverage-v2 trial has no attempts, the release timer picks up new gameplay from committed main. Tooling changes keep the queued build. The worker claims fixtures under the publisher's lock, then releases the lock before launching SC2. Both builds stay fixed from the first claim, even when a job fails or scores zero valid pairs. Check `release/trials/runs/*/job.json` and `release/trials/events.jsonl` before interpreting a zero count. The promotion check still needs 48 verified pairs.

### Check the opponent opening before tracing a score change

Run this on the arena host from the repository root. The terminal prints the counts and the pairs whose scores changed. The JSON retains every selected pair, including unchanged wins, errors and replay paths.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
work=$(mktemp -d "$arena/eval-loop/runtime/checks/openings.XXXXXX")
python3 -B tools/eval-loop/trial_openings.py "$arena" --jobs 6 --out "$work/pairs.json"
```

To reproduce the first 42 pairs on Dec 18, append `--first 42 --baseline candidate-ce6f5fc7cc586d1bff84 --candidate candidate-8073f0381107b9521923`. Both score changes involved different openings. Against Chance, only the challenger faced a Command Center started on its natural at loop 890. Against Mulebot, only the baseline faced forward Barracks. Inspect both games before crediting a fix or diagnosing a regression.

The comparison uses the promotion sample unchanged. It checks production, early defenses and town hall starts in the first two minutes. A forward structure lies at least one third of the way toward our start along the line between spawns. Similar openings can still differ in timing, scouting, army orders and local threats. Missing evidence stays unknown. Our extra town hall starts use the shorter game’s end in each pair. A start can be canceled, built at home or never mine. Tracker coordinates include information the bot might not have seen. Check player vision before changing a policy.

Check `opponent_starts` even when there is no broad opening label. Each row records the start loop, structure, x and y through two minutes. This includes gas, supply, defenses and canceled construction. It cannot establish completed tech or mining. The `construction` comparison groups starts on the same loop, checks the order of the structure types and compares their tracker tiles. For a matching order, `loop_deltas` gives the candidate game start loop minus the baseline game start loop for each structure. An empty or truncated opening stays unknown. This comparison never changes the promotion sample.

In the first 21 valid pairs for candidate `8c00f222bbc9ec537a92`, 12 opponent construction sequences matched and eight also matched every tracker tile. Two pairs with similar opening labels differed in Extractor starts. Of three gains, the opponent changed from a Forge opening to multiple Gateways in one, built the same structures on different tiles in another and built the same sequence on the same tiles in the third. In the last pair, both opponents started two Refineries before the Barracks. Neither had a broad opening label. Check later engagements before attributing the gains to the challenger.

### Test a blocked natural

The early proxy defense is a worker tactic. It needs current vision of an SCV inside a qualifying unfinished foundation. Once a scout leaves, workers may continue an observed Move toward the foundation or an active attack on the same SCV while the route stays safe. A fresh attack requires current vision. Keep this separate from the learned loss forecast and from expansion spending.

The Dec 18 drill is in `checks/proxy-0940`. Frozen control `candidate-95deb64b56ad7839930d` and challenger `candidate-6af7a4d09b92c22d3ea3` used the same scripted opponent on AcropolisAIE. It sends one SCV, starts a Command Center on our natural at loop 885 and never replaces a dead builder. Both starts were checked for P2, T2 and Z2. Each game ended at the planned loop 3320. See `outcomes.json` and the saved replays under `drills`.

| Entry | SCV killed from southeast | SCV killed from northwest | Control completion |
| --- | ---: | ---: | ---: |
| P2 | 1205 | 1200 | 2485 |
| T2 | 1219 | 1173 | 2485 |
| Z2 | 1355 | 1754 | 2485 |

All times are game loops. In four of six pairs the challenger had a lower mineral collection rate at loop 1120. The other two tied. No challenger lost a worker to the opponent. None started another town hall by the cutoff.

### Follow a blocked expansion through recovery

The six-minute follow-up paired nine games per snapshot on one Acropolis start. The scripted opponent left the foundation, sent one replacement SCV or canceled. Compare the saved games from the repository root.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
root="$arena/eval-loop/runtime/checks/recovery-1000/dense"
for mode in abandon replace cancel
do
  python3 -B tools/eval-loop/expansion_recovery.py "$root/$mode" "$root/fog-$mode" 1 2 3
done
```

Each folder holds the opponent script `fixture.py`, numbered replays in `in` and matching player captures from `observe_workers.py` in `out`. Verify the requested seed and bot snapshots in the match records. The reader checks the opponent script, map, players, build, starting bases, first foundation, duration, sample schedule and replay hashes. Capture from loop zero and sample every loop during the first second of construction. A 16-loop stride missed a six-loop SCV sighting. Later times are sampled. `first_run_end` ends the initial sequence of positive samples. A gap can hide movement or attacks.

The first enemy Command Center finished twice with `candidate-6af7a4d09b92c22d3ea3` and once with `candidate-bd6cbe91c1283bd977df`. Both original misses cleared in the rerun. T2 then missed a brief sighting in the unattended case. All 18 games showed a worker gathering from a local patch followed at the next sample by a mineral return to the new hall. This establishes an order, not a deposit time. Keep the opening with each result. In the Z2 cancellation pair the later Hatchery followed a Roach Warren, reversing their earlier order. All games ended at the time limit. Repeat with new spawns and supporting fire before drawing a ladder conclusion.

### Check a worker route under player vision

Use the same follow-up time for both arms. In the first 38 eligible pairs of the Dec 18 trial, the baseline lost 138 of 664 redirected workers within 30 seconds of their first redirect. The challenger lost 88 of 502. Restricting each pair to follow-ups ending by the shorter game changed that comparison to 96 of 544 and 86 of 496. Nine pairs lost fewer workers, ten lost more and 19 tied. These games give little evidence of a consistent survival improvement.

Run from the checkout on the arena host. Pin the trial before the evaluator rotates to a different build. Keep the local trial sample separate from the ladder contact study.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
work=$(mktemp -d "$arena/eval-loop/runtime/checks/vision.XXXXXX")
mkdir "$work/out"
python3 -B tools/eval-loop/trial_redirects.py "$arena" --first 38 --jobs 8 \
  --baseline candidate-ce6f5fc7cc586d1bff84 --candidate candidate-6897270041d527a7ab0d \
  --out "$work/trial.json"
python3 -B tools/eval-loop/worker_vision.py stage "$work/trial.json" "$work/in" 258781761 231582431 227510973
podman run --rm --network none -v "$work/in:/input:ro" -v "$arena/maps:/maps:ro" \
  -v "$work/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py /input /maps /out --wire
python3 -B tools/eval-loop/worker_vision.py report "$work/trial.json" "$work/out" "$work/review"
tool="$PWD/tools/eval-loop/worker-routes.rktl"
racket -f "$tool" < "$work/review/2.json" > "$work/check.json"
(cd "$arena/snapshots/eval-loop/candidate-6897270041d527a7ab0d" &&
  racket -f "$tool" < "$work/review/2.json" > "$work/control.json")
```

For ladder games use a new work directory. Stage with `observe_workers.py --stage --redirects "$study" "$arena" "$work/in"` and run the same capture. Supply `"$study/redirects.json"` to the report command and select a ladder match ID instead of 2. Use fresh captures with full wire history. A group Move can have different individual targets. Compare the active order before each change with the observation one loop after its previous command.

The second local game is T2 against RustyNikolaj. At loop 22973, 27 SCVs received a Move toward the remaining base. The sieged Tank had disappeared from vision. Join `exposed` to input rows by index, then to workers by index. Deduplicate tags per click because one order can participate in two redirects. The trial checker flagged zero of those 27 routes. With recent siege sightings enabled the checker flagged all 27. Worker routing now keeps the last known firing range for up to two volleys, subject to the world model clearing the sighting. Workers can still move outward.

This replays a route check against opening terrain and recorded observations, with four-loop samples for the preceding 96 loops. It does not simulate different movement, guarantee another exit, reconstruct the whole game state or estimate lives saved. Check the next emitted orders and measure time to resume mining before promotion.

### Test the defenders separately

A home-defense squad can have units at both bases. Test whether guards at the assigned base receive orders while the camera is on the other fight. Inspect the final clicks as well as the tactical requests. In the mixed worker and army test the bot requested attacks at x=36 and x=72 but issued one at x=54. Both groups lost their intended destinations. Keep the two locations separate while preserving the shared minimap cooldown. With only one legal click the primary defense goes first.

To reproduce the controlled experiment, pin both versions and the catalog. Run this on the arena host. The command writes a plan and checks the frozen sources. Add `--run` to execute both versions in SC2.

```bash
python3 -B tools/eval-loop/parallel_practice.py "$arena" \
  --baseline candidate-f755e6894105e873b274 --candidate candidate-67087c25f5ba1e965240 \
  --harness candidate-25d0dc6c4711d8b02ded --seed 5207786 --start 33.5 138.5 \
  --guard sc2-def-dual-tvz-5
```

Choose a scenario from `tools/parallel-guards.json`. The ground guard drills have 12 workers at each base. The four-Ling and five-Ling variants also change where the units start. Compare within a single variant. Require both attacks, matched spawn, matching setup and identical start loops. Keep unmatched games as diagnostics. The regular comparison excludes mismatched starts.

### Can workers resume mining while both halls take fire?

The nine synthetic air drills use one Mutalisk per base, 16 workers at the main and eight at the natural. Each race also has one flying support unit at the main. Set `arena` as above and `baseline` to the snapshot you want to compare against this checkout. Run each attack schedule separately.

```bash
for target in halls switch workers
do
  python3 -B tools/eval-loop/parallel_practice.py "$arena" \
    --baseline "$baseline" --seed 8282 --start 33.5 138.5 \
    --guard "sc2-def-dual-air-p-$target" --run
done
```

Replace `p` with `t` or `z` for Terran or Zerg. The setup waits until at least game loop 2,700 to exercise the bot after its opening. The clock advances in an isolated lobby without a played build order. All fights last 1,120 loops. The attackers focus the halls throughout `halls`, switch to worker pursuit at loop 560 of `switch`, and pursue workers throughout `workers`.

Check both sites in `two_base`. The `accepted_targets` counters separate direct orders on a hall or worker from an approach to a hall or a search for unseen workers. Count accepted orders separately from damage. A hidden worker can survive while gathering nothing. Compare minerals gathered, actual worker losses, mining uptime and pauses after moving. Exclude pairs with different starting worker positions, mining orders, target patches, setup times or spawns even if the seed agrees. A gain against hall attacks alone is insufficient to promote a change.

### Inspect guard orders

Read `comparison.json` first. After a run, set `pair` to the directory printed by the planner. The following command accepts one or more arm directories and prints one JSON object per replay.

```bash
python3 -B tools/eval-loop/guard_orders.py "$pair/baseline" "$pair/candidate" > "$pair/orders.jsonl"
```

Check `first_local`, `simultaneous`, `joint_orders` and the raw destinations. Times are relative to setup. A joint order selects guards born at both lines. A local order targets the nearer hall's side of the map or a unit born there. This is an approximation. Check the actual points for clicks between bases. The window ends just before the last original attacker from either line dies, or at the drill end if both waves have survivors. Surviving units can move away. Unknown selections can hide orders. Use `group_orders.py` for the full game, including legitimate regrouping after one wave dies.

### Which layer changed the order

The registry identifies the threatened halls. Squad micro checks local attackers and keeps eligible guards near their own line. It can also send idle guards to an off-camera breach while another group is fighting on camera. The attention controller gives the secondary destination lower priority and keeps the existing control group, cooldown and event costs.

Two independent steps could undo that assignment. First, combining point orders by squad sent mixed defenders to the midpoint. Second, even after preserving a distinct target, the small-group pass could merge three guards at each base. The regression test reproduced two targets at 48 and 72 becoming a single order at 60. The batcher now separates the support click in both passes. For six or seven combat units the existing small-army rule also accepts two separate home-defense point attacks covering the full army more than half a viewport apart. A lone three-unit order can still be deferred without earlier batch credit. Check this explicitly if a replay shows no orders.

### Replay checks on Dec 18

All games used Acropolis. In three baseline starts of the harder Terran drill at seed 5207786 the bot sent all six Marines toward the main. SCV losses ranged from one to seven. With only the first merge corrected, `candidate-ba853858a13744225d01` sent them between bases in all three starts. With both corrections, each group of three received its own attack order five loops after setup in all three starts. The main target was (30, 135) and the natural target was (30, 111). One later order at +165 still selected both groups. The three trials lost four, one and two SCVs. Their setup loops were 68, 76 and 76 against 72 in each baseline game. None qualifies as a paired outcome.

The easier Terran trial issued no detected local orders during overlap and lost no workers. Both Protoss trials issued simultaneous local orders but also had a later joint move. These three starts also differed from the baseline. To repeat the checks, use the command above with `sc2-def-dual-tvz-4`, `sc2-def-dual-pvz-4` and `sc2-def-dual-pvz-5` in addition to the three repetitions of `sc2-def-dual-tvz-5`.

With the same seed in `sc2-def-dual-zvz-4` and `sc2-def-dual-zvz-5`, the trial never combined Queens during overlap. In the four-Ling variant one Drone died, one Ling survived and natural mining uptime was 34.6%. In the five-Ling variant the Queens got simultaneous local orders at +5, all Drones survived and both waves died. Both trials began at 76 against 72 in the controls. Keep the four-Ling case open. Check the first natural response at +25 and the surviving Ling before drawing conclusions.

### Check on four more Terran starts

Repeat the same five-Ling command once for each seed below. Keep every result, including a plan that exits with an excluded comparison. The guard reader can inspect both completed replays even when the ordinary comparison excludes them. These seeds have now been used.

| Seed | Setup loops, control and trial | First simultaneous local orders in trial | SCVs lost, control and trial | Eligible |
| --- | --- | --- | --- | --- |
| 5207792 | 72 and 76 | +5 | 4 and 2 | No |
| 5207793 | 72 and 72 | +5 | 2 and 2 | Yes |
| 5207794 | 72 and 76 | +5 | 1 and 2 | No |
| 5207795 | 72 and 72 | +45 | 2 and 1 | Yes |

The control issued no simultaneous local orders on these four starts. Joint orders fell from ten to zero on 5207793 and from eight to one on 5207795 while both waves had survivors. In the two eligible comparisons, the main and natural mining uptimes rose from 77.4% and 46.8% to 86.1% and 64.5% on 5207793 and from 71.6% and 54.9% to 72.3% and 61.4% on 5207795. The control left two Lings alive in the latter game. The trial cleared both waves in both games. Check why the first local clicks were delayed on 5207795 and whether the joint focus fire at +229 was appropriate. Two pairs on one layout give little evidence about general worker survival or ladder strength.

### Mixed Protoss attacks

The training selection linked ZvP game 5208076 at loop 15403 to 5207718 at 12607. The first had three Stalkers at one site and two Adepts with a Zealot at the other. The second had the same split with extra units. The first lost eight and three Drones. The second lost five and one plus a Hatchery. These attacks are useful for testing which site gets attention.

Use the two ZvP cases from `tools/parallel-guards.json`. Each has two Queens and 12 Drones per base. Swap which wave attacks each base. The attackers come from the first game. The guards, worker counts, map positions and attack orders are controlled. The games had different supporting units, buildings and terrain.

```bash
arena="$HOME/sc2-local-arena"
harness=candidate-d0a9b3a4f12c228603ff
for site in main natural
do
  python3 -B tools/eval-loop/parallel_practice.py "$arena" \
    --baseline candidate-f755e6894105e873b274 --candidate candidate-67087c25f5ba1e965240 \
    --harness "$harness" --seed 5207718 --start 142.5 33.5 \
    --guard "sc2-def-dual-zvp-$site" --run
done
```

Run the guard reader above on each output. The Dec 18 results below use the same arena runner and guard catalog for both arms. The control predates the changes to local orders and the trial includes them. The table lists Drones lost at the main and natural respectively.

| Seed | Stalkers at | Start loops | Control | Trial | Eligible |
| --- | --- | --- | --- | --- | --- |
| 5207718 | Main | 72 and 72 | 2 and 3 | 5 and 1 | Yes |
| 5207718 | Natural | 76 and 76 | 4 and 1 | 6 and 6 | Yes |
| 5207719 | Main | 76 and 76 | 0 and 3 | 1 and 6 | Yes |
| 5207719 | Natural | 76 and 72 | 0 and 4 | 3 and 3 | No |

The second seed used the opposite spawn at 33.5, 138.5. In every eligible pair the trial issued local orders at both sites on at least one shared tick and the control never did. The trial still lost 25 Drones versus 13. In the worst pair, the trial's first local main order came 33 loops after setup versus one loop for the control. Both waves still had survivors at the end. Inspect which targets the Queens could hit, when workers left and how long mining stopped. A count of simultaneous orders alone would reward the worse result.

A separate check used snapshot `candidate-c992ca6fe6c3b83a04fc` with the current bot source against the same historical control. The first seed used both waves. Two further seeds checked Stalkers at the natural after a start mismatch. The cumulative result was 24 Drones lost versus 23 across three eligible pairs. The control won one of the three drills and the current bot won none. There is no consistent worker advantage in this small sample.

| Seed | Main spawn | Stalkers at | Start loops | Control | Current | Eligible |
| --- | --- | --- | --- | --- | --- | --- |
| 5207720 | 142.5, 33.5 | Main | 76 and 76 | 2 and 9 | 2 and 8 | Yes |
| 5207720 | 142.5, 33.5 | Natural | 72 and 76 | 4 and 3 | 5 and 1 | No |
| 5207721 | 33.5, 138.5 | Natural | 76 and 76 | 1 and 2 | 3 and 3 | Yes |
| 5207722 | 142.5, 33.5 | Natural | 72 and 72 | 6 and 3 | 4 and 4 | Yes |

The replays, per-base orders and comparisons are in `checks/proxy-1142` under `paired`, `mirror`, `latest`, `fresh5207721` and `fresh5207722`. The first four runs in `games` lack saved setup loops and are excluded. These drills do not contribute to ladder ratings.

### Check the weapon before pulling a guard back

On Dec 18 we replayed three ZvP pairs from the mixed attack study under player vision. The Queen was sometimes at full health, backing away while a Stalker closed on Drones. The kiting decision compared the Stalker's six-tile weapon with the Queen's eight-tile air weapon. Her ground weapon reaches five tiles. Squad micro now compares against the weapon for the visible target and still gives ground at point-blank range. The air and close-contact controls are in `tests/squad-micro-test.rkt`.

**How to rerun the comparison**

Use the frozen arena snapshots on the training host. Change the seed for new evidence. Switch the start to 142.5 33.5 for the opposite spawn. The runner prints a directory for each drill. Inspect `comparison.json` and both `arena.json` files. Keep excluded pairs in the record.

```bash
arena="$HOME/sc2-local-arena"
for site in main natural
do
  python3 -B tools/eval-loop/parallel_practice.py "$arena" \
    --baseline candidate-c992ca6fe6c3b83a04fc --candidate candidate-a6315644d178c0aca329 \
    --harness candidate-809a6518a39a2cdaf958 --seed 5207733 --start 33.5 138.5 \
    --guard "sc2-def-dual-zvp-$site" --run
done
```

The two bot snapshots differ only in `lib/tactics/squad-micro.rkt`. Both use the same test runner. The original warmup let workers switch patches before the attack. Even with the same spawn and setup loop, two of the three previous current-bot comparisons had different worker positions. Treat the earlier 24 versus 23 worker total as a diagnostic only.

That experiment waited until at least loop 20 to spawn workers in a fresh two-base drill. It gave them eight loops to start mining, as in the withdrawal drills. The runner records each worker's position, active ability and target coordinates at setup. Comparing these fields excludes unequal starts even when the clock matches. With a 48-loop warmup all eight pairs from seeds 5207729 through 5207732 failed this check. With eight loops, six of eight pairs from 5207733 through 5207736 passed. Do not pool results from different warmups.

**What changed in the fights**

Read each pair as control followed by trial. A cooldown reset is an observed rise in a guard's weapon cooldown between consecutive samples. Count it at the guard's starting base. The count measures weapon use. It cannot establish a hit or attribute a kill.

| Seed | Stalkers at | Queen cooldown resets | Drones lost | Drill result |
| --- | --- | --- | --- | --- |
| 5207733 | Main | 50 to 81 | 8 to 6 | Both lost |
| 5207733 | Natural | 63 to 80 | 4 to 4 | Loss to win |
| 5207734 | Main | | | Excluded, workers differed |
| 5207734 | Natural | 72 to 77 | 7 to 5 | Loss to win |
| 5207735 | Main | 68 to 86 | 5 to 9 | Both lost |
| 5207735 | Natural | 69 to 80 | 8 to 7 | Both lost |
| 5207736 | Main | | | Excluded, workers differed |
| 5207736 | Natural | 60 to 86 | 8 to 7 | Both lost |

Across the six eligible pairs, cooldown resets rose from 382 to 490. Drone losses fell from 40 to 38. Neither version had active mining orders in the second ten-second window. Inspect seed 5207735 at the main first. The trial fired more often but lost two extra Drones at each base. Check worker routes and target choice before tuning the retreat distance. This sample only covers one map and one attack pattern with the bases swapped.

See `checks/queens-1156/results.json` and the matching `run<seed>` folders. The `verify` and `end` folders contain four replay checks from 5207733 at the natural and 5207735 at the main. Include the terminal observation at loop 484 to count the last volleys. The release trial and the competition bots use separate builds.

### Did the bot move the workers before they took damage?

A Drone can have a Move order when it dies even if the bot issued no command as it started moving. Check the preceding pause. In the earlier seed 5207735 trial, all five casualties at the natural lost health as they resumed moving. Four had no player command in that interval. The fifth had no confirmed Move selecting that worker. These observations cannot identify the cause of the movement.

Use the instrumented runner for both arms. This command checks the experiment plan on the arena host. Add `--run` to play. The candidate tests a camera change that we rejected.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
python3 -B tools/eval-loop/parallel_practice.py "$arena" \
  --baseline candidate-a6315644d178c0aca329 --candidate candidate-324fd5485e6968326533 \
  --harness candidate-f16a4c5658d9a0450afa --seed 5207737 --start 33.5 138.5 \
  --guard sc2-def-dual-zvp-natural
```

Set `pair` to the printed directory after playing. Inspect `comparison.json` for unequal starts before comparing outcomes.

```bash
python3 -B tools/eval-loop/guard_orders.py "$pair/baseline" "$pair/candidate" > "$pair/orders.jsonl"
```

* In `outcomes`, read `pauses_after_move` by starting mineral line. Each pause begins at the first sample with no active order following Move. `hp_drops` sums observed health and shield decreases between idle samples. `exit_hp_drop` covers only the interval ending at the next order. Open pauses and missing workers have no exit measurement. Sampling can miss short orders or damage between observations.
* `worker_resumes` covers the entire drill. Older reports without pause data return null. For each return to Move, inspect commands after the last idle sample through the next sample. `selected_move` requires a decoded Move selecting that worker. `other_or_unknown` includes unrelated commands and uncertain selections. `no_command` means the replay recorded no command or target update by this player during the interval. An earlier order may still take effect.
* In `damaged_workers`, each worker appears once at its first return to Move with a health or shield drop. The tag is the replay's low 32 bits. Times are relative to setup. A kill requires a later tracker death credited to the opponent by the end of the drill. Missing kill evidence cannot establish survival.

**Dec 18 camera trial**

We tested keeping nearby workers in view on a defense camera jump. Of ten pairs on one map, seven started with matching workers. The original won four and lost 42 Drones. The camera change won three and lost 43. Both had 134 recorded camera displacements of at least 12 tiles between successive player camera updates during the fights. Neither restored mining in the second ten seconds. We kept the original scheduler.

For diagnosis we replayed all 20 games under player vision, including unmatched starts, every four loops through loop 480. Both complete mining windows matched the live counts at each base. We counted 1,082 returns to Move after a pause. A matching Move was recorded for 925 of 968 returns without a health drop and 8 of 114 with a drop. Of the latter 114, 70 had no command and 36 had other or uncertain commands. Counting each worker once per game, 110 took damage as they resumed and 53 later died to the opponent. Test whether workers can leave before contact. Check when a safe route existed, which workers the camera could select and when a matching command was sent. Keep the other base's losses and mining in the comparison.

Evidence is in `checks/escape-2044` under the evaluator runtime. See `comparison`, `resumes-escape-2044.json` and `resumes-verify.json`. Two fresh control drills at seed 5207741 verified live reporting in both attack orientations. They are outside the 20-game analysis.

## Test two worker defenses from one fight

When matched duels drift before a late decision, run this short SC2 drill
with two compiled snapshots. It uses the local arena's Acropolis map and
Podman image. Keep output in an arena checks directory. Run once with the
battery and once without it, then reverse the snapshot arguments to check
for an effect of run order.

```sh
python3 -B tools/eval-loop/branch_drill.py "$baseline" "$candidate" \
  --seed 789 --lings 22 --no-battery > "$out/branch.json"
```

This is a separate single-player fixture. Twelve Probes, two Stalkers
and an Adept defend the main against ordinary Zerglings. The harness
commands the visible pack to attack the Probe closest to its center.
If the pack cannot detect that Probe, it attacks toward the original
Nexus position. Check `raid_fallback` in the trace for this case.
The enemy has no speed research. Use the two-player arena to check
speed, other upgrades and transfer. The controllers run without macro.
They see the warmup, but the fixture owns the initial mining assignments.
Only emitted unit orders go to SC2. The controllers keep their camera,
selection and budget state internally. This drill cannot validate camera
motion on the wire.

For a Reaper raid, run two Adepts and 18 mining Probes with a Pylon and
Shield Battery. Eight Reapers approaching together can kill the guards
before the workers join the fight. Add `--split` to put one Reaper at the
workers at release, or `--flank` to turn the approach of the main group.
Each visible Reaper attacks the nearest Probe or Adept. The formations
use offsets from the Acropolis two-Adept defense recordings. This fixture
uses its own mining warmup and attacker policy.

```sh
for seed in 789 1155284125; do
  python3 -B tools/eval-loop/branch_drill.py "$baseline" "$candidate" \
    --seed "$seed" --reapers 7 --split --flank --from-release --horizon 560 \
    > "$out/reapers-$seed.json"
done
```

Check `status`, `first_order_change` and `first_observed_change` before
attributing a result to the candidate. A verified run with identical
orders measures repeatability. Compare surviving guards, workers and
minerals after the first change. An enemy leaving vision can reduce
`visible_reapers` without a kill.

To test a ranged raid, run the same two builds as Terran. Sixteen SCVs
and two Marines defend the main. The first command keeps all visible
Adepts attacking. The second orders each visible Adept back to its spawn
point while its health plus shields are at or below 70. The others focus
the worker nearest their own center. A recovering Adept can rejoin. The
threshold controls this experiment.

```sh
python3 -B tools/eval-loop/branch_drill.py "$baseline" "$candidate" \
  --seed 1873013 --adepts 3 > "$out/committed.json"
python3 -B tools/eval-loop/branch_drill.py "$baseline" "$candidate" \
  --seed 1873013 --adepts 3 --withdraw-hp 70 > "$out/withdraw.json"
```

The scripted opponent can order only visible units. Losing sight of an
Adept does not establish a kill. Inspect `raid_orders` to check that a
withdrawal actually occurred. Follow the same tags in `scvs`, `guards`
and `raiders`. Enemy orders and cooldowns may be missing under player
vision. Use the friendly cooldown changes and the observed damage to
check a shot. The script issues the raid much earlier than in a normal
game. Check the influence of opening mining rules before drawing a
conclusion about a ladder loss.

### How does initial positioning affect survival?

Use `--from-release` to measure 400 loops from the appearance
of the attackers. Passing the same build twice gives a control even
when it never changes an order. Require matching traces for that control.
Change one setting between runs, then check both spawn directions.

```sh
for formation in front split side behind; do
  python3 -B tools/eval-loop/branch_drill.py "$baseline" "$baseline" \
    --seed 1873013 --adepts 3 --shade --guards-first --from-release \
    --guard-start "$formation" > "$out/$formation.json"
done
```

The default puts both Marines four tiles toward the approach. The other
starts put one on each flank, both beside the Command Center or both
behind it. Check actual `guards` positions at elapsed zero. SC2 resolves
collisions at spawn. Compare the first damage taken, first volley,
guard survival, surviving workers and income. Repeat with seed 1155284125
and remove `--guards-first` to test an attacker that ignores the guards.
Use `--horizon 960` to follow the fight for the duration of the E03
defense drill. Measure both builds over the same window. A worker alive
with one health at loop 400 can die before it returns any minerals.
Check `scvs` and the mineral bank again at the end.

### What happens when the attackers focus the defenders?

Add `--guards-first` to either Adept run. Each attack order targets the
nearest visible Marine to the pack's center while one is available. The
pack then switches to SCVs. Check when each guard takes damage, when
the next shot lands and when the workers come under fire. If no Adept
actually retreats, runs with and without a withdrawal threshold may be
identical. Count that response once.

### Did a shade change the retreat direction?

Run the same Adept commands with `--shade`. The raiders cast Psionic
Transfer at release. Their shades cross the mineral line while the
Adepts attack. At 112 loops after release the script orders visible
Adepts to cancel, then resumes the normal raid. This timing is a drill
setting. The fixture does not test a completed teleport.

Check `shades` and `raiders` separately in the trace. Compare the movement
of reloading defenders when the shades pass behind them. A shade can
signal a future threat to workers. It cannot hit a defender. Look for a
step toward the attacking Adepts that exposes a defender to another shot.
The [controller test](../../tests/squad-micro-test.rkt) compares this
with a real melee unit behind the same defenders and a grenade nearby.

The runner repeats the cast from the start of the raid. For traces
covering loop 256, check for ability 2594 at that loop and follow the
shades on the next observations. Add `tick` and `elapsed` for the loop.

### Did one step interrupt fire?

To test whether a specific step interrupted fire, append `--omit-moves`
to either Adept command. For each Marine-only Move in the measured
window the runner restarts twice. It removes only that order, replays
later friendly orders unchanged and lets the scripted attackers react.
The prefix must match the recorded observations and command results.
A clock, state or command mismatch fails the replay.

Read `omissions.before` and `omissions.after` separately. Add `elapsed` to
`tick` to locate each Move. Use only verified trials. Short windows and
windows with rejected orders have no score. For a rejection, inspect
`rejection.orders` and `rejection.offset` in loops since the Move.
Compare `original` and `omitted` over the next 28 loops.
Each entry in `cooldown_rises` gives
loops since the Move and the shooter's tag. Check visible health and
shields on matching enemy tags, worker losses and Marine health. A
cooldown rise can precede damage. The `branch` observations include the
engagement, target order and attacker response. These windows can
overlap. Never sum shots across them or assume a live controller would
issue the same later orders. Test a proposed rule in fresh paired fights.

### What does the comparison verify?

The baseline plays without interruption. SC2 restarts the seeded game
for the candidate and for a replay of each recorded command stream.
The runner rebuilds the fixture and checks the original spawn, warmup,
clock and common orders before each comparison. Every four loops it
compares the mineral bank and visible player units, including positions,
health, shields, weapon cooldowns and orders. The repeats must match the
scripted attacker's orders, fallback flag and rejected commands. Hidden
engine state is unobserved.

Use reports marked `replay=restart`. Older quicksave reports can repeat
the same error in both runs. In an Adept raid the Marines' retreat at
loop 152 was accepted after loading but the Marines remained stationary.
With uninterrupted play the Marines moved by loop 156. Rerun affected
comparisons before using them to select a controller.

By default `tick` marks the first different order. With `--from-release`
it marks the start of the raid. Add `first_order_change` for the first
different command, or `first_observed_change.elapsed` for the first
different sampled state. Check `changed_tags` and `minerals_changed` before
attributing a loss to the first command. A null result means every sampled
state matched. Another command may have intervened before a delayed
difference. The two controllers keep making decisions throughout.

* Use only `status=verified` to compare outcomes. This means both
  recorded command streams reproduced the checked state, even if the
  bot made mistakes. Inspect `trace.before` and `trace.after` for
  rejected orders and follow the affected tags in `probes`.
* `unchanged` means the runner found no different order. Change the
  situation before collecting more repeats. A mismatch invalidates
  the comparison, including any partial score.
* Compare surviving workers, remaining visible attackers and minerals
  gained since `start`. Check whether the fight is still active.
  Different launches can produce different openings even with the same
  seed. Compare arms within one save and report separate starts.

## How many miners can actually fight?

Start economic workers at a real town hall with eight mineral patches
and two geysers. Use `use_main_base` for a defending line or
`use_p2_main_base` for the opponent's line. Keep field workers for
specific jobs such as scouting, repair and attacking. Rebuild the
catalog with drill_catalog.py and check the configured worker counts.
Then check the owning player's `mining_line` at release. These drills
assign mineral gathering and leave the gas sites available.

Generate six Probe rush defenses per race. Use Zerg, Terran or Protoss for
the defending side. Each set covers both Acropolis spawns, two attacking
worker counts and an opponent that moves between swings.

```sh
python3 -B tools/eval-loop/worker_rush.py "$out/rush" --race Zerg
```

Run the two frozen builds with the same arena seed and separate output and
replay directories. Add these arguments to each sc2-tactics-arena.py run.

```sh
--scenarios "$out/rush/cases.json" --start-file "$out/rush/starts.json" \
  --mode duel --opponent dummy --map AcropolisAIE.SC2Map --suite all \
  --race all --duel-seed 3841138153 --step-size 4 --capture-inputs
```

In the worker_exits.py report below, use `matched_totals` for pairs with
identical recorded setups and verified local mining at release. Check
`approach_differences` separately. The two games can still diverge before
the first hit. With captured weapon data, `worker_contact` counts each
worker once if any visible opponent worker is within its weapon range
plus both radii. Compare their combined health and shields with the
whole line. Cooldown, orders and blocking can still prevent a hit.

For a repeatable Zerg defense, restart SC2 on the same seed. Run each
snapshot first in turn. Repeat with 14 attackers and check the recorded
spawn before comparing sides.

```sh
python3 -B tools/eval-loop/branch_drill.py "$baseline" "$candidate" \
  --probes 15 --seed 789 --from-release --horizon 760 > "$out/rush-15.json"
```

Every branch drill requires eight patches and two geysers at the main.
At release each worker must be gathering from a local patch or returning
minerals. Inspect `mining_line` for the split. The 16 Drones face Probes
that retarget the nearest visible Drone each step. The restart check
verifies observed states and command results. Visibility can disappear
when the last defender dies. Use the duel runs to measure enemy losses.

## Did injured workers actually escape?

Run the same mineral-defense catalog and seeds on both builds with
`--capture-inputs`. Keep the replays directories beside each arena.json.
From the repo root, with the protocol bindings on the Python path, run

```sh
PYTHONPATH="$HOME/sc2-local-arena/pylibs:$PYTHONPATH" \
  python3 -B tools/eval-loop/worker_exits.py \
    --before "$baseline"/*/arena.json --after "$candidate"/*/arena.json \
    > "$out/worker-exits.json"
```

Check `skipped` first. A retry can start on the opposite side even with
the same seed. Different recorded upgrades also exclude a pair.
Compare survival, minerals gathered and economic passes
in matched pairs. A harvest or return order at the end doesn't prove
the worker delivered minerals.

Check `mining_restarts` for each original worker's first accepted Gather
after an accepted Move during the drill, including uninjured workers.
`move_after_loops` measures the gap to the next accepted Move. Missing
means no further Move was observed before the drill ended. Queued
requests are excluded. Compare short gaps with damage timing and total
income. An early turn can save a worker or interrupt a safe return.

For each original worker, inspect the first observed drop in health plus
shields or disappearance. The report records the first accepted Move or
Gather within 24 loops and displacement 20 loops after that command when
the observation exists. A response of `none` can include a worker already
moving or fighting. A Gather can be ordinary mining. Check the target,
next command and loss time before attributing an escape to mineral walking.

Follow injured workers through the next fight. `workers_ordered_back_to_attack`
counts original workers given an accepted Attack after an accepted Move or
Gather following first damage. `workers_ordered_back_without_shields` counts
those with at least one such attack at zero shields on a unit with positive
shield capacity. Both counts include returns after the 24-loop response window.
Each worker counts once per drill. Inspect `first_attack_after_exit` and
`attack_without_shields` for the command loop, last Move or Gather, health,
shields and active order. The report also gives the center distance in map
tiles to the nearest visible enemy and the nearest completed, powered
Shield Battery with energy. A visible enemy can be a building. Proximity
alone does not show weapon reach, healing or the intended target. A worker may have been assigned ordinary mining or a new fight.

Read each worker's `returns` in order. A return starts with an accepted
Attack after a Move or Gather. Repeated Attack commands count once until
the next accepted Move or Gather (`exit`), disappearance (`lost`) or
last observation (`capture_end`). Each observation precedes commands on
that loop. An exit can still show damage or a new weapon cooldown.
`observed_attack` records the first subsequent observation with an active
Attack order. A rise in weapon cooldown suggests the worker swung.
It cannot confirm damage dealt or identify a target. A drop in combined
health and shields is recorded separately. A disappearance alone gives
no measurement of the final hit.

Compare `lost_during_return` with `lost_after_return_exit`. The latter
counts workers lost after the last exit, even much later. Check the gap
between that exit and the loss before blaming the attack. Inspect
`before_loss` for the last visible health, order and enemy distance.
`lost_without_worker_attack_order` counts losses where no friendly worker
on the whole map showed Attack in that observation. In multi-base drills
check the local group in the recording. An active order alone cannot
establish that anyone was in range.

Use `line_at_enemy_count_change` to separate the approach from the
cleanup. Each entry gives the first observation or a change in visible
enemy counts by unit type, with worker count, combined health and shields,
Attack orders and harvest orders across the map. For a Zergling raid,
find the first drop from eight or more visible Zerglings (unit type 105)
to fewer than eight. This is where the mining reserve can change. Compare
how many workers each side had left at that point and how many it lost
afterward. Check the actual order change on the same inputs. An enemy
can leave vision, and the controller may count only nearby attackers.
A change in visible numbers alone proves neither a kill nor a decision.

Before crediting a reactive change, check `approach_differences`. For
each pair, the tool compares the release loop, elapsed time to the first
injury or disappearance, and the first elapsed loop where worker states
differ. It compares exact positions, health plus shields and first order
abilities as a group, ignoring tags and enumeration order. Small position
differences count. Identical worker states alone cannot establish equal
enemy positions, targets or controller state.

For an isolated one-base raid, set `paired_mining` to true in both copies
of the scenario. In paired drills with upgrades, the runner waits until at
least loop 128 to spawn workers. With a four-loop step, ordinary on-time
starts issue Gather at 132 and begin combat at 144. Late research can still
shift the start. Paired mining uses a shorter warmup and captures patch assignments,
both armies and the dispatch loop. The report flags differences and setup
errors. Keep these runs separate from the default warmup. Totals retain
all pairs with the same scenario, seed, spawn and protocol, including
pairs where the approach drifted. Repeat the unchanged bot to measure
variation before interpreting small differences.

### Did workers deliver minerals after the escape?

In each arm of the worker exit report, read `mining_by_origin`. Assign workers to
the nearest starting hall in two-base drills. Other drills use one group named
`all`. Workers keep that assignment after a transfer. Divide `idle_loops` by
`worker_loops` for the idle share. Each interval uses the order and cargo seen
at its start. Check `idle_loaded_loops` for workers waiting with minerals.

A pickup or unload requires a change of mineral cargo on a surviving worker.
`loaded_before_loss` counts workers carrying at their last observation. They
could have delivered before dying between observations. Keep the drill's
reported mineral total separate. Check that initial cargo plus pickups equals
unloads plus cargo at last sight before loss plus final cargo.

### Did the new order reach the worker in time?

Use the two frozen builds on the **trial's** captured observations.
Run each catalog separately. The trial directory must contain one
recording per scenario and seed.

```sh
PYTHONPATH="$HOME/sc2-local-arena/pylibs:$PYTHONPATH" \
  python3 -B tools/eval-loop/worker_exit_orders.py \
    "$reference_snapshot" "$trial_snapshot" "$candidate"/*/arena.json \
    > "$out/first-worker-orders.json"
```

Check `status`. A trial mismatch means the trial failed to reproduce the
actual requests through the first differing tick. The report stops there
because subsequent frames already reflect the trial's actions.

Check both `workers` and `omitted` at that tick. The first lists added
Move or Gather requests. The second lists requests that the reference
would have sent to workers on the same observations. A worker left out
of a group turn can keep moving without a new order. Check `order_before`,
`observed_order`, displacement and `health_after_20` for that worker. Both
lists describe outcomes in the trial. A changed destination can put a
worker in both lists, so count unique tags for survival.

Count Gather and Move separately. Check the recorded result (1 indicates
acceptance), remaining health, displacement after 20 loops and survival
at the end. A missing follow-up observation leaves displacement unknown.
The reference controller predicts orders only. For its actual outcomes
use the separate live runs.

## Check a defense order against its cost

On Dec 18 the ten batches in `checks/situation-study-q_v3pmuo` covered 39 games. Of 1,673 local visits, 1,248 introduced a new detail or type. Those games added detailed coverage for 97 of 15,414 ladder visits. Only five additions were among 2,101 defenses with other activity. In the entire history, 46 of those defenses had a detailed local match and just nine had one in multiple batches. For Z2 against Terran the counts were one detailed match and zero repeats in 118 such defenses. This is a better reason to schedule targeted practice than the overall novelty rate.

Keep the evaluation questions separate. In this study, four validation rematches had intervening practice. Worker damage improved once, tied twice and worsened once. The offline model's Brier error fell from 0.19253 to 0.18442 on 1,276 local windows with at least two prior games. It also fell on windows with no prior match. No policy weights changed. Use the next training pass to test whether a prediction improves on held-out games, then check whether the bot actually uses it.

### Inspect a replay

In one Ultralove loss, 32 Zerglings were directed at one Reaper. At loop 6997 a group of 29 was ordered back toward the main. Nine died by loop 7123 with that move as their last decoded order. Find the same sequence from the repository root on the arena host.

```bash
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
checks="$arena/eval-loop/runtime/checks"
work=$(mktemp -d "$checks/orders.XXXXXX")
python3 -B tools/eval-loop/group_orders.py --player 1 --unit Zergling --start 3000 --end 8000   "$checks"/larva-0144/picker/paired/candidate/1/workdirs/*/replays/*.SC2Replay > "$work/orders.jsonl"
python3 - "$work/orders.jsonl" <<'PYTHON'
import json, sys
for line in open(sys.argv[1]):
    game = json.loads(line)
    print(game["sha256"], game["losses_by_prior_order"])
    for i, order in enumerate(game["orders"]):
        if 6900 <= order["loop"] <= 7000:
            lost = sum(d["prior_order"] == i and d["loop"] <= 7123 for d in game["deaths"])
            print(order["loop"], order["action"], order["target"], order["count"], lost)
PYTHON
```

Pass several replays to get one JSON line per game. The window includes both endpoints. The requested tracker unit type determines which orders and individual deaths appear. Team losses and kills include all unit types with opposing player credit, anywhere on the map. For simultaneous fights, inspect tags and positions before attributing a death to one base. The zero-based `prior_order` links to the last decoded order in this window. Check its age. Unknown selections, including many human control groups, can hide later orders. Never infer chase duration, contact or a causal effect from this field. Keep numeric ability links on other builds.

### Repeat the controlled comparison

The hypothesis was that a crowd of melee defenders can get stuck trying to hit one moving target. The candidate changed a single home-defense batch to attack the chosen location when a second similar raider was nearby and the defenders would crowd even two circles around the first. It preserved finishing shots and cliff checks. This was a squad order experiment. The geometry was a heuristic. It did not measure pathing or train a policy. Pro examples include both point orders and whole-group focus. Account for Queen support and spacing before comparing their trades.

```bash
base=candidate-f755e6894105e873b274
trial=candidate-5d69b81dfa39be9beb0b
drills="$checks/melee-0228/drills"
study=(python3 -B tools/eval-loop/melee_study.py "$arena" "$base" "$trial")
"${study[@]}" --plan-only
"${study[@]}" --from-duels "$drills"
for id in ling32-reaper14 ling24-reaper10; do
  "${study[@]}" --from-duels "$drills/repeat" --scenario "$id"
done
```

To run fresh games on a host with working Podman, run `"${study[@]}"` in the same Bash shell. Substitute two compiled candidate names to test another change. The baseline provides the common arena runner. Each invocation creates a new directory under `checks/melee-study-*`. Keep all draws and failures. Inspect the two manifests, replays and `orders.json` files before using `pair.json`. The opening lists loops since start, command, target kind and number of Zerglings selected. An absent opening means the decoder could not identify one.

All games use the Acropolis main, 12 Drones, a dummy opponent and a 448-loop observation window. Require the same spawn, seed, build, starting composition and tracker birth positions. SC2 still varies between repeats. The script checks credited deaths against the end counts and stops on a mismatch. A pass alone can hide the loss of the entire defense.

| Starting forces | Drone losses | Zergling losses | Reapers killed |
| --- | --- | --- | --- |
| 32 vs 14 | 5 to 0 | 32 to 28 | 6 to 14 |
| 32 vs 14 repeat | 9 to 1 | 21 to 32 | 7 to 9 |
| 24 vs 10 | 0 to 0 | 24 to 18 | 5 to 10 |
| 24 vs 10 repeat | 0 to 0 | 24 to 24 | 6 to 7 |
| 8 vs 3 control | 0 to 0 | 3 to 2 | 3 to 3 |

Each cell goes from baseline to candidate. All four large openings switched to a point attack. Both small groups focused a unit, yet the first order came at different times. Treat repeated starts as a check on variability, never as independent ladder coverage.

### Check transfer before promotion

The three Z2 games against zig-reapers on each version are in `checks/melee-0228/fights`. The report in `results` checks matching starts and exclusions. Rebuild the opening evidence with the following command.

```bash
python3 -B tools/eval-loop/group_orders.py --unit Zergling --end 8000   "$checks"/melee-0228/fights/paired/*/*/workdirs/*/replays/*.SC2Replay > "$work/openings.jsonl"
```

| Map | Game outcome | Drones lost by 8000 | Zerglings lost | Reapers killed |
| --- | --- | --- | --- | --- |
| Ultralove | Both lost | 10 to 12 | 54 to 54 | 5 to 1 |
| Persephone | Both won | 0 to 1 | 17 to 11 | 17 to 15 |
| Pylon | Baseline hit time cap, candidate lost | 0 to 0 | 13 to 21 | 6 to 14 |

**Decision.** Keep the tactic out of production. Exclude Pylon from paired outcome counts. Neither eligible result improved. The winning candidate also lost a Drone. The source and tests are preserved in `checks/melee-0228/defense.patch` against 618efbad, with the frozen trial on the arena host.

Next, capture target distance, time in contact, the order that ends pursuit, Queen firing opportunities and mining recovery per base. Preserve the winning defenses and include a second occupied base. Test the decision to disengage separately from the decision to focus. Keep weapon and terrain legality in the engine. A neural score could rank feasible orders once the observations and downstream outcomes are reliable. Compare a fixed and a learned ranking on the same unseen starts before spending games on reinforcement learning.

## From exposure to a production decision

Start by asking which common ladder situations the local games rarely reproduce. In `curriculum.json`, `ladder.by_entry_matchup` separates the game build, bot entry and races actually played. Random as Zerg has its own row for each observed opponent race. An absent matchup means no observations. Each row includes `busy_defense` and `isolated_defense`. Busy means another contact in the preceding 30 seconds or on the same tick. Check actual overlap with the contact study before designing a two-front drill.

On Dec 18 the ten latest batches yielded 1,259 novel visits out of 1,715 in 41 games. They added five detailed matches for the 2,056 busy ladder defenses in a fixed 245-game sample. Across all batches only 45 of those defenses had a detailed match and nine had a second batch. Mothman-Z2 against Terran had 82 detailed matches in 636 visits overall, yet none in 102 busy defenses. Use that gap to choose what to practice.

The same study had just four validation rematches with intervening practice. Worker outcomes improved once, tied twice and worsened once. The offline worker damage predictor reduced Brier error from 0.19360 to 0.18424 on 1,272 held-out local windows with two or more prior training games. Error also fell on windows with no prior matching games. The predictor uses its own feature groups. Neither result establishes that playing more local games improves the deployed policy.

### Reproduce the comparison

Use the saved study below for the Dec 18 case or substitute the directory printed by a fresh run. Run from the repo root. The local replay archive and its Python dependencies in `$arena/pylibs` are required.

```bash
arena="$HOME/sc2-local-arena"
study="$arena/eval-loop/runtime/checks/situation-study-k_mtcd0b"
work=$(mktemp -d "$arena/eval-loop/runtime/checks/production-XXXXXX")
echo "$work"
python3 -B tools/eval-loop/trial_production.py "$arena" "$study" \
  --start 2969 --end 8000 --out "$work/production.json"
```

The script reads the reviewed release pairs saved in `exposure.js`, checks its hash against `curriculum.json` and verifies both replay hashes against the files on disk. Keep the study, raw replays and output together. A study without a trial or a missing replay stops the analysis. Omit `--out` for JSON on stdout. Add `--matchup ZvT` to include all ZvT games, including Random. Never feed trial examples into training.

Read each pair in two ways.

1. Compare the same interval in both games. It excludes the start loop and includes the end. A short interval is null. Count only pairs with complete evidence on both sides. The example uses the last common Drone birth before the divergence and stops before the challenger's first Drone casualty. This is a retrospective investigation. Choose a window before scoring a new experiment.
2. Read each defense's `visit`, including its site, opening, threat, earlier training games, opponents and replay link. Open `index.html#<sha>:<side>:<seq>` in the decisions dashboard. Compare the 30 seconds through contact with the following 30 seconds. `visit.lost` concerns the local contact. Production and enemy kills in `before` and `after` cover the whole player. Windows can overlap. Never sum them to get game totals or pair contacts by list position.

The saved study had 29 pairs and 28 complete intervals. In pair 29, Z2 lost to Reapers after the baseline won. Both arms started 37 eggs. The baseline issued 18 Drone commands and finished 14 Drones and 20 Zerglings. The challenger issued zero Drone commands and finished zero Drones and 46 Zerglings. It first lost a Drone to the enemy at loop 8030. Both arms had 11 distinct defense visits over the game, none with a detailed pretrial match. In pair 20 both won and finished 42 Drones each. This is a matchup control. Check the actual pressure and build before comparing decisions.

On build 75689, `larva_commands` counts player one's explicit ability 193 commands by index. Index 0 trains a Drone. One command may select several larvae. An Egg transition on the same loop corroborates spending without identifying the product or proving that a given order succeeded. Check unmatched loops in both directions. Births can follow earlier orders. A worker consumed by construction is not an enemy kill.

### Isolate the allocation decision

```bash
probe="$PWD/tools/eval-loop/larva-budget.rktl"
snapshot="$arena/snapshots/eval-loop/candidate-6897270041d527a7ab0d"
(
  cache=$(mktemp -d /tmp/lane_larva_XXXXXX)
  trap 'rm -rf "$cache"' EXIT
  export PLTCOMPILEDROOTS="$cache:"
  (cd "$snapshot" && racket -f "$probe") > "$work/frozen.tsv" &&
    racket -f "$probe" > "$work/current.tsv" &&
    diff -u "$work/frozen.tsv" "$work/current.tsv"
)
```

Each of 16 rows starts a fresh Layer 2 engine with a synthetic guarded Warren position. The fixture has 19 Drones, three Queens, a Spine, two busy Hatcheries, five visible Reapers and eight in the estimate. At 20 Zerglings the target was 30 workers. With 50 minerals, one Larva produced a Zergling order and three available larvae produced a Drone order. With 150 minerals and three larvae it requested three Zergling eggs. The sampled checkout and frozen challenger agreed on every row. These are proposed orders from independent frames. The replay cannot tell us the exact internal state.

**Allocation hypothesis.** Trace the planned worker share, affordable larvae, emergency reservations, submitted orders and confirmed eggs across consecutive frames. Check whether rounding repeatedly eliminates a positive worker share under adequate cover. Test the same bank with a breach, no cover, an imminent supply block and pressure that clears. Count each confirmed spend once even if several frames requested it. Keep the decision in the Layer 2 governor and resource ledger. A missing command after funding warrants a wire trace first.

Only consider retraining when legal choices reach the game and the prediction or ranking remains wrong on unseen starts. Compare against the frozen policy on fresh opponents, maps and openings. Record workers produced, mining, base survival, defensive trades and outcomes on every front. A worker gain that costs the base fails. Keep the replay used to choose the problem out of promotion evidence.

## Check production at each Hatchery

The worker budget tells us what the bot wanted to buy. It misses a second decision. Which Hatchery should supply the Larva? With three or more Larvae, passive spawning pauses. An injection can still add Larvae. Spending at the main while the expansion stays capped can therefore reduce future options on both fronts.

**How we found it.** Six Z2 Reaper defenses had only one close pro match after checking the local forces, site, damage, static cover and parallel activity. At loop 4560 on Persephone the control had four sampled Reapers at home. A 2024 Reynor game on build 92440 had three at loop 4080. Both had two completed Hatcheries and lost no workers in the next minute. Our expansion spent all 1,344 loops capped and his spent 145. Across both bases we saw 11 new Larvae and zero new Drones versus 20 and eight. The armies, injections and patches differ. Use that example to choose a measurement. It cannot set a target Drone count or a build timing.

**Repeat on a reviewed trial.** Run from the repository root. This uses the same frozen study as the worker analysis above. Substitute the next study directory to check later releases.

```bash
arena="$HOME/sc2-local-arena"
study="$arena/eval-loop/runtime/checks/situation-study-k_mtcd0b"
work=$(mktemp -d "$arena/eval-loop/runtime/checks/capacity-XXXXXX")
echo "$work"
python3 -B tools/eval-loop/trial_production.py "$arena" "$study" \
  --start 4559 --end 5903 --out "$work/trial.json"
python3 - "$work/trial.json" <<'PY'
import json, sys

with open(sys.argv[1]) as source:
    trial = json.load(source)
length = trial["end_inclusive"] - trial["start_exclusive"]
for pair in trial["pairs"]:
    for arm in ("baseline", "candidate"):
        game = pair[arm]
        capacity = (game["interval"] or {}).get("larva_capacity")
        if not capacity or capacity["unassigned_larvae"]:
            continue
        bases = sorted(capacity["halls"], key=lambda h: h["ready"])[:2]
        if len(bases) == 2 and all(h["observed_loops"] == length for h in bases):
            print(pair["mid"], arm, game["outcome"], *(h["capped_loops"] for h in bases))
PY
```

For every Zerg perspective, including Random, inspect `interval.larva_capacity` and the same field in each defense's `before` and `after`. A short interval stays null. Compare only games with the necessary bases alive for the whole window. Use coordinates and completion times to identify expansions. Include the games where defense succeeded. Overlapping contacts share production.

**Repeat on isolated replays.** The standalone tool includes the first loop and excludes the last. The command below measures exactly the same 1,344 loops as the trial command. It needs Bash and the stored diagnostic replays. Use `--side 2` for the second player. Keep different game builds and opponents separate.

```bash
run="$arena/eval-loop/runtime/checks/larva-0144"
for arm in baseline candidate
do
  python3 -B tools/eval-loop/larva_capacity.py --totals --start 4560 --end 5904 \
    "$run"/picker/paired/"$arm"/{1,2,3}/workdirs/*/replays/*.SC2Replay \
    "$run"/fresh/paired/"$arm"/{1,2}/workdirs/*/replays/*.SC2Replay \
    > "$work/$arm.json" || break
done
```

Read `capped_loops` against `observed_loops`. Two live bases contribute two loops of observation per game loop. Starting stock counts toward the cap. New births exclude starting Larvae and include injections. An Egg is a tracked Larva changing type. Count each tag once, including its recycle index. Birth location is a proxy for origin. The tool uses the nearest completed friendly base within 7.5 tiles and reports ties and distant Larvae as unassigned. Check that count before interpreting any difference. Time capped alone cannot tell us how many additional Larvae the bot could have produced.

The Dec 18 study contained 29 reviewed pairs. Its 18 Zerg games yielded 187 defense visits with 374 complete before and after windows. Fifteen games had both opening bases alive throughout the separate minute above. The expansion spent longer capped in 13, including all four wins. The totals for each of those 15 games matched a direct replay scan. These are descriptive counts. Requiring two surviving bases excludes early failures.

### Test one decision at a time

The diagnostics used Z2 on build 75689, frozen control `candidate-f00447ad0ac29c1334a3` with the same library as `9b71848b`, and fresh seeds outside release qualification. Match both spawns, map, seed, opponent assets and actual races. Check for commands from both players and for the intended threat. A lobby rejected before play has no result.

1. We tried carrying unused fractions of the worker budget between confirmed purchases. Restricting it to rush defense barely gave it a chance to act. Extending it to expansion play also failed to give a clear signal. Both variants lost the same three Reaper starts as the control. We dropped both.
2. We tested changing only the origin of funded Larva orders in Layer 2. Keep command access first, then safe vacancies for Drones. Among otherwise equal options, prefer the Hatchery that needs the fewest purchases to get below three Larvae. Count only the purchases needed to cross that boundary. Leave unit choice, the budget and the neural policy unchanged. This tests whether production was being stranded at an expansion.

We held back the second change. The four completed pairs cut the share of time capped from 53.3% to 43.2% across two bases. Births rose from 50 to 53, yet Eggs started fell from 47 to 43. The candidate won once and the control lost all four. The split below shows why we need more than a game score. The first three metrics cover the sampled minute across both bases. Workers are the last active count through loop 8000. Each cell shows control then candidate.

| Reaper start | Capped loops | Larvae born | Eggs started | Workers | Result |
| --- | --- | --- | --- | --- | --- |
| Ultralove | 1898 / 995 | 13 / 14 | 6 / 12 | 29 / 17 | Both lost |
| Pylon | 1232 / 1586 | 14 / 13 | 16 / 7 | 21 / 17 | Both lost |
| Persephone | 1496 / 585 | 11 / 12 | 12 / 11 | 13 / 24 | Candidate won |
| Incorporeal | 1105 / 1475 | 12 / 14 | 13 / 13 | 19 / 20 | Both lost |
| LeyLines | 1358 / 589 | 15 / 12 | 15 / 16 | 24 / 25 | Candidate timed out at the game limit |

The standalone command includes LeyLines for its complete early window. Across those five windows capped loops fell from 7,089 to 5,230 out of 13,440. Both arms produced 65 Larvae and started 62 versus 59 Eggs. Replace `{1,2}` with `1` in the fresh replay path to reproduce the four completed pairs. The five starts use the same clock interval to inspect spending. Reapers arrived at different times. For a defense comparison, align on local contact and verify each side's actual threat first.

In a separate 12-pool check on Ultralove, both lost despite the candidate having 15 active workers against seven through loop 4344. Exclude Magannatha because the opponent produced no Zerglings. Also exclude the AxeFighter comparison because the control hit a wall timeout. These exploratory games cannot establish an Elo gain.

**Next experiment.** Start with Ultralove and Persephone. Trace one funded purchase at a time from intended product through selected tag, actual Egg, unit birth and first contact. Check where reinforcements emerged and whether changing origin delayed defense. Compare injections, mining, casualties and simultaneous demands. Test a revised rule on unseen maps and opponents before promotion. A lower cap fraction earns no reward on its own.

On the arena host, `$run/HOST.md` describes the isolated harness. Keep snapshot `candidate-0fb1ee20d1531fbd5b7e` for comparison. The experimental source and tests are in `$run/picker/saved` with SHA256SUMS. The review files are `picker/stats`, `fresh/stats` and `fresh/rush` under the run. The pro search in `compared.json` includes the Reynor replay starting with `e2d151c820`. The lookup and replay files stay on the host. The analysis tools can take new games without the old snapshots.

## Reproduce a blocked Drone order

A supply milestone can arrive early when a defense produces many Zerglings. On Ultralove the experimental Larva picker had 20 active workers through the early raid, yet the log repeatedly showed a target above 20 and 450 minerals reserved with the Hatchery first. From loop 5033 through 5881 it issued 11 Zergling commands and one Roach command. Each had an Egg transition. There were no Drone commands. The last log before a command was between 1 and 41 loops old. It gives a lead to investigate and only identifies the first goal.

Use the following controlled check to identify the requests. Run it from the repo root on the arena host. The last column lists each reservation, its source and mineral cost. Run the same probe against both frozen snapshots. The experimental policy is available on the arena host. It was held back after the games below.

```bash
arena="$HOME/sc2-local-arena"
probe="$PWD/tools/eval-loop/larva-budget.rktl"
base="$arena/snapshots/eval-loop/candidate-f00447ad0ac29c1334a3"
experiment="$arena/snapshots/eval-loop/candidate-0d4c861247b3786c867f"
work=$(mktemp -d "$arena/eval-loop/runtime/checks/opening-XXXXXX")
echo "$work"
(
  cache=$(mktemp -d /tmp/lane_opening_XXXXXX)
  trap 'rm -rf "$cache"' EXIT
  export PLTCOMPILEDROOTS="$cache:"
  (cd "$base" && racket -f "$probe" -- --opening) > "$work/before.tsv" &&
    (cd "$experiment" && racket -f "$probe" -- --opening) > "$work/after.tsv" &&
    diff -u "$work/before.tsv" "$work/after.tsv"
)
```

Each of nine positions has 19 Drones, two idle Hatcheries, three Queens, 24 Zerglings, a Spine, three Larvae and a Warren under construction. The experiment varies visible Reapers and minerals without adding an estimated enemy force. The two low-bank rows with five Reapers expose the interaction. The opening reserved 275 minerals for the third Hatchery and 175 for another Queen. Emergency army orders could pass those savings while workers waited. Deferring just those savings let the existing worker plan order one Drone with 50 minerals and three with 150. Zero or one Reaper left the opening unchanged. A bank of 300 still funded the Hatchery. A difference gives `diff` exit code 1.

Separate that mechanism from fighting. In the same Ultralove loss the bot ordered 32 Zerglings onto one Reaper at loop 6913, then moved 29 toward the main at 6997. Nine died by 7123 with that move as their last decoded order. In the control, two Banelings received credit for seven Reaper kills at 7492 and 7505. On Persephone, the winning variation got most of its early Reaper kills from Roaches. Check orders and local force balance before deciding whether the bot needs to change its unit mix, movement or spending. Replays alone cannot establish what a different command would have achieved.

### What happened in the games

The Dec 18 run in `checks/pressure-0211` reused the five frozen Reaper controls. Only the build-order reservation rule differed in the challenger. The earlier Larva picker and the Queen pricing correction were absent. Each pair matched the map, both spawns, races, opponent assets and seed. We counted Drone completions from loop 2970 through 7999 and active workers at loop 8000. Each cell shows control then experiment.

| Map | Drones completed | Active workers | Result |
| --- | --- | --- | --- |
| Ultralove | 11 / 4 | 29 / 21 | Both lost |
| Pylon | 2 / 5 | 21 / 24 | Both lost |
| Persephone | 1 / 0 | 13 / 10 | Both lost |
| Incorporeal | 1 / 4 | 19 / 23 | Experiment won |
| LeyLines | 5 / 4 | 24 / 24 | Both lost |

Together the experiment finished 17 Drones against 20. Enemy kills of Drones rose from seven to 11. Army resources lost rose from 8,375 to 9,500 and enemy army resources killed rose from 4,400 to 4,600. On Ultralove and Persephone the experiment lost a Drone before loop 3500. Early contacts can differ even with matched starts. A separate Ultralove 12-pool pair ended in two losses. Both lost their expansion even though the experiment still had 16 workers against seven at loop 4344. Keep this rule out of the release. Next isolate the clash at the edge of the base, checking whether the melee units can actually reach their selected target before the squad turns around.

The host folder contains `PLAN.md`, `opening/results`, `follow/results`, `follow/rush` and `opening/saved`. To inspect the actual replay orders run the following from the repo root on the arena host.

```bash
arena="$HOME/sc2-local-arena"
run="$arena/eval-loop/runtime/checks/pressure-0211"
D="$run" H="$arena/eval-loop/runtime/checks/larva-0144" PYTHONPATH="$PWD/tools/eval-loop:$arena/pylibs" \
  python3 -B "$run/orders.py" pi1b pi1c pi3b pi3c
```
These four names select the earlier control and picker games on Ultralove and Persephone. The output lists only orders for which a selection was decoded.

### Check the ledger independently

In a separate test the infrastructure planner requested two Queens at the price and supply of one. The ledger divides a batch total by its count to find an affordable subset. That let it approve two Queens on 174 minerals when one cost 175. Submit the full batch costs, let the ledger choose the count and keep enough supply and minerals for a ready mobile anti-air counter before ordering a second Queen. Test the case with a Spire, a Larva and enough gas for a Corruptor, then remove each condition. The Battlecruiser scenario in the macro suite also checks whether a Corruptor actually gets an order.

```bash
(
  cache=$(mktemp -d /tmp/lane_queens_XXXXXX)
  trap 'rm -rf "$cache"' EXIT
  export PLTCOMPILEDROOTS="$cache:"
  raco test tests/infra-scaler-test.rkt tests/resource-ledger-test.rkt tests/macro-engine-test.rkt
)
```

### Read sampled orders correctly

The live bot separates orders in a single `sched=(...)` entry with commas. Older logs also use spaces. Count a frame once even when the unit repeats. In the 58 logs of the same 29-pair study, recognizing batched orders raised the count of sampled frames with an expansion plan from 846 to 1,577 and a gas building from 775 to 1,959. These counts measure planner activity. Use replay foundations to check starts and income samples to check collection. Recompute old reports from their source logs before comparing changes across this parser update.

## Choose a problem

- Inspect `defense_priorities` by entry and matchup. It ranks distinct training games with worker damage after a defense lacking a detailed local match. A game can appear in several families. Include wins. Check kill credit and resource trades before calling damage a mistake.
- Treat a recent contact as a workload hint. Another window starting in the preceding 30 seconds can already be over. For two-base practice, `parallel_contacts.py` requires two different locations, contacts at most four seconds apart, two halls completed and alive through both starts, a sampled named attacker at each, and disjoint sampled combat indices. The four-second tolerance is a search choice. Prefer exact same-loop examples. Look for `at_contact` on every unit. The last tracker observation can be nearly 240 loops old.
- Keep pairs with no worker loss as controls. Look at each contact once if it occurs in multiple pairs. Separate deaths on the opening tick from the following 30 seconds. `credited` is the subset of later deaths attributed to the named threat. A distinct location and disjoint sample do not prove two independent armies. Check the clips.
- Open both moments and their local pro references. Match opening, location, available defenders, relative forces, upgrades, static cover, existing damage and simultaneous commitments. Compare the response and cost. A global median building time mixes unrelated builds. Mark missing evidence explicitly. The search selects training examples only. Release trials and validation never supply practice.

## Run the paired experiment

The opt-in catalog `tools/parallel-defense.json` starts from AI Arena 5207786, Mothman-P2 against Terran at loop 11520. Contacts 25 and 27 were two simultaneous expansions. Six Marines and a Cyclone faced one Stalker and a Battery. A Reaper appeared at the other base. Marines killed two Probes and the Reaper killed four. Siege Tanks killed another two. The drill isolates the visible attackers and omits the tanks. It uses a main and natural with 16 Probes each, standardizes power and placement, and runs for up to 960 loops. These are controlled choices. The drill cannot reproduce the full replay.

```bash
python3 -B tools/eval-loop/parallel_practice.py "$arena" --seed 5207786
```

Planning freezes the current checkout with the evaluator's snapshot code and selects the configured baseline. It validates both arms and writes two plans plus `commands.json` under a fresh `checks/two-bases-*` directory. Record both snapshot names. To reproduce a plan use `--baseline NAME --candidate NAME` with the directory names from the plans. By default the candidate supplies the catalog and runner. Use `--harness NAME` to select a separate frozen snapshot for both. For a change-specific test choose the immediately preceding bot snapshot as the baseline. The scheduler's default control may differ in many other respects.

When a local SC2 worker is available, run from the host with the normal Podman and Racket prerequisites. This uses one worker and runs arms sequentially outside the automatic queue.

```bash
python3 -B tools/eval-loop/parallel_practice.py "$arena" --seed 5207786 --run
```

The seed is a reproducible experiment choice. The runner pins the shared harness and catalog for both arms, transfers only starting positions from the control, and targets each mineral line separately using the attacker's own vision. Keep `baseline/`, `candidate/`, replays, manifests and `comparison.json`. A missing natural, incomplete units, unpowered Battery, missing mining evidence, absent accepted attacks, differing fixtures or inconsistent worker totals invalidate the comparison. A failed comparison is not a draw.

Read `baseline_metrics.two_base` and `metrics.two_base`. Follow workers by starting cohort across evacuations. Check workers lost and active mining orders per starting worker over time at each line. Also check actual minerals gathered across both lines. The 1,080 net economy threshold doubles the existing single-line 540 convention for this diagnostic. It is uncalibrated. One line can subsidize a collapse on the other. Review the per-line changes before drawing conclusions.

Each site's `worker_samples` lists consecutive 224-loop windows, about ten seconds each at Faster speed. The last can be shorter. Divide mining samples by the sum of mining, idle, other order and absent samples for the same window. Each initial worker contributes once per observation, even after leaving the line. Idle means no active order. Absent means missing from the observation. Use the separate loss count for deaths. Check `two_base_errors` on excluded runs. The dummy waits until after setup to attack. We compare the first accepted attack loop at each base across arms.

## Repeat the first pilot

These frozen snapshots are on the arena host. Use the shared harness to study older bots that predate this drill. Only the baseline gets the requested coordinates. The candidate must match the observed baseline. The runner may discard unopened lobbies. Keep every played result, including errors. A missed spawn stops the experiment. Matching seed and spawn does not guarantee identical play.

```bash
repeat_defense_pair() {
  python3 -B tools/eval-loop/parallel_practice.py "$arena" --seed 5207786 \
    --baseline ec090125-5ef8f9e4171dfaf4a990 \
    --candidate candidate-b890393254899d74f6c8 \
    --harness candidate-06b638690c1f8cca37b4 --start "$1" "$2" --run
}
repeat_defense_pair 33.5 138.5
repeat_defense_pair 142.5 33.5
```

Dec 17 pilot on Acropolis, one pair per spawn. Both sides first issued accepted attack orders at offset four loops on both fronts. These four games used the frozen runner directly in Podman. We checked the runner, map, catalog, seed, bot identifiers and replay files and used the normal paired scorer. Earlier trials with different runners are excluded. The host command above also handles compilation and manifests.

| Start | Bot | Probes lost, main / natural | Mining orders, main / natural | Minerals gathered | Net economy |
| --- | --- | --- | --- | --- | --- |
| 33.5, 138.5 | Control | 4 / 2 | 6.1% / 4.6% | 20 | -55 |
| 33.5, 138.5 | Candidate | 0 / 0 | 36.2% / 1.3% | 210 | 385 |
| 142.5, 33.5 | Control | 2 / 1 | 28.7% / 4.1% | 165 | 240 |
| 142.5, 33.5 | Candidate | 0 / 6 | 35.9% / 1.3% | 220 | 95 |

All four missed the provisional economy target. The candidate gathered more minerals in both pairs but lost three more workers in the second. Neither version recorded a mining order for any original natural worker after the first window. In the first candidate game all 16 survived and were idle in every observation from loop offset 448 onward.

## Verify mining in full games

The build-order engine is off in isolated drills. Worker saturation still runs. The drill also uses the opening game clock. Neither its tactical leases nor its economy necessarily match a later ladder game.

To inspect a saved study, set `study` to the directory printed by `situation_study.py`. These commands stage only training games with matching hashes. They run on the arena host with the existing SC2 image, player vision and no external network. Use a fresh output directory. To retry an incomplete capture, append only the missing match IDs to the Podman command.

```bash
audit=$(mktemp -d "$arena/eval-loop/runtime/checks/worker-return-XXXXXXXX")
python3 -B tools/eval-loop/observe_workers.py --stage "$study" "$arena" "$audit/input"
mkdir "$audit/results"
podman run --rm --network none -v "$audit/input:/input:ro" -v "$arena/maps:/maps:ro" \
  -v "$audit/results:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py /input /maps /out
python3 -B tools/eval-loop/mining_return.py "$audit/results" "$audit/input" > "$audit/return.json"
```

The reader expects SC2 build 75689. It checks the observed player and clock. It samples about twice a second from ten seconds before contact through the following minute or replay end. Keep the compressed observations so another agent can check the classification without running SC2 again.

1. Start with a gather order targeting minerals or a return order carrying minerals within 11 tiles of the contact hall, ten to five seconds before contact. Look for a Move there between five seconds before contact and ten seconds after it. These are possible evacuations. Other jobs can also cause a Move.
2. Follow each full worker tag until missing. Record arrival within 11 tiles of a different completed grounded hall after leaving the original radius. A missing worker can be inside a refinery, building or dead. Report missing follow-up separately.
3. Check the first observed mineral order after arrival. Also look for an empty worker picking up new mineral cargo and later losing that cargo near a hall. That transition is evidence for a trip. It cannot measure the exact deposit. Separately flag ten seconds of consecutive idle observations near a hall without a visible enemy within 15 tiles. This distance is a review filter. It cannot establish route safety.
4. Count observations by worker and contact. Games can contain several contacts, and a worker may recur. Keep match IDs, sites and wins. Check replays before attributing a delay to controller ownership, a blocked path, the camera budget or unavailable jobs.

The Dec 18 audit covered 38 contacts in 14 ladder games. We saw 75 prior miners move and 34 reach another hall across four games. Six had a mineral order within ten seconds of arrival. All 28 others had the full ten seconds of follow-up. Twelve showed new cargo clearing near a hall during the observation window. Twenty-five had a sustained idle interval without a nearby visible enemy, including eight workers in a win. The table counts distinct tags within each listed contact.

| Match | Bot | Contact | Arrived | Mineral order by 10 s | Idle for 10 s |
| --- | --- | --- | --- | --- | --- |
| 5207786 | P2 | 25 | 18 | 6 | 12 |
| 5207862 | Z2 | 65 | 5 | 0 | 5 |
| 5210355 | PC | 229 | 8 | 0 | 8 |
| 5211630 | XC | 23 | 3 | 0 | 0 |

## Test the defense pull separately

A controlled test showed that a large worker defense could suppress mining for unrelated idle workers. Saturation already excludes tactical leases. During a large pull with two or more completed bases, let free idle workers take a local job only at a completed, unthreatened line after checking their route. Keep the single-base hold. The full games above establish the symptom. Their replays cannot identify internal leases. Investigate later-game recovery separately, including the cost of transferring to a distant vacancy when the nearby line is full.

Run `tests/worker-saturation-policy-test.rkt` for the opening and later clock controls. Repeat the two spawn commands above with baseline `candidate-b890393254899d74f6c8`, candidate `candidate-6cfe017ca6d5f58dc3df` and the same shared harness. Keep retries and record the absolute setup loop as well as both attack offsets. We discovered that an earlier setup tick could change opening orders. The scorer now excludes mismatched start loops. This also disqualifies the second pair in the original pilot, which started at 72 and 76.

On Dec 18 we played three pairs per spawn. Across all six pairs, minerals gathered rose from 1,230 to 2,200 and Probe deaths rose from 7 to 17. One pair started at 72 and 68 and is excluded under the new rule. In the remaining five, minerals rose from 1,035 to 2,020 and deaths from 7 to 13. Mean mining order share among the original natural workers rose from 1.3% to 39.8%. The candidate gathered more minerals in all five, but every game missed the provisional economy target. The exclusion rule was added after inspecting results. Repeat on new starts before making a release decision.

## Repeat the escape timing experiment

The first question was whether new gather orders exposed workers on the way to safety. Nine of the 13 dead workers in the five matched pairs above had no new gather command from anyone between their last move and death. We could not establish camera contention from the replays. We did see the main stay unavailable after the Reaper died. This suggested a smaller experiment.

Layer 4 already owns the evacuation decision. It can use the death tags present in the bot's observation. Keep unresolved attackers separately for each hall. Reopen the route when the last identified threat dies and the line is clear. Keep the ordinary delay after losing vision, an unknown tag or a mine warning. The runtime test in `tests/evac-arrival-test.rkt` covers a missing attacker, delayed confirmation, simultaneous reinforcements and a confirmed kill. A replay can reveal an enemy death before the bot sees it. Never feed replay truth into the live controller.

On the arena host, review the saved games without starting SC2.

```bash
arena="$HOME/sc2-local-arena"
python3 -B tools/eval-loop/escape_review.py "$arena/eval-loop/runtime/checks/escape-0014"
```

To plan the same eight pairs, run the following from the checkout. Add `--run` to the command for 16 games on a host with a free SC2 worker. The first line gives the series directory. All seeds and both spawns are planned before play. A missed control spawn or worker failure stops the run. A scored exclusion keeps both games and the series continues. Save the directory even if a run fails.

```bash
python3 -B tools/eval-loop/practice_series.py "$arena" \
  --baseline candidate-6cfe017ca6d5f58dc3df \
  --candidate candidate-b8a6c14518a258ef22c5 \
  --harness candidate-06b638690c1f8cca37b4 \
  --seeds 5207787 5207788 5207789 5207790 \
  --start 142.5 33.5 --start 33.5 138.5
```

After a played series, pass its directory to `escape_review.py`. The script also accepts individual pair directories. It uses the normal scorer and rejects duplicate replay hashes and mixed bot revisions. Review every exclusion. The replay reader is specific to the Reaper and bio drill. It identifies the original natural Probes by spawn location and measures the first recorded Move toward the main within six tiles of its center by at least half the cohort in one selection. A negative delay means the order preceded the recorded kill. Missing timing stays unknown. An order alone tells us neither arrival nor the bot's reason for moving.

On Dec 18 we ran the pinned runner directly in isolated Podman containers. We checked the snapshots, runner, map, catalog, seed and replay files before scoring. Four of eight pairs began on different setup loops. Preserve all 16 games. Only the four matched pairs below contribute to the comparison.

| Seed | Spawn | Loops from kill to order, control / candidate | Probe deaths | Minerals gathered |
| --- | --- | --- | --- | --- |
| 5207787 | West | 57 / 7 | 0 / 4 | 425 / 405 |
| 5207788 | East | 56 / 5 | 4 / 0 | 395 / 485 |
| 5207788 | West | 54 / 6 | 0 / 0 | 470 / 440 |
| 5207790 | West | 55 / 6 | 0 / 0 | 440 / 455 |

The move came earlier in all four. Both lost four workers. Minerals rose from 1,730 to 1,785 across the four games. Losing four additional Probes on one west start deserves investigation. Every game missed the provisional economy target. These runs establish a timing change. They provide too little evidence to infer a survival or ladder improvement.

Start with seed 5207787 west. In `candidate.natural_casualties` all four eventual casualties received the move at loop 201. Two died at loops 317 and 345 without a later command in a known selection. The other two were redirected at loop 265 and died at 407 and 704. Check the tracker tags in the report. These commands cannot tell us whether any particular move caused a death.

## Separate defense orders from mining and escape outcomes

The west casualties above had two different histories. Two workers reversed direction. Two more stopped after a Nexus Recall at loop 289. Ten other workers stopped at the same time and appeared at the main after Recall. An idle order can mean the worker is waiting for a spell. We replayed all 16 games with player vision, sampled every four loops and followed the original natural workers. Of 34 deaths, 26 followed a redirect and eight occurred during Recall. This includes unmatched games for diagnosis. An exposed worker can be more likely to receive a new order in the first place.

The same replays showed a second problem. After the Reaper died, the bot kept eight main workers on defense while the enemy attacked the natural. The squad had no target at the main and attacked the ground near its own minerals. Fix the decision to assign a worker before the squad takes control. Suppressing repeated orders alone would leave the worker unavailable to mine.

Use the same shared harness as above. The following experiments reuse frozen control `candidate-b8a6c14518a258ef22c5`. Seeds 5207791 through 5207794 at both spawns provide eight control games shared by the experiments. Each candidate must match its own controls. The matched subset can differ, so compare within rows only.

| Experiment | Candidate | Matched pairs | Probe deaths, control / candidate | Minerals | Net economy |
| --- | --- | --- | --- | --- | --- |
| Gather on the far side during a crowded crossing | `candidate-2af12a9ad6b26231355b` | 4 | 9 / 8 | 1,710 / 1,660 | 1,960 / 1,960 |
| Restrict pulls to workers near the attacked hall | `candidate-3afbae21687c768d403a` | 4 | 9 / 31 | 1,710 / 1,920 | 1,960 / 1,070 |

Neither experiment justified the change on its own. In the second trial the main workers received four attack orders after the Reaper died, down from 137. But the bot then drafted the workers fleeing the natural into a lethal charge. The next candidate checks projected damage on the approach and through the worker's first swing, even with other bases alive. Workers already in melee contact can fight. The existing emergency, proxy and mixed melee responses stay separate.

The replay report records each original cohort's active mining share, attack orders involving main workers after the kill, and Recall orders. Each command counts once regardless of selection size. Count attacks only for pairs where both arms killed the Reaper. Inspect `main_attacks_after_kill` by loop and worker tag before inferring a wasted command. A later threat may justify a new pull.

### Repeat both changes together

Run the commands from the checkout. Add `--run` to the series command on the arena host to play. The review commands below use the saved games. The last command limits the report to fresh seeds.

```bash
arena="$HOME/sc2-local-arena"
python3 -B tools/eval-loop/practice_series.py "$arena" \
  --baseline candidate-b8a6c14518a258ef22c5 \
  --candidate candidate-f00447ad0ac29c1334a3 \
  --harness candidate-06b638690c1f8cca37b4 \
  --seeds 5207791 5207792 5207793 5207794 5207795 5207796 5207797 5207798 \
  --start 142.5 33.5 --start 33.5 138.5
checks="$arena/eval-loop/runtime/checks"
python3 -B tools/eval-loop/escape_review.py "$checks/approach-0051"
python3 -B tools/eval-loop/escape_review.py "$checks/approach-0051"/pair[5-8][EW]
```

Earlier trials are in `crossing-0028` and `leases-0041` under the same checks directory. Review them separately because they share controls and have different candidates. All games used the frozen SC2 runner directly in isolated containers. The replay comparison checks the absolute start loop and both attack offsets.

On Dec 18, 12 of 16 pairs matched. Four had different setup loops. The candidate gained net economy in 11 of the matched pairs. The eight fresh pairs used seeds 5207795 through 5207798. All eight gained net economy. The table gives sums except for average mining order shares.

| Measure | Control | Both changes | Fresh control | Fresh with both changes |
| --- | --- | --- | --- | --- |
| Main attack commands after the kill | 416 | 0 | 279 | 0 |
| Main mining | 35.2% | 71.9% | 35.2% | 72.2% |
| Natural mining | 48.1% | 49.6% | 48.4% | 50.4% |
| Probes lost | 23 | 12 | 14 | 6 |
| Minerals gathered | 5,050 | 6,160 | 3,340 | 4,145 |
| Net economy | 6,000 | 7,660 | 4,040 | 5,245 |

Seven of the eight fewer deaths on fresh starts came from one east game, seed 5207796. On seed 5207793 west a Probe headed to the main at loop 197, turned back at 285 and died at 476. The control lost none. Net economy fell from 650 to 635 despite gathering 35 more minerals. No game reached the provisional target of 1,080. All games came from one Protoss defense on one map. The runtime tests check all three races, but the gameplay evidence is specific to this situation.

## Check transfer across races

**Current decision.** Keep the defense change under evaluation. It improved main mining in all three exercises. Worker survival and net economy went the other way in the small Terran and Zerg samples. Start with the Terran replays before trying a different worker allocation or changing weights.

To review the saved games on the arena host, run from the checkout in Bash. Remove `--summary` for JSON with the replay paths, hashes, worker tags, orders, deaths and paired comparisons.

```bash
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks"
python3 -B tools/eval-loop/escape_review.py --summary "$checks/approach-0051"
python3 -B tools/eval-loop/escape_review.py --summary "$checks/transfer-0058"/pair[1-4][EW]
python3 -B tools/eval-loop/escape_review.py --summary "$checks/transfer-0058"/pair[5-8][EW]
```

To plan the same Terran and Zerg tests, use the frozen bots and shared harness below. Each invocation writes a new series directory on its first output line. Append `--run` to the Python command on the host to play all eight pairs for each race. Then pass each series directory separately to `escape_review.py --summary`. Use the preceding section for Protoss. For a new intervention, freeze both bot versions and choose unused seeds before looking at results.

```bash
arena="$HOME/sc2-local-arena"
for race in Terran Zerg; do
  python3 -B tools/eval-loop/practice_series.py "$arena" \
    --baseline candidate-b8a6c14518a258ef22c5 \
    --candidate candidate-f00447ad0ac29c1334a3 \
    --harness candidate-5e8ae0e799bce973a00c \
    --seeds 5207800 5207801 5207802 5207803 \
    --start 142.5 33.5 --start 33.5 138.5 --transfer "$race"
done
```

The two synthetic scenarios in `tools/parallel-transfer.json` put a Reaper at the main and six Marines and a Cyclone at the natural. The natural has one Marauder or Roach. This tests the same decision with different units. The defenses differ in strength and available abilities. Compare each race with its own control. The transfer exercises carry no pro labels and add no ladder games.

On Dec 18 the frozen runner played both arms in isolated containers. Nine of 16 new pairs had different setup loops. Keep every played game, including exclusions. Retry only lobbies rejected before play. The table uses matched pairs, showing control to candidate. Mining is the average share of sampled orders for the original main cohort. Losses and net economy are sums.

| Matchup | Matched | Main mining | Workers lost | Net economy | Pairs gaining net economy |
| --- | --- | --- | --- | --- | --- |
| PvT, earlier run | 12 of 16 | 35.2% to 71.9% | 23 to 12 | 6,000 to 7,660 | 11 |
| TvT | 5 of 8 | 33.9% to 70.8% | 37 to 57 | 95 to -135 | 2 |
| ZvT | 2 of 8 | 40.3% to 69.8% | 10 to 16 | 495 to 255 | 1 |

**Follow each worker.** The group timing can miss individual orders. For every initial natural worker the reader also records its first selected Move targeting within six tiles of the main. A redirect is a later Move targeting a point closer to the natural than to the main within 96 loops of that first order. This roughly 4.3 second window is a diagnostic choice. Repeating the original order does not reset it. A worker counts once even after multiple redirects. A recorded selection cannot establish movement, arrival, path safety or cause of death. Death and the end of a game can cut the observation short.

| Candidate | No recorded main move, lost / workers | Early redirect, lost / workers | Other main move, lost / workers |
| --- | --- | --- | --- |
| PvT | No cases | 4 / 24 | 8 / 168 |
| TvT | 16 / 16 | 41 / 53 | 0 / 11 |
| ZvT | 12 / 16 | 4 / 12 | 0 / 4 |

**Cases to inspect.** In TvT seed 5207801 east, all 16 SCVs got the main order at loop 193. Eleven got a redirect at 237 and another two by 257. Twelve died. Check `pair2E` against its one-death control. In `pair4W` all 16 died without a recorded main move. Investigate the two failures separately.

1. Replay both arms. At each order change log the local visible attackers, safe path, squad ownership and accepted order. Check whether a threatened worker actually had a viable route. Compare workers that survived the same contact.
2. Test one tactical change at a time. Start with maintaining an escape destination while the path stays safe. Preserve immediate responses to new hazards. Separately test whether distant attackers inflate recruitment at the main. The candidate ordered 51 main SCVs to attack across five games, the control 50, through the Reaper kill or the end of the exercise. The counts alone cannot tell us how many were needed.
3. Keep seeds used for diagnosis out of the next holdout. Include a quiet main, a threatened route and mixed melee and ranged pressure. Inspect both mineral lines, losses, income and the final trade. Check fresh full games in each matchup before relying on a local gain. Keep any learned risk estimate in shadow evaluation until the relevant inputs and executed alternatives are captured.

## Why we rejected the longer escape

**Decision on Dec 18.** Keep the existing bot. A trial that favored more distant stops lost 90 workers against 67 for the control on ten matched fresh starts. It also failed to send more groups beyond the estimated reach of the pursuing Cyclone. The next question is whether the workers can continue past the stop. A safe route into a pocket may still leave the group surrounded.

In TvT seed 5207801 east the original 16 SCVs received a Move toward the main at loop 193. At loop 237, eleven got the same Move back toward the natural. All eleven died. Feeding the observed positions and motion into the terrain route check reproduced the same eleven warnings. Using the same positions without motion produced zero. The control in the earlier trial also turned workers around and lost only one. This is why the experiment retained warnings about moving enemies.

The trial changed only the tactical choice of a temporary stop. It checked whether a fast ground pursuer could reach firing distance by the next group retry, including the rounded minimap click. It kept shorter options when terrain left no alternative. The first version used the enemies that triggered evacuation. A separate test showed early Marines could trigger the retreat while their Cyclone escort was missing from that list. The revised version included nearby escorts when testing the stop. Both versions stayed in frozen experiments. The table covers the revised version.

| Sample | Matched pairs | Worker losses, control to trial | Minerals gathered, control to trial | Change in net economy |
| --- | --- | --- | --- | --- |
| TvT, previously used seeds | 8 of 16 | 88 to 59 | 3,515 to 3,300 | +1,235 |
| ZvT, previously used seeds | 8 of 16 | 70 to 68 | 3,410 to 3,265 | -45 |
| PvT, previously used seeds | 9 of 16 | 10 to 19 | 4,590 to 4,520 | -520 |
| TvT, fresh seeds | 5 of 8 | 26 to 47 | 2,130 to 2,055 | -1,125 |
| ZvT, fresh seeds | 5 of 8 | 41 to 43 | 2,035 to 2,080 | -55 |

All 128 replays had distinct hashes. The scorer excluded 29 of 64 pairs for different setup loops. Seed 5207809 alone accounts for 22 of the 23 extra deaths on fresh starts. East, the control lost none of the nine workers it redirected together. The trial lost ten of eleven. West, those groups lost two of sixteen and fourteen of sixteen. Matched starts can still diverge before an order. Repeating these games with an unchanged bot on both sides would help quantify that variation.

**Repeat the check.** The control is `candidate-f00447ad0ac29c1334a3`, the revised trial is `candidate-a439363137c9231c5a0f` and the harness is `candidate-5e8ae0e799bce973a00c`. The previous transfer commands work with these names. Use seeds 5207800 through 5207807 for diagnosis and 5207808 through 5207811 to reproduce the fresh games. For Protoss omit the transfer flag and use 5207791 through 5207798. All these seeds are now used.

The first command below reviews the fresh Terran games. The remaining commands replay the first group redirect for each qualifying game across all four saved series. Run in Bash from the checkout on the arena host.

```bash
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks"
python3 -B tools/eval-loop/escape_review.py --summary "$checks/perimeter-new-0123"/pair[1-4][EW]
audit=$(mktemp -d "$checks/redirects-XXXXXX")
mkdir "$audit/out"
python3 -B tools/eval-loop/redirect_study.py stage "$audit/in" \
  "$checks"/{perimeter-0123,perimeter-test-0123,perimeter-new-0123,perimeter-pt-0123}/pair[1-8][EW]
podman run --rm --network none -v "$audit/in:/input:ro" -v "$arena/maps:/maps:ro" \
  -v "$audit/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/redirect_study.py capture /input /out /maps
python3 -B tools/eval-loop/redirect_study.py report "$audit/in" "$audit/out"
```

The first group redirect is one selection containing at least two original natural workers getting their first early redirect. Orders on the same loop remain separate. The reader counts later deaths through the end of the drill. The capture uses player vision one loop before that command. For parallel capture supply `--shards N --index I` once per index from zero through N minus one. Run the report after all shards finish.

Of 70 matched games, 56 had a group redirect. In 26 pairs, both games had a group redirect and exactly one visible Cyclone in the sample. Six first stops in each arm lay beyond the estimated reach. The estimate adds weapon range, both unit radii and 2.14 seconds of travel at the bot's configured speed. It omits terrain, acceleration, other weapons and Lock On. The distance is to the commanded point. The replay cannot establish arrival from that command. Use `jobs.json` and the sampled frames to check the underlying positions.

**Next experiment.** Measure time under fire along each feasible exit, including the next leg toward a working line. Check for delays before the first escape order. Run an unchanged control against itself before attributing small differences to a policy. Keep the 1700 release evaluation independent of these synthetic outcomes.

## Decide what changes next

| Evidence | Next experiment |
| --- | --- |
| Little sampled contact or missing unit identity | Improve capture. Do not manufacture absent units or treat missing observations as zeros. |
| Recurring ladder problem with few matches | Add a controlled drill and an easier control. Vary approach, force size, map and simultaneous pressure one factor at a time. |
| Correct intent, wrong unit assigned or order never issued | Trace perception, squad ownership, camera and accepted orders. Repair the responsible engine layer. |
| Predictions systematically wrong despite adequate observations | Train a shadow predictor on recorded inputs. Compare with the frozen model by matchup, opponent and scouting recency on a fresh holdout. |
| Legal, executed decisions differ in outcome from the same start | Test one action choice with matched seeds. Consider policy learning only after logging alternatives, execution and delayed costs on both fronts. |
| Repeated practice without held-out gains | Audit labels and opponent diversity. Reserve fresh opponents and starts before tuning again. |

For every experiment record the bot, matchup, build, source game and sequence IDs, intended decision, chosen layer, snapshot pair, seeds, game count, observed commands, worker losses, mining uptime and trade. Compare versions on several starts and separate control drift. Multiple encounters from one replay share a game outcome. Report distinct games and opponents. Never count clips as independent ladder wins.

Use the next uncovered situation to test a single behavioral change against a frozen control. Keep diagnostic cases outside promotion evidence. Continue the normal release gates in [ROLLOUT.md](ROLLOUT.md). A positive result on one seed cannot authorize a weight change or ladder release.

## Fight at several locations while running one bot

Run these drills on the arena host. The miner reads the current reviewed pro index. The default uses 2025 and 2026. Use `--since 2024` to expand coverage. The same patch and starting-condition exclusions as the review apply. Use a compiled, frozen evaluation snapshot and a separate output directory. Keep these exploratory scores out of promotion and training labels.

```bash
set -e
arena="$HOME/sc2-local-arena"
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
out=$(mktemp -d "$arena/eval-loop/runtime/checks/fronts-XXXXXX")
snapshot=$(python3 -B - "$arena" <<'PY'
import json, sys
from pathlib import Path
arena = Path(sys.argv[1])
state = json.loads((arena / "eval-loop/runtime/status.json").read_text())
print(arena / "snapshots/eval-loop" / state["candidate"])
PY
)
test -f "$snapshot/lib/compiled/bot-runtime_rkt.zo"
python3 -B tools/eval-loop/mine_fights.py "$out/catalog.json"
python3 -B tools/sc2-tactics-arena.py --validate --scenarios "$out/catalog.json"
python3 -B tools/sc2-tactics-arena.py --repo-dir "$snapshot" --arena-dir "$arena" \
  --maps-dir "$arena/maps" --mode duel --opponent dummy --suite all --race all \
  --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 1953 --workers 3 \
  --scenarios "$out/catalog.json" --out "$out/arena.json" \
  --stream-jsonl "$out/stream.jsonl" --save-replays-dir "$out/replays"
python3 -B tools/eval-loop/fight_report.py "$out/catalog.json" "$out/sites.csv" "$out/arena.json"
echo "$out"
```

Each exercise puts one bot in one SC2 game. The scripted opponent has an independent group at each position and targets only visible local enemies. The sites are at least 36 map units apart. All groups spawn together. A site is won by eliminating the opposition. Leaving the 12-unit radius with an enemy still inside concedes that position. This tests an explicit hold order. A withdrawal can be sensible in an actual game. The outcome freezes when a site resolves. Winning the whole exercise requires winning every fight.

- **Observed** exercises start from separated locations in one tracker sample of a pro game, played from each side. A casualty within 120 game loops anchors the search at each site. The miner counts distinct observed tags within 11 map units and requires compatible ground forces on both sides. Tracker coverage is sparse. Unrecorded units, upgrades, health and exact formations are unknown. Spawn geometry is standardized.
- **Composite** exercises combine observed forces from separate contacts in the same matchup. Three, four and five fights build on the same initial groups. These are synthetic combinations. Several sites may come from one replay. Keep all samples from that replay together in any future training split.
- **Economy** exercises keep eight starting SCVs and three fights constant while switching macro off and on. Compare actual worker counts and mineral collection over 560 loops in `concurrent.macro`. Check `combat_end` and accepted command times before attributing production to the fighting period. Match the map, seed, start position, start loop and initial combat positions across runs. A common seed alone does not fix the spawn.

Use `sites.csv` to check which groups received a unit target or a point order within their own site. An order can include multiple groups and still have a local target for one group. A weapon can fire automatically without any order. The peak counts how many groups took damage or lost a unit within the same 22-loop window, on either side. A low peak can reflect early withdrawal. Keep these trials in the results. The CSV export rejects missing exercises, duplicate results, changed provenance and invalid setups.


### Check where both armies appeared

In an open field, the ends of a formation can land on a cliff even when the center is clear. SC2 may then create the right number of units on a distant part of the map. The arena checks the ground around each planned spawn for ordinary mobile combat drills. When a spawn is blocked it looks for another site for both armies together.

Inspect the recorded center and any displaced units before scoring a run.

```sh
jq '.scenarios[] | select(.formation_check) | {id, win_type, formation_check}' "$study/result.json"
```

A unit more than 12 tiles from every planned spawn for its side and type triggers `invalid_setup`. The threshold allows normal packing. Smaller shifts, missing units and two groups of the same type appearing together can escape this check. Check the first owner observations in `fight_snapshots.start` for close comparisons. The league report and practice accounting also check older records with a plan and starting observations.

When varying the position of an escort, keep the main force and opponent at the same actual coordinates in each arm. If the arena chose different centers, find a common walkable patch for all variants and repeat. Compare the first orders, enemy kills and self-detonations separately.

### Compare two bot snapshots at each location

Use one saved catalog, arena script, map, step size and seed. Save the first run above as the control. Set `challenger` to a second compiled snapshot. Ask the challenger to use the same starting locations.

```bash
python3 -B - "$out" <<'PY'
import json, sys
from pathlib import Path
folder = Path(sys.argv[1])
games = json.loads((folder / "arena.json").read_text())["scenarios"]
(folder / "starts.json").write_text(json.dumps({s["id"]: s["p1_start_xy"] for s in games}))
PY
test -f "$challenger/lib/compiled/bot-runtime_rkt.zo"
python3 -B tools/sc2-tactics-arena.py --repo-dir "$challenger" --arena-dir "$arena" \
  --maps-dir "$arena/maps" --mode duel --opponent dummy --suite all --race all \
  --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 1953 --workers 3 \
  --start-file "$out/starts.json" --scenarios "$out/catalog.json" --out "$out/new.json" \
  --stream-jsonl "$out/new.jsonl" --save-replays-dir "$out/new-replays"
python3 -B tools/eval-loop/fight_report.py "$out/catalog.json" "$out/paired.csv" \
  "$out/new.json" --baseline "$out/arena.json"
```

The arena waits for the same setup boundary before spawning the groups. The comparison checks the actual combat start loop, spawn, both armies' positions at every site, upgrades, races, engine, map and seed. A single mismatched location excludes the whole exercise because each site competes for the same attention. Excluded rows retain the reason and have an empty win delta. Compare actual outcomes as well as wins. For example, an unresolved fight and a lost fight both score zero wins.

Report observed pairs separately from composites. Count repeated local forces once when measuring novelty. The larger drills reuse their smaller subsets. Both perspectives, macro controls and repeats on another spawn also share source material. Keep those dependencies in mind when judging how well a change might transfer to ladder games.

### How much does a second fight cost at home?

Use the same compiled snapshot and arena directory as above. A worker death must occur within 12 map units of a completed, live town hall. The tracker must show the killer's unit type nearby and a separate engagement at least 32 units away at the same sample. The two casualty times can differ by up to 240 loops. Count actual overlap in the drill using `simultaneous_damage`. Save the source replay, patch and game time with each result.

The arena starts eight workers gathering at the main. It spawns the recorded raiders and any recorded guards in standard positions. The real base could have had more workers or unseen defenders. The scripted raiders prioritize visible original workers nearby. Evacuation is allowed. The control removes the distant fight and keeps the bot, home forces and starting positions fixed.

```bash
raid_dir=$(mktemp -d "$arena/eval-loop/runtime/checks/raids.XXXXXX")
python3 -B tools/eval-loop/mine_fights.py --raids "$raid_dir/both.json"
python3 -B tools/eval-loop/mine_fights.py --raids --alone "$raid_dir/alone.json"
run_raid_drills() {
  local arm=$1
  shift
  python3 -B tools/sc2-tactics-arena.py --repo-dir "$snapshot" --arena-dir "$arena" \
    --maps-dir "$arena/maps" --mode duel --opponent dummy --suite all --race all \
    --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 3377 --workers 3 \
    --scenarios "$raid_dir/$arm.json" --out "$raid_dir/$arm-results.json" \
    --stream-jsonl "$raid_dir/$arm.jsonl" --save-replays-dir "$raid_dir/$arm-replays" "$@"
}
run_raid_drills both
python3 -B - "$raid_dir" <<'PY'
import json, sys
from pathlib import Path
d = Path(sys.argv[1])
games = json.loads((d / "both-results.json").read_text())["scenarios"]
(d / "starts.json").write_text(json.dumps({s["id"] + "-alone": s["p1_start_xy"] for s in games}))
PY
run_raid_drills alone --start-file "$raid_dir/starts.json"
python3 -B tools/eval-loop/fight_report.py "$raid_dir/both.json" "$raid_dir/pressure.csv" \
  "$raid_dir/both-results.json" --alone "$raid_dir/alone-results.json"
python3 -B tools/eval-loop/fight_report.py "$raid_dir/both.json" "$raid_dir/sites.csv" \
  "$raid_dir/both-results.json"
```

Read one home row per matched pair in `pressure.csv`. Columns starting with `prior_` refer to defense alone. Compare the original workers still present, how many of those have mining orders and total minerals collected over 560 loops. Workers trained later can mask losses. A missing worker tag can also mean a morph. Check replay kills before attributing a death. A home win requires eliminating the raiders while retaining an original worker and the original town hall. If both sides remain, use the worker and mining measurements even when the result is unresolved. Join to the distant result in `sites.csv` by exercise ID.

Count a confirmed SC2 defeat or the destruction of the original town hall as a home loss. The arena records the death event by tag so lifting a Command Center still counts as survival. Older reports leave the town hall columns blank. Check their saved replays, especially for a death on the last step. Keep the result of any distant fight and inspect the replay for a destroyed town hall. Workers can survive a defeat. A shorter game cuts off mineral collection, so the report shows the defeat totals for all matched pairs and compares mining totals only when both sides finished the full window. Check both counts together. The CSV retains the last measurements and the duration for each side. A timeout or unknown game ending is still an incomplete run.

Use `--baseline` with two simultaneous runs to compare revisions. Keep that separate from `--alone`, which tests the effect of distant combat within one revision. Count source games separately from repeated situations. The default starts in 2025. For older validation add `--since 2024` to both mining commands and separate years by the source metadata in the catalog.

### Check how much the unchanged bot varies

Run the baseline again with the same catalog, starting locations, seed, arena script, map and step size. Save separate results and replays. Use the three reports together.

```bash
python3 -B tools/eval-loop/fight_report.py "$out/catalog.json" "$out/three.csv" \
  "$out/new.json" --baseline "$out/arena.json" --repeat "$out/repeat.json"
```

A mismatch in any run excludes that exercise from both comparisons. The report checks the repeated bot revision. Columns beginning with `prior_` and `repeat_` describe the two unchanged runs. Unprefixed results describe the candidate. A changed win in the repeat shows that even matched starts can play out differently. Check for worker losses, interrupted mining and SC2 defeats across all three runs. A single repeat cannot establish statistical significance.

### Do workers return when a raid leaves?

Use `--recovery` to mine worker losses where all sampled raiders left the mineral line. The miner checks a 12-unit radius around a completed town hall. It requires the same tracker indices, owners and types at least 20 units from home 240 loops later, with no intervening birth or type change at those indices. The hall must stay in place and no opponent may be sampled within 15 units at that next observation. Sparse positions can miss units. This selects a subset of ground raids with positive evidence of departure. It does not measure the professional player's mining orders.

Each home source stores `raider_positions` as rows of index, type, first x and y, then next x and y. The arena orders surviving home attackers back toward their own base halfway between samples, at loop 120 of the drill. That timing and path are experimental choices. Distant groups keep fighting. A clean withdrawal can leave the combat result unresolved.

Run the following after defining `run_raid_drills` above. The first catalog keeps any observed simultaneous combat. The optional stacks add fights from distinct games to solo raids. Each extra fight matches the matchup, year and patch. The larger side has at most three times the unit count and 1.5 times the approximate unit cost from the replay review weights. These filters still allow counters and terrain advantages. Report composites separately. They reuse the same opening groups as the number of sites increases and omit raids without enough qualifying games.

```bash
python3 -B tools/eval-loop/mine_fights.py --recovery "$raid_dir/recovery.json"
run_raid_drills recovery
python3 -B tools/eval-loop/fight_report.py "$raid_dir/recovery.json" "$raid_dir/recovery.csv" \
  "$raid_dir/recovery-results.json"

for n in 3 4 5; do
  python3 -B tools/eval-loop/mine_fights.py --recovery --stack "$n" "$raid_dir/load$n.json"
  python3 -B - "$raid_dir" "$n" <<'PY'
import json, sys
from pathlib import Path
d, n = Path(sys.argv[1]), sys.argv[2]
games = json.loads((d / "recovery-results.json").read_text())
by_id = {g["id"]: g for g in games["scenarios"]}
plan = json.loads((d / f"load{n}.json").read_text())["scenarios"]
assert plan, "No qualifying stacks for this size"
starts = {s["id"]: by_id[s["solo_id"]]["p1_start_xy"] for s in plan}
games["scenarios"] = [by_id[s["solo_id"]] for s in plan]
(d / f"prior{n}.json").write_text(json.dumps(games))
(d / f"starts{n}.json").write_text(json.dumps(starts))
PY
  run_raid_drills "load$n" --start-file "$raid_dir/starts$n.json"
  python3 -B tools/eval-loop/fight_report.py "$raid_dir/load$n.json" "$raid_dir/load$n.csv" \
    "$raid_dir/load$n-results.json" --alone "$raid_dir/prior$n.json"
done
```

Check `withdraw_order` against the planned delay. The last uninterrupted interval without opposing combat units within 15 units starts at `clear_loop`. Both clients supply positions for scoring. A blank means there was no such interval at the end or the run predates tracking. Raiders can still threaten an evacuated worker outside that radius.

Of the original workers alive without mining orders at clearance, `resumed_end` counts how many of those same workers have mining orders at the end. Compare it with `paused_at_clear`. The delay to the first such order is `first_resume` in loops. A missing delay can mean nobody paused or nobody resumed. Check the replay for deaths, construction or other tasks before calling anyone idle. `mined_after_clear` counts minerals from the whole economy during the final clear interval. Its duration varies. Use total minerals over equal windows for comparisons and check supply, since extra units can change production. Check `simultaneous_damage` before counting a full overlap. Compare the same matched home situations across sizes and rerun unchanged controls before attributing a difference to the bot.

### Check the original fight before drawing a lesson

Pass `--play "$arena/eval-loop/runtime/play"` to `fight_report.py` to add each side's nearest completed grounded town hall distance, deaths and deaths beyond the drill roster by unit type. The audit uses the pro contact location, a radius of 11 and the 120 loops before and after the sample. Excess deaths can reflect missing units, reinforcements or earlier losses. Count distinct replay, side, sample and location combinations before using repeated failures to choose a training target.

For stricter comparisons, add `--open-field` to the `--recovery --stack` command in the loop above, using a fresh directory. This removes added fights within 12 units of a completed town hall on either side, those with excess deaths and those where the sample boundary cuts through a group. The home raid stays unchanged. Skip sizes with no qualifying stacks.

Run `fight_report.py` with `--play` on existing drills. When `pro_group_clipped` is true, inspect `pro_our_omitted_neighbors` and `pro_enemy_omitted_neighbors`. The check counts supported fighters outside the 11-tile circle within three tiles of a sampled ally inside it at the same tick. It credits extra units of that type already in the drill. Blank means unassessed, including worker raids. This is a proximity check. It cannot establish who fought, or recover unseen units, creep, elevation or upgrades. Try adding the missing rank and varying the enemy response before using a loss to change tactics or create training labels.

### Did the distant group actually fight?

Read weapons and orders separately. A point Attack outside the site can still engage enemies along the way. The report counts these as `distant_attack_moves` and plain Move clicks outside the same radius as `distant_moves`. Check both sides' cooldown rises within 12 map units of the starting site until the local objective resolves. For each original team, `ours_shooters` and `enemy_shooters` count distinct units with a rise. The corresponding `_resets` columns count all observed rises and `_first_reset` records the first elapsed loop. A rise indicates weapon activity and does not confirm damage or identify the target. Short cycles can fall between samples. Blank weapon counts mean the recording lacks this instrumentation.

In mirror matchups, exchange the armies away from home while keeping the bot, home defense and map start fixed. Each distant group takes the opposing pro perspective. This tests how the bot performs with either army. Unit collision, supply use and the path back home can still change. Use the following with `run_raid_drills` above and a fresh directory. Set `n` to the number of sites.

```bash
n=5
for side in original swapped; do
  python3 -B tools/eval-loop/mine_fights.py --recovery --stack "$n" --open-field \
    --field-side "$side" "$raid_dir/$side.json"
done
run_raid_drills original
python3 -B - "$raid_dir" <<'PY'
import json, sys
from pathlib import Path
d = Path(sys.argv[1])
games = json.loads((d / "original-results.json").read_text())["scenarios"]
starts = {g["id"] + "-swap": g["p1_start_xy"] for g in games}
(d / "swap-starts.json").write_text(json.dumps(starts))
PY
run_raid_drills swapped --start-file "$raid_dir/swap-starts.json"
python3 -B tools/eval-loop/fight_report.py "$raid_dir/original.json" "$raid_dir/sides.csv" \
  "$raid_dir/original-results.json" --swapped "$raid_dir/swapped-results.json" \
  --play "$arena/eval-loop/runtime/play"
```

Exclude the entire pair for a changed home setup, site or incorrect roster. The swap check allows SC2 to separate overlapping units within each validated spawn. Ordinary revision comparisons still require exact starting positions. Keep unchanged armies as repeat controls, including one-on-one fights. For uneven groups, review losses on both sides first. Before diagnosing a bad retreat, compare value traded with the cost of giving up the site. Check the original pro contact and nearby support before labeling a training example.

### Does the firing line chase a wounded enemy?

Start with the units involved in a missed volley. The first argument selects the matchup from our perspective. The second lists our unit types, counted together. The third selects the enemy type. Each site needs at least two units on each side matching those filters. The miner uses each qualifying contact once and distributes them over simultaneous fights. Add `--open-field` to exclude contacts near bases and those with unrepresented deaths. Check how many remain before scheduling.

Use the compiled snapshot and `run_raid_drills` function above. Give the output a fresh directory for each comparison.

```bash
raid_dir=$(mktemp -d "$arena/eval-loop/runtime/checks/pursuit.XXXXXX")
python3 -B tools/eval-loop/mine_fights.py "$raid_dir/pursuit.json" \
  --since 2025 --pursuit ZvP roach,hydralisk stalker
run_raid_drills pursuit
python3 -B tools/eval-loop/fight_report.py "$raid_dir/pursuit.json" "$raid_dir/pursuit.csv" \
  "$raid_dir/pursuit-results.json" --play "$arena/eval-loop/runtime/play"
```

The pro replay supplies local rosters. The arena standardizes geometry and starting health. The scripted opponent pulls one unit toward the edge of the site once its combined health and shields drop below its maximum hull health while another of the same type survives. The rest keep attacking. A blank `pull_order` means the script never issued that move. A recorded loop measures the first order. Verify movement and actual chasing from player vision before attributing a loss to targeting.

Repeat the unchanged bot and the candidate at matched starts using the same catalog. Pass the original and repeat reports to `fight_report.py` with `--baseline` and `--repeat`. Compare `baseline_pull_order`, `repeat_pull_order` and `pull_order`. Keep all starts in the outcome comparison, including fights that ended before a pull. Report trigger counts separately. A change in damage output can itself affect whether a pull happens.

### Mix the older drills with each other and with pro contacts

Start with a situation the bot mishandles. Keep it at site one and play it twice on the same bot, first with simultaneous pressure and then by itself. The control keeps the same upgrades, time limit and home economy. Use the `run_raid_drills` function defined above with a frozen snapshot. This example tests whether the Ravagers still use Corrosive Bile against sieged tanks while the bot runs its base and fights in three other places.

```bash
raid_dir=$(mktemp -d "$arena/eval-loop/runtime/checks/mix.XXXXXX")
python3 -B tools/eval-loop/mix_drills.py "$raid_dir/both.json" \
  --controls "$raid_dir/alone.json" --sites 4 --macro --seed 4 \
  --play "$arena/eval-loop/runtime/play" --since 2025 \
  --pick sc2-real-z02-roach-ravager-vs-tank-bio
run_raid_drills both
python3 -B - "$raid_dir" <<'PY'
import json, sys
from pathlib import Path
d = Path(sys.argv[1])
games = json.loads((d / "both-results.json").read_text())["scenarios"]
(d / "starts.json").write_text(json.dumps({s["id"] + "-alone": s["p1_start_xy"] for s in games}))
PY
run_raid_drills alone --start-file "$raid_dir/starts.json"
python3 -B tools/eval-loop/fight_report.py "$raid_dir/both.json" "$raid_dir/sites.csv" \
  "$raid_dir/both-results.json" --play "$arena/eval-loop/runtime/play"
python3 -B tools/eval-loop/fight_report.py "$raid_dir/both.json" "$raid_dir/pressure.csv" \
  "$raid_dir/both-results.json" --alone "$raid_dir/alone-results.json"
```

Repeat `--pick` to name more drills. Remaining spots take contacts from distinct pro replays of the same matchup. Without picks, the generator groups compatible original drills first. It uses each at most once per catalog. Change the seed to vary partners. Keep the generated catalogs with the results because the replay pool grows. Use `--open-field` to filter out pro contacts near bases. Each composite is a new test. Its open ground, upgrades and simultaneous opponents can differ from the source replay.

If a later fight fails, run that site alone at its original coordinates. For open-field mixed drills, the runner reserves earlier formations during terrain selection and spawns only the chosen fight. Keep the same bot, map, seed, start, upgrades and economy. This example uses the third fight in the preceding exercise.

```bash
python3 -B tools/eval-loop/mix_drills.py "$raid_dir/third.json" --catalog "$raid_dir/both.json" --isolate 3
python3 -B - "$raid_dir" <<'PY'
import json, sys
from pathlib import Path
d = Path(sys.argv[1])
games = json.loads((d / "both-results.json").read_text())["scenarios"]
starts = {s["id"] + "-alone-3": s["p1_start_xy"] for s in games}
(d / "third-starts.json").write_text(json.dumps(starts))
PY
run_raid_drills third --start-file "$raid_dir/third-starts.json"
python3 -B tools/eval-loop/fight_report.py "$raid_dir/both.json" "$raid_dir/third.csv" \
  "$raid_dir/both-results.json" --alone "$raid_dir/third-results.json" --alone-site 3 --follow
```

Check `excluded` before counting wins and `matched_tracking` before comparing trades. A solo win and a concurrent loss warrant tracing the first command that diverged. Check whether the camera arrived, whether the proposed order went through and whether a command for another fight interrupted it. Cooldown resets indicate weapon activity. They cannot tell you which target took damage.

For a busier version of the Ravager exercise, add `--min-pro-units 3 --pro-value-ratio 2`. Each added fight needs three or more units per side, and the more expensive force can cost at most twice as much as its opponent. The original drill stays unchanged. Check how many units fired at each site, the first local order, the first Bile order and the trade before retreat. The default still includes small harassment contacts. If too few separate replays qualify, reduce the number of sites.

To run older drills only, use this generation command in a fresh directory and follow the same run and reporting steps.

```bash
raid_dir=$(mktemp -d "$arena/eval-loop/runtime/checks/archive.XXXXXX")
python3 -B tools/eval-loop/mix_drills.py "$raid_dir/both.json" \
  --controls "$raid_dir/alone.json" --legacy-only --share-upgrades --sites 5 --macro --seed 5
```

The default requires identical upgrades for each player across original drills. SC2 applies them everywhere, including any pro sites. With `--share-upgrades`, each player receives the union of that player's upgrades. Check `added_our_upgrades` and `added_enemy_upgrades` before grouping these variants. The generator always matches the two races and time limit. The catalog lists exclusions. Keep running special terrain, static traps, transports with passengers, preconfigured forces and custom objectives in their native suites.

Use `sites.csv` for all fights and `pressure.csv` for site one. Exclude rows with a nonempty `excluded` field. Check how many sites actually took damage within 22 loops. Compare local orders, weapon activity, value lost, accepted ability commands and minerals mined over the full window. Mining appears once per game. Ability counts track accepted commands per issuing unit before the site resolves. Verify hits and targets in the replay. Support units count toward losses but cannot hold a position alone. A retreat can concede ground and still save the right units. Compare the native drill objective and replay before treating it as a mistake. Repeat the unchanged bot to check variation before changing policy.

### Follow the same units after a position falls

A unit can retreat, fight again, or die to a group that started elsewhere. Keep the original score for holding ground. Add `--follow` to the report command to count deaths through the end of the exercise. This works with the replay dependencies on `PYTHONPATH` and the saved replays from the run above.

```bash
PYTHONPATH="$arena/pylibs" python3 -B tools/eval-loop/fight_report.py \
  "$raid_dir/both.json" "$raid_dir/after.csv" "$raid_dir/both-results.json" \
  --alone "$raid_dir/alone-results.json" --follow
```

For paired totals use only rows with `matched_tracking` true. This requires matching starts and equal observation time across the arms. For the whole game omit `--alone` to include every site. Check `tracking_loops` and `loops_after_result` before comparing runs. Zero follow-up time gives no evidence about the retreat. An unresolved site has no late window.

To see whether an early advantage lasts, run the longer drill once per build. Add `--follow --at-loop 180 --at-loop 360` to the report. Compare `trade_at_180`, `trade_at_360` and `tracked_trade` on the same row. Each checkpoint includes deaths up to and including that loop after release. The report leaves out checkpoints beyond the observed window, unpriced comparisons and mismatched pairs. Repeating a short drill with the same seed can produce a different fight.

- `our_deaths` counts original units that died anywhere by the end of the exercise. `our_late_deaths` is the subset lost after the local result. The enemy columns use the same rule.
- For kiting drills, read `tracked_trade` alongside the position result. It subtracts our losses from enemy losses through the end of the exercise. Positive means a favorable exchange. `late_trade` counts just the part after the site verdict. These estimates use arena unit weights and assign deaths to the victim's starting site. A blank means the roster could not be priced against the recorded opening total.
- The exchange summary counts wins with negative trades and concessions with positive trades. It includes only sites with prices for every run and matching observation windows. For an archived control with a different naming convention, set `solo_id` in the mixed scenario to the original exercise ID before using `--alone`. The usual checks on the starting forces and positions still apply.
- Read `death_events` to see which units paid for a retreat. Compare both sides by starting unit and form at death. A surviving Medivac can mask extra Cyclone losses. Each event gives the loop since release, whether it followed the local result, and the victim's tracker tag (low 32 bits of the observation tag). Killer fields identify an original group when the replay supplies a matching tag. They stay null otherwise.
- `our_losses_by_enemy_site` groups those deaths by the killer's original site. `our_kills_by_enemy_site` groups kills credited to our original units by the victims' starting sites. These are group identities. Check the replay for the actual location. Unattributed deaths include missing killer tags and killers outside the starting forces. Never add kill credits to victim deaths.
- The host records a replay checksum with each new saved concurrent game. Older isolated reports can use a single sibling replay in `replays/` and aligned opening snapshots. Their recorded digest identifies the file used for this analysis. `checksum_verified` is false without an original checksum. Keep incomplete or ambiguous captures out of training.

A lower death count can come from avoiding a necessary fight. Check what the group protected, damage dealt, and mining during the same interval. Count repeated runs of the same situation separately from unique exposures.

### Check whether the first cast came in time

For drills with expected abilities, `first_ability_loops` records the first accepted command for each ability ID at that site. The time is relative to the start of combat. `first_cast_loop` is the earliest of those times. `first_cast_minus_damage` subtracts the first damage observed at that site on either side. A negative value means the order preceded that damage. A blank means a required event or its timing was unavailable. Old runs with counts alone keep blank timing fields.

Compare repeats of the same drill with the same upgrades, spawn and local forces. For example, separate a Disruptor's Purification Nova from a Stalker's Blink even when one command selected several groups. Inspect the target and eventual hits before attributing a loss to timing. A shared deadline across different builds or fights would hide the situations where waiting was appropriate.

### Reuse a mineral defense under simultaneous pressure

Run the mixed drill procedure above with this generation step. The example adds three fights to the original Mutalisk defense. Drop the pick to cover every compatible home defense. Change the site count to three or five to vary the pressure.

```bash
python3 -B tools/eval-loop/mix_drills.py "$raid_dir/both.json" \
  --controls "$raid_dir/alone.json" --home-defense --sites 4 --seed 123 \
  --play "$arena/eval-loop/runtime/play" --since 2025 --open-field \
  --pick sc2-def-rd12-pvz-mutalisk-harass-defense
```

Site one keeps the archived worker count, guards, raiders, time limit and upgrades. The arena distributes workers across the live mineral patches. Every worker must start gathering. Both arms run macro. Additional picks select compatible archived fights. Otherwise the generator uses compatible field drills first and fills remaining sites from distinct pro games. The open field filter applies to those pro contacts. The combination is synthetic. Use the original suite for drops, cloaked starts, buildings, special opponent scripts and the original net economy threshold.

In the mixed exercise, clearing the raiders while retaining a worker can count as a win. Check the town hall, minerals, remaining original workers and how many of them are mining. Add `--follow` to both report commands to trace casualties through the end of the game. Compare only rows with matching starts and equal observation windows. A Drone can leave the workforce to build. Count `original_worker_deaths` from replay deaths in worker form and keep other disappearances separate.

`our_friendly_fire_deaths` counts deaths credited to a different friendly starter. They remain part of `our_deaths_unattributed` because no enemy starting group gets credit. The victim's row lists `friendly_fire_events` with the loop since combat began, the killer's original site and both starting unit types. Check the replay for the actual ability and damage to survivors.

### Choose the kind of distant fight

Use `--pro-value-ratio 1.5` with `mix_drills.py` to sample contacts where the more expensive visible force costs at most 50 percent more than the other. This filters only the additional pro fights. Keep the archived drill unchanged. Check the resulting armies and their actual weapon activity. Equal spending can still give one side an advantage through range or splash. Omit the flag to include large mismatches for retreat practice.

For example, combine `--home-defense --pick sc2-def-rd38-zvp-queen-stalker-defense --since 2025 --open-field --pro-value-ratio 1.5 --sites 5 --seed 123` with the command above in place of its exercise options. Keep three of the same field contacts when scaling down to four sites. Compare the same bot twice at each size before judging a change. Record early game defeats even when they shorten the mining window. Compare worker deaths, minerals and surviving miners only over equal windows.

### Check the return trip after a worker escapes

In the archived Queen defense against three Stalkers, a Drone moved out of range, received a Gather order at 1.7 health and died after turning back. The patch was reachable. The automatic return trip toward the Hatchery passed through Stalker range. Check the selected worker and its health on the frame before the click. Damage can arrive between that observation and the first frame with the new order.

When releasing a moving defender, the tactical layer checks the approach from the patch to the near edge of the hall. It estimates one volley from each visible attacker covering the route. A lethal total rules out that patch for this worker. The estimate assumes the attackers can focus the miner. It does not predict actual target choices or projectiles already in flight. Workers without a move can still use a mineral walk to escape. Run `tests/defender-return-test.rkt` for the mixed selection, alternative patch, overlapping weapons and repeated shooter cases.

Recheck lost workers and time spent mining together. Six equal-window pairs on the original Stalker defense recorded 29 worker deaths on the baseline and 22 with the check. Minerals fell from 2,860 to 2,795. In 11 equal-window pairs from pro raids, deaths went from 54 to 49 and minerals from 335 to 360. A twelfth pro attack with seven Stalkers ended in an early defeat only on the candidate. Neither rerun reproduced the defeat. Keep that matchup in the regression set. Most of these pro contacts came from 2024. Use them to test geometry and local decisions, with separate checks for current balance.

### Can the natural escape while the main needs attention?

In Arena game 5214233 the natural Orbital was losing health to Reapers. Its line was empty and a bunker at the main kept requesting the camera. We replayed the last 30 seconds of player observations through the bot with fresh runtime state. With eight loops between samples the planner proposed 15 evacuations. None reached the wire. Matching the bunker request in the home defense queue brought the Orbital on screen. The order still requires fixation, recent damage, an idle evacuated hall, another completed base and a safe route to a mineral line. A Marine arriving before the click can close this window. See `tests/expansion-relocation-test.rkt`.

For live SC2, run both cases from `tools/parallel-relocation.json` with a compiled snapshot and a fresh output directory. This adapts the situation to Command Centers with workers and macro enabled. The added Supply Depot gives ordinary player vision at a third mineral line. The second case adds Marines at the natural.

```bash
mkdir -p "$raid_dir"
python3 -B tools/sc2-tactics-arena.py --repo-dir "$snapshot" --arena-dir "$arena" \
  --maps-dir "$arena/maps" --mode duel --opponent dummy --suite all --race Terran \
  --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 6543 --workers 2 \
  --scenarios tools/parallel-relocation.json --out "$raid_dir/results.json" \
  --stream-jsonl "$raid_dir/results.jsonl" --save-replays-dir "$raid_dir/replays"
```

Compare equal starting loops, `two_base_setup`, map, seed and durations with `two_base_valid` true. Check the depot position on new maps. A depot near the center of the mineral arc blocked the landing in an early experiment. Read `two_base.natural.hall` and the corresponding main history. Times are observed state changes in loops since combat began. A flying hall must return to ground to count as landed. Confirm the landing coordinates and check how much was mined. Keep deaths, missing observations and bases still in flight separate. Workers remain in their starting groups. The total also includes `other_worker_losses` among workers added later.

In the Dec 19 check (arena checks directory `flight-1448`), the original bot issued a lift in one of 24 recorded attacks and the revised bot did so in two. The extra order was for 5214233. Replay observations stay fixed after each command. Only count the first lift per hall. In live drills from both starts, both builds landed in all four Reaper-only runs per build across two rounds. The revised build landed with more health in three. Both builds lost the natural against Marines in all three comparable pairs. One Marine pair differed at setup. In the final round the Reaper-only totals were 24 versus 15 workers lost and 150 versus 105 minerals gathered. One revised run saved the building and gathered zero. Check where surviving workers can resume mining before calling this an economic improvement.

### Check who can act after a landing

In the Dec 19 player observations from `flight-1448/newC` (Reapers, bottom start), the natural landed at game loop 788. Twelve of the 13 survivors had no orders in at least 90% of the next 288 samples. Routes from eight SCVs crossed enemy fire. Their evacuation kept requesting the camera even when all moves were rejected. Four other SCVs had a clear route, but the outstanding evacuation kept the transfer from getting camera time. Replaying those observations through the revised bot produced a Gather for the four at loop 796. The previous bot issued none for them after landing. Check both the camera decision and the worker tags. A command on fixed observations cannot establish delivery of minerals.

Use the relocation command above with seed 6543 for both attacks and repeat the Reaper attack with seed 3357. Pair by attack, seed, spawn, start loop and full `two_base_setup`, including worker positions and orders. Keep early eliminations in the results. Check income in the live stream. The score field in these player captures stayed at zero even when the live stream recorded income.

In `income-1504` four of six pairs had identical setups. In those four the original and revised builds respectively gathered 1,435 and 1,690 minerals and lost 38 and 30 workers. The other two pairs differed in starting miners. One revised run there lost all 16 workers, 11 by the time the natural landed. Across all six runs per build, both passed the two Marine drills despite losing the natural, and both failed all four Reaper drills. Review the retreat and return to mining under continuing fire before interpreting the income change as better defense.

### Compare the drill catalog with local fights in pro replays

From the repo root on the arena host, use the reviewed player index and its raw replays. Keep 2024 separate. The effect index is keyed by replay hash and can be reused in the same directory when new games arrive. Use a fresh directory for each set of live trials.

```bash
arena=$HOME/sc2-local-arena
export PYTHONPATH="$PWD/tools/eval-loop:$arena/pylibs"
out=$(mktemp -d "$arena/eval-loop/runtime/checks/drill-comparison.XXXXXX")
python3 -B tools/eval-loop/drill_comparison.py "$out" --play "$arena/eval-loop/runtime/play" --runs "$arena/eval-loop/runtime/runs"
python3 -B tools/eval-loop/drill_report.py "$out"
google-chrome "file://$out/drills.html"
```

A match requires the same races and nearby role (raid, defense or field), all requested combat types on each side and at least two thirds overlap on each side. Overlap is twice the sum of shared counts divided by the combined count. A drill that calls for workers needs workers observed or lost on that side. The report checks requested upgrades separately at the sample loop. Inspect the closest replay before inferring a tactic. Several contacts can belong to one game. A kill or death involving an absent type in the following 120 loops can indicate reinforcements, a change of form or missing support. Use this flag to review coverage. Keep future events out of the bot's inputs.

For optional spell trials set `snapshot` to an existing frozen, compiled candidate. Each drill gets one isolated replay. The generator uses the sampled positions preceding a named spell product, requires its caster and rejects situations that would drop sampled units. It preserves supported upgrades. Health, energy, terrain and the scripted opponent can differ from the pro game.

```bash
python3 -B tools/eval-loop/spell_drills.py "$out"
python3 -c 'import json,sys
for s in json.load(open(sys.argv[1]))["scenarios"]:
    print(s["id"])' "$out/spell-drills.json" > "$out/ids"
while read -r sid; do
  folder="$out/spell-drills/$sid"
  mkdir -p "$folder/replays"
  python3 -B tools/sc2-tactics-arena.py --repo-dir "${snapshot:?set a frozen candidate}" \
    --arena-dir "$arena" --maps-dir "$arena/maps" --mode duel --opponent dummy \
    --suite all --race all --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 6543 \
    --workers 1 --scenarios "$out/spell-drills.json" --scenario-ids "$sid" \
    --stream-jsonl "$folder/stream.jsonl" --save-replays-dir "$folder/replays" \
    --out "$folder/arena.json" || break
done < "$out/ids"
python3 -B tools/eval-loop/spell_drills.py "$out" --results "$out/spell-drills"
python3 -B tools/eval-loop/drill_report.py "$out"
```

The results check both armies at spawn and look for the bot's named tracker product. An effect alone cannot establish targeting or damage. For neutral Force Fields use the Sentry creator tag to identify the player. Blink, Corrosive Bile and Psi Storm remain unverified by this method. The archived ability check in the catalog uses the latest scored run per unchanged drill across builds and may accept several alternative commands.

In the Dec 19 audit in `return-1521`, 36 of 303 combat drills matched a 2025 or 2026 site. Six had missing unit types in follow-up kills at every matching site. All seven optional trials on local build 75689 had the requested starting armies. The two Raven trials illustrate why a missing effect needs review. One drill ended in 40 loops before the pro Auto-Turret appeared at offset 110. In the other, a Siege Tank killed a Stalker 36 loops after the sample, but the sample contained no tank. Treat these as diagnostic cases and keep them out of release scoring.

### Compare mixed siege lines under player vision

Use the arena, output directory and compiled snapshot from the drill comparison above. Generate mixed Lurker and Siege Tank lines directly from 2025 and 2026 positions. Each line includes at least one mobile and one deployed unit of the same type. The miner keeps holds, even when the pro made no mode change. Each arm needs its own results directory. The following runs the candidate once per situation.

```bash
python3 -B tools/eval-loop/siege_drills.py "$out/lines.json"
python3 -c 'import json,sys
for s in json.load(open(sys.argv[1]))["scenarios"]:
    print(s["id"])' "$out/lines.json" > "$out/line-ids"
while read -r sid; do
  folder="$out/lines/$sid"
  mkdir -p "$folder/replays"
  python3 -B tools/sc2-tactics-arena.py --repo-dir "${snapshot:?set a frozen candidate}" \
    --arena-dir "$arena" --maps-dir "$arena/maps" --mode duel --opponent dummy \
    --suite all --race all --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 3357 \
    --workers 1 --scenarios "$out/lines.json" --scenario-ids "$sid" \
    --stream-jsonl "$folder/stream.jsonl" --save-replays-dir "$folder/replays" \
    --out "$folder/arena.json" || break
done < "$out/line-ids"
python3 -B tools/eval-loop/siege_drills.py "$out/lines.json" --results "$out/lines"
cp "$out/lines/line-results.json" "$out/line-results.json"
python3 -B tools/eval-loop/drill_report.py "$out"
```

The arena records the enemy types visible in the first playable observation delivered to the bot, the first contact loop and the largest simultaneous count of visible enemies of those types. These counts come from player vision. The replay check separately confirms the spawn and follows type changes for the original group through the shorter of 120 loops and the local drill. Mobilizing describes a change to mobile form. It does not prove displacement. Compare the first change only when the full opponent composition was visible at the start. Pro vision, health, terrain, reinforcements and objectives may differ.

In the Dec 19 check under `line-1545`, both builds matched the first change in two of the three full-contact starts on seed 3357. Both deployed against six Zealots where Serral first unburrowed and both won. Against seven Zealots at loop 28560 of the same game, one build saw the opponent late and the other never saw one. Keep both outcomes in the record. That pair cannot measure the effect of the planner change. Check the regression in `tests/siege-leapfrog-test.rkt` for a controlled example where a mobile front unit must deploy before the last covering Lurker can leave.

### Work backwards from a pair of units

The drill comparison above builds a replay hash index in `pairs/`. Reuse it when adding games. Each event links the full index and recycle bits of two units. A credited kill gives the victim and killer, even for a projectile that outlives its source. A targeted order requires one unambiguous selected unit and an enemy tag. Unknown selections and builds without a command decoder stay unclassified. Repeated targets can produce many orders. A named spell product links the creator to the spawned object. It does not identify who took damage.

Look at the preceding two position reports within 480 loops and earlier events for that pair. A change in separation needs the same tags at both times. Check each unit's path before inferring pursuit or retreat. The nearest opponent of each type within 11 tiles can suggest a place to look even when nobody dies. Proximity alone establishes neither vision nor combat.

The report keeps the old casualty samples, adds disjoint local samples around interactions and checks the same roster criteria. The interaction filter can also find relevant pairs in very different armies. For example, review a Reaper attacking a worker even when an unrelated army is fighting elsewhere. Check role, other threats, reinforcements, terrain and upgrades before using an example as a drill. Spell generation now requires the actual creator to be in the starting sample. Keep trials with inconsistent spawn loops in `spell-exclusions.json` and out of the denominator.

For actual player vision, start with the comparison directory above before staging any previous captures. These examples use AI Arena build 75689 and the matching local map files. The ladder index accepts a folder of numbered replays. Use a fresh output directory for a different capture set. Pass the same `--source` and `--targets` to both vision commands to examine other unit types. Choose games with one victim side for that interaction.

```bash
python3 -B tools/eval-loop/pair_events.py "$out" --ladder "$arena/replay-review-867078a6"
python3 -B tools/eval-loop/pair_vision.py "$out" --stage 5213174 5212978 5212975
podman run --rm --network none -v "$out/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$out/out:/out:rw" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 -B /input/observe_workers.py /input /maps /out
python3 -B tools/eval-loop/pair_vision.py "$out"
python3 -B tools/eval-loop/drill_report.py "$out"
```

Match the two exact tags under the victim player's fog of war at four-loop intervals for the preceding 224 loops. Preserve frames where the victim's order is visible and the attacker disappears. Hidden attackers and radar blips get no position. The player may see a threat through another unit. A sampled order can have been issued earlier. Group victims by game, killer and death loop to spot clustered losses.

In `detector-1556` the 66 recent pro games gave 231 of 303 combat drills a related action and 38 a comparable roster, up from 36 on casualty samples alone. The 603 games from 2024 stayed separate. In three selected ladder losses, 61 worker deaths shared 29 game, killer and loop combinations. In game 5212975 at loop 19219, ten Probes died to a different mine from their attack target. Test the worker response with two mines, a gap in detection and a control with one mine. Compare worker losses, time away from mining and cleanup of the threat across identical starts. Use the future killer only for review. The playing bot gets the information available at each decision.

Use the **Movement only** filter to find drills with a distance change but no matching kill, targeted order or spell product. Movement has no assigned attacker. For base defense, check that the friendly member of the pair is a worker. The old filter required an enemy action against a worker even for movement.

Rechecking the same games in `backup-1734/movement` recovered movement examples for 30 of 68 recent base-defense drills and 50 in the separate 2024 set. Of those 30 recent drills, 27 already had shared actions elsewhere. One of the three others is the Widow Mine drop defense. At loops 23280 and 23760 in SHIN vs LiquidClem, a Drone and Medivac were 16.55 and 7.62 tiles apart. Check the flight path, cargo, deployment and player vision before using that encounter as a drop. Two different Drone defense drills point to the same Drone and Probe in FalconsSolar vs trigger. Count this once when measuring exposure.

### Recover the roster before an interaction

Rerun the drill comparison and report above with the existing pair index. In **Find a drill**, choose **Recovered earlier** for examples that the usual site search missed. **Any roster match** combines both searches once per drill. Keep the two time periods separate. The earlier examples are diagnostic and do not enter the spell drill generator or the release score.

Start from a targeted order, a credited kill or a measured change in separation. Look back at most 240 loops for the latest shared position report strictly before it. The full tags have to supply both positions. Check each against the archive slot, owner, unit form and coordinates. Require both units within 11 tiles of their midpoint. Center the normal roster and research checks there, preserving the defender's perspective and using only worker positions and base locations already known. Several pairs can share a fight. Count repeated orders for the same directed pair on one earlier frame once. Keep movement distinct from direct events.

The report traces the example tags from that earlier frame through 720 loops after the event or the replay end. Later events are for review only. A probable Archon merge needs the original tracker, a single Archon completion on that side at that loop and exactly two nearby Templars removed without credited killers. Both must have existed at initialization. Check for other possible causes. Missing tracker events do not prove survival, ability use or vision.

In the Dec 19 run under `checks/throughput-1953/study`, 5,927 of 25,559 recent orders and kills had synchronized earlier positions within one update. Of those, 5,611 passed the distance and archive checks. The 66 recent games matched 38 drills at sites. Earlier rosters around orders and kills added seven drills and movement added one more. The separate 603 games from 2024 went from 99 to 110. In ShoWTimE versus SHIN, the High Templar in the movement example received four kill credits after the Zergling died. Its probable merge started at loop 14151 and completed at 14343. The sample also contained Lurkers, Hydralisks and Roaches. Check those threats before drawing conclusions from the simpler drill.

### Check tracker coverage against player vision

Use the pro comparison directory above as `out`. Set `study` to a fresh path under the arena. The default picks the most recent compatible archived external win and loss available per entry since upload. Use `--stage-all` instead of `--stage` for all compatible archived post-upload external games in the current listing, including draws. This can take substantial SC2 time. Reuse the completed captures for further analysis.

```bash
set -e
study="$arena/eval-loop/runtime/checks/attack-pairs-$(date +%s)"
python3 -B tools/eval-loop/pair_audit.py "$study" --stage
podman run --rm --network none -v "$study/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$study/out:/out:rw" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 -B /input/observe_workers.py /input /maps /out
python3 -B tools/eval-loop/pair_audit.py "$study" --pairs "$out/pairs"
python3 -B tools/eval-loop/pair_drills.py "$study"
```

Open `audit.html`. Each game uses the first ten minutes or the available duration. Compare the same credited kills with identified units three ways. First use tracker positions on the previous 240-loop boundary. Then look for both tags under the bot's vision at that same tick. Finally use all observations taken every 16 loops in the preceding 240. These sets can differ in either direction. Preserve the original side, full index and recycle bits. Missing positions cannot establish visibility. The local engine supports build 75689. The pro samples here use tracker positions only.

The second search starts from a visible attack order even when neither unit dies. It counts a directed pair once per replay. Simultaneous orders have centers at least 32 tiles apart in the same observation, including attacks already in progress. Several pairs can share one fight and one loss. Compare matchup, base context, unit types and combat count overlap on both sides. Later credited deaths in the next 224 loops stay separate from retrieval. The overlap filter can admit different supporting units. Inspect the two rosters before treating a peer as a training example.

The field drill generator uses only direct pro evidence with at least two thirds overlap per side. It keeps one example per pro game, frame and side and rejects unsupported armies. It reuses the pro positions and supported upgrades. Tracker positions are rounded and the local map, health, vision and opponent policy can differ. The trials are diagnostic. Run the Marine versus Stalker subset with two frozen compiled snapshots from the active trial as follows.

```bash
run="$study/marine"
mkdir "$run"
python3 - "$study/pair-drills.json" "$arena/eval-loop/runtime/release/trial.json" "$run" <<'PY'
import json, sys
from pathlib import Path
catalog, trial, run = map(Path, sys.argv[1:])
pins = json.loads(trial.read_text())
ids = [s["id"] for s in json.loads(catalog.read_text())["scenarios"]
       if s["reference"]["ladder"]["pair"] == ["marine", "stalker"]]
(run / "config.json").write_text(json.dumps(dict(ids=ids, baseline=pins["baseline"], candidate=pins["candidate"])))
(run / "ids").write_text("".join(s + "\n" for s in ids))
PY
for arm in baseline candidate; do
  revision=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$run/config.json" "$arm")
  snapshot="$arena/snapshots/eval-loop/$revision"
  test -f "$snapshot/lib/compiled/bot-runtime_rkt.zo"
  while read -r sid; do
    folder="$run/$arm/$sid"
    mkdir -p "$folder/replays"
    python3 -B tools/sc2-tactics-arena.py --repo-dir "$snapshot" --arena-dir "$arena" \
      --maps-dir "$arena/maps" --mode duel --opponent dummy --suite all --race all \
      --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 3357 --workers 1 \
      --scenarios "$study/pair-drills.json" --scenario-ids "$sid" --rev-id "$revision" \
      --out "$folder/arena.json" --stream-jsonl "$folder/stream.jsonl" --save-replays-dir "$folder/replays"
  done < "$run/ids"
done
python3 -B tools/eval-loop/pair_drills.py "$study" --results "$run"
```

The Dec 19 sample in `checks/recover-2008` includes 24 games from all twelve entries. The three methods found 391, 998 and 1,642 of 1,667 pairs. Among 6,390 attack pairs, 1,006 matched a direct pro example with similar counts. Those matches reused 127 distinct pro frames. The 102 generated drills included twelve Marine versus Stalker cases. Both frozen builds won two and lost six with matched starts and contact. Three starts differed in visibility. In the remaining exercise, six Marines began out of sight of two Stalkers. Across six paired runs at five requested seeds, at least one build never saw the enemy in every pair. Track failures to reach contact separately from fighting strength. Recheck the approach before attributing a draw to a tactical change.

### Test worker defense against overlapping mines

In AI Arena game 5212975 a line of Probes pursued one mine through another mine's range. The first mine stopped about 5.5 tiles from the last Nexus. The exercises rotate the approach away from the mineral patches and replace the full battle with one mine, two mines or a mine with three Marines. Each race gets 16 workers and a detector. The mines start burrowed. The tests isolate the response after arrival and leave out the approach and the rest of the siege.

Set `baseline` and `candidate` to frozen compiled snapshots. Use the `arena`, `out` and `PYTHONPATH` from the drill comparison. Run the short set first. The longer set changes both the seed and the second mine's flank, so compare builds within each set.

```bash
set -e
for batch in short long; do
  study="$out/mine-trials/$batch"
  mkdir -p "$study"
  seed=6543
  options=(--paired-mining)
  if [ "$batch" = long ]; then seed=3357; options+=(--long); fi
  score=(python3 -B tools/eval-loop/mine_defense.py "$study" "${options[@]}")
  "${score[@]}" > "$study/ids"
  paired=()
  for arm in baseline candidate; do
    trials="$study/$arm"
    while read -r sid; do
      folder="$trials/$sid"
      mkdir -p "$folder/replays"
      python3 -B tools/sc2-tactics-arena.py --repo-dir "${!arm}" \
        --arena-dir "$arena" --maps-dir "$arena/maps" --mode duel --opponent dummy \
        --suite all --race all --map AcropolisAIE.SC2Map --step-size 4 --duel-seed "$seed" \
        --workers 1 --scenarios "$study/mines.json" --scenario-ids "$sid" "${paired[@]}" \
        --stream-jsonl "$folder/stream.jsonl" --save-replays-dir "$folder/replays" \
        --out "$folder/arena.json"
    done < "$study/ids"
    "${score[@]}" --stage "$trials"
    podman run --rm --network none -v "$trials/in:/input:ro" -v "$arena/maps:/maps:ro" \
      -v "$trials/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
      -B /input/observe_workers.py /input /maps /out
    if [ "$arm" = baseline ]; then
      "${score[@]}" --baseline "$trials"
      paired=(--start-file "$study/starts.json")
    fi
  done
  "${score[@]}" --baseline "$study/baseline" --candidate "$study/candidate"
done
python3 -B tools/eval-loop/drill_report.py "$out"
```

Review the two mine cases separately from supported attacks. A group can change direction when another miner gets closer. Track the original worker by tag while it remains in range and is still attacking a mine. A visible enemy cooldown of zero persisted after observed mine kills on build 75689. The worker's time in range is a risk estimate. A mine can still fire. Check behavior when the lead worker dies, the target disappears, the guard force changes or another mine appears.

In `mines-1618` 11 of 18 final pairs matched map, build, starting base, spawn loops and whole tile positions. Count deaths over the first 672 or 1120 loops after the enemy spawn. The optional order capture ends at absolute loop 672 or 1120, before the death window ends. Orders indicate assignments and cannot establish delivered income. Check net score only with matching start and duration. The net score includes enemy value destroyed and a penalty per lost worker.

The five matched two-mine pairs lost 22 workers on baseline and 10 on candidate. Both cleared all ten mines. The four matched Marine-supported pairs lost 20 and 18 workers respectively. Restricting the latter to the three with equal scoring durations gives 10 and 13. Both Terran controls lost more SCVs with the candidate. In those runs five of the six additional deaths occurred before the first sampled frame with a mine visible without Marines. Compare the first Marine volley and SCV targets in these runs before attributing the difference to the isolated mine response. Keep the remaining seven pairs available to review setup differences.

### Work backward from a mine hitting a worker

Run the following after building the pro pair index above. The first command reads the indexed replays and joins their hashes to the dated player records. The report keeps 2024 separate.

```bash
python3 -B tools/eval-loop/mine_defense.py "$out" --pro-pairs "$out/pairs"
python3 -B tools/eval-loop/drill_report.py "$out"
```

In both samples, group opposing worker deaths by game, full killer tag and loop. Search the preceding 224 loops for credited kills within 11 tiles of any worker in the group. Include a Marine on the mine's side as either killer or victim. The coordinates refer to the victim. Earlier events can suggest related fights but cannot establish that the Marine covered the mine. Keep events on the impact loop out of the history. Use the replay hash, loop, tags and prior kills in `pro-mines.json` to inspect the original game. This sample misses nonlethal contacts and unidentified attackers. Never give the bot the future killer or outcome.

For repeated tests use a fresh study directory for each batch. Add `--guards` to the options above to run only the Marine cases. Repeat with the same frozen bot on both sides of the comparison to measure variation. Use `--paired-mining` throughout generation, staging and scoring. Omit it throughout for old single-base replays. The option changes mining warmup and records the actual Gather commands and first combat observations. Match coordinates and mineral assignments across runs because the engine assigns different tags. Identical commands can produce different movement and observed orders. Count a verified early wipe as a failed defense and keep it outside equal-window totals. For paired captures, inspect each worker's last order, movement and player vision before impact. Samples fall one to four loops before the kill. A worker targeting a unit may still be walking toward it.

In `guard-1635`, 54 repeated drills with one mine and three Marines produced 56 lethal mine impacts. A Marine killed a worker or a worker killed a Marine before 36 of them. The same pattern preceded none of 22 impacts in 66 recent pro games and 17 of 245 in 603 games from 2024. Only one recent replay was from 2026. Broader Marine combat appeared before two recent impacts. Review `pro6a88420112` at loop 16162 for ten Probe deaths after a Nexus fell, and `procaeb4edace` at loop 18140 for a Drone death after an Overseer fell. Test detector loss and an army fighting beside the workers separately. Preserve worker-only drills as stress tests.

Of 27 trial pairs, 12 lacked the earlier dispatch record. Fourteen matched Gather commands and none matched the full observed combat start. In six same-bot pairs the two groups lost 24 and 32 workers. In the other eight pairs the current bot lost 35 and the delayed reinforcement experiment lost 52. The experiment stayed out of the bot. These are repeated observations with varying starts. They cannot isolate a causal effect or predict ladder rating.

### Count survivors and repeated encounters

A kill cannot establish how often the same threat failed. To sample both outcomes, start at each opposing mine deployment in the ladder pair index. Supply an opponent from the archive. Use a fresh directory per opponent and keep the existing `comparison.json` in the report root. The standalone capture accepts one or more match IDs at the end of the Podman command for parallel runs. Assign each match exactly once.

```bash
set -e
for opponent in widowfruit Slowpoke; do
  trial="$out/exposure/$opponent"
  python3 -B tools/eval-loop/mine_exposure.py "$trial" "$out" --stage "$opponent"
  podman run --rm --network none -v "$trial/in:/input:ro" -v "$arena/maps:/maps:ro" \
    -v "$trial/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
    -B /input/observe_workers.py /input /maps /out
  python3 -B tools/eval-loop/mine_exposure.py "$trial" "$out"
done
python3 -B tools/eval-loop/drill_report.py "$out"
```

The observer uses player vision on build 75689. It samples every eight loops starting at least 24 loops before deployment and ending just before 224 loops afterward, clipped to the replay. Overlapping windows share samples. A worker enters the study the first time a visible burrowed mine is within five tiles, measured center to center. Cloaked units without detection and blips cannot trigger entry. The mine might be reloading. A later crossing or a gap in observation starts another episode. Store all episodes in `exposure.json` but count only the first per game and worker. Several mines can threaten the same worker at once.

Record the order, target, nearby workers and visible forces before looking at outcomes. Check the worker again after 48 loops. Require every intermediate sample, even if the tracker recorded a kill. Treat a disappearance without an opposing kill as unknown. A surviving worker can still be wounded or away from mining. Track later game results separately. When comparing orders, check how many distinct games, players and attacks contributed each group.

In `contact-1657`, 25 games contained 323 episodes across 254 workers. At the first follow-up 158 workers were alive and 92 had died. Three windows ended early and one worker went missing. Initial mines received credit for 30 of the 92 deaths. Of 24 workers attacking an in-range mine against widowfruit, 17 died. All 17 came from game 5212975. Do not generalize that rate to a new army or train a blanket ban on fighting mines.

For the supported drill above, add `--guards --marines 9` throughout generation, staging and scoring. The default guard has three Marines. In six heavy attacks, checking whether the escort could kill an approaching worker in one volley cut worker deaths at 224 loops from 76 to 32. By the end of the 672-loop drill or a full worker wipe, deaths were 94 and 93. No mine was cleared. The experiment avoided all visible mine contacts but lost 93 workers to Marines. Five pairs matched initial Gather commands. None matched every position when the fight started. Keep the experimental patch out of the bot. Compare reachable shelter and arriving reinforcements before treating extra time as a benefit.

### Did escaping miners pay for the lost base?

Use the paired exercise above with a fresh study directory per batch. Set `options=(--shelter --marines 9 --long)` and repeat with three Marines. Use the same options to generate, stage and score. For the matched examples in `shelter-1717`, use seed 6543 on AcropolisAIE, step size 4 and the start at (33.5, 138.5). Preserve the rejected starts and show the differences. The shelter exercise places 16 workers and a detector at the main and eight workers at the natural. Only the main gets a scripted raid. The natural can still come under fire. The standard dual defense continues to require attacks on both bases.

In the worker table, expand a contact to follow the same two tags backwards for up to 224 loops. Start at the first observed targeted attack, drop in combined health and shields near a visible opponent, or approach within five tiles. If none occurs, review the closest visible approach within 11 tiles. This last choice uses the whole trajectory and belongs only in replay review. Team vision cannot tell us which unit spotted the opponent. A nearby unit is a candidate for review. Check kill credit separately. A worker can die between samples without a recorded health drop.

Follow every starting worker regardless of contact. An arrival means coming within ten tiles of the natural. Count a delivery when a worker picks up minerals in that area and loses the cargo within four tiles of the completed, grounded hall. This is a four-loop observation proxy. The scoreboard also shows the engine's collected minerals for both bases. Count workers still alive at the end with one or more deliveries and with two or more. Verify losses against the original groups. Use the observed state of the original halls even when the tracker lacks a killer.

In the long runs, the baseline was 108f718a and the experimental bot was 17ba6913. With two finished halls, the experiment checked whether the escort alone could kill an approaching worker in one volley. A worker already in melee could still fight. Each row below covers one matching start per race, with 1,120 scheduled combat loops. Compare the recorded armies, worker positions, orders and player view at the start as well as the map, spawn and duration. Separate starts on the opposite side of the map differed in the opening observations.

| Escort | Worker deaths | Survivors delivering twice | Minerals | Main halls lost | Marine deaths | Mines cleared |
| --- | --- | --- | --- | --- | --- | --- |
| Nine Marines | 44 → 6 | 3 → 35 | 670 → 1,800 | 2 → 3 | 8 → 0 | 0 → 0 |
| Three Marines | 10 → 8 | 16 → 18 | 1,580 → 1,610 | 0 → 0 | 9 → 9 | 3 → 3 |

Keep the patch experimental. In the matched heavy Protoss raid the baseline Probes killed six Marines and the mine killed another. The Nexus survived. The experiment saved 11 more Probes but lost the Nexus at combat loop 664 with all nine Marines alive. The other heavy Protoss start showed the same tradeoff. Test a smaller counterattack with arriving defenders and measure whether the surviving force reaches the natural. The scripted raid ends too early to establish the eventual game result.

### How many workers die before help arrives?

Repeat the long shelter drill above in separate folders with nine Marines, then add `--support 2`, `--support 4` or `--support 6` to every generation, staging and scoring command. This is the supply of the Stalkers, Roaches or Marines placed at the natural. Equal supply has different combat value across races. The bot decides whether to send them. The attacker still targets the main. A force surviving there can threaten the natural later in a full game.

In `backup-1734` all nine pairs matched the recorded starts and duration. The baseline and experimental builds were the same as in the long shelter study. Each row covers three pairs, one per race. First fire is the first observed weapon cooldown increase from the natural defenders. Worker deaths on the same loop are excluded from the count before fire. A defender can fire from outside the 12-tile arrival radius. Check the observed firing time, arrival count and casualties together.

| Support supply | Workers lost before fire | Total workers lost | Main halls lost | Defenders lost | Mines cleared |
| --- | --- | --- | --- | --- | --- |
| 2 | 21 → 2 | 34 → 13 | 2 → 3 | 3 → 4 | 0 → 2 |
| 4 | 2 → 3 | 5 → 7 | 2 → 2 | 8 → 8 | 2 → 3 |
| 6 | 3 → 3 | 6 → 9 | 1 → 0 | 9 → 9 | 3 → 3 |

At low support the experiment saved workers but again lost the Nexus. At high support the outcome varied by race. In both Terran runs with six defending Marines, all six died. The experimental bot kept the Command Center. Keep the volley change out of the bot. A policy learned from these examples needs an estimate of when help can fire, the approach path and the likely cost of losing the hall.

### Follow repeated group orders under player vision

Run from the repository root with the arena and output folder from the drill comparison. Use a fresh directory for captures. Leave off the snapshot and pair arguments to study the current release trial. To reproduce the first 32 pairs of the withdrawn build use the commands below. Keep the captures outside the repository.

```bash
set -e
export PYTHONPATH="$PWD/tools/eval-loop:$arena/pylibs"
python3 -B tools/eval-loop/trial_redirects.py "$arena" --jobs 5 --first 32 \
  --baseline candidate-ce6f5fc7cc586d1bff84 --candidate candidate-8c00f222bbc9ec537a92 \
  --out "$out/redirects.json"
study="$out/repeated"
python3 -B tools/eval-loop/repeat_vision.py "$out/redirects.json" "$study" --stage
podman run --rm --network none -v "$study/in:/input:ro" -v "$arena/maps:/maps:ro" \
  -v "$study/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py /input /maps /out
python3 -B tools/eval-loop/repeat_vision.py "$out/redirects.json" "$study"
python3 -B tools/eval-loop/drill_report.py "$out"
```

To parallelize capture, pass disjoint groups of match IDs from `in/contacts.json` at the end of the Podman command. Each worker enters once per game when consecutive group Moves selecting that tag have destinations within five tiles and occur one to 224 loops apart. A group includes at least five workers. Other commands can intervene. Keep only orders with 672 loops of follow-up by the earlier of the two game endings. A worker may have been at the destination before the second order. The moves alone cannot show that the worker was trapped.

Use the observation one loop before the second order to identify visible opponents within 11 tiles of its target. Record worker arrival, exit, health drops and enemy proximity every four loops. Compare death positions to the same destination. The order at +671 can indicate mining, though a Gather order alone cannot establish a deposit. A missing worker without a death stays unknown. The schematic clips use every fourth observation plus the last one and show only observed units in the local square.

The 32 pairs yielded 41 games with repeat orders. The baseline lost 111 of 363 selected workers, 69 near the destination. The candidate lost 84 of 326, 59 nearby. Six baseline and three candidate workers had unknown outcomes. Of the 59 nearby candidate losses, 28 had a visible enemy near the target before the order and 31 had one appear later. Those workers share games and battles. Check each game's exposure and duration before attributing the difference to a code change.

Review seeds 51297135 and 150091887. Against PolyMorph, 21 of 22 nearby candidate losses had an enemy already visible at the destination. Against SmoothBrain, only two of 13 did. Both arms lost three early SCVs to Reapers. The builds faced different later economies and attacks. Test whether to leave a gathering point as danger approaches, separately from how to select the initial destination.

The old release candidate 8c00f222 was withdrawn on an independent crash reproduction. The same code crashed in the Terran cheese trial on Persephone, seed 28625964. The only Command Center changed type at loop 5136. A released worker can use a clear mineral walk even without a ready hall. Verify the outward path first and evaluate a return leg only when a hall exists. The release checks include `tests/defender-return-test.rkt`.

### When did workers lose room to escape?

Use the repeat study above with a new capture directory. Set `snapshot` to one compiled candidate snapshot for both arms. Start with the original player observations and check the same choices against the same terrain and weapon rules. Run from the repository root.

```bash
set -e
export PYTHONPATH="$PWD/tools/eval-loop:$arena/pylibs"
tool="$PWD/tools/eval-loop"
study="$out/repeated"
(cd "$snapshot" && racket -f "$tool/escape-options.rktl" -f "$tool/test-escape-options.rktl" </dev/null)
python3 -B "$tool/repeat_vision.py" "$out/redirects.json" "$study" --wire --stage
podman run --rm --network none -v "$study/in:/input:ro" -v "$arena/maps:/maps:ro" \
  -v "$study/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py --wire /input /maps /out
python3 -B "$tool/repeat_vision.py" "$out/redirects.json" "$study" --wire --snapshot "$snapshot" --jobs 5
python3 -B "$tool/drill_report.py" "$out"
```

Start one loop before each of the two orders. Check every four loops until the next interval begins, then through the original follow-up. Use the first warning for each worker in each interval. The warning comes from the visible mobile combat unit with the least distance left to ground weapon range, including both unit radii. Require at most one worker stride, using normal speed for 1.07 seconds. Exclude workers and buildings as triggers. The two units producing the warnings can differ. At the initial observation show the ordered point. At a later warning show the then active Move, if any.

Test eight directions snapped to minimap coordinates. Require a clear direct path and over one worker diameter more clearance from the closest weapon envelope at each step. Try the same direction and both adjacent directions for a second step. Prefer a second step, then the largest first gain. A worker on a blocked map tile is unscored. A route warning uses the bot's terrain and weapon checks on the recorded Move. A clear check can still lead into a pocket. The map shows opening terrain and omits later structures, other workers blocking movement and spell effects.

Only after choosing a route, estimate arrival from total segment length at normal worker speed, rounded up to a four-loop sample. Check the original attacker's observed range with continuous vision and check all visible mobile shooters at arrival. The enemy followed the recorded game. This cannot measure its reaction to an unplayed move or establish that the bot could issue both orders in time.

In `pursuit-1759/early` the same 32 pairs yielded 15,967 observations from 41 games. The route checker used candidate-64f25714515915bb5f95. Of 59 candidate workers lost near the target, the later search found two steps for seven, one for 12 and none for 35. Five starts were blocked. An earlier count combined blocked starts with failed searches. Repeating the captures changed some visibility readings in three games. The 59 nearby losses and their 28 versus 31 split by visibility at the target held.

The **Two steps earlier, no exit later** selector includes all outcomes. It found 13 baseline workers, eight lost, and 17 candidate workers, 12 lost. Nine candidate losses near the target came from four games. No observed mobile shooter covered the proposed endpoints at estimated arrival for these nine. Across all 103 later two-step choices on the candidate, the original attacker covered five endpoints and tracking was incomplete for 20. Another attacker covered one of the other 78.

Start with Drone 88080389 at loop 21464 against PolyMorph. Check the earlier approach before trying a new destination. Keep all workers sharing an order together in validation, and split games by replay before learning. These cases were selected on a later repeat. Test the decision on fresh raids including workers who never receive a second order before changing live tactics.

### Who closed the distance?

Run the drill comparison and report commands above. Open the paths section in drills.html. Search by player, map, unit, full tag or replay key. Each result starts at a credited kill or a single-unit target order and walks back through the two tags. Both units must have tracker positions at the same two earlier ticks within 480 loops. The diagram connects recorded endpoints. Whole-tile positions do not establish the route, vision, spell impact or intent. The nearest-opponent search keeps one neighbor of each type per unit. A direct event can recover a pair even when neither was on that shortlist.

In the 66 recent games, 6,613 of 25,127 kills and 52 of 432 targeted orders had at least one synchronized earlier sample. Two samples were available for 815 kills and eight orders. Search for Roach SCV 117178369 on Ultralove. Between loops 12480 and 12720, the Roach went from (87,143) to (87,145) and the SCV from (96,132) to (84,149). The kill followed at 12724. Include miners moving into danger when designing a drill. The killer's tag belongs only in the review.

Against the previous published comparison, 194 of 303 combat drills became 198 with movement evidence. The additions were two High Templar and Marine cases, a burrowed Lurker and Marine case and a Cyclone and Roach case. Direct actions stayed at 231, comparable rosters at 38. Keep the 603 games from 2024 separate.

### Check how early workers leave a raid

Use the two-arm mining procedure above. For each case choose a fresh study directory under the comparison directory, set the score command below and pass approaches.json as the scenario catalog. Preserve the same seed, map and spawn for both arms. Run the same stage, observer and comparison steps. The final command writes approach-results.json. Regenerate drills.html to inspect the matched pairs and individual workers.

```bash
case_name=roach
study="$out/approaches/$seed-$case_name"
mkdir -p "$study"
score=(python3 -B tools/eval-loop/mine_defense.py "$study" --approach "$case_name")
"${score[@]}" > "$study/ids"
# Run both arms and capture player vision as in the mining procedure.
"${score[@]}" --baseline "$study/baseline" --candidate "$study/candidate"
python3 -B tools/eval-loop/drill_report.py "$out"
```

Use roach, front and opposite for different directions, reinforced for four supply of defenders at the natural, and marine and stalker as controls. These are synthetic attacks on two mining bases. A first Move is the first sample of an active order among main workers. It can be unrelated to combat. Inspect the selected worker's orders, first damage, survival and deliveries. Compare total income and hall losses too. A worker who survives without returning to mining can still leave the economy worse off.

In the Dec 19 study under `approach-1817`, the experimental bot counted visible ground shooters already in range of miners before 4:30. The existing checks for a group, local defenders and a safer hall still applied. The experiment stayed out of production. The 66 recent pro games included 228 worker kills by Roaches across 20 games, none before 4:30. This early attack tests a vulnerability. Those kills cannot tell us how often pros escaped before taking damage.

The 84 SC2 drills covered 42 pairs. All 12 east pairs on seed 8182 differed in mining setup. Exclude those even when the result looks favorable. Six Marine and Stalker controls had unchanged first Move timing. For the 24 west Roach pairs on seeds 8181 and 8183, the first observed main worker Move was earlier in all 24. Worker losses fell in 14, tied in four and increased in six. Total losses fell from 146 to 111, mineral income rose from 13,090 to 13,450 and Roaches killed fell from 15 to seven. Protoss lost 47 versus 23 miners, Terran 45 versus 33 and Zerg 54 versus 55. These are paired drill observations with variation even in controls.

Open the approaches section and inspect batch 3f, Zerg. The candidate had all 16 Drones on Move by loop 64. The nearest of those Drones to the natural went from 23.2 tiles at loop 60 to 35.2 at loop 200. None reached it. Ten baseline Drones reached the natural and delivered. Test whether the first safe step still leaves a connected path to a mining base before trying earlier evacuation again. Preserve the unfavorable pair and its original fog of war.

### Follow the escape order through the next decision

For each worker in the approaches view, compare the first visible threat, damage and movement with the replay's Move targets. Match by full worker tag. The group size counts selected workers. A target near the natural shows intent. Check arrival and a mineral delivery separately. Use the procedure above with `--approach hydralisk` or `--approach marauder` to add five Hydralisks or five Marauders from opposite sides of the mineral line.

In 3f Zerg the earlier trigger sent 16 Drones away at loop 61. The next Move came at 117. When the crossing opened in the combined experiment, 11 were redirected at 65. Layer 4 now lets an endangered worker on a confirmed temporary Move retry as soon as its route to a safer mining base clears. The rule keeps existing mining transfers intact. Test the same crossing with no minerals at the destination to catch false redirects.

On Dec 19 we compared the same 42 west-side Acropolis starts on seeds 8181, 8183 and 8185. Count a raid once if a town hall fell. The arena economic score adds gathered minerals and enemy value killed and subtracts 50 per worker lost. It omits our lost town halls.

| Change | Workers lost | Minerals | Workers delivering at natural | Raids losing a hall | Attackers killed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Baseline | 236 | 23,620 | 421 | 18 | 22 |
| Redirect only | 205 | 24,260 | 433 | 18 | 14 |
| Earlier trigger and redirect | 159 | 25,675 | 482 | 25 | 16 |

Keep the earlier trigger experimental. The redirect alone saved workers in 20 pairs, tied in eight and lost more in 14. Protoss lost a hall in seven raids versus four, Zerg in five versus eight and Terran in six on both versions. In 3f Zerg the redirect alone lost 11 Drones versus six. Across the 18 held-out pairs it lost 77 workers versus 90 but gathered 10,425 minerals versus 10,530. Check defender positioning and whether attackers switch to the hall after the workers leave. Repeat on other spawns and in full games before deployment.

### Did attackers switch from miners to the hall?

Use a separate batch per map, spawn, seed and defending force. The ranged raid procedure above accepts `--extended` for 90 seconds and `--race Protoss` for a single defending race. Against five Roaches, `--approach roach` has no combat backup. The `reinforced`, `six` and `ten` variants put four, six and ten supply at the natural. Protoss gets two, three or five Stalkers respectively. Generate one catalog for both builds. After the arena writes both replays, collect both perspectives in fresh directories.

```bash
arena="$HOME/sc2-local-arena"
study="$out/approaches/$seed-six"
score=(python3 -B tools/eval-loop/mine_defense.py "$study" --race Protoss --approach six --extended)
mkdir -p "$study"
"${score[@]}" > "$study/ids"
# Run both arms with approaches.json as in the mining procedure.
for arm in baseline candidate; do
  trial="$study/$arm"
  "${score[@]}" --stage "$trial"
  "${score[@]}" --stage-attacker "$trial"
  for capture in "$trial" "$trial/attacker"; do
    podman run --rm --network none -v "$capture/in:/input:ro" -v "$arena/maps:/maps:ro" \
      -v "$capture/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
      -B /input/observe_workers.py /input /maps /out
  done
done
"${score[@]}" --baseline "$study/baseline" --candidate "$study/candidate"
python3 -B tools/eval-loop/drill_report.py "$out"
```

At setup SC2 checks routes from each main miner to natural miners and from each ground reinforcement to main miners. Any unit with no route to any sampled destination excludes the pair. The query measures connectivity at setup. Congestion, safety and later blockages can still change the outcome. Older 50-second captures without route checks remain readable. Keep them separate from extended trials.

Use the attacker's view only for retrospective review. Count the first active attack order per raider every four loops. One sustained order contributes multiple observations. Count a worker to main switch only when the same raider has resolved targets in consecutive samples. Keep missing targets and point orders unresolved. Check damage separately in the defender's replay. Compare the 50 and 90 second checkpoints on the same games. A surviving Nexus under sustained attack is an unresolved defense.

On Dec 19 the study in `nexus-1854` used 42 games. All six Torches games had disconnected mining lines and different natural worker starts between arms. None of the 96 main Probes or 18 Stalkers had a crossing at setup. All 36 west Acropolis games passed. The following results compare the original bot to the redirect alone. The nine unreinforced pairs cover three attack directions. The other rows each use the same single direction on three seeds.

| Stalkers | Pairs | Probes lost | Minerals | Nexuses lost by 50s | Nexuses lost by 90s | Stalkers lost | Roaches killed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 9 | 36 to 31 | 11,925 to 12,215 | 3 to 4 | 8 to 8 | 0 to 0 | 0 to 0 |
| 2 | 3 | 8 to 8 | 4,155 to 3,925 | 0 to 0 | 1 to 1 | 6 to 6 | 8 to 8 |
| 3 | 3 | 29 to 12 | 2,990 to 3,830 | 0 to 0 | 0 to 0 | 0 to 3 | 15 to 15 |
| 5 | 3 | 9 to 11 | 4,335 to 4,070 | 0 to 0 | 0 to 0 | 1 to 1 | 15 to 15 |

With zero or two defenders, all surviving Nexuses still had active attack orders against them at the last sample. With three Stalkers, worker target observations fell from 1,545 to 709 and three Stalkers died across two of the candidate games. With five, worker target observations rose from 502 to 848. Investigate who draws the next volley and how quickly the Stalkers can disengage. Validate with fresh connected spawns before using this as evidence for promotion.

### Which orders actually changed on the same frame?

Start with a scored defender capture. Use a fresh directory under the drill report, with a short descriptive name for each policy test. Point `baseline` and `candidate` at immutable compiled snapshots. Each must contain its own `lib` directory. The same Racket driver reads both versions using the snapshot supplied to `racket -S`.

```bash
study="$out/order-checks/Cover within one step"
probe=(python3 -B tools/eval-loop/defender_orders.py "$study")
"${probe[@]}" --stage "$raid1" "$raid2" --loops 120 900
podman run --rm --network none -v "$study/in:/input:ro" -v "$arena/maps:/maps:ro" \
  -v "$study/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py --wire /input /maps /out
"${probe[@]}" --unit stalker --compare "$baseline" "$candidate"
python3 -B tools/eval-loop/drill_report.py "$out"
```

Supply trial folders with side-one manifests as `raid1` and `raid2`. Choose an absolute replay loop interval that includes the approach. Reuse the captured files for each comparison. The probe groups all surviving units of the requested type into one committed home defense squad at their center, with a fixed camera and two available orders. Use isolated fights. This assumption can combine distant fronts in a full game. Perception carries the preceding observation. The order ledger, squad and ability state reset at each frame. The comparison checks proposed Layer 4 actions. A live click still depends on camera, command history and the governor. A changed proposal alone cannot predict the next hit or a game result.

The Dec 19 study in `contact-1909` traced six Acropolis raids. The game beginning with replay digest `083055330d95` shows Stalker 4355260418 moving at loop 428 with five health and 4.51 loops of weapon cooldown left. The live replay then shows it ordered to attack at 432 and gone by 464. Its nearest healthy teammate was outside firing range at 428. Requiring immediate cover changed three of 1,097 observations containing Stalkers and missed this one. Allowing a teammate to close within one micro beat changed five, including 428. Adjacent observations share the same fight. Across the 66 recent professional replays, only 45 credited kills between Roaches and Stalkers had two earlier synchronized position samples. They cannot establish the exact timing of a retreat.

Both experiments stayed out of production. These totals use the same 12 matched 90-second raids against five Roaches with two or three defending Stalkers. Each arm uses the same starts across six seeds on Acropolis. Initial states can match while paths differ before any wounded unit qualifies. Keep the results separate from the five-Stalker controls and the Ultralove sample.

| Policy | Probes lost | Stalkers lost | Roaches killed | Nexuses lost | Minerals |
| --- | ---: | ---: | ---: | ---: | ---: |
| Current tactics | 52 | 14 | 47 | 2 | 14,780 |
| Teammate in range | 40 | 24 | 42 | 2 | 15,980 |
| Teammate within a step | 50 | 20 | 38 | 3 | 15,560 |

Before repeating these trials, check whether the wounded unit's move actually reached the wire. Count the attackers that switched to its covering teammate and the teammate's next shot. The two experimental patches and their snapshots are saved with the study.

### Did the proposed retreat reach SC2?

Run a frozen duel with `MOTHMAN_TRACE_ORDERS=1` and a separate `--stream-jsonl` ending in `stream.jsonl` for each scenario. Use four-loop steps, save the replay and stage both player views with the shelter procedure above. Each bot writes its own optional file next to the progress stream. Empty files from rejected starts are ignored. The trace includes the active and queued orders, cooldown, visible contacts, proposals, commands admitted by fair play, actions sent and SC2 responses. It creates no additional training windows.

For each trial, use a directory containing a single completed scenario, its defender capture and its `attacker` capture. Use the same directory order for both commands. Set `report` to the directory containing `comparison.json` and `study` to a fresh absolute path outside the repository.

```bash
review=(python3 -B tools/eval-loop/order_trace.py "$report/live-orders.json" "$raid1" "$raid2" --unit stalker)
"${review[@]}" --stage-paths "$study"
podman run --rm --network none -v "$study/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$study/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 -B /input/observe_workers.py /input /maps /out
"${review[@]}" --paths "$study"
python3 -B tools/eval-loop/drill_report.py "$report"
```

Open `drills.html#liveOrders`. Start with an enemy's active attack against a defender. Follow the uninterrupted runs of player vision and targeting back to their first observed samples. A lock already active at the start can be older. Then check whether a nonqueued move was proposed, admitted, sent and active at the next sample. A new point can reflect batching or map bounds. Formation slots can differ from the group destination. The report keeps these points separate. No admitted move can also mean the unit was already moving.

The analysis checks full unit tags and observed order queues against the defender replay. It follows each attacker's first direct switch to a squadmate until a new command or interruption. A subsequent cooldown rise while the attacker still targets the squadmate is evidence consistent with firing. Several attackers can see the same shot. The records do not establish which enemy took damage. All opponent orders and path queries are for offline analysis only.

On Dec 19, `orders-1924` recorded six new pairs on Acropolis with five Roaches and two or three Stalkers. Each setup used seeds 8181, 8183 and 8185. The report labels the current bot `base` and the withheld teammate-within-a-step experiment `new`. The counts cover all proposed Stalker moves while targeted, including ordinary kiting and group retreats. They cannot isolate the experimental branch.

| Across six drills per build | Current | Experiment |
| --- | ---: | ---: |
| Unit decisions with a move proposal | 243 | 233 |
| SC2 accepted a move | 204 | 186 |
| Moving order four loops later | 197 | 161 |
| Direct enemy switches to a squadmate | 96 | 89 |
| Switches with a later cooldown rise during the lock | 31 | 34 |
| Probes lost | 22 | 26 |
| Roaches killed | 25 | 20 |
| Minerals gathered | 7,815 | 7,550 |

In `new8181-six` a Roach started targeting Stalker 4354998274 at loop 540. At 568 the Stalker had 50 HP including shields. Its move reached SC2 and was active at 572. Roach 4356833281 switched to Stalker 4355522562 at 580. The teammate's cooldown rose at 584.

Across both builds, 26 of 80 accepted moves with zero reported path distance showed Attack four loops later, compared with 3 of 310 with positive distance. Zero can still allow partial movement. Mean displacement was 0.33 tiles for the 80 zero results and 0.60 for the 309 observable positive results. One defender was missing at the next sample. Decisions within a fight are correlated. Check alternative reachable destinations on the same frames before changing the kiting policy. The experiment stayed out of production.

### Check an alternative retreat on the same terrain

Run the defender comparison above with `study` set to its output directory. The driver now supplies the replay's map grids to perception. When both policies propose one point move for the same unit, ask the SC2 replay client for both path distances at the decision loop. The path query uses the defender's own unit tag and player vision. Set `paths` to a fresh absolute directory outside the repository.

```bash
probe=(python3 -B tools/eval-loop/defender_orders.py "$study")
"${probe[@]}" --stage-paths "$paths"
podman run --rm --network none -v "$paths/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$paths/out:/out:rw" --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 -B /input/observe_workers.py /input /maps /out
"${probe[@]}" --paths "$paths"
python3 -B tools/eval-loop/drill_report.py "$out"
```

The report at `drills.html#decisions` reads studies under `$out/order-checks`. Keep moves with zero distance in the denominator. A clear path says nothing about whether a unit keeps firing or protects a mining line. Exclude changes to attacks or missing moves from the paired path count. Keep those changes in the order table.

On Dec 19, `kite-1938` compared two Layer 4 experiments on 2,929 observations with Stalkers present from 12 Acropolis replays. Turning a blocked step along a wall changed 380 unit destinations on 229 frames. Positive SC2 paths rose from 140 to 380 for those destinations. The other policy kept an existing attack on an in-range target when the ordinary step was blocked. It withheld 368 move proposals on 231 frames.

The live drills covered two and three Stalkers against five Roaches on Acropolis. The builds shared the same 12 control games. Both experiments beat the control economy score in three of twelve comparisons. Both were withheld.

| Policy | Probes lost | Roaches killed | Drills losing a hall | Minerals gathered |
| --- | ---: | ---: | ---: | ---: |
| Current | 41 | 47 | 0 | 15,800 |
| Turn along wall | 52 | 43 | 2 | 15,335 |
| Keep attacking | 48 | 41 | 3 | 15,400 |

### How repeatable is a local duel?

Four independent runs of the current build against the scripted opponent requested seed 8181 at the same spawn. All four had the same recorded formation and orders at loop 36 after removing the actors' own tags. All four had different replay lobby seeds and different unit assignments. Worker losses were 6, 10, 3 and 3. Four further runs with sorted cleanup commands still had distinct lobby seeds and assignments. Sorting was discarded.

For two-base drills the stream now keeps the requested seed. The report also reads the lobby seed from the replay and checks the starting units with their tag indices and recycle bits. It compares the following observation without each unit's own tag. All 24 comparisons above differed by then. The replay lobby seed and the requested seed describe separate fields. These checks cannot identify the source of randomness.

Compare matched setups as samples from independent games. Repeat the unchanged build to measure ordinary variation before attributing a gain to a patch. Use identical observations for proposed orders and terrain checks. Evaluate downstream damage, worker survival, mining and hall losses across fresh games and maps. Use one sample per game when estimating uncertainty. Never count individual movement decisions as independent games.

## Analyze the whole replay archive

The opening study answers how much the sparse tracker misses. Use the archive jobs below for coverage across entire games. They include wins, losses, ties, self play and drills. Keep the work directory outside the checkout and separate from the live replay browser. Use one writer per job. Run each watcher as its own long-lived process. After a pass, the watcher sleeps for the requested number of seconds. Omit `--watch` for a single pass.

```bash
arena="$HOME/sc2-local-arena"
work="$arena/eval-loop/runtime/checks/archive-2028"
export PYTHONPATH="$PWD/tools/eval-loop:$arena/pylibs:$PWD/tools"
python3 -B -m pip install --no-deps --only-binary=:all: --target "$work/legacy" sc2reader==1.9.0
export PYTHONPATH="$work/legacy:$PYTHONPATH"
python3 -B tools/eval-loop/archive_pairs.py "$work" --workers 12 --watch 1800
```

The default scan walks local replay files under the home directory. Repeat `--root` to select specific trees, including the pro packs. Paths with the same SHA-256 count once. The scanner reads the reviewed player list from the replay browser. It stores the original full tags, unit forms, positions and events under `pairs/`. Each file under `sites/` links a local setup to an event strictly after it. A spell product identifies its creator when available. It cannot establish who took damage. The tracker can miss units, vision and whole contacts between samples.

Read `progress.json` for processed games, failures, games with recoverable setups and games with simultaneous activity. The SQLite table `results` records errors by replay. Failed replays are retried on the next scan. A roster match requires the same matchup, location role and ordered unit types, with at least two thirds Dice overlap on each side's combat roster. Direct evidence includes orders and credited kills. Movement evidence requires a change of separation. Check each separately. The 2024 and recent cohorts can both match the same setup. Compare patches and upgrades before turning a match into a drill. Never use these retrospective observations as live policy inputs.

Install the legacy reader once per environment with the existing arena Python dependencies. The scan only loads it for command streams without a usable protocol schema.

Check the evidence for each cohort in `progress.json` before counting situations. The archive stores three additional cohorts under `scenarios/<sha>.json.gz`. The duel matcher, pro reference index and promotion scores exclude all three.

| Cohort | What the file can establish |
|---|---|
| `solo` | A single listed player can face several scripted armies. The index preserves their full tags and positions. |
| `custom` | Other player counts or missing roster details. A controller ID identifies the controller of a unit. Different controllers may be allies. |
| `inputs` | No tracker. Orders retain the decoder's original user or player slot and target fields. A target update continues an order. A replay with only recorded departures and no commands contributes to `no_orders`. |

For solo and custom games, inspect `interactions` for credited kills, spell products and changes in separation. The `kills_with_prior_positions` count requires a shared earlier position sample for both full tags. It does not establish that either player had vision. For inputs alone, never infer the source unit, a hit, a win or a tactical outcome. The two decoders use different ability and target formats. Check `decoder` and `build` before interpreting them.

For each earlier loop, count separated sites by choosing the first coordinate in sorted order and keeping each subsequent point at least 32 map units from all retained centers. The count is conservative. `ticks_5` means five or more. An ongoing fight can appear at multiple loops. Measure uncertainty by game.

### How many games have several comparable decisions at once?

Use `counts.other` in `progress.json` once `processed` equals `requested`. This includes drills and self play. The archive backfills the following counts from saved sites on the first run. Each subsequent scan reuses the results until the reference set changes.

| Counter suffix N from 1 to 5 | Games with at least N separated locations at one prior snapshot |
|---|---|
| `direct_games_N` | A unit target or credited kill follows at each location |
| `recent_games_N` | All N also match direct examples from 2025 or 2026 |
| `2024_games_N` | All N also match direct examples from 2024 |
| `either_games_N` | Each location matches either reference group |

The search checks all combinations up to five locations with centers at least 32 map units apart. Each game contributes once per threshold. Substitute `frames` for `games` to count qualifying snapshots. Missing counters mean zero on a completed scan. The columns overlap. The pro examples can come from different games. The later events can occur at different times and the tracker cannot establish visibility. Check the player observations below before scoring decisions. Use `counts.recent` and `counts.2024` for direct interactions within the reference games themselves.

### Verify player vision

After inventory, stage matching builds and maps. The queue includes every Mothman side in self play and both sides when neither player has a Mothman name. Staging copies only those replays and the two worker scripts into the container input directory.

```bash
python3 -B tools/eval-loop/archive_vision.py --stage "$work" --maps "$arena/maps" --watch 2400
```

After staging has created `vision/in/queue.json`, start the capture workers once. Leave the shard count unchanged while workers are running. Use the same output folder on restart to reuse finished captures. The last command scores captures when their tracker records and pro references are available.

The local scheduler allows the named `mothman-archive-` workers below to run alongside one match batch. It checks the image and the replay worker command. A regular SC2 game still blocks another batch.

```bash
for i in 0 1 2 3
do
  podman run --network none --cpus=1.25 --memory=4g --detach \
    --name "mothman-archive-vision-$i" \
    -v "$work/vision/in:/input:ro" -v "$arena/maps:/maps:ro" \
    -v "$work/vision/out:/out:rw" --entrypoint python3 \
    docker.io/aiarena/arenaclient-combined:v0.8.0 \
    -B /input/archive_vision.py --shard "$i" --workers 4
done
python3 -B tools/eval-loop/archive_review.py "$work" --watch 60
```

Read `vision/staged.json` for eligibility and `vision/progress.json` for reviewed perspectives. Each full-game observation samples every 16 loops under player vision. Count the first observed active attack per ordered pair of tags. Check both tags for credited losses over the next 224 loops. A short follow-up stays separate. The absence of a credited loss cannot establish survival. Inspect `vision/reviews/` for individual orders, simultaneous centers, pro links and the observation cutoff. Check `vision/excluded.json`, `vision/out/*.error` and the `reviews` table in `vision/comparisons.sqlite` for gaps. Inspect the actual visible units before using a replay of a debug drill whose setup may have failed to reproduce.

The observer streams frames to a compressed file and publishes it only after the last frame. For a failed capture, inspect the error and worker logs first. After correcting the problem, run the same container command for the affected shard with a new container name and append `--retry-failed` after `--workers 4`. Keep the shard count and output mount unchanged. The retry exits after one pass, skips completed files and clears the error on success.

### Build field drills from the entire archive

Run this after a completed archive scan. Repeat when new games or player observations arrive. Use a fresh output directory for each snapshot. The 24-game opening study above remains useful for reproducing that experiment.

```bash
out="$arena/eval-loop/runtime/checks/field-archive-$(date +%s)"
python3 -B tools/eval-loop/archive_drills.py "$work" "$out"
```

Read `coverage.json` before using `pair-drills.json`. The tracker section includes both sides of indexed two-player games outside the pro reference set. It counts local pairs with a prior setup and a later unit target or credited kill. The vision section counts each directed attack pair once per reviewed perspective. It also compares tracker positions, same-tick visibility and any prior visibility for the same credited kills. Those perspectives can include both sides of a replay. Never add the two streams or the two reference years to estimate distinct fights.

Drills require a direct pro match in the field. The generator checks the pro replay, side, prior loop, full tags, event and patch. It ranks by roster overlap, preferring a visible local order on ties. Separate sites at least 32 map units apart can yield different drills at the same loop. The output keeps the original pro positions relative to the center and supported upgrades. The local example can come from self play, a drill or another player. Check the source replay and patch before using it in training. Scenario validation checks structure. Test both builds for matching spawns, visibility and contact before comparing their scores.

### What did the defender see before an incoming order or kill?

Run this after the field catalog above. It uses the same player captures. Repeat in the same dedicated output directory as the queue fills. The per-view files under `views/` are reused for unchanged inputs. Save a separate copy of the reports before rerunning if you need to compare snapshots.

```bash
python3 -B tools/eval-loop/incoming_drills.py "$work" "$out/incoming" \
    --catalog "$out/pair-drills.json" --jobs 4
python3 -B tools/eval-loop/incoming_practice.py "$out/incoming" --per-matchup 2
```

The search takes the first shared observation within 240 game loops before each enemy unit target or credited kill. Both units must be visible and within two local radii of one another. The local roster and location come from that observation. Targeted orders can include spells. A kill selects an example where a unit died, so never use the kill sample to estimate the chance of survival.

Read `incoming/coverage.json` for counts by game result, self play, MicroDummy and other players. Repeated orders for the same pair, event kind and first observation count once. `incoming/incoming.jsonl.gz` keeps matches with pro examples. The defender comes first in the tags and unit types. A null `return_order` means no sampled attack order from that defender against that source between the observation and the event. Automatic fire, protective spells and orders from allies can still matter. The `loss` label tracks credited deaths in the following 224 loops and marks short observations separately.

Use `incoming/pair-drills.json` for additional field positions. Player one controls the pro defender with that player's units and supported upgrades. The pro matchup, role, directed unit types and event kind must agree, with at least two thirds combat roster overlap on both sides. The catalog filter skips positions within 32 tiles on the same pro side and loop. Omitting it produces the full incoming catalog. Keep outcomes and later orders out of policy inputs. Verify the spawn, terrain and available energy in SC2 before drawing a tactical conclusion.

The practice command ranks the new positions by distinct external games with the same pro match. It keeps at most one position per pro replay per matchup. `practice-recent.json` contains scenarios and `practice-recent-support.json` lists the counts of supporting games by outcome. Self play, scripted drills and unknown results do not vote. Use `--cohort 2024` for a separate older set. A frequent match identifies a situation worth testing. It cannot tell us which response is better.

### How did the situation develop around the drill?

```bash
python3 -B tools/eval-loop/drill_context.py "$work" "$out/context" \
    "$out/pair-drills.json" "$out/incoming/pair-drills.json"
```

Join `context.jsonl.gz` by scenario ID. The focal pro player is always first in the tag pair. Each record retains both players' reports around the encounter, local credited casualties within 11 tiles and witnessed tracker positions at the setup and the following tracker sample. A newly recorded unit can have been present earlier. Never treat the sparse sample as a complete force or as player vision.

The search spans 224 loops on each side of the interaction. The whole-game comparison takes the last shared player report at or before that window and the first shared one at or after it. Read the actual report loops. Gaps are the focal player minus the opponent. A positive change in supply lead can coincide with a worse worker or army position. A missing endpoint leaves the comparison unknown. For orders, check the selected tags, the target and the point separately. A target can be known when the issuing group is unknown. Ability links are build-specific. A command gives evidence about an attempt, never certainty of execution. Missing command protocols leave tracker evidence only.

Keep these retrospective labels separate from the inputs used to choose an action. For paired SC2 tests, use `--start-file` on the second run with each scenario ID mapped to the first run's `p1_start_xy`. Check both starting bases in the replays as well as army spawns and opening visibility. A reversed home base can reverse a retreat with identical unit coordinates.

### Did the same caster produce a spell effect?

The same archive command writes `casts.jsonl.gz` for all indexed non-reference duels, including contacts at bases. Inspect `casts` in `coverage.json` first. Pick a spell, a game result, an evidence type and a pro cohort. The report separates matches against other players by win, loss, tie or unknown result. Self play, MicroDummy and other players have their own groups.

For each caster on either end of a pair, keep the best roster overlap per earlier tracker sample and cohort. Compare movement with movement and direct interactions with direct interactions. Several targets of the same caster count once within each group. Keep the cohorts and evidence types separate because a single cast can appear in several groups.

Look for the first matching product from that player's full caster tag after the setup through the next 240 loops, including the last loop. Use `caster_index` on both tag lists. The paired counts are `both`, `local_only`, `pro_only` and `neither`. Exclude `short` and `unmatched` from comparisons. Check `pro_games` and `pro_windows` for repeated use of a reference. A window counts one distinct pro replay, setup loop and caster tag. These are selected examples. They cannot estimate general pro casting rates.

The tracker exposes Adept shades, Reaper grenades, Purification Nova, Parasitic Bomb, Auto Turret, Force Field and hallucinated Phoenixes through named products. A product can appear anywhere. Check its coordinates, the caster's survival, ability availability, patch, terrain and vision before diagnosing a missed cast. A kill can select a caster that died during the window. A product alone cannot establish the intended target, damage or a correct decision.

### Which attack orders actually overlap?

Run this alongside the archive review. It reads every available player view in the queue and checks every sample again, including pairs already seen fighting. It requires no prior kill, tracker setup or pro match. It can find an overlap that begins after both pairs first received orders.

```bash
python3 -B tools/eval-loop/parallel_orders.py "$work" "$work/parallel" --workers 3 --watch 180
```

Read `parallel/progress.json`. Use `games` for distinct replay hashes, `views` for player perspectives by outcome and `frames` for observed time samples. A long fight contributes many frames. Self play, MicroDummy drills and other players have their own groups. The queue order favors some types of games, so partial results cannot estimate a ladder rate.

Each selected pair has a visible attacker with an active unit attack order and a visible enemy target. Pair centers must be at least 32 map units apart in the same sample. At each threshold from two through five, search for a qualifying subset again after matching the visible armies. For example, `all_3` counts at least three simultaneous locations, `recent_3` requires a direct 2025 or 2026 pro comparison at each one and `either_3` also allows 2024. Separate locations can match different pro games. These orders can include attacks on buildings. A spell, a move or an attack on a point alone cannot qualify.

Use `parallel/views/<hash>-<side>.json` to inspect the first sample at the largest observed count for each comparison. Each example includes the two tags, location, local armies, pro links when available and credited losses over the next 224 loops. Check the patch and commands before using an example for practice. Counts of attacks do not establish how well the player responded.

The watcher retries scoring errors and reuses successful results until the capture, tracker file or reference pool changes. See `pending` for missing captures, `capture_errors` for failed captures, `unscored` for available views awaiting this pass and `errors` for individual scoring failures.

### Who was defending when the attackers arrived?

The full-game review above writes mining line visits to `lines` in each review. For an interactive report on the opening study, set `study` to the completed `pair_audit.py --stage-all` directory with the original inputs, captures and local event index.

```bash
python3 -B tools/eval-loop/line_support.py "$study" --workers 4
google-chrome "$study/line-support.html"
```

Start a visit when at least three visible ground fighters from the tracked roster are within 15 map units of a completed, grounded town hall with workers. Assign workers to the closest hall. Track overlapping attacks on separate bases and require a gap longer than 448 loops before recording another visit to the same hall. Record the roster before checking for enemy-credited deaths among those workers over the next 448 loops. Exclude short follow-ups from loss rates.

Compare attackers, defenders and simultaneous demands before judging a response. A fighter elsewhere may already be occupied even without an attack order on a visible target. Air units, structures, terrain and time to return also matter. Inspect `line-support.json` for the nearby units and order targets. Cluster by replay when comparing outcomes.

Use **Earlier sighting** to follow at least two of the arriving fighters back to the first sample together within the bot's 38-unit home perimeter over the previous 20 seconds. This is a retrospective tag match. They may have been attacking a different base or changed course. Never pass the identities of future attackers to the bot.

**After 20 seconds** can isolate lines with no enemy-credited loss of a starting worker or hall, every starting worker still observed, and none gathering or returning resources. Orders count anywhere on the map and cannot measure income. Check the worker tags, competing orders, evacuation routes and remaining danger before deciding whether it was safe to resume mining. An incomplete observation is separate from an observed worker with no order.

In the Dec 19 opening study, 13 visits cost at least three workers with tracked fighters only elsewhere. Eight had an earlier sighting at least five seconds before entry. Replaying the same player observations through the command controller revealed nine orders across four games that opposed a requested move when combining control paths or absorbing a mover into an attack. A corrected selection leaves that member on its previous order. Check which units actually receive the click and test defenders already moving away. These open-loop comparisons cannot establish survival or rating gains. Count actual changes to the selection in live drills before using their scores to evaluate this behavior.

### Follow the original miners after contact

The full-game reviewer follows workers with a gather or return order one sample before entry. It checks the same unit tags at 20, 30 and 40 seconds. In each review, see `lines[].recovery`. In `vision/progress.json`, `miners_448`, `miners_672` and `miners_896` count mining orders, other orders, idle and missing workers at those delays in loops. A missing worker could be inside a transport or building, have changed form or have died. A missing observation excludes that visit at that delay. Counts include repeat visits. Compare like builds and game modes, and cluster by replay.

The opening report generated by `line_support.py` uses a fixed set of visits with observations at all three delays for its timeline. Use **Original miners** to inspect idle workers at one delay. Filtering on the outcome changes the sample. In 400 ladder openings on Dec 19, the fixed set contained 424 visits. Of 5,860 worker observations at each delay, 3,268 had mining orders at 20 seconds, 3,673 at 30 and 3,834 at 40. The number unseen grew from 417 to 716. Orders alone cannot measure income.

To process a staged ladder study earlier in the full-game queue, set `study` to the ladder directory, `work` to the archive root and `arena` as above. The extra workers exit after one pass. They use the digest and player side, skip completed captures and share the regular review queue. The regular shards keep their original numbering. Mount the viewer scripts from a frozen copy in `$work/vision/in` that supports `--study`.

```bash
for i in 0 1
do
  podman run --network none --cpus=1 --memory=4g --detach \
    -v "$work/vision/in:/input:ro" -v "$study/in/contacts.json:/study.json:ro" \
    -v "$arena/maps:/maps:ro" -v "$work/vision/out:/out:rw" \
    --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
    -B /input/archive_vision.py --shard "$i" --workers 2 --study /study.json
done
```

### Could an idle worker return to minerals?

Use a fresh directory for each diagnostic. Set `source` to a completed opening study with `line-support.json`, or to the full archive's `vision` directory. Staging freezes the completed reviews so a growing queue cannot change the denominator during capture. Choose a frozen bot checkout for the return route policy.

```bash
source="$work/vision"
probe="$work/mining-return"
snapshot="$arena/snapshots/warning-2111/compatible"
python3 -B tools/eval-loop/mining_restart.py "$probe" --stage "$source"
podman run --rm --network none --cpus=1.25 --memory=4g \
  -v "$probe/in:/input:ro" -v "$arena/maps:/maps:ro" -v "$probe/out:/out:rw" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/observe_workers.py --wire /input /maps /out
python3 -B tools/eval-loop/mining_restart.py "$probe" --snapshot "$snapshot" --workers 3
```

Read `restart.json`. The diagnostic selects visits with every original worker still visible 20 seconds later, no mining orders and no credited loss of those workers or the hall. It asks SC2 for paths to a point 1.5 tiles from each mineral patch toward its completed hall, within 11 tiles of the hall. A zero path length gives no positive evidence. The route checker separately screens travel to the patch under recorded player vision with 96 loops of recent samples, including worker threats and without the evacuation exception. The checker also tests both directions between the approach point and the near edge of the hall's five by five footprint. This approximates a deposit trip. The actual path and future enemy movement can differ. Sparse history can miss threats.

Each idle worker counts once per visit at each delay. `clear` covers the approach, and `cycle` additionally requires a screened deposit trip. `spare` counts workers with at least one candidate patch and a vacancy at its closest completed hall. `slots` maximizes assignments within the visit. It limits each patch to two workers, subtracts observed mineral targets and caps total assignments at the hall's reported vacancies. It ignores simultaneous demands outside the visit. `options` shows one example per worker and need not be the maximizing allocation. Fields starting with `prior_` repeat the calculation for workers mining before contact. Compare held evacuation orders, camera access and actual commands before attributing a stall to the planner. Keep this retrospective selection out of live policy inputs.

### Do miners get back to work during an air raid?

Run this alongside the capture queue. Each pass scores new player views and retries failed reads. Use a fresh output directory if the capture format or scoring rules change.

```bash
air="$work/air"
python3 -B tools/eval-loop/air_contacts.py "$work" "$air" --workers 3 --watch 180
```

An arrival requires a visible aircraft capable of ground attacks within 15 tiles of a worker who had a mining order one sample earlier. The radius screens for proximity. It cannot establish weapon range or intent. Each worker belongs to the closest completed grounded hall within 15 tiles. Count a new arrival after 20 quiet seconds. A separate event records two or more prior miners switching to Move in one sample during contact. These events can occur much later than arrival. Suppress overlapping move windows at the same hall.

Read `progress.json` for counts and `events.jsonl` for the original player, loop, aircraft and worker tags. The move group includes only miners that switched orders. At 20 seconds the report separates local mining orders, mining orders near another base, mining orders away from any base, other orders, idle, missing and credited losses. Mining orders cannot establish deposited resources. Each idle sample covers one worker observed with no order at a 16-loop sampling interval. Short windows contribute no outcome. The same worker can appear again. Count games separately when estimating uncertainty.

For each arrival, `intercept.first` records the first observed local attack order on one of the original aircraft. Check its full target tag, defender tag, type and game loop. Follow each flyer only while it stays visible, airborne and within 15 tiles of the contacted miner's original position. The order must target the same unit within 22 tiles of the defender. A later sighting or an order at another base cannot fill the gap. The first sample can already show an active order. A unit may also fire automatically or follow a point command without a direct target order.

Use `arrivals` for the number of completed visits and `by_order` to compare worker losses, mining recovery and town hall losses across `at_contact`, `later` and `no_target_seen`. Check `intercept.samples` before diagnosing a late defense. A single observation gives little time to react. Counts describe observations every 16 loops for up to 20 seconds. The same game can appear in several groups. Compare like openings and local rosters before attributing differences to the orders.

`completed_moves.external` excludes Mothman mirrors, MicroDummy and views without a Mothman player. The result and aircraft breakdowns overlap. Aircraft labels describe the visible types near the miners at the move. Check for other threats and town hall losses before concluding workers should have stayed.

For the return route check above, replace its staging command with the following. Use a fresh probe directory and the same capture and scoring commands. This selects groups whose workers were all observed but had no mining orders 20 seconds after the move, without a credited worker or hall loss.

```bash
python3 -B tools/eval-loop/mining_restart.py "$probe" --stage "$work/vision" --air "$air/events.jsonl"
```

For each idle worker with an individually reachable spare patch at 20 seconds, `next_orders` checks the next five seconds of recorded orders every eight loops. A mining order at any sample counts as resumed, even if interrupted later. Otherwise a missing sample is incomplete, any other command is reported separately and only a complete run without orders counts as remaining idle. Multiple workers can have the same option. Use `slots` for the number that could mine simultaneously under the route and occupancy checks.

### Does the bot abandon a winnable fight when another one starts?

Start with a completed tracker pass and a staged vision queue as above. Use a fresh study directory for each inventory. This example asks for three simultaneous locations, each with its own 2025 or 2026 pro reference. Choose two through five with `--locations`. Run `--include-2024` in a separate directory to measure additional coverage. Each option records its reference cohort.

```bash
study=$(mktemp -d "$arena/eval-loop/runtime/checks/parallel.XXXXXX")
python3 -B tools/eval-loop/parallel_setups.py mine "$work" "$study" --locations 3
python3 -B tools/eval-loop/parallel_setups.py score "$work" "$study"
```

The search keeps unit targets and kills with at least two thirds overlap on each side's local combat roster, the same unit pair, local role and matchup. It searches for separated subsets at one tracker loop, keeping alternatives for the visibility check. Centers must be at least 32 map units apart. Each pro example can come from a different game. A tracker event selects the example with hindsight. Keep its result, timestamps, hidden units and pro reference out of policy inputs.

Read `contacts.json` for excluded games and compatible player perspectives. A repeated perspective at another loop counts as another setup. Self play can contribute two views. For priority capture of pending views use the existing queue, worker script and output directory. The following worker exits after the study. It reuses completed captures.

```bash
podman run --rm --network none --cpus=1 --memory=4g \
  -v "$work/vision/in:/input:ro" -v "$arena/maps:/maps:ro" \
  -v "$work/vision/out:/out:rw" -v "$study:/study:ro" --entrypoint python3 \
  docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /input/archive_vision.py --shard 0 --workers 1 --study /study/contacts.json
python3 -B tools/eval-loop/parallel_setups.py score "$work" "$study"
python3 -B tools/eval-loop/parallel_drills.py "$work" "$study"
```

In `scores.json`, visible requires the correct owners, tags and types at separated sites in one observation before their respective events. Matched also requires that the combat rosters and role still fit the pro references. Workers and halls are recorded separately from combat overlap. Check the actual unit counts. Tracker sampling can miss nearby units. A visible active attack can be automatic. Loss tracks credited deaths of the selected pair over the next 224 loops. A missing kill leaves survival unresolved. Partial views stay out of the totals for complete observations.

The generator uses only matches at the original loop. It translates whole visible field groups to the arena, keeps supported research and rotates every site into the lead position for an isolated control. It standardizes health, energy, objectives and terrain. Check `skipped.json` for bases, unsupported units and spread-out groups. Do not turn a worker evacuation into a hold order. When there are playable scenarios, set `snapshot` to the same frozen compiled bot for both arms.

```bash
for arm in alone drills
do
  mkdir -p "$study/$arm/replays"
  python3 -B tools/sc2-tactics-arena.py --repo-dir "$snapshot" --arena-dir "$arena" \
    --maps-dir "$arena/maps" --mode duel --opponent dummy --suite all --race all \
    --map AcropolisAIE.SC2Map --step-size 4 --duel-seed 1953 --workers 3 \
    --scenarios "$study/$arm.json" --out "$study/$arm/arena.json" \
    --stream-jsonl "$study/$arm/stream.jsonl" --save-replays-dir "$study/$arm/replays"
done
python3 -B tools/eval-loop/fight_report.py "$study/drills.json" "$study/comparison.csv" \
  "$study/drills/arena.json" --alone "$study/alone/arena.json" --follow
```

Compare only matched starts. Inspect shared move orders, weapon cooldown resets and deaths after leaving the area. A group that withdraws from a losing fight can be making the right decision. Count rotations and repeated seeds as measurements of the same situation.

## The first Zealot against a Pool rush

The legacy PvZ 12 Pool drill starts with two Zealots, two Adepts and a Stalker against fourteen Zerglings. We also lose the first Zealot before help arrives. This shorter drill starts with just that Zealot, a Probe and the buildings, facing four or six Zerglings from each direction on mirrored spawns. It approximates a Torches opening on open ground on Acropolis with completed structures and macro enabled. It tests the defender's orders. It cannot establish when to build the Core, whether mining recovers or whether the bot can beat a particular opening.

From the repository root, set BASE and NEXT to compiled snapshots and OUT to a new output directory. Each run saves the cases, actual results, replays, log and review. Keep the arena code fixed across both runs.

```sh
python3 -B tools/eval-loop/pool_drills.py run "$BASE" "$OUT/before"
python3 -B tools/eval-loop/pool_drills.py run "$NEXT" "$OUT/after"
python3 -B tools/eval-loop/pool_drills.py review "$OUT/before/result.json" "$OUT/after/result.json"
```

Use `--angle front` before the subcommand to attack toward the gap instead of around the Pylon. Use `--post corner` to move only the starting Zealot. Use the same options for review. Compare builds within each setup. The review checks actual spawns, building tiles and unit groups. SC2 can spread the wave slightly differently. If the attacker observation is missing at the start, the visible wave must be complete and at full health. The review requires attacker observations at the checkpoint.

Check the first sampled accepted order (18 is Hold Position) and the first observed retreat in game loops from the start. Compare the original Zealot's health and shields, distance from the Pylon, net building damage and surviving wave at 180 loops, about eight seconds. The final counts and winner cover the entire drill. Verify unexpected losses against replay deaths. A starting worker can walk back to the distant main. Older runners could charge that as a loss after 35 tiles. Only advance a promising decision to a full game once it survives changes in angle and spawn.

### Can the first Zealot stop a runby?

Use the first observed group near a Pylon before the second Zealot appears. Pass PvZ training games decoded with `replay_archive.load` and saved as individual JSON files. A separate optional player capture supplies one matching local situation. Pick the capture tick from the player's view before contact. Use a fresh directory for each immutable build.

```bash
python3 -B tools/eval-loop/approach_drills.py "$OUT/before" "$PRO_GAME" --capture "$FRAMES" --loop "$TICK" --snapshot "$BASE"
python3 -B tools/eval-loop/approach_drills.py "$OUT/after" "$PRO_GAME" --capture "$FRAMES" --loop "$TICK" --snapshot "$NEXT"
python3 -B tools/eval-loop/approach_drills.py "$OUT/after" --review
```

Omit `--snapshot` to prepare only. Add `--guard-at -1.5 -1.5` to test an extra starting post that far from the Pylon in drill coordinates. The output includes source samples, arena cases and expected starts. The tracker may report only moving units. Use only the positions sampled together and treat the pack size as a lower bound. Inspect `samples.json` for unfinished buildings, which spawn complete in the drill. The open Acropolis site preserves the local building offsets with a vertical reflection when needed. The real ramp, fog history, exact travel distance to home, construction and later waves are absent. Eight workers start at the separate main. The trial stops at the last four-loop step before or at the second observed Zealot birth.

One pack moves eight tiles past the reference Pylon toward the source Nexus. The other attacks the guard whenever visible. Both are scripted alternatives. A crossing is the first time a Zergling reaches a line three tiles behind the Pylon, perpendicular to the route. It can cross that line while chasing a defender. Check the crossing count and time, guard health, enemies still alive and minerals mined separately. Units can fight after reaching the waypoint. A kill there cannot undo an earlier crossing.

Compare matched starts and check the defender orders in `result.json`. The review rejects misplaced structures, units displaced by more than one tile, missing synchronized observations, wrong starts and incomplete trials. Save rejected results and repeat only the invalid setup. Count paired variants as one source situation. Check any improvement against the longer split raid before scheduling a full match.

### Does the wall stop a runby on the source map?

Start with a player capture. Give the map filename and the source player's uncropped Nexus coordinates from the replay tracker. The script translates every position by the same crop offset. Check the original game and map version before comparing runs.

```bash
python3 -B tools/eval-loop/approach_drills.py "$OUT/observed" --capture "$FRAMES" --loop "$TICK" --map-file "$MAP" --map-home "$X" "$Y" --snapshot "$BASE"
python3 -B tools/eval-loop/approach_drills.py "$OUT/control" --capture "$FRAMES" --loop "$TICK" --map-file "$MAP" --map-home "$X" "$Y" --wall "$LAYOUT" --hold --snapshot "$BASE"
python3 -B tools/eval-loop/approach_drills.py "$OUT/trial" --capture "$FRAMES" --loop "$TICK" --map-file "$MAP" --map-home "$X" "$Y" --wall "$LAYOUT" --snapshot "$NEXT"
```

Use `--wall` to change the building positions while keeping the same roster, attackers, deadline and destination. Give the reference Pylon, guard and all building centers in the capture's coordinates. These example coordinates came from a Torches replay. Check each footprint against the map placement grid. The arena creates finished structures, so a drill cannot establish when the build is affordable or whether the opening actually places that wall.

```json
{"anchor":[102,125],"guard":[98.5,119.5],"buildings":[["Pylon",102,125],["Pylon",102,122],["Gateway",99.5,121.5],["Gateway",96.5,123.5],["CyberneticsCore",102.5,128.5]]}
```

When comparing bot builds, repeat the trial with identical flags and a fresh output directory. Use `--review --against "$OUT/trial"` on the new directory to check paired starts and actual unit positions. The comparison excludes forced holds.

The destination is four tiles from the Nexus along the original approach. Compare `reached_main` and `first_main` within six tiles of the Nexus. Crossing lines move when the anchor changes. Review the owner traces in `raid_orders.tracks`, measured from that anchor. Compare `--hold` only as a placement control. It overrides the bot's guard order every step and the review checks that the guard stayed on the requested point. Repeat without it to measure bot decisions. Use `--guard-at` to vary where the guard starts relative to the new Pylon.

### Can a mixed defense keep the ramp closed as new attackers arrive?

Pick a main ramp with one completed Zealot and nearby Stalkers, Adepts or Sentries. Use a player capture that starts before the second Nexus finishes. Give the wall Pylon in capture coordinates. The window must cover the late attackers' travel time. These settings reproduce a Torches defense.

```bash
scene=(--capture "$FRAMES" --map-file TorchesAIE_v4.SC2Map --map-home 124.5 159.5 --loop 9320 --mixed-anchor 102 125 --window 384 --guard-at -3 -6.5)
python3 -B tools/eval-loop/approach_drills.py "$OUT/base" "${scene[@]}" --snapshot "$BASE"
python3 -B tools/eval-loop/approach_drills.py "$OUT/next" "${scene[@]}" --snapshot "$NEXT" --against "$OUT/base"
```

The two orders send Zerglings toward the same point by Move or Attack Move. The optional second pair moves only the starting Zealot. Each Zergling enters once at its first sighting within 16 tiles of the Pylon. You can start with one visible Zergling if a second one enters during the captured window. Inspect the source orders to distinguish a leading attacker from a scout that actually turned away. The drill sends both toward the base. Review requires identical initial positions and scheduled waves across builds. It checks every arrival on its scheduled loop within one tile because collisions can shift later spawns. Inspect defender orders, health, workers and mining alongside main arrivals. Vary the contact frame and extend the window before accepting a change. For a longer check, replace the timing and guard flags with `--loop 9296 --loop 9368 --window 528` and keep the same anchor. Nearby frames from one fight count as one source game.

If a result swings, rerun the uncertain cases on both builds in fresh directories. Use `--review --against "$OUT/base" --repeat "$OUT/base2" --candidate-repeat "$OUT/next2"` on the candidate directory. Each repeat may contain a subset of the original cases with unchanged names and starts. Compare `baseline_arrivals` and `candidate_arrivals`. If `arrival_ranges_overlap` is true, the observed counts do not separate the builds. Disjoint ranges alone cannot prove a gain. Check `same_initial_defense` for differences in starting health or orders. A unit can already be attacking at the first observation. Treat such differences as a reason to inspect the start before attributing the result to the patch.

Use `hold_observations` to check the handoff between defenders. Identify each by unit type and spawn point. `active` counts samples with Hold Position first in the order queue. `queued` counts samples with Hold behind another order, often Attack. `first_loop` is the first observation of either, relative to drill contact. The two counts are disjoint. An absent queue in an older result gives a null summary. These counts cannot establish whether a unit physically blocked the ramp. Check the position track and enemy arrivals as well.

For mixed defenses, start replay review at the earliest loop in `first_differences`. Compare the first run of each build with the other build, then with its own repeats in command-line order. Each entry identifies a defender by type and spawn. The report compares the primary ability, combined health and shields, and the first separation of at least one tile in either position or point targets. Positions are offsets from the anchor. Targets are map coordinates and only compared when both sides target a point. The report stops comparing each unit when either track ends. Missing fields mean no difference met that condition while both units were observed. A difference that occurs between repeats can arise even with unchanged code.

SC2 can record a different multiplayer lobby seed on each run with the same requested seed. For home worker drills, the arena waits until more than 48 loops have passed since cleanup was first observed, so the bot no longer counts setup casualties. Check the actual start loop in the report. The `start_check` section lists differences in lobby seed, unit facing, weapon cooldown, health, orders and ground access. Missing observations appear under `unobserved`. Keep both the baseline and candidate repeats when judging a result.

For a main ramp, inspect `start.reachable` against `start.initial_attackers`. This counts attackers connected to the attack destination on the map grid after covering the tiles occupied by the observed buildings. It ignores mobile blockers and uses four directions. It cannot establish clearance for a particular unit radius. When the grid is disconnected, review the layout separately. A permanent seal can also strand friendly units. Comparison excludes a fully disconnected first wave.

To test an already occupied door, use the same map and anchor with `--loop 4028 --loop 5504 --window 336` on the Torches source capture. Omit the guard offset. Inspect whether the Zealot stays in place when the other fighters engage. Then check the late runby with the original positions. This second check measures how the bot copes when the gap is initially open.

Generated ramp drills start eight Probes mining before the first contact. Review rejects a partial dispatch and comparison rejects different fight start loops. Rebuild both sides when changing the setup. Earlier drills killed the original workers close enough to contact to trigger evacuation, then left newly spawned workers competing for attention with the ramp defense. Discard those income comparisons.

Check `mining_start`, `first_mining_loop`, `first_income_loop` and `mined_at_8s` in the review. The two loop counts start at contact. A missing first event means it was never observed. To test whether the bot can restart idle workers, set `breach_mining` to false in both scenario files before launching the arena. Keep those results separate.

The drill starts with full health and completed buildings, including expansion sites still under construction in the capture. It omits unfinished defenders and later friendly reinforcements. The enemy follows the selected orders. This tests positioning under pressure and cannot reproduce the full game economy or establish a ladder gain.

### When the attackers ignore the guard

In two Torches games, Zerglings reached the exposed Cybernetics Core while a Zealot held at the Pylon. On the northern start the Core fell shortly after completion. The normal dummy prefers armed units, so it rarely reproduces that decision.

Use `--raid-core` before each subcommand to make the wave attack the visible Core and turn on a nearby ground defender. Repeat with `--angle front` to check the other approach. The review requires an observed order on the Core within one step of the start. It rejects mixed objectives and mismatched spawns. Keep any unpaired game in the archive, including the final game if the lobby budget ran out.

```sh
python3 -B tools/eval-loop/pool_drills.py --raid-core run "$BASE" "$OUT/raid-before"
python3 -B tools/eval-loop/pool_drills.py --raid-core run "$NEXT" "$OUT/raid-after"
python3 -B tools/eval-loop/pool_drills.py --raid-core review "$OUT/raid-before/result.json" "$OUT/raid-after/result.json"
```

The intercept loop marks the first time a Zergling gets within the dummy's engagement distance of the defender. This is a proximity check. Check the actual orders, damage and deaths before attributing a hit. Evaluate Core and Pylon damage at eight seconds, then the final Zealot and Zergling counts. A drawn drill can leave a building badly damaged. The drill starts with full health and completed buildings, so verify the timing of construction and the economy separately in a replay.

To test another structure, set `p2_raid_target` to the name of a single building in the scenario. This option is for standalone dummy duels against Zerglings. The dummy uses its own vision and returns to its usual targets when it loses sight of the building. Look for `raid_orders` in the result or stream. The four-case review specifically expects the Core.

Use `--raid-core --shields 35` before each subcommand to start with the shield points seen on the second Zealot after it cleared the Pylon on Torches. That Zealot had 100 health and 35 shields. A rule that helped a fresh defender failed here because it required all 50 shields. Compare the actual shield readings across both arms. The arena's `p1_shields` setting changes shield points on the named unit types without changing hull health. SC2 can start regenerating immediately after debug setup. We observed 35.25 shields at the first sample four loops later. This exercise omits the preceding combat and its regeneration delay.

Use `--raid-core --shields 20 --core-hp 262` to test whether the Core can survive after a fight at the Pylon. At loop 3112 of the northern transfer game, the defender had 120 combined health and shields and the completed Core had 263. In SC2 4.10, requesting zero shields left all 550 on the Core. The drill instead sets 262 hull points and one shield, and checks the observed values. Only the durability and local formation are approximated. The SC2 setup does not reproduce the earlier fight or the exact map.

Read `core_hp_shield` at the eight-second checkpoint and `final_core` and `final_zealot` at the end. A lower damage total can simply mean the starting building had fewer points to lose. Compare within the same starting condition and keep both the intercept and the final outcome. A candidate that protected a fresh building in both directions still lost the northern transfer game. Verify the next order under player vision before promoting a rule.

### Can the Zealot leave the Pylon in time to save the Core?

At loop 2904 in the northern Torches loss, four Zerglings were at the Core and two were at the Pylon. The Core had about 540 combined points. The split drill starts with a fresh Zealot and that much Core durability. Two Zerglings attack the first Pylon, while another two or four attack the Core. Each group switches to a defender independently on contact. Eight Probes start at the main mineral line. The fight is on open terrain away from the Nexus. This tests continued mining during combat. It does not recreate a runby into the workers, construction progress, the original Pylon damage or reinforcement timing.

```sh
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 539 run "$BASE" "$OUT/split-before"
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 539 run "$NEXT" "$OUT/split-after"
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 539 review "$OUT/split-before/result.json" "$OUT/split-after/result.json"
```

Repeat with `--angle front` before each subcommand and new output directories. Reuse a matching control. Check the ordinary single wave as well, since holding the first position can cost a Zealot against a larger pack.

1. Verify both groups received their intended attack orders. The comparison checks the original attacker tags and exact target buildings. The guard position comes from the spawn observation before debug health changes.
2. Check each group's surviving attackers at eight seconds and the remaining points on each original building at twenty seconds. Contact loops measure proximity. Read `raid_orders.defender_orders` in the full result to see actions observed on the original defender. Each command gives the ability, target tag and map point when present. Elapsed loops are relative to the start.
3. Compare minerals collected at eight and twenty seconds and workers with mining orders at the end. Run the full twenty seconds even when a group is eliminated. Check later losses and income in a real replay before drawing conclusions about ladder play.

### Does the wall hold until help arrives?

In the northern 12 Pool replay on Torches, one Zealot appeared at loop 2916 and the next one at 3336. Use the 420-loop gap to test the handoff. Keep the original twenty-second drill for comparison. To isolate the effect of help, run both of these thirty-second cases on the same build. Use a fresh output directory for each run.

```sh
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 539 --reinforce-at 0 run "$BASE" "$OUT/alone"
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 539 --reinforce-at 420 run "$BASE" "$OUT/relief"
```

The arena creates a fresh Zealot at the first guard's starting point. The review checks its tag, location, health and arrival. This isolates defense from the bot's ability to afford, queue and rally the unit. Check the Core when help arrives and again at thirty seconds. Count each surviving Zealot separately and compare mineral collection at eight, twenty and thirty seconds. A guard that holds the wall for another ten seconds may still leave the next defender outnumbered.

The next replay showed a Core with 495 combined points when the guard appeared. Three more pairs of Zerglings came into vision at offsets 40 to 44, 248 to 252 and 488 to 492 loops. Test that pressure on both builds with the following commands.

```sh
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 494 --reinforce-at 420 --follow-up run "$BASE" "$OUT/waves-before"
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 494 --reinforce-at 420 --follow-up run "$NEXT" "$OUT/waves-after"
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 494 --reinforce-at 420 --follow-up review "$OUT/waves-before/result.json" "$OUT/waves-after/result.json"
```

Each pair appears together on the first sighting loop, at an approximate offset from the Pylon mirrored with the wall. These are scripted arrivals. They join the attack on the Core. If the attackers lose sight of every target, they search the last observed location of their objective. The review checks new tags and positions from the attacker's observations. SC2 can spread a group over two tiles. The comparison also checks that the center of each arriving pair is within half a tile across builds.

Read `core_lost_loop` and `first_pylon_lost_loop` for the first observation where each building was missing. Check `return_loop` and inspect the attacking player's replay if the Core survives with many Zerglings left. A lure that buys time, an idle opponent and a cleared wave have different implications. Use a matched game to check promising changes after iterating on drills.

### Do both Zealots fight before one falls?

In a reinforcement drill, read each defender's weapon cycles after arrival alongside the building losses. The arena records increases in weapon cooldown from the owner's observations every four loops. It ignores any cooldown already running when help arrives. A cycle is evidence of an attack, with no guarantee of damage. The first guard can still be alive and far from the wall. Check `both_attacked_before_first_loss` to see whether both units started an attack after the handoff while both were present. They could attack at different times or target different enemies. Older results omit these fields.

Use `--reinforce-at 260` to vary the time available to the first guard. In the 2024 Classic vs Elazer game on Ghost River, four Zerglings were recorded close to the first Pylon at loop 2640 and the second Zealot appeared at loop 2901. The drill rounds this interval to the nearest four-loop step. Tracker positions are intermittent. The sample does not establish first contact or reproduce the whole pro defense.

### Does a narrower gap protect the Core?

Keep the same frozen bot, arrival time and attack groups. Move the Core alone. Zero means its footprint touches the Pylon, one leaves a tile and two is the default. The first Pylon and Core touched in the Classic game. This experiment keeps the other drill positions fixed, including the Gateways and the spawn of each pack. The approach distance to the Core changes. Terrain, the rest of the wall and the pro's construction sequence can affect the result.

```sh
for gap in 2 1 0
do
  python3 -B tools/eval-loop/pool_drills.py --split --core-hp 494 --reinforce-at 420 --follow-up --core-gap "$gap" run "$BASE" "$OUT/gap-$gap"
done
python3 -B tools/eval-loop/pool_drills.py --split --core-hp 494 --reinforce-at 420 --follow-up review "$OUT/gap-2/result.json" "$OUT/gap-1/result.json" "$OUT/gap-0/result.json" --gaps 2 1 0
```

Supply the expected gaps in input order. The review verifies each observed footprint and rejects a change of build across different gaps. Compare Pylon damage, the loop the Core fell, each defender's weapon use and survival, remaining attackers and minerals mined. A change that buys time at the cost of both defenders needs a check against the next wave.

## How should the bot share attention?

Keep each local fight's decision separate from the camera visit that
executes it. The registry already groups nearby units by contact. A single
reinforcement hotkey can span several contacts. Its name is a poor key for
remembering which fight needs help.

1. Track members, the local objective, current orders and the next useful
   action per contact. Carry waiting time with surviving members when
   groups split or change names. Drop work when the contact disappears.
2. Let the scheduler choose which view needs the next click. A group
   already firing can often wait. A group moving past a target may need
   attention before its next shot. Count macro work in the same budget.
3. Recheck visibility, selection, the target and emergency overrides on
   arrival. Issue only legal commands and keep the existing limits on
   camera movement and actions. Check whether a later shared command
   cancels work that just succeeded.

This is the design to test. The default scheduler still tracks regions.
Compare the same fight alone and alongside other fights with identical
starting conditions. Vary the local decision, group selection and camera
policy separately. Check time to useful action, missed shots, casualties
and mining for every location. A faster first view alone is inconclusive.

## Check a decision against the live duel

For a local duel, add `--capture-inputs --save-replays-dir "$checks/replays"`
to the tactics arena command. The arena runs one exercise per game and
saves the player one observations delivered to the bot from loop zero,
including the proxy's setup filters. It also saves unit commands sent
to SC2 with the corresponding response codes. Each final scenario row's
`duel_inputs` names its directory under the replay directory. Capture
adds disk I/O, so use separate runs for latency measurements.

Reconstruct the **original snapshot first**. Use its actual race,
step size, macro setting and a window inside its captured game. For a
concurrent Terran exercise with mining released at loop 308, use

```sh
python3 tools/eval-loop/drill_orders.py attention "$snapshot" "$capture" \
  --race Terran --macro --since 308 --until 784 --recorded \
  --sites "$checks/result.json" > "$checks/verified.json"
```

Check `recorded.source`, `different_ticks` and `missing_ticks`. Matching
requires the same action, units, target and queue flag in the same step.
The comparison preserves duplicates and ignores order within the step.
For `proxy_requests`, inspect each command's `result` in `recorded.frames`.
SC2 reports success as 1. A missing result is unknown. Even success
does not establish damage or healing. Check the following observations.

For older replay captures, `--recorded` uses `observed_actions` in the
next observation. This can miss rejected commands. It needs the Python
SC2 protocol package. The last step may lack a following observation.
Reconstructed decisions can diverge even for the original bot. Compare
`recorded.shared_moves` with the reconstructed `shared_moves` before
attributing a problem to group selection. A new decision in a replay
requires a fresh live drill to measure its consequences.

## Could another unit cover this position?

Before treating a lost position as a tactical error, compare the units
traded, the objective and the support available in the source replay.
`fight_report.py --play` adds outside support for both sides. These units
were outside the 11-tile sample but within nominal ground weapon range of
an opponent inside it. The check uses rounded tracker positions and base
ranges from arena build 75689. It cannot establish vision, terrain,
weapon readiness, collision radii, patch changes or actual fire. An empty
result leaves those questions open. Open-field mining skips flagged fights.

Generate a controlled pair for each supported side. The control removes
only that side's outside support. Both variants use the same centered
formation, supported upgrades completed by that loop and opposing support.
The evidence includes nearby deaths within 120 loops either side of the
sample, with negative offsets for earlier deaths. Units that already died
do not respawn. Health, cooldowns, terrain and opponent behavior are
standardized. Treat the exercise as a test of dependence on support.

~~~sh
python3 tools/eval-loop/support_drills.py "$checks/support.json"
python3 tools/eval-loop/support_drills.py "$checks/support-four.json" --fronts 4 --macro
~~~

The default uses eligible 2025 and 2026 games. Use `--since 2024` for
older evidence or `--key` for one replay. The existing review filter
excludes patch 5.0.16. Use `--fronts 1 --macro` to isolate the effect of
mining. Additional fights come from separate games of the same year,
patch and matchup, favoring larger groups. They share the first fight's
upgrades and use standard formations. Report them as a composite.

Run both members together in dummy duel mode with `--duel-seed` and
`--capture-inputs`. Check both spawns, start loops, unit types and applied
upgrades before comparing outcomes. In a composite, compare site one
and the other sites separately. A local win can coincide with a loss
elsewhere. Count both perspectives of one pro contact only once when
reporting replay coverage.

## Does adding production displace a fight group?

Use the two synthetic four-front starts below with a compiled snapshot
and an empty output directory. Both start with eight SCVs. The arena
adds supply and a Barracks after release, then a Factory and Starport
while the bot is switching between fights. Both resource settings
together use the SC2 debug bank. This isolates selection pressure and
does not reproduce a build order or a normal resource curve.

```sh
arena="$HOME/sc2-local-arena"
mkdir -p "$checks"
printf '%s\n' '{"production-zerg":[142.5,33.5],"production-terran":[142.5,33.5]}' > "$checks/starts.json"
python3 -B tools/sc2-tactics-arena.py --repo-dir "$snapshot" \
  --arena-dir "$arena" --maps-dir "$arena/maps" --map AcropolisAIE.SC2Map \
  --mode duel --opponent dummy --suite all --race all --step-size 4 \
  --scenarios tools/eval-loop/production_fights.json --workers 2 \
  --duel-seed 1155284125 --start-file "$checks/starts.json" \
  --capture-inputs --save-replays-dir "$checks/replays" --out "$checks/result.json"
```

Check `concurrent.valid` and each fight's starting positions first.
Each `home_production` row gives the elapsed loop, structure type and
offset from the starting town hall. SC2 can adjust its position.
`concurrent.macro.structures` gives the actual tag and position, when
the bot could first see it, and the first observed order, if any.
`wait_loops` runs from first sight to first observed order. Check
`ability` before calling that a training delay. In one run a Factory
lifted instead. Compare the other fronts' losses, weapon cooldown
resets, sites held and minerals collected through the same end loop.

Run the attention comparison above with `--all-groups` to retain the
entire roster even on steps without commands. Look at keys 5 through 8
before and after the production visit. Repeat with `--preserve-wings`
to let a parent army refresh its own hotkey without stripping units
from its saved local group. Reassignment to a different squad still
removes those units. This experiment is off by default. Check the
first changed command separately from the first change in estimated
input count. A cheaper selection can let the next Move interrupt fire.

When a production building comes into view and its usual key holds a
fight group, check whether it joined an existing production key. The
bot prefers the same type, then a two-type group, then a vacant
production key. With all three keys occupied it can pack a third type.
For a complete two-type group, budget a Tab to switch abilities. For
three types, budget a portrait click to isolate the producer. A shared
Move still applies to the full selection unless the bot pays to narrow
it. Check the next army order too. The controller test in
`tests/fairplay-controller-test.rkt` forces three simultaneous saved
groups even when a particular SC2 recording never fills those slots.

### Can a marching group shoot while the camera is busy?

Run the production command above with the following start file and
replace `production_fights.json` with `regroup_fights.json`. Use an empty
directory for each snapshot.

```sh
mkdir -p "$checks"
printf '%s\n' '{"packed-mixed-3":[142.5,33.5],"secured-4":[142.5,33.5],"packed-nearby-5":[142.5,33.5]}' > "$checks/starts.json"
```

These synthetic drills put five Marines and a mobile tank at each
site. The second site faces a Banshee, with a Marine escort in the
four-site drill. Site three faces a tank push. Check the roster before
the first shot. Recall and Tab can switch the tanks into siege mode
while keeping the group selected. A Marine-only Move needs a portrait
selection. A cheaper selection alone need not change the issued order.

Compare the first repeated rally with the camera elsewhere. Check each
fight on the same hotkey separately. A marching group can fire when its
forecast favors fighting and it has a ready shot. A tank deploying in
the path of incoming ground fire can also need cover. If two groups
qualify for Attack-Move to the same point, look for both sets of tags
in one order. Check that a third group with a different job keeps its
orders. Then follow the next camera switch. A local Move can cancel
fire even after a successful remote command. Compare deaths, weapon
activity and mining over the same window.
Repeat the unchanged build to measure variation. Score the escorted
case separately and check whether the tank push still wins.

To test a deployed tank with a Marine screen, generate four synthetic
variants of the five-site drill. Use a fresh `$checks` directory. Run the
same command with `"$checks/held.json"` and the generated start file.

```sh
mkdir -p "$checks"
python3 - "$checks" <<'PY'
import copy, json, sys
from pathlib import Path

out = Path(sys.argv[1])
plan = json.loads(Path("tools/eval-loop/regroup_fights.json").read_text())
base = next(s for s in plan["scenarios"] if s["id"] == "packed-nearby-5")
cases = []
for extra, delay in [(1, 112), (0, 144), (1, 160), (0, 192)]:
    case = copy.deepcopy(base)
    case.update(id=f"screen-5-{delay}", max_loops=672,
                description="Two deployed tanks and three mobile tanks under simultaneous pressure.")
    for site, fight in enumerate(case["fights"], 1):
        for side, shift in [("p1_units", -extra), ("p2_units", extra)]:
            for unit in fight[side]:
                unit[2] += shift
        if site in (1, 3):
            tank = next(u for u in fight["p1_units"] if u[0] == "siege-tank")
            tank[0] = "siege-tank-sieged"
            fight["source"]["advance_after"] = delay if site == 1 else delay + 64
        fight["source"]["drill_id"] = f"{case['id']}-site-{site}"
    cases.append(case)
(out / "held.json").write_text(json.dumps(dict(plan, scenarios=cases)))
(out / "starts.json").write_text(json.dumps({s["id"]: [142.5, 33.5] for s in cases}))
PY
```

Compare the first Unsiege (390), first enemy sight and first weapon reset
on sites one and three. The delay controls the opponent's advance. Our own
movement can trigger contact earlier. Check whether the Marines leave
cover while the tank transforms. Compare changes within each start because
both spacing and delay vary across starts.

To distinguish a slow push from a failed defense when the attack arrives
immediately, run a second set with the same armies and positions. Keep the
original starts and IDs in the first set. Use the following files in a
separate output directory for each build and repeat.

```sh
python3 - "$checks" <<'PY'
import json, sys
from pathlib import Path

out = Path(sys.argv[1])
plan = json.loads((out / "held.json").read_text())
for case in plan["scenarios"]:
    delay = 16 if case["id"] in ("screen-5-112", "screen-5-144") else 56
    case["id"] = f"early-{case['id']}"
    for site, fight in enumerate(case["fights"], 1):
        fight["source"]["drill_id"] = f"{case['id']}-site-{site}"
        if site in (1, 3):
            fight["source"]["advance_after"] = delay
(out / "early.json").write_text(json.dumps(plan))
starts = {s["id"]: [142.5, 33.5] for s in plan["scenarios"]}
(out / "early-starts.json").write_text(json.dumps(starts))
PY
```

Report the number of whole games won alongside results for each site.
Five fights share the same orders and camera budget. Compare each replay
with a repeat of the same build before assigning a loss to the scheduler.
Look for a rally that separates the infantry from the tank. If they pull
back, check for lost sight followed by another forward Move.

With `attention --recorded --sites`, each site's `observed_weapons`
summarizes the original player observations through the selected
window, before the site ends. Keys are SC2 unit type IDs. Compare
Marine (48) cooldown rises and the Marines present at the first
sieged tank (32) rise. Mobile tanks (33) have their own row. A rise
requires consecutive observations of the same tag and form. It shows
weapon activity and cannot establish which enemy took damage.
Counts include only starting units within 12 tiles of their own site
at the observation. A missing escort could have moved away, boarded
a transport or died. Check the tracked losses before attributing it.
Replaying a different controller on those inputs changes proposed
orders. The recorded cooldowns remain those of the original game.

Compare `first_damage.loop` with `first.loop` for each unit type. The
former marks the first observed drop in combined health and shields.
Its `actors` list gives each affected tag, the net drop, the prior
weapon cooldown and the orders before and after the drop. For example,
Marine orders of 16 in both observations indicate a Move on either side
of the damage. Check for a later cooldown rise before concluding that
the Marines never fired. The same symptom can occur in a win.

Both samples must show the same unit and form inside the local window.
A null `first_damage` means no qualifying drop was observed. An instant
kill, a change of form or a unit leaving the site can hide damage.
These observations alone cannot identify the attacker or separate
multiple hits, healing and friendly fire.

With `--sites` and `--recorded`, check each site's `order_comparison`.
It counts compared, missing and changed ticks until that fight ends and
shows the first difference. A shared click that drops only the other
wing leaves this site's order unchanged. Point coordinates use the
precision of the wire. Replay both builds on each recording. Check
that its original build reproduces the commands before interpreting
differences elsewhere.

The same report gives `recorded_move_changes` for each site. It compares
each unqueued point Move in the recording with the first order on each
local unit just before the request. The `attack` list includes Attack
and Attack-Move. The `reverse` list means the new point is more than
90 degrees from the pending Move destination as seen from that unit.
The `blocked_ground` list includes local ground units ordered onto a
blocked tile on the initial pathing grid, even when they were idle.
The report reads that grid from the captured `info.pb`. A missing grid
leaves this check unavailable. SC2 can adjust a click, some units can
cross cliffs and the grid can change during play. Check where the
units actually went and whether they could still fire.

A shared click can appear at several sites. Check the following
observation for acceptance, actual travel and shots. An emergency
withdrawal can legitimately replace an attack.

### Did the retreat open space for the tank?

Use the same Acropolis duel command with `siege_support_fights.json`
and a fresh output directory. Both starts put the siege line at site
three, alongside an infantry fight, a Banshee raid and mining.

```sh
mkdir -p "$checks"
printf '%s\n' '{"tv-tank-control":[142.5,33.5],"tv-tank-cyclones":[142.5,33.5]}' > "$checks/starts.json"
```

The third site uses the rounded tracker positions from Oliveira's side
against Clem at IEM Katowice 2024 on Solaris, loop 12480, patch 5.0.12.
Within 13 tiles of Oliveira's tank at (77, 68), the sample shows seven
Marines against eight and a sieged tank on each side. Expanding to
26 tiles adds a ninth opposing Marine and three Cyclones. Both drills
keep the ninth Marine. Only the second keeps the Cyclones. The offsets
are relative to (84, 68). SC2 separates overlapping spawns, so compare
actual positions before scoring.

This is a test of supporting units. The other fights are synthetic.
The arena omits the Auto-Turret recorded 38 loops earlier, original
terrain, workers at the fight and prior damage. The pro tracker
records nine SCV losses on Oliveira's side within 13 tiles of the tank
over the next 112 loops. Those losses matter when interpreting a
retreat. The drill cannot measure whether the workers escaped.

On Acropolis with the fixed start above, site three puts the friendly
tank close to a cliff. Check the initial grid before attributing the
outcome to the pro formation. To test whether the available retreat
route matters, negate the x offset of every unit on both sides of site
three and keep the other sites unchanged. For a separate timing check,
use the original offsets and set `fights[2].source.advance_after` to
32 loops. Record the actual spawn offsets and the enemy's first shots.
Units already in weapon range can fire before the advance.

Follow each wing through camera changes. Check the distance from the
nearest visible attacker before and after each Move, how many Marines
were still covering the tank at its next shot, and whether an Unsiege
order arrived before the next volley. For a routine rally, check if
the enemy was moving into range before the next micro step. For an
actual retreat, check whether the waypoint led through the enemy line
or pulled another fight onto the same path. Compare commands on the
same observations before attributing a change in wins to the planner.

### Did the fight start before anyone could select the squad?

To give the bot time to select units, use the same formations with two
different enemy start times. For example, generate both versions of the
production exercise in separate directories.

```sh
for delay in 0 96
do
  out="$checks/approach-$delay"
  mkdir -p "$out"
  python3 tools/eval-loop/mix_drills.py "$out/cases.json" \
    --catalog tools/eval-loop/production_fights.json --approach "$delay"
  printf '{"production-zerg-approach-%s":[142.5,33.5],"production-terran-approach-%s":[142.5,33.5]}\n' \
    "$delay" "$delay" > "$out/starts.json"
done
```

Run the duel above for each directory using its own `cases.json`,
`starts.json`, replays and results. The generator spreads up to ten units
per side at each open site into two staggered ranks. It keeps the units,
upgrades and source references. The new positions and timing are synthetic
even when the lineups come from pro games. Compare actual starting positions
and release loops. The bot receives no free camera visits or hotkeys.

The delay controls the dummy's first scripted order. `advance_after` gives
the requested delay and `advance_order` records the actual loop for a
delayed order. Idle enemies can fire earlier and the bot can leave the site.
The fight report flags `conceded_without_observed_damage` when the army
left without a sampled health or shield drop on either side. A unit lost
between samples can still be missing. Check deaths, shots and any orders
to regroup before treating the result as evidence about combat.

Run `attention` with `--sites "$checks/result.json" --all-groups --recorded`
and start the trace at release. Check that the reconstructed commands
match the recording. Read each entry in `sites` in game loops from release.

* `first_proposal` shows the first request involving any starting unit at
  this site. `first_command` shows the first order issued to any of them.
  Compare the tags and ability before treating the gap as a delay. In one
  four-fight drill the bot proposed Move for ten units at release and gave
  seven Marines Stim at loop 44. The Move may never have gone out.
* `first_binding` lists the first observed hotkeys and which starting units
  they cover. It requires `--all-groups`. The roster is sampled after the
  step. A key present in the first sample may have been set earlier.
  `first_fixation` tracks the objective center. A unit can move away from it.
* `first_enemy_sight` uses the player's vision of a starting opponent.
  `first_weapon_reset` uses the first local weapon cooldown rise from either
  side recorded by the arena. Spells may deal damage without one. Each
  event includes the previous step's `prior_binding`. Null means no earlier
  complete roster was available. An empty list of slots means no starting
  unit at this site was bound. A hotkey acquired on the event step is late
  for this measurement. Count unique tags across keys.
* `first_remote_bound_command` lists the bound actors at this site outside
  the usable view and the selection needed for the full order. Inspect
  `commands_with_remote_members` for subsequent orders as well. A shared
  order can appear at several sites. Use `selection.remote_by_ability`
  for game totals, including production and commands after fights end.

These fields describe the requested trace window. Site tracking ends at
concession. A null first event means it was never observed in that window.
A `whole_type` match describes group membership. Check the ability before
inferring that Tab could leave the rest of the group selected. For instance,
ability 560 trains a Marine, while 16 moves the selected units. Neither
the action trace nor the roster records physical key presses.

For proxy captures the replay tool uses the same action translator as the
ladder bot. When translation changes an order, the trace retains both
`controller_commands` and the translated `commands`. Check these when a
point order approaches the edge of the playable map.

## Did another task interrupt the fight?

When an isolated drill improves but the same fight gets worse alongside other
tasks, trace the first missed action. Use the capture described below and a
snapshot with `current-attention-observer`. Include `--macro` for economy
drills. The trace replays the full setup before the requested window.

```sh
python3 tools/eval-loop/drill_orders.py attention "$snapshot" "$capture" \
  --race Terran --macro --since 552 --until 588 > "$checks/attention.json"
```

With `--sites`, inspect `shared_moves` for a single unqueued Move sent to
units from two or more unresolved fights. Each entry includes the loop,
site numbers and outgoing command. Check the proposals at that loop for
the source and squad. Membership follows starting tags, so verify that
the groups are still apart before blaming a shared retreat for a loss.

Check `regroup_moves` and `recorded.regroup_moves` when only one fight
remains. Each entry lists the unresolved objectives in `sites` and the
completed objectives in `finished_sites`. A move involving two active
sites and one finished site appears in both reports. A finished objective
can still have enemies nearby. Check the surviving units and their orders
at the time of the click. Reinforcements can now leave a winning group
firing while another group of at least four returns to the rally point.

When the main army has separate contacts, the bot now checks each
contact's forecast before a strategic withdrawal. A group that can
profitably keep fighting retains its orders while another group retreats.
This applies to offscreen orders, minimap selection during a camera visit
and short steps inside the viewport. Emergency disengagement still takes
priority. With the free camera, a single withdrawal order can also
select reinforcements at several contacts. The same local forecasts
now keep favorable groups out of that order. A single stranded group
can still return home. Use `--separate-retreats` to try this separately
on restricted offscreen orders. Omitting a new Move cannot stop an old one.

The bot can evaluate all known friendly units while looking elsewhere.
Selection and targeting have separate requirements. For example, a
bound group can move via the minimap, but a worker placing a building
needs a view of the site. If the worker is unbound and far away, the
bot first visits the worker and binds it. A mixed group can supply a
particular unit type. The controller models a type focus for abilities
and a portrait selection for movement. Picking some Marines from a
larger group of Marines can require additional portrait clicks. The
controller estimates these inputs against the action budget. It does
not observe individual Tab presses or simulate their exact timing.

When a group spans fronts, the controller can save visible units from
the army, home defense or reinforcements on an empty key from 5 through
8. The original group stays intact. When a new production building
would displace a saved army, it can join another production key with
at most two building types. Only buildings in the current view can
join. If no compatible key exists, the building reclaims its usual key.
The controller compares a single recall and portrait edits with combining
saved groups. When keys overlap, it also tries the key covering the most
requested units for each offscreen actor. For example, a tank might be on
8 by itself and on 1 with its escorts. To move that squad with a second
wing on 0, recall 0 and Shift-recall 1. Adding 8 would select nobody new.
Charge for removing any unwanted portraits and for the Move. Compare
`selection.estimated_events` and the actual ordered tags on the same
capture. Count the initial cost of saving each group as well.

On a two-type key, the controller keeps the selection through complete
Stim subgroups and individual training orders from a unique producer of
its type. For example, training from a Barracks and a Starport on the
same key costs up to five inputs. The controller budgets a recall, a
possible Tab to the first type, a train command, Tab and the second
train command. Two Barracks on the key would require a separate selection
to address one specific Barracks. A Move for one type also needs a
portrait click, which changes the selection. A rejected order leaves
both the selection and the focused type alone.

For example, suppose four Marines and two Marauders at one fight all
need Stim. A box selection, one Stim press per type and Tab cost four
inputs. Saving the selection on a spare key costs a fifth. The bot sends
two type-specific orders to SC2. If a wounded Marine skips Stim, saving
all six requires a fresh box. Compare `event_budget_before` and
`event_budget_after` in each frame to see how many estimated inputs
remain for other fights or a worker transfer. Replay both versions on
the same observations to find the first changed order. Use live drills
to check whether a delayed order is retried.

Use `gather_waits` to follow a worker across consecutive saturation
requests. Each row starts at the first observed proposal. `wait_loops`
ends at the last observed proposal, including the frame when a matching
gather was sent. `withdrawn` means the request disappeared and `pending`
means the trace ended. Neither counts as a completed transfer. A change
of patch increments `retargets`. The controller still requires a stable
target for its overdue worker priority. `empty_view_ticks` lists frames
when the camera had settled on the proposed destination with no estimated
inputs left. It does not establish whether the worker was selectable.

The scheduler keeps an unaffordable destination waiting. It can jump
early when inputs will expire by fixation. When a retreat is pending or
an urgent local fight needs a different view, the gather must fit the
current budget to compete. A visit to select a distant worker can still
proceed. Check the actual command and whether the worker resumed mining.

Check `selection.counts` for each capture. Each actor counts once per
command. The trace records its position and modeled groups when the
order was issued. `remote_bound` includes commands during camera travel.
Check `selection.review` for remote actors without a binding, including
larvae reachable through a bound Hatchery. A missing position is counted
separately. These are reconstructed selections. Verify the command stream
with `--recorded` before interpreting a live game.

Use `selection.commands_with_remote_members` to count commands once
even if they affect many actors. Check how many match one whole group,
a union of whole groups or one complete type. Review partial selections
against the frame's `roster`, which includes uncommanded group members.
These counts describe possible selections, including groups that were
already active. They do not count actual key presses. Compare
`selection.estimated_events` over identical observation windows and
check for missed production, worker transfers and delayed withdrawals.

Measure camera service and order changes separately. Compare
`first_fixation` and `longest_gap_samples` per site with the accepted
orders before and after a jump. A fast camera visit can still end with
another group's retreat canceling a shot. For live comparisons, match
the actual spawn, start loop and tracking duration, then check each
site's outcome, losses and mining. A drop in shared moves alone does
not show that a group should have stayed in the fight.

With `--attack-history`, check `pursuit_windows` for a ready unit
pursuing the same enemy outside its base weapon range on consecutive
observations. Each sample has a visible armed alternative within range.
The first alternative can change during the window. The gap and margin
at the first sample include both unit radii. Subtract `start` from
`last` for the observed span in game loops. Review the recorded orders,
cooldown and next shot before calling this a mistake. The calculation
uses the captured unit data and omits range upgrades, minimum range,
terrain and special targeting rules.

For a captured duel, combine `--recorded` and `--attack-history` on
`drill_orders.py attention` to find `reload_turns`. Each row follows one
unit through an accepted Move, targeted Attack and another Move before
the first weapon cooldown expired. The second and third observations
must show the previous order type, including the attack target. This
excludes many automatic target changes and queued or rejected requests.
The attack can still be a deliberate approach. Inspect the unit's route,
health and nearby threats. Check `matching_proposals` for possible
controller owners. An empty list means no exact match and null means
reconstructed commands already diverged from the capture.

Add `--attack-history` to read the original unit orders and weapon cooldowns
at every proposed direct attack. Compare `observed_same_attack`,
`observed_moving` and `observed_reloading` with `observed`. Verify that
all selected units were visible. A zero cooldown alone cannot establish
that a weapon can hit the target. The `sent` count, `prior_attack` loop
and `moved_since_attack` count come from the reconstructed bot within the
trace window. The previous attack must have exactly the same selected
units and target. A queued move does not interrupt it. Once decisions
diverge, the recorded world still follows the original game.

Within each proposal, `shooters` lists the observed actors. Compare the
current `order`, `engaged_target` and weapon `cooldown` with the proposed
target. SC2 can report type 32 with zero cooldown while a tank is still
deploying (order 388). Check the next observations for a cooldown reset
and a surviving target before attributing damage. Each actor's
`command_sizes` lists the sizes of immediate attacks on that target
that included it. An empty list can mean the order was queued. A size
of one means a solo order, even if the actor came from a mixed group.

Each summary counts direct tactical viewport attacks on a unit. A match means
at least one proposed unit got the same attack on the same target in that step.
`unsent_during_jump_by_focus` groups unmatched proposals by where the camera
went when fixation was lost. Treat those counts as leads. Duplicate orders
can be suppressed even if the camera stays still.

For simultaneous drills, add `--sites "$run/result.json"` to the attention
command and set `--since` to the release loop. Use the player one capture
with the same replay SHA. Compare both builds on that capture first.
The `sites` array follows the original groups even if control groups change.
It counts samples after release and before each site's recorded result,
within the requested window. Times are loops since release. A missing first
fixation means the objective center never appeared in a fixated command
view in those samples. A moving army can leave the objective. Check its
orders and later casualties separately.

For moving groups, inspect the units in each explicit field bid.
`field_request_samples` counts samples with a bid for at least one original
unit. `field_relabels` counts transitions where a continuing unit changed
camera labels between adjacent samples. `longest_unseen_field_samples`
counts the longest uninterrupted run for one original unit whose requested
point was outside the fixated view. A missing bid breaks the run. This can
include time spent waiting for fixation after a camera jump. The scheduler
itself ages bids while offscreen. Older snapshots without membership
report null for all three fields.

The registry groups simultaneous contacts by local engagement. The camera
request carries those units through the attention controller. Replay the
same observations with each scheduler policy on a snapshot that supports
the experiment. Keep the same release loop and macro setting throughout.

```sh
for policy in region units handoff
do
  python3 tools/eval-loop/drill_orders.py attention "$snapshot" "$capture" \
    --race Terran --macro --since 308 --until 660 --sites "$run/result.json" \
    --field-scheduling "$policy" > "$checks/attention-$policy.json"
done
```

Omit the flag to use the snapshot's own policy. Check `field_scheduling`
in the output before comparing builds. Older builds used `region`, which
tracks waiting time by camera label. With
`units`, each member keeps its own wait while its field keeps asking from
offscreen. The longest continuing wait determines the group's bonus.
An arrival starts at zero even if it takes the previous group's hotkey.
The current default `handoff` adds an early exit to another field once fixation and
the post-action delay have elapsed, no work is deferred and the current
step has no viewport order here. The normal crisis and movement limits
still apply. The handoff reduced the longest waits in the four- and
five-front drills. Total holds were unchanged across the matched drills.
Compare proposed and sent orders on the exact frame of the jump.

Compare `longest_gap_samples` with direct attacks on the local enemy and
commands shared across starting groups. A single camera turn can serve
several units. Two distant contacts under one hotkey need separate visits.
The scheduler still has one camera, fixation delay, dwell and action limits.
Check whether a withdrawal at one fight cancels a favorable exchange at
another. Keep the local forecast and the shared retreat decision separate.

In the fight report, `enemy_hp_drop` and `ours_hp_drop` sum decreases in health
plus shields on each side through the local result. The `late_hp_drop` fields
continue from that point to the end of observation. Compare equal windows.
These values can reveal damage during a retreat even with zero weapon resets.
They omit disappearing units' final hits and damage healed between samples.
They do not identify the attacker. Check replay deaths and ability evidence
before crediting a tactic. Older runs leave these columns empty.

1. Check `proposals` for the squad, unit tags and intended target. A proposal
   already accounts for the view available to the squad. If it picked a
   different target, check whether the preferred one was visible and in view.
2. Compare `bids` from explicit requests, proposed orders, control group
   synchronization and base tours. Inspect `focus`, `moved` and `dwell_remaining`.
   The scheduler can change its focus label without moving the camera.
3. Use `command_view`, `viewport` and `fixated` to check that step. A camera
   move can put the target in `camera_after` too late for those commands.
   Compare `proposals` with `commands` and then the actual replay. Budget,
   selection and duplicate suppression can also prevent an order.
4. Change one request in an experimental build and replay the same observations.
   Verify the command and the cost to the displaced task before running paired
   live drills. The reconstruction cannot predict the resulting fight.

## How long did a new unit wait in a ladder game?

Use the bot slot, opponent ID and requested opening from the match manifest. For Random, pass the race actually played. This example follows the first Void Ray in a local PvT game on SC2 build 75689. Run from the repository root with a new capture directory.

```bash
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks/arrival-0916"
replay="$checks/latest/arena/runs/ladder/replays/001_Mothman-PC_vs_RustyNikolaj_AcropolisAIE.SC2Replay"
capture="$checks/ladder-review"
python3 tools/eval-loop/drill_orders.py stage "$replay" "$capture" \
  --ladder-bot Mothman-PC --race Protoss --side 1 --opponent RustyNikolaj \
  --cheese-profile pvt-proxy-stargate-voidray --start 0 --until 7200
podman run --rm --network none -v "$capture:/study:rw" -v "$arena/maps:/maps:ro" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /study/observe_workers.py /study /maps /study --wire
export PYTHONPATH="$arena/pylibs" PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python
python3 tools/eval-loop/drill_orders.py arrivals "$capture" \
  --race Protoss --unit-type 80 --until 7200
python3 tools/eval-loop/drill_orders.py attention \
  "$arena/snapshots/sentry-0239/core-game-escort49" "$capture" \
  --race Protoss --macro --all-groups --recorded --since 4200 --until 7196 \
  > "$capture/attention.json"
```

Use the raw SC2 unit type ID for the replay build. The wait runs from the first complete observation of a friendly tag of that type through its last consecutive sample without a command, order or weapon cooldown. Check displacement alongside the wait. Units can move or fight automatically. A cutoff or disappearance gives only a lower bound. Changing type or returning to view does not start a second wait for that tag.

Ladder captures use the playable area as their coordinate system from loop zero. Keep full-map tracker positions and duel captures separate. An offset can change which tile a minimap click reaches. Compare the recorded command and its selection with the reconstructed proposals and admitted orders. Allow one more observation after the last decision to recover its recorded order. Use the actual replay for outcomes. A reconstruction can diverge even on the same build.

### Can a worker evacuation interrupt an active Nova?

For match 5209141 use the ladder procedure above with `--ladder-bot Mothman-P2 --race Protoss --side 2 --opponent widowfruit --start 0 --until 17616`. Trace attention from loop 17160. The first Mine is visible on the four-loop clock at 17408. Compare the first raid bid, the camera arrival, each worker group selected and the return to the Nova. Check Nova steering and delayed orders on the other front. In match 5216359 use Mothman-P2 against Mothman-X2 on side 1 through 20100. The workers have already received a Move before the Nova launches.

The original replay lost ten Probes to three Mines. The scheduling test checks whether a remote selection fits between visits to the Nova. The local SC2 drill in `eval-loop/runtime/checks/impact-0745` separately applies those worker commands to a rebuilt mineral line. It cannot measure the cost of lost steering on the other front. Verify that the attacking player has Drilling Claws in the observed upgrades. The generic debug upgrade command omitted it on build 75689. Use a Factory Tech Lab with an Armory and confirm upgrade 122 before spawning Mines.

## Did the first exchange improve?

Use two SC2 duel reports captured with `--capture-inputs` and a sibling `replays/` directory in each run. From the repo root, compare the saved observations before scheduling another batch.

```bash
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks/volley-1047"
PYTHONPATH="$arena/pylibs" python3 -B tools/eval-loop/opening_exchange.py \
  "$checks/walk/result.json" "$checks/fire/result.json" > "$checks/exchange.json"
```

Keep every outcome. Use `matched` to separate differences in starts from changes in play. This checks the visible starting formations, health, shields, cooldowns, spawn, setup and observation cadence. The setup loop can differ. Identical starts can still diverge before the first order.

Each contact follows the starting units of one fight through movement. Times count loops since release. A cooldown rise indicates weapon use. The damage column sums observed health and shield decreases between consecutive sightings, including a confirmed death after a sighting. It excludes the sample with the first friendly loss. Visibility gaps can hide damage. A missing event stays null. Use the recorded outcome even if surviving army value favors the other side.

Check `observed_before_first_order` for events that predate any recorded order to that group, including events visible on the same tick as the first order. A command can only affect later observations. Recheck the first changed command on identical inputs before attributing an improvement to a decision.

## Check repeat casts

Look for cooldown rejections in each run's `diagnostics.json` or the paired `comparison.json`. A drill can pass its spell requirement on the first cast, lose the second order and still win. Check `metrics.cooldown_rejections` and `baseline_metrics.cooldown_rejections` independently of the outcome. A sampled entry from an older report establishes that a rejection occurred. It cannot tell you how often.

For a single caster the report shows the previous accepted single-unit order, the rejected order, the next observed offer before or at the next request, and that request's response. These are absolute game loops for the same unit tag and exact ability ID. An empty offer means there was no positive sample in that interval. A group response does not establish success for each caster. Use the recorded observations to confirm execution, targets and damage.

Use `sc2-spl-sp03b-pvz-nova-recharge` to isolate the second Nova. It starts one Disruptor and an Observer against four burrowed Lurkers. Rotate the same start 90 degrees with `sc2-spl-sp03c-pvz-nova-vertical`. The camera covers fewer tiles vertically. The approach and direction of retreat relative to home can also change. Compare with the larger `sc2-spl-sp03-pvz-disruptor-nova-vs-lurker-hydra` fight. Drills requiring multiple casts query abilities every step and keep the fight running through quiet cooldowns until elimination or the scenario limit. Keep the cast count separate from how many Lurkers survived.

## Test an opening attack against a withdrawal

After a regular targeted or rotating drill batch, check the matching folder under `runtime/order-trials`. The experiment keeps the frozen bot, opponent, map, seed and spawn. It substitutes one unqueued group command in an isolated fight against the scripted opponent. The replacement is either an attack toward the visible enemies or a move the same distance away. Neither policy controls later orders. The planned scenarios and running order go into `plan.json` before either side starts.

The intervention can occur on release or one observation step later. For the later command the proxy must see both owners on that decision loop, with every original tag still present. A missing owner, an extra step or unresolved target leaves the original command alone. The decision hash includes initial facing and cooldown, loop, offset, both current forces and queued orders for a delayed decision. Only visible enemies determine the replacement point. The owner snapshots used for scoring still start at release or its first valid sample. Check the offset before comparing exchange durations.

Read `comparison.json` in two ways.

* `pairs` requires matching pre-action states, cohorts, inputs and observation windows. `excluded` records why a fixture missed those checks. `executed_both` keeps the original direct destination test. A shared requested seed does not fix initial facing.
* `assigned.rows` keeps each valid fixture's two final outcomes, including skipped substitutions and rejected orders. It also records the early exchange when valid. `exchange_missing` explains an unavailable early measurement. Check `same_release_layout`, `same_release_facing` and `same_decision_loop` separately. Identical layouts can have different turn times. Never treat these rows as exact matches or optimal-action labels.

SC2 may shift a unit's point by its offset from the selected group's center. Read `direct` and `translated` for active orders observed within two steps before replacement. Both preserve the original 0.1 tile tolerance. `queued_only` means the command appeared behind another order. `active_group` requires acceptance and observation of every selected actor at either valid point. Actual shots, terrain and later movement still matter.

For batches with `randomized_first_arm`, the order is randomized once per batch. Each complete batch reports `assigned.mean_delta`, the mean attack score minus withdrawal score with one point per win and half a point per draw. A missing or invalid fixture leaves it null. Keep every assignment and count batches as the randomization units. Do not pool builds, call a swing in one batch an improvement, or select only cases where both arms executed. Earlier reports with alternating order do not have this design. These experiments are separate from promotion evidence.

## Which enemy did the damage?

Use either a saved 1v1 replay or a captured tactical duel result with its adjacent `replays/` directory. Omit `--side` to inspect both players. Each output line covers one player in one game.

```bash
python3 -B tools/eval-loop/replay_losses.py --side 1 "$before/result.json" "$after/result.json"
python3 -B tools/eval-loop/replay_losses.py "$replay"
```

The duel report checks the replay hash, drill name and start loop against the capture. It counts enemy last hits from release through the end loop. A replay alone covers the entire game. Use separate replays for separate drills.

Check the leaders for paid unit kills, estimated minerals plus gas lost including structures, worker kills and value lost before the first completed base fell. Ties share first place. Unknown attackers remain in the totals under `?` and cannot lead. The local replay parser omits Interceptors. The AI Arena report counts paid Interceptors. The resource peak uses 30-second intervals from the start of the replay.

For each source, `spans` gives the worst ten seconds or less for each metric. It records the first and last contributing game loops, amount and victims. The earliest span wins a tie. Empty metrics have no span. In the production review, follow a Peak link to the corresponding timeline. Check both links when the losses cross a timeline boundary. Expand the source table to find threats that never led the totals.

Use the ten-second comparison buttons to find games where the leader for a burst differs from the leader for the same metric over the whole game. Tied rankings count as different only if they have no leader in common. Choose an enemy type from **All enemy types** to rank its bursts even when it never led. Switch between kills, estimated resources and worker kills. The table shows the victims and when the burst happened relative to the first completed base loss. The rankings below it compare all enemy types in the selected games.

Check location, attacker tags and prior orders before turning a peak into a drill. One type may have been fighting at multiple bases. In match 5209141, Tanks led all three totals against Mothman-P2. Widow Mines still killed ten Probes from loops 17475 to 17545, before the first completed base fell. In 5218347, all 23 Drones killed by two Mines at loops 31539 and 31542 had received an attack order on the same Marine at loop 31477. Test worker attack orders separately from evacuation routes.

Check the victims before promoting a change. In a Zerg retreat drill, a Widow Mine killed 13 Zerglings on one route and seven Banelings on another. Estimated losses to the mine rose from 325 to 525. Check first changed orders, survival and whether the group completed its job. A last hit alone cannot show which decision caused the loss.

## Does the whole group clear the mine?

These are controlled variations on the Zerg side of T09. Run the same group against each compiled snapshot in a fresh directory. Use `--group bait` for the original contact, a stronger escort and an Overseer. Use `--group flank` to vary the escort and include a no-mine control. Use `--group route` to change the approach angle and rotate both armies at the opposite spawn. Omit the group to generate all 15 cases.

```bash
arena="$HOME/sc2-local-arena"
python3 -B tools/eval-loop/mine_retreat.py "$out" --group route
python3 -B tools/sc2-tactics-arena.py --capture-inputs --repo-dir "$snapshot" \
  --arena-dir "$arena" --maps-dir "$arena/maps" --map AcropolisAIE.SC2Map \
  --mode duel --opponent dummy --suite all --race all --step-size 4 \
  --duel-seed 1155284125 --workers 3 --scenarios "$out/cases.json" \
  --start-file "$out/starts.json" --save-replays-dir "$out/replays" \
  --stream-jsonl "$out/results.jsonl" --out "$out/result.json"
python3 -B tools/eval-loop/replay_losses.py --side 1 "$out/result.json"
```

Check the tail of the formation as it turns toward home. Compare Baneling and Zergling casualties, distance toward home and the first changed order on identical observations. An escort can kill a straggler. A Baneling can also detonate without giving the enemy a kill. The local report lists Baneling deaths where the tracker credits the same unit as the killer under `baneling_detonations`. These can include effective attacks. Check the casualties on the other side too. Even with a fixed seed the release loop can vary. A draw over 240 loops can show successful escape without showing that the army could win the fight.

## Which units waited for an order?

A single command can move only part of a squad. Follow the actors in an urgent retreat request using a captured duel and its original snapshot. This example stops one step before the final observation because the arena can stop accepting commands there.

```bash
arena="$HOME/sc2-local-arena"
run="$arena/eval-loop/runtime/checks/wings-0705/old"
capture=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["scenarios"][2]["duel_inputs"])' "$run/result.json")
PYTHONPATH="$arena/pylibs" PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python \
  python3 -B tools/eval-loop/drill_orders.py attention \
  "$arena/snapshots/sentry-0239/core-game-slot195" "$run/replays/$capture" \
  --race Zerg --since 208 --until 428 --recorded --response-source urgent-retreat \
  > "$run/retreat.json"
```

Check `recorded.different_ticks` and `recorded.missing_ticks` first. Read `responses.episodes` by tag and first request loop. Repeated requests keep their original start. Each wait ends on the next outgoing command of any kind, a recorded death or the trace cutoff. A command can be queued or supersede the request. Check the ability, target and proxy result before crediting an escape. A missing actor at the initial request is unscored. Later absence alone cannot confirm death.

Compare the first fixated view with the first observed drop below starting health plus shields. Both fields are absolute loops. A unit can receive a command by hotkey before the camera arrives. A long wait on an existing order can be harmless. The recorded health and deaths belong to the original run even when testing a different controller.

## Did the change affect the decision?

Start with a single saved tactical duel from local SC2 build 75689. Choose the side, its actual race, the observation step and the first playable loop from the arena result. Use a cutoff after the decision and before the replay ends. This example uses player one in a Zerg drill with a four-loop step, released at loop 124. Run from the repository root with an unused capture folder and two compiled bot snapshots.

```bash
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks/fleet-1821"
capture="$checks/review-fleet"
snapshots="$arena/snapshots/sentry-0239"
python3 tools/eval-loop/drill_orders.py stage \
  "$checks/baseA/replays/arena_self_Zerg_vs_Protoss_b3.SC2Replay" "$capture" \
  --race Zerg --start 124 --until 240
podman run --rm --network none -v "$capture:/study:rw" -v "$arena/maps:/maps:ro" \
  --entrypoint python3 docker.io/aiarena/arenaclient-combined:v0.8.0 \
  -B /study/observe_workers.py /study /maps /study --wire
python3 tools/eval-loop/drill_orders.py compare \
  "$snapshots/core-game-airRangeJ" "$snapshots/core-game-airLeadL" "$capture" \
  --race Zerg --until 240
```

Reuse the capture and repeat only the last command. Each bot sees the same player observations from setup onward. The driver hides enemy units before release, warms up the runtime and compares outgoing unit commands from release through the cutoff. Check command counts for a silent bot. The report shows the first differing loop and both sets of orders with full unit tags. Run the same build on both sides as a control when testing a new drill.

The arena and driver also hide death tags before release. Earlier drills counted workers and temporary tech removed during setup as losses, enough to trigger retreats in some Carrier fights. New duel results say `setup_deaths_filtered: true`. To investigate an older result that lacks that field, add `--include-setup-deaths both` to the comparison. To isolate the filter's effect, pass the same snapshot twice and use `--include-setup-deaths baseline`. Establish fresh controls before judging changes in win rate.

Use `compare --macro` for drills with `allow_macro` enabled so both bots run their build orders. Compare economy and combat-only exercises in separate batches. This reconstructs decisions with the standard race bot. It does not replay live scheduling, the exact second player's release delay or a cheese policy. Later frames still reflect the original game's orders.

Add `--recorded` to check the first changed decision. A proxy capture gives
the requests from that step, including rejected orders. For an older
replay, run with `PYTHONPATH="$arena/pylibs" PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python`
and capture at least one step beyond the decision. For a difference at
loop 356 with step 4, inspect the commands recorded on loops 357 through
360. An empty list means no unit command was recorded in that interval.
A null window means the capture cutoff left no next observation.

### Follow a changed order in SC2

A replay can still show a projectile after the candidate's earlier cast
would have exploded. Use `attention --feedback-dir` with a running drill
adapter to measure both the shot and any simultaneous worker defense.
Choose a single game. Set `--since` to the last common observation, at or
after release. Give each run a new directory under the arena checks folder.

```bash
python3 -B tools/eval-loop/drill_orders.py attention "$snapshot" "$capture" \
  --race Protoss --macro --since 17376 --until 17588 --step 4 \
  --feedback-dir "$checks/branch-a" --response-source macro-scout \
  > "$checks/branch-a-trace.json"
```

The driver plays the capture through 17376, then publishes `17376.json`
with the camera state, proposals and emitted commands. The adapter applies
the commands in SC2, advances four loops and atomically renames the next
serialized SC2 Response to `17380.pb` in the same directory. Continue with
one JSON reply per observation through the cutoff. The driver waits up to
120 seconds per step. Missing observations, a wrong player or a wrong clock
fail the run. The final trace labels the last recorded loop in `feedback_after`.

The adapter owns the scenario setup and tag and coordinate mapping. Check
both fronts against the simulator, including deaths and spell timers. State
which units and orders still come from the recording. Keep recorded outcomes
and site scores separate. Compare the first changed click and the next
exchange, then repeat from the opening if earlier decisions can change the cast.

### Compare recorded requests and point targets

With a proxy capture, `request_changes` also compares orders over the full interval from release. A kept order has the same loop, actors, ability, target and queue flag. Changing the actor set of a group order removes one request and adds another. Read response codes only on reproduced baseline requests. An added order has no measured response. Ambiguous duplicates have a null code. Unreproduced requests indicate that the baseline missed part of the live stream. Check both accepted and rejected orders before running live trials. For example, a Recall fix should suppress commands to passengers while preserving legal casts outside the spell.

For a known point ability, add `--area ABILITY RADIUS LOOPS` to `drill_orders.py compare` on a live proxy game recorded with `--capture-inputs`. Try `--area 3757 2.5 180` for Nexus Recall or `--area 1036 1.5 64` for Storm. Set `--until` beyond the last cast plus the observation interval. The wire log cannot distinguish a targetless order from a point at the origin. Use only abilities that target a point. Add `--recorded` to see the first changed command window too.

Read `area_orders` by loop and actor set. A timing change produces separate rows. Missing points stay null and duplicate requests are marked ambiguous. The comparison follows visible units whose hull touches any of the three circles at the order or the next observation. Compare position, health, shields and recorded orders at those two samples and across the requested interval. The earlier sample falls at or before the interval start, the final one at or after its end. Missing observations stay null. Only the recorded game has measured outcomes. Overlap cannot prove a hit, evacuation or death.

If a sibling replay is present, the tool checks its SHA-256 and side against the capture directory before joining tracker events. Check `area_replay_sha256` and `tracker`. Disappearing tags can be merges. Check killer credit, positions and completion events. The Archon events include other merges by that player across the map.

Check the unit tags, targets and positions for the build that played the
replay. If neither reconstruction matches, investigate the discrepancy
before crediting the change. Check later movement, spell coverage and
damage in the replay. Use short live drills to measure outcomes with a
nearby start and another opponent response.

When a drill combines historical observations with a live SC2 fight,
keep a roster of the tags controlled by SC2. Compare each observation
sent to the bot with a separate log of the simulated units and buildings.
Check both directions. A surviving base must stay visible after its
recorded death, and a destroyed base must disappear even if it survived
in the replay. Use live health, shields, energy, assigned workers and
death events. List anything still taken from the recording. Recheck both
controllers after fixing a mismatch.

In Torches game 5224409, fifteen Probes kept mining at a Nexus the
controller could no longer see. The replay had removed it. See
`checks/torches-0946/closing/report.md` in the evaluator runtime
for the corrected drill and the per-frame check. Track arrivals, mineral
deliveries and deaths at the next base as well as the initial escape.
A pursuing army can reach the next mineral line much sooner when the
workers leave together.

In four Hydralisk openings, changing Shroud placement changed commands on the first playable loop in all four. Three attempts to change anti-air targeting left both losing openings unchanged through loop 240. The best of those attempts won three of eight live drills against four for the baseline. We kept the existing targeting policy.

## Pick the next matchup to investigate

Open Training priorities by bot and opponent race in the local ladder panel.
The production replay refresh saves matchup-priorities.json alongside
coverage.json. It matches external results since each upload to the
opponent's competition 38 history. It reconstructs pregame ratings in
result order and checks opponent identity, result and equal opposite
rating changes. Failed refreshes do not feed the next plan.

Synthetic Elo uses a single added draw against the average opponent.
Rank by the sum of scores expected at 1700 minus actual game points,
with half a point per draw. This counts how often we play a matchup
and how strongly those opponents played on the ladder. The gap measures
the past sample. It cannot predict how many points a fix will recover.

An asterisk means removing a single opponent can change the choice.
For each profile with all three matchups and a stable positive priority,
count its gap toward that matchup. Split Random by rolled race here.
The planner adds at most one unresolved drill with at least three games.
It alternates the largest eligible gap with the other eligible matchups.
This is shared tactical practice. The drill does not test an opening or
prove a profile improved. If every existing drill passes, inspect losses
and narrow wins for a missing decision before expanding the catalog.

### Compare tactical decisions within a fight

Run from the repo root. Reuse the interaction index from [the catalog comparison](#compare-the-drill-catalog-with-local-fights-in-pro-replays) as `out`. Use a separate gallery directory to select one recorded run per drill without changing published clips. To review a specific published gallery use its original local index, which retains paths to the recordings.

```bash
arena=$HOME/sc2-local-arena
export PYTHONPATH="$PWD/tools/eval-loop:$arena/pylibs"
study=$(mktemp -d "$arena/eval-loop/runtime/checks/choices.XXXXXX")
python3 -B tools/eval-loop/drill_gallery.py index --root "$study/gallery"
python3 -B tools/eval-loop/drill_choices.py "$study" --gallery "$study/gallery" \
  --play "$arena/eval-loop/runtime/play" --index "$out" --jobs 4
python3 -B tools/eval-loop/upgrade_pairs.py "$study/probes"
```

An optional `--events` directory can supply decoded tracker and game event arrays in gzip files named by replay SHA-256. Missing files fall back to the source replay for supported builds. The local recording digest must match the gallery. Look in `review.json` under `sources` for excluded games and command coverage. Unsupported builds stay unknown.

To find missing drills, start with `pro_coverage.csv`. Each row counts pro perspectives from one patch, including repeated contacts in the same game. The first failed check explains the gap. `paired` means at least one usable drill. `also_present` counts the closest paired drills that include the named signal, unit or research state. Other units can be present on the pro side. A match does not guarantee the same unit issued an order. Read `pro_windows.csv` to check that actor, the other units, the direction of play and both outcomes. Only windows with a recorded command for a local actor contribute to action counts.

To practice a specific contact, select a unique replay prefix, loop and player from that CSV. This example uses two 2025 fights with different Zealot research. Set `out` to the interaction index as above. The generator writes a scenario file and a source manifest.

```bash
python3 -B tools/eval-loop/contact_drills.py "$study/pro_windows.csv" "$out" \
  "$study/contact" pro57a5c5a/11760/1 pro2ca16e0/13680/1
```

Use `contact/cases.json` in a frozen arena duel with `--capture-inputs`, `--save-replays-dir` and a fresh output directory per opponent. After each run, set `run` to its directory and use the corresponding report and replay paths.

```bash
python3 -B tools/eval-loop/contact_results.py "$study/contact/sources.json" \
  "$run/result.json" "$run/replays" "$run/review"
```

Compare the four-second orders and credited deaths in `contact_results.csv`. Resolve any flags in `check` first. Read `units.csv` for health and shields at the first observation at least 90 loops later. Blank values mean unseen or truncated. The maximum observed drop measures the largest decline in combined health and shields from the initial sample over the whole drill. It misses unseen damage, regeneration between samples and lethal blows. A stalemate can follow an earlier exchange. `abilities.csv` here covers the starting combatants only.

These probes use single field contacts from the supported ground roster. They request the recorded offsets, selected unit research and ground upgrades. The arena can shift units during setup. Terrain, support beyond the sample, prior damage, cooldowns and opponent behavior can change the decision. Keep the generated IDs to exclude their source game from independent comparisons. Treat the pro action as a hypothesis. Repeat the same setup with different decisions and opponent responses before assigning a training reward.

Start with `review.md` and use `windows.csv` to find the clip, front and loop. Each CSV line covers one window and pro patch, or a window without peers. Count a local decision once across patches. The gallery mixes historical versions. Compare current builds on fresh paired runs.

Use `exchanges.csv` to find an aligned game, player, loop and map position. It keeps the orders, angular spread, spell products and deaths for each side of a comparison. The table in `review.md` gives each local window equal weight within each pro patch. A single pro fight may match several drills. Do not treat those as independent examples. Later windows with unlocated survivors stay in `windows.csv` for review.

### Check who was missing from the fight

Start with `pro-participants.csv` for one row per indexed contact, including contacts with no matching local drill. Own refers to player one here. In `exchanges.csv`, own refers to the matched pro. Join the two files on game, position and pro time. Use `loop` in `pro-participants.csv` and `tick` in `exchanges.csv`. The `loop` in `exchanges.csv` is the bot clock. The index only covers contacts with at least one sampled unit on each side. A unit can appear in multiple windows.

* Before the sample, `ordered_unlocated` counts distinct live units selected to attack a sampled enemy or attack a point within 11 tiles in the preceding 90 loops. The tracker has no position for those units at the sample. `ordered_elsewhere` counts units sampled outside that circle. A group command alone cannot place them in the drill.
* From the sample through the next 90 loops, `involved_unlocated` and `involved_elsewhere` count distinct missing participants credited with a kill or killed in that circle. Count only units already alive at the sample. The death location is the victim's. A ranged attacker can be outside the circle.
* `additional_deaths` and `additional_killers` describe overlapping subsets. `ordered_involved` counts the intersection of selected and subsequently involved tags. Each column reports unit types at the sample. A blank means unavailable evidence and zero means no matching tags were found.

Compare the two windows before adapting a drill. On Solaris at IEM Katowice 2024, Clem vs Oliveira, loop 12480, the tracker omitted all of Oliveira's SCVs from the local sample. Five SCVs from a recent attack selection were still alive. Nine unsampled SCVs died nearby over the next 90 loops, including those five. Try a separate worker defense exercise and measure worker losses, army survival and position independently. Only measured positions belong in an exact reconstruction. Keep the later deaths out of matching, controller input and placement.

### Check ability use

Check `abilities.csv` once per front. It separates script expectations, sampled offers, orders and response counts by exact ID. Blank sample fields preserve missing data. For example, compare the first Scanner Sweep order in H06 with the moment the forward force stops providing sight. Verify the effect in the player recording and check which targets became visible, whether the tanks fired and what survived. Repeat with a closer tank line, a split enemy formation, the opposite spawn and an unscripted opponent. A scan before a spotter crosses the ridge may pass the script and expire when it matters.

* The opening uses 90 loops from the first usable snapshot. If SC2 delayed the sample after setup, that window begins at the recorded tick. Later windows follow original unit tags at recorded tracker samples. For older solo raids without snapshots, recover membership only when the live tracker roster matches every starting count. Never use birth coordinates for later movement. Check unlocated survivors before interpreting a sparse formation. A resolved front stops contributing. Partial windows and missing selections cannot trigger review. This misses some short contacts, reinforcements and movement between samples.
* A peer needs the same matchup and objective class, all local unit types and a count overlap of at least two thirds on each side. Check requested upgrades, then match the applied presence or absence of Charge, Blink, Stim and Storm for the relevant units. Exclude the original source game when identified. Keep one vote per game within each patch. Check unresolved fronts against single or multiple pro contacts and require nearest enemy distance within four tiles for the tighter comparison. A simultaneous contact need not be an active firefight.
* Look at `peers[].comparison` for credited deaths with and without each observed order or tracker product. Zero credited deaths can accompany severe damage. Peer selection can start from a death. There is no random assignment. A difference at 80 percent agreement across five or more games is a prompt for review. No automatic reward follows.
* In `exchanges.csv`, check the `our_attack_` and `pro_attack_` columns alongside the killer counts. Each command involving this group counts once. A unit target missing from the opposing roster goes into `outside_target` and is excluded from local attacks. For remaining attacks, `local` means the entire selection was in this group and `shared` means the selection included other tags. A shared attack can be an order to the whole army. Point destinations can be anywhere. Blanks mean an older index lacks this evidence. Rebuild both indexes before comparing. These counts do not establish intent or a hit.
* The order evidence distinguishes attacks, moves toward or away from the starting enemy center, and approaches after an enemy move away. Two actors ordered at the same target give a focus signal. A ranged attack, move and attack sequence can indicate kiting. Read weapon resets and damage before judging timing. A worker mineral click followed by a redirect can indicate mineral walking. The hold command link on pro builds is tentative. Angular spread around the enemy is only a formation clue. Neither the optimal concave nor intent follows from it.
* Seven named spell products can identify a creator in the tracker. Other casts and pro availability can be unknown. New duel reports sample SC2 abilities every 16 loops by actor, with position, energy and cooldown. The command log preserves tags, target, queue state and response. For observed unit targets, `p1_target_views` joins by zero-based command index. Compare unit display, center tile visibility, camera coverage and response independently. An enemy on screen can still produce a visibility rejection. A fogged center tile alone cannot prove the order was illegal. Missing observations stay unknown. An offer still needs a legal target and a tactical reason. One accepted group order may have several actors. Specific and generic IDs can differ, as with Stalker Blink and generic Blink. Check individual IDs before treating a combined receipt as success.

For a suspected mistake use `probes/manifest.json` to select one pair. Run `off.json` and `on.json` as separate arena catalogs with the same scenario ID, seed, map, start file, bot and opponent. These probes only remove existing research and omit the original scripted receipt requirement. They stay outside the regular catalog. Compare the two raw arena reports with the following command.

```bash
python3 -B tools/eval-loop/upgrade_pairs.py "$study/probes" --results "$off_report" "$on_report"
```

Check `pairs.json` for setup differences, the first recorded unit states, start loop and ability responses. Matching seeds can still produce different starting states. Repeat identical arms to measure drift. To test a tactical choice, keep technology fixed and vary the decision on the same observation. Check target, survival, objective progress and the next exchange before using the example for learning. Recheck successful changes against other enemy responses and simultaneous fights.

## Did the sampled army stay together?

Use `fight_report.py --play` with the replay archive. The CSV includes
`pro_our_before`, `pro_our_after`, `pro_enemy_before` and `pro_enemy_after`
for combat contacts. Compare the same 11-tile area 240 loops either side of
the sample. Missing samples and worker protection drills leave blank cells.

* `same_local` and `same_elsewhere` count matching tracker indices by unit
  type inside and outside the area. The owner and type must match, with
  no recorded birth or type change for the index between samples.
* `unmatched` counts units in the central sample without that evidence.
  Sparse observations, deaths and morphs can all cause this.
* `other_local` counts observations in the adjacent sample without a
  central match in the area. These can include workers and support.
  They do not establish arrivals or orders.

For example, at loop 10800 in Rogue against herO on Incorporeal LE the
sample contained five Roaches. At 11040 only one matched locally, alongside
seven other Roaches, eight Hydralisks and one Zergling. Use the five-Roach
drill to compare controllers. Score the pro decision separately because
the static exercise omits the changing army around it.

Run the following from the repository root to review coverage across
the indexed archive before selecting exercises. The default starts in
2025. The output below includes 2024 with separate year and patch totals.

```sh
python3 tools/eval-loop/contact_audit.py ~/sc2-local-arena/contact-history.jsonl --since 2024
```

Each line covers one mined contact with both players in replay order.
The counts for each phase report contacts where either side showed the
specified evidence. Categories can overlap. The miner requires a nearby
casualty and small supported ground armies. Its coverage excludes many
scouting, air and spell interactions.

## Did the controller change this fight?

Before crediting a win or blaming a regression, run both frozen controllers
on both sets of saved player observations. This also checks whether a drill
actually exercised a proposed change. Use paired concurrent arena runs
captured with `--capture-inputs`. Keep each result beside its replays.
Supply the exact controller snapshots used in those runs, in the same order
as the results.

```sh
python3 -B tools/eval-loop/fight_attribution.py \
  "$baseline" "$candidate" "$before/result.json" "$after/result.json" \
  --step 4 > "$study/attribution.json"
```

The script checks the exercise IDs, source contacts, starts and formations.
It runs each build from setup on both histories. For each history the build
that played it must reproduce the unit commands sent to SC2 from release
until the last observation. The final observation has no following step.
Command order, grouping, targets and queue flags matter. The proxy can
suppress setup requests, so the script compares setup between controllers
separately.

* `reproduction_failed` identifies ticks where the playing build disagreed
  with the recording. Check the snapshot and capture first.
* `setup_changed` means the controllers already differed before release.
* `same_commands` means there is no evidence of a changed unit order on
  either history. Keep the outcomes in the evaluation. Do not count a
  different result as evidence that the proposed tactic worked.
* `different_commands` gives a starting point for inspection. Check
  `first_by_site` in site order for the first absolute game loop affecting
  each site's starting units before that site resolved. A null value can
  still hide an indirect effect such as another group arriving.

Only the first difference on a history uses observations collected before
that difference could affect the game. Later differences are diagnostic.
A changed request establishes neither acceptance by SC2 nor an improvement.
Compare the actual fights, repeat both starts and check other formations.

## Can an Oracle raid reach workers while the natural is under attack?

Start with PvZ games against a Hatchery first opening in the offensive histogram. Choose worker kills by Oracle. Compare the same minute and restrict the denominator to games where the attacker was fielded. Also compare the first minute after production so a late first Oracle doesn't look like a failed raid. Check pressure at home and available anti-air in player vision before choosing an intervention.

Use a frozen, arena-ready build with its bundled Racket runtime and the local arena's Podman image and Persephone map. From the repository root, set `BUILD` to the snapshot directory and `OUT` to a directory outside the repository. Run the same set for each build.

```bash
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/quiet.json" --lings 0
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/immediate.json"
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/later.json" --delay 224
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/defended.json" --spore --queens 2
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/scouted.json" --spore --scout
```

This is a synthetic two-player SC2 drill starting at 4:00 with a fresh controller and 20 miners per side. Two Oracles start near home. Two Zealots and an Adept can defend against six Zerglings. The delayed wave also starts farther away. The scout variant adds an Observer at the enemy natural. The bot receives its own observations. Both clients supply scoring data. The harness executes every unit command from the ladder controller. This includes construction, production and mining so the command budget reflects the orders actually sent. Review `all_orders` for the whole bot and `orders` for the Oracles. The score counts observed Probe tags reported dead by SC2. A worker mining inside a gas building can temporarily disappear from the unit list. Compare runs carrying `macro: true` in the settings. Earlier files dropped construction and production after charging their cost, which could exhaust the command budget. Queens and the Spore defend the main under normal game AI. Use `--oracles 1` for the first aircraft alone.

Check starting sides in the JSON before comparing trials. A shared seed can still produce mirrored starts. Each row covers four game loops. Arrival means an Oracle center came within four tiles of a mineral patch. Time near Drones uses the same distance to a Drone center, sampled at the start of each interval. Both are proximity measures. A beam order can target the home fight and can fail. Check rejected orders, energy, actual worker deaths and aircraft survival together. Keep the original two-Queen drill as a separate test of close combat.

### What happens when the Queens respond?

Use the same frozen build for each of these conditions. The single-base setup removes the second Zerg mineral line and its eight Drones. The 12 starting Drones mine at the main. The Protoss economy is unchanged. An optional Observer starts at the Zerg main in this setup. First verify the Oracles can leave the empty natural and reach an unguarded main. Compare Queens already on the line with Queens responding to a casualty.

```bash
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/empty.json" --single-base --lings 0
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/front.json" --single-base --lings 0 --queens 2
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/line.json" --single-base --lings 0 --queens 2 --queen-position line
python3 -B tools/eval-loop/oracle_raid.py "$BUILD" "$OUT/response.json" --single-base --lings 0 --queens 2 --queen-position reserve
python3 -B tools/eval-loop/raid_response.py "$HOME/sc2-local-arena/eval-loop/runtime/play" > "$OUT/responses.jsonl"
```

Use runs with both `initialize_model` and `macro` enabled. A fresh midgame controller needs the first player view to start the opponent model. In older drills it could stay inactive until the first death. Starting the model at 4:00 still omits the previous four minutes of scouting and build history.

The reserve starts 13 tiles toward the attacking side. After the first Drone death, the Queens focus the visible Oracle closest to the Hatchery or attack-move to the base if neither is visible. Inspect `queen_order` for the actual target. The lowest Oracle health records the minimum observed hull health across the entire raid, excluding shields. Check deaths separately because destroyed units disappear. The five-second counts exclude the triggering death. They are null without a response or without five seconds of follow-up. A response requires a successful hit, so report the share of raids that triggered one. Positions for all Queens are for scoring only. Match attack targets against `contacts` from Protoss vision. Each contact records tag, type ID, x, y and health. Match the parallel `oracle_tags` and `oracles` lists within each frame.

The replay script uses eligible PvZ games against Hatchery first since 2025, with an Oracle before 5:00. It looks for the first order before 6:00 with at least two Queens selected alone targeting an Oracle within 17 tiles of a Zerg Hatchery site already started. Selection does not prove weapon range. Offsets in `hits` are game loops relative to that order. Count only Oracle kills of Drones and deaths of Oracles within 14 tiles of the target point, up to 112 loops on either side. Keep zero offsets separate. A null contact means no matching order was found. A null hit list means follow-up was too short. An empty list means no qualifying local death. Count decoder errors separately. Pro orders can precede any casualty. Compare the preceding damage and positions before using a pro example to judge a drill.

## Compare all nine matchups

The production review groups perspectives by the races that played. A Random bot that rolled Zerg against Protoss belongs in ZvP. Open the histogram on the production review page, choose a matchup, then switch between damage dealt and damage received. Select spell commands to inspect target types, points and the order on the replay clock. Keep both pro perspectives in the input. Offensive kills use the opponent's casualty stream in the same replay.

For a smaller offline report, run these commands in tools/eval-loop after the production review refresh. The first pass reads the archive. The second reuses its tracker facts for a more recent comparison. Change the output directory to preserve a previous result.

```bash
root="$HOME/sc2-local-arena/replay-review-867078a6"
out="$HOME/sc2-local-arena/eval-loop/runtime/matchups"
mkdir -p "$out"
python3 -B matchup_gaps.py --refresh --raw "$out/tracker.jsonl" --output "$out/2024" --year 2024
python3 -B matchup_gaps.py --raw "$out/tracker.jsonl" --output "$out/2025" --year 2025
python3 -B spell_gaps.py "$root/situations/index.json" "$out/abilities2024.json" --year 2024
python3 -B spell_gaps.py "$root/situations/index.json" "$out/abilities2025.json" --year 2025
python3 -B matchup_report.py "$out/2024/matchup-gaps.json" "$out/abilities2024.json" "$out/matchups.html" --recent "$out/2025/matchup-gaps.json" "$out/abilities2025.json"
python3 -B matchup_opportunities.py "$out" "$out"
```

- The histogram weights events by game time. The offline report compares outcomes per active unit or building minute within shared enemy openings and five-minute phases. Fielding counts use fixed checkpoints and games still running. No comparison implies that a particular build must include that unit.
- First use counts a game once per ability during the first 90 seconds from the first recorded caster type. The game must last through the window. This does not prove the caster survived, had energy or faced an appropriate target. The first worker kill uses the same eligible games and window. It credits any attacker of that type and does not establish that a particular spell caused a kill. Check the engagement and alternatives before changing the controller.
- A spell target can be a unit, point or self. Selection gaps can sometimes be resolved using a unique caster type from the build-specific ability link. The dashboard labels these cases. A matching tracker event supports a cast or mode change. A Stasis Ward appearing on a tile does not prove anyone triggered it. A missing cast can reflect an unknown link or a same-loop mode transition. Some 2024 Shield Battery commands are unmapped. Check spell_coverage in index.json before treating zeros as evidence.
- Cache entries retain full commands and standalone tracker events. Only orders enter the command histogram. When a replay's command stream cannot be decoded, its kills and losses remain eligible. Check the patch and map context before combining years. A replay header alone cannot identify all balance overrides.

Open opportunities.html for the drill proposals. The catalog pairs a replay comparison with a hypothesis, a control and a decision owner. The status compares the sign of the gap between two overlapping cohorts. It does not measure improvement. Select a decision to find equivalent tests in other matchups. Keep older-only and reversed gaps out of tuning until a build and patch check explains them.

Trace the first difference on identical observations. If the contact is absent, fix the perception index in Layer 1. If production or placement made the response impossible, inspect Layer 2 and preserve its resource reservations. If the units exist but the wrong squad arrives, inspect Layer 3. If the right squad arrives and switches targets, isolate Layer 4 with the same orders and enemy positions. Only use a learned preference when legal alternatives have matched outcome evidence. Do not turn matchup rates into controller thresholds.

### Start worker drills at a working base

Use the defending side's real starting town hall and resource layout. For defense set `scoring_mode` to `mineral-defense`. For offense use `worker-runby` and set the minimum worker kills for a pass. Use `mineral-line-harass` terrain. The arena places the defending workers near patches, sends Gather from their owner's connection and lets them mine before combat. The map supplies the geysers. These drills assign workers to minerals. Keep field workers for tasks such as a Probe rush, repair, scouting, or a controlled target comparison.

Measure offsets from the town hall. Positive x points away from the mineral line. The y coordinate runs across the approach. Try an outside approach and a side entrance. In `mining_line`, check the expected worker count, `standard` (one hall, eight live mineral patches and two geysers), and `all_mining` at release. Missing evidence leaves the start unverified. For an attack, the defender's observation shows whether the workers were gathering even when the attacker could not see them. A worker carrying minerals with a return order can have no target tag.

The dashboard compares the starting workers on minerals alongside worker losses and income in paired mineral defenses. It flags a nonstandard layout or a mismatch between workers seen at home and workers in the drill. "Start unverified" means the release observation is missing, incomplete or from a different loop. Keep these runs separate from verified starts when comparing outcomes.

For single-line mineral defenses at the main, `defended_hall` tracks the starting town hall's health plus shields. A destroyed hall fails the drill. The economic score also cannot earn a pass when the hall took damage in the last two seconds, a ground attacker remains, and no surviving non-worker defender can hit any of the attackers. The dashboard flags that case as under fire. This is a conservative check at the time limit. It cannot predict the next volley or credit reinforcements after the window. Compare both builds with the same scorer and keep the raw mineral and worker totals.

Wall breach drills with home workers start them gathering by default. Set `breach_mining` to false for an idle-worker control. Rerun both builds when comparing with an older idle start.

Parallel production drills warm up the home workers separately from the combat groups. Set `worker_spawn` in the first fight's source to vary the worker count. The production exercises start 16 SCVs on minerals while four fights run elsewhere. The arena rotates the building offsets in quarter turns so positive y points away from the resource line. Inspect construction orders, `mining_end` and minerals collected. A full assignment at the start cannot show whether production pulled everyone off mining.

The production fixture stresses spending. Requesting both minerals and gas outside the main-base setup uses the SC2 all-resources command. A request for 500 minerals can yield 5,050 at release. For an economy control, remove both grants and use the same arena arguments with the generated scenario file. Check the actual bank in the owner's release observation and compare only like starts.

```bash
python3 - tools/eval-loop/production_fights.json "$OUT/earned.json" <<'PYTHON'
import json, pathlib, sys
source, output = map(pathlib.Path, sys.argv[1:])
suite = json.loads(source.read_text())
for scenario in suite["scenarios"]:
    scenario.update(p1_minerals=0, p1_vespene=0)
output.write_text(json.dumps(suite))
PYTHON
```

In simultaneous drills with macro enabled, the aggregate army trade follows the starting fighters by tag through the last observation. A new Factory or Marine cannot offset a dead fighter. Rerun both builds with this scorer. Old totals can show zero losses even after several deaths.

Check each site's first local order alongside `ours_shooters`, `enemy_hp_drop` and the result. A group can fire automatically without a new local command. A group can also concede its position while most members survive. Site order counters stop at resolution. Use the saved command log and starting tags for later actions. Keep the home spawn fixed within a pair since a change of starting corner changes the route to each fight.

The Baneling suite includes a control with workers mining throughout, a group retreat and a two-way split for each defending race. The `p2_worker_exit` script sends groups toward base-relative targets at the first step on or after `after`. At `resume` the surviving workers are available for mining again. Both times are loops since release. Check the actual dispatch, each group's command result and observed motion, and `mining_again` at the last observation. The `confirmed` field requires a successful command and at least one worker moving half a tile closer in each group. Read the full tag lists when comparing partial evacuations. Compare minerals collected across matching durations. Time away from mining can come from the scripted retreat itself.

### Did the targeted spell take effect?

Run this against a duel result saved with `--capture-inputs`. The default pair is Cyclone Lock On (ability 2350, buff 116). Supply both IDs from the captured game build to check another unit-targeted spell with a visible buff.

```bash
python3 -B tools/eval-loop/spell_evidence.py "$OUT/result.json"
```

Read the SC2 response for each command separately from the target's status. A result of 1 indicates acceptance, 2 indicates an unsupported command, and 6 means cooldown. A missing result stays unknown. The next sample can fall after the spell ends. Check the two game loops. A missing observation of the target leaves its buff status unknown, even after an accepted command.

`newly_marked_after_success` counts accepted commands whose target changed from visibly unmarked to visibly marked by the next sample. Another caster or autocast can produce the same mark. The report also lists other visible marked enemies at the command loop. Look up the relevant unit tags before attributing a kill or a retreat to a specific caster.

### Test Banelings against a screen

Run once per frozen build with a fresh output directory and distinct snapshot metadata. This set is separate from the default evaluation roster. Compare the first target, splash victims, surviving units and value lost by both sides. Keep the no-screen, dense screen and armed screen controls. Check the local positions in the captured observations before pairing results. A fixed seed alone does not guarantee identical starts.

```bash
arena="$HOME/sc2-local-arena"
suite=tools/eval-loop/baneling_screen.json
mkdir -p "$OUT"
python3 -B tools/sc2-tactics-arena.py --scenarios "$suite" --validate
python3 -c 'import json,sys; print(json.dumps({r["id"]:[33.5,138.5] for r in json.load(open(sys.argv[1]))["scenarios"]}))' "$suite" > "$OUT/starts.json"
python3 -B tools/sc2-tactics-arena.py --repo-dir "$BUILD" --arena-dir "$arena" \
  --maps-dir "$arena/maps" --map AcropolisAIE.SC2Map --mode duel --opponent dummy \
  --suite all --race all --step-size 4 --duel-seed 1155284125 --workers 2 \
  --start-file "$OUT/starts.json" --scenarios "$suite" --capture-inputs \
  --out "$OUT/result.json" --stream-jsonl "$OUT/results.jsonl" --save-replays-dir "$OUT/replays"
```

Score the saved run and a matching replay with the same tracker reader. Use the Zerg player's side in each input.

```bash
python3 -B tools/eval-loop/replay_losses.py --side 1 "$OUT/result.json"
python3 -B tools/eval-loop/replay_losses.py --side 2 "$PRO_REPLAY"
python3 -B tools/eval-loop/blast_windows.py "$OUT/result.json"
```

Each entry in `baneling_outcomes` gives the death loop, elapsed loops since release, tracker position, cause and last hits credited to that exact unit on that loop. A self kill can accompany a successful hit. Zero credited kills can still mean damage. Check the next few loops for follow-up kills and count any Banelings that survived separately.

The blast report compares visible enemy health and shields on both sides of each four-loop interval. Read `worker_drop` alongside credited kills. Other attacks and regeneration can contribute. The calculation omits units that disappear and counts a shared interval once, even for multiple explosions.

Compare `line-zealot` with `line-flank`, then add the Stalkers in `line-guarded`. Use `splash-zealot` for the open-field control. When the whole squad retreats, check whether the engagement forecast assumed the Banelings would explode on the first defender. Compare the escort fighting alone against the joint forecast. When the squad already splits, inspect each group's first order and which defenders could fire on the route. The Terran and Zerg controls test the same decision with different weapons. A pro replay can establish the sequence of victims even when it cannot establish which orders caused it.

### Check loaded transport departures

Start with a frozen build and a new output folder per trial. From the repository root, set BUILD and OUT and run the following. Repeat with shift in place of build in the first command to test a second approach angle. The first argument to the review command remains review. The observations require the SC2 Python protocol package.

```bash
python3 -B tools/eval-loop/transport_flights.py build "$OUT"
arena="$HOME/sc2-local-arena"
python3 -B tools/sc2-tactics-arena.py --scenarios "$OUT/cases.json" --validate
python3 -B tools/sc2-tactics-arena.py --repo-dir "$BUILD" --arena-dir "$arena" \
  --maps-dir "$arena/maps" --map AcropolisAIE.SC2Map --mode duel --opponent dummy \
  --suite all --race all --step-size 4 --duel-seed 1155284125 --workers 2 \
  --start-file "$OUT/starts.json" --scenarios "$OUT/cases.json" --capture-inputs \
  --out "$OUT/result.json" --stream-jsonl "$OUT/results.jsonl" --save-replays-dir "$OUT/replays"
PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python python3 -B tools/eval-loop/transport_flights.py review "$OUT" > "$OUT/flight-metrics.jsonl"
```

The six layouts vary cargo, distance and anti-air coverage. Release starts with passengers already aboard. Times are the first observed game loop relative to release. Boost requires the speed buff. A passenger exit requires the original passenger tag on the map. Empty cargo and ship disappearance are recorded separately. Exit distance is measured to the enemy town hall, which can be several tiles from the workers. Examine both worker kills and the whole trade. Clearing an armed defender can matter more than landing close to workers. Check ship health, cargo and start coordinates across trials. A seed fixes the intended geometry but loading can move the transport.

Check the ship's actual squad and objective before changing a route. A loaded rescue near a battle needs a safe release. An isolated delivery can have a distant goal before the local worker line is visible. The fleet planner can propose orders for more transports than can act. Test a rejected proposal, an issued command and an observed effect separately. During setup the duel proxy can discard commands after the bot has emitted them.

### Check the handoff after landing

Run the transport commands above with `landing` in place of `build`. Hold the Marine cargo and entry angle fixed while varying the defenders. Keep the original approach from the six departure drills as another comparison. Check the first fighter, the arrival that changes the local balance and the last passenger. First worker and defender orders refer to the first observed targeted attack by an original passenger. The defenders in these layouts are Stalkers and Queens. An attack order alone cannot establish a hit. Record ships that turned back with the passengers separately from failed attacks on the ground.

### Reconstruct a defense at the replay coordinates

A map can have two plausible natural expansions. Use `replay_origin` in a single combat drill with a fixed map and open or natural terrain to place both armies relative to a recorded location. Offsets follow the map axes. Check actual spawn locations in the captures because SC2 can separate overlapping units. The arena flags structures displaced more than one tile and units displaced more than twelve tiles from the nearest requested spawn of their type.

For PvT replay 5221244, set BUILD to a frozen bot and OUT to a fresh directory. From the repository root run

```bash
arena="$HOME/sc2-local-arena"
python3 -B tools/eval-loop/natural_defense.py "$OUT" --replay "$arena/replay-review-867078a6/5221244.SC2Replay"
python3 -B tools/sc2-tactics-arena.py --scenarios "$OUT/cases.json" --validate
python3 -B tools/sc2-tactics-arena.py --repo-dir "$BUILD" --arena-dir "$arena" \
  --maps-dir "$arena/maps" --map MagannathaAIE_v2.SC2Map --mode duel --opponent dummy \
  --suite all --race all --step-size 4 --duel-seed 1155284125 --workers 2 \
  --start-file "$OUT/starts.json" --scenarios "$OUT/cases.json" --capture-inputs \
  --out "$OUT/result.json" --stream-jsonl "$OUT/results.jsonl" --save-replays-dir "$OUT/replays"
python3 -B tools/eval-loop/natural_defense.py "$OUT" --score-report "$OUT/result.json"
```

The drill starts with 17 attackers and six defenders observed at loop 15120. Four additional defender positions are estimates. Two Tanks start sieged in positions observed at 15360. The controls move only the defenders or remove only the Tanks. The dummy uses its own orders. Starting health and weapon cooldowns use arena defaults. Sentries and High Templars start with 75 energy. Check `evidence.json` for the reconstruction. Compare accepted spell orders, actual damage and objective survival separately. The optional summary score assigns 50 points for keeping the Nexus, 20 for keeping the Warp Gate, 20 for the fraction of defender value retained and 10 for the fraction of attacking value removed. These weights express a preference for saving the base. They have no Elo calibration.

## Find and replay economic slowdowns

Use the packed HTML from the local matchup lab. Regenerate that snapshot when its
replay inventory changes. Keep results outside the repository. The input is
read as data. The study does not execute any scripts from the report.

```bash
A="$HOME/sc2-local-arena"
LAB="$A/matchup-lab"
OUT="$A/eval-loop/runtime/checks/growth-$(date +%s)"
export PYTHONPATH="$A/pylibs:tools:tools/eval-loop"
python3 -B tools/eval-loop/growth_study.py "$LAB/report.html" "$OUT" --train
python3 -B tools/eval-loop/growth_practice.py "$OUT/windows.json" "$OUT/base" --arena "$A" --binary "$BASELINE"
python3 -B tools/eval-loop/growth_practice.py "$OUT/windows.json" "$OUT/test" --arena "$A" --binary "$CANDIDATE" --baseline "$OUT/base"
python3 -B tools/eval-loop/growth_report.py "$LAB/report.html" "$OUT" --pair "Worker production" "$OUT/test"
```

The standard Zerg profile waits for ranged support even though its separate
support technology option is off. Earlier growth practice captures omitted
that wait. Start a new Zerg baseline before comparing gameplay changes.
Rescoring an existing run without a binary still reports its recorded options.
Use growth_drill.py with --no-wait-for-support to reproduce the earlier Zerg setting.

Set BASELINE and CANDIDATE to frozen matchplay executables before running the
drills. Both arms use the same map, race pair, source game ID as seed, built-in
difficulty and eight-minute cutoff. The opponent selects its own build. These
are transfer tests, not recreations of the source games. Use separate directories
and add `--rank 2` to both calls for the next distinct training replay per
matchup. Missing matchups have no further qualifying example. To resume an
interrupted arm use `--resume` with the original executable. To rescore existing
captures omit `--binary`. The companion growth.html belongs beside report.html.

In each arm, inspect `opening_orders` alongside `worker_orders`. The former
reports the first accepted expansion order, the mineral bank in that frame
and the first accepted Marine, Zealot or Zergling order. The latter uses the
actual start of construction. A builder can die between these observations.
Check the order target before associating an attempt with a specific site.

Compare the first army point order with the first one targeting the opposing
start tile. Local defense can precede a departure by minutes. The group size
counts tags on that one order. Check the replay for arrival, subsequent
reinforcements, diversions and losses. An attack on another tile will not
count here. For Zerg, count Zergling production commands separately from
live Zerglings. One command normally produces a pair.

Each window begins at minute 3 through 6 with at least two completed bases.
Compare changes over the following minute. Match by matchup, opponent opening,
clock, number of finished bases and whether any workers have been killed.
Use the latest year with four distinct pro games, ranking up to twelve by
initial active workers, supply and army value. Distances give one worker the
weight of two supply or 100 army value. Record the pro IDs, sides and patches.
These nearest examples can still be far apart and builds differ between
tournaments and Arena. Do not copy pro timings into the planner.

A slow window falls below the pro lower quartile for active worker change
plus workers killed by the opponent. This proxy includes workers consumed by
buildings and changes in active jobs. Check actual worker orders, mineral jobs,
gas jobs, completed foundations, worker losses, unpriced losses, supply,
available army and known trades before promotion. Lower bank alone proves
nothing. The first macro difference compares accepted ability IDs and times.
Inspect targets in the captured commands for placement changes.

The optional offline learner uses PyTorch. Group both sides and all windows
of each ladder replay together. Hold out one fifth of games within each of
two groups, those with an external Rust standard example and the remainder.
A fresh snapshot can change membership. Compare methods on the same frozen
manifest. Keep the retrospective opening label and post-window state out of
features. Compare per-game Brier scores against the overall frequency and
the training rate by race, profile group and minute. No weights are installed.

### Will the infantry advance under tank cover?

The Ultralove case adapts the observation at loop 9104 from the second
TvP growth drill seeded by game 5227978. The first tank had deployed. Three
Marines were in front with a larger group trailing. The earlier controller
summoned the screen back toward the tanks while the defenders were already in
siege range. The drill places the same types in two waves, with fresh units
and scripted spacing. It does not reproduce earlier movement, damage or orders.

Build the local `siege` binary at each revision. Save each executable under
the arena directory. The ladder uses the distinct `matchplay` executable.

```bash
A="$HOME/sc2-local-arena"
OUT="$A/eval-loop/runtime/checks/screen-$(date +%s)"
PYTHONPATH="$A/pylibs:tools:tools/eval-loop" python3 -B tools/eval-loop/screen_drill.py "$A" "$OUT" "$BASE_SIEGE" "$TEST_SIEGE"
```

Add `--review` to check the saved captures again. Output columns are case,
first command difference, our losses and enemy losses in the control, then
our losses and enemy losses with the change. Values are estimated resource
costs. Inspect unpriced units and the affected actors in results.json.
No change is expected without a tank, when it is too far away, or with the
opposing line shifted out of range. Compare the first changed order and the
next fight in the longer growth drill before promoting a change.

### Does the column keep its orders under overlapping fire?

Use the short Ley Lines drill first. In AI Arena game 5229227, the Zerg
attack saw two deployed Tanks. When reinforcements arrived under fog, ten
units received a point attack at loop 7125, then Stop at 7133. Seven resumed
the attack at 7141. With the original assembly policy, the order in which the
planner visited the guns changed the size of the stop group. Check the Rust
barrage tests for the reversed tags and the separated approaches.

Build a local siege executable at each revision as in the preceding drill.
Run both on the same fixed seed.

```sh
OUT="$A/eval-loop/runtime/checks/approach-$(date +%s)"
PYTHONPATH="$A/pylibs:tools:tools/eval-loop" python3 -B tools/eval-loop/screen_drill.py "$A" "$OUT" "$BASE_SIEGE" "$TEST_SIEGE" --assault
```

The first eight Zerglings provide vision. The next group approximates
the positions at loop 7124. SC2 separates stacked units. Its Terran computer
can reposition the Tanks. The earlier damage, tech and prior orders differ
from the ladder game. Compare the pair, smaller and larger groups and extra
Marines. Check closer and wider Tank spacing and the single Tank control.
Use `--review` to validate the replay hashes, births, starting base and
first differing order again. For `march_restarts` in results.json, each row
gives a unit tag, the first point attack tick, the stop tick and the renewed
attack tick at that point. A long pause can be intentional. Review the gaps,
losses on both sides and contact position before interpreting a change.

For a longer transfer check, run the reinforcement drill above with
`--front column --limit 10080` and the matchplay executable. The defender
has a Zerg base and scripted Terran units. Early Marines delay the rush.
Read the actual Tank positions and compare accepted orders with the shadow.
If none changed, use the short drill to test the specific decision.

### Protect a builder while another base is under attack

Use the siege binaries and arena path from the preceding drills.

```sh
OUT="$A/eval-loop/runtime/checks/builder-$(date +%s)"
PYTHONPATH="$A/pylibs:tools:tools/eval-loop" python3 -B tools/eval-loop/screen_drill.py "$A" "$OUT" "$BASE_SIEGE" "$TEST_SIEGE" --builder
```

The third Command Center in the Acropolis launch check at 7dd2efa6 met a
Zergling on the footprint. SC2 rejected placement after accepting the order.
The first builder died. The next one started the building 497 loops after
the rejection. The drill keeps a real Terran opening against a Zerg computer
and varies the position, number and arrival of Zerglings. The computer
controls them after spawning. Expect different chases from the original
Racket game. Compare the first changed army order to the first sighting,
including any intervening local fight.

Use `--cases approach both natural` to isolate the two sites. The natural
control places the other Zergling far from the third base. The blocked and
second cases use different seeds. Three and late test contact during
construction. Add `--review` to score saved captures. The two numbers for
each arm on stdout are estimated resource losses for us and the computer.

In results.json, construction.orders records the tick and builder tag for
each accepted attempt. Compare those with foundation starts, placement
errors, escort orders, losses near the site and remaining Command Center
health at loop 7200. An absent foundation has null health. Only the delayed
Command Center invalid-location error is allowed and reported. Compare
whole-game losses and worker kills as well. A surviving building alone
cannot establish that diverting defenders helped the rest of the map.

For economy transfer, rerun growth_practice.py with the saved capture
directory and no --binary. In results.json each side's worker_orders
lists the last accepted worker order before each new base, order ticks
during construction and the next one after completion or loss. Null means
unobserved. One tick can contain multiple orders. These are global orders,
not worker births or proof of an idle producer. SC2 command frames and
tracker completion times can differ by a few loops. Check losses, supply,
jobs and the fate of the base before proposing earlier production.

### Which reinforcements can reach a fight?

Given player observations from observe_workers.py in WIRE, repeat the
same command with several lookaheads, including zero. The ticks must have
matching numbered protobuf files in the same directory as data.pb.

```sh
PYTHONPATH="$A/pylibs:tools/eval-loop" python3 -B tools/eval-loop/contact_groups.py "$WIRE" 9676 9728 --loops 48
```

Each edge links opponents when either weapon could reach the other in
time. Groups include indirect connections through a common opponent.
Compare tags, the ready subset and actual orders before scoring a
withdrawal. Long horizons can join fights across a choke. The estimate
uses observed cooldowns, fixed target positions, straight paths and
base weapon stats. It excludes workers, spells and units with no listed
weapon. A ready tag does not prove a shot or legal vision of a cloaked
unit. Run this offline before changing deployment.

The public package review during the Acropolis checks exposed a family
relationship. The Random bot who dispatches to versions of really, why
and what. Keep related implementations together when splitting practice
from validation. Keep an author's historical rating separate from a
downloaded version and exclude crashed opponents from outcome scoring.

### Which army orders follow a loss of vision?

Use local growth practice captures and a data.pb from the same SC2 build.
Keep the corresponding SC2Replay beside each JSON capture with the same
stem. The audit checks the replay digest and rejects duplicate replays.

```sh
PYTHONPATH="$A/pylibs:tools/eval-loop:tools" python3 -B tools/eval-loop/approach_review.py \
  "$WIRE/data.pb" "$OUT/approaches.csv" "$OUT/base/"?v?.json
```

Each row tracks one unit receiving an accepted army attack move. The default
screen looks for at least three mobile ground weapon carriers last seen
within 64 loops and 14.5 tiles of the actor, closer to the goal than it is.
Workers are excluded. Change these review settings with `--memory`, `--radius`
and `--minimum`. The last known positions can be stale and the destination
test does not establish which path the unit followed.

Current means every qualifying defender is visible, mixed means some are,
and lost means none are. Fog observations never refresh a position. The
default horizon is 224 loops. Another order to the same unit during that
window is skipped. Only tracker deaths matched by index and recycle bits
count as deaths. Exclude truncated windows and unresolved disappearances.
The unit can move elsewhere or receive new commands during follow-up.

Break down results by replay, matchup, actor type and group size. One order
can have many recipients and one battle can affect multiple orders. Check
what the group gained in exchange before treating casualties as a mistake.

### Is the controller actually directing the fight?

Generate the opponent catalog with `python3 -B tools/eval-loop/opponent_drills.py "$OUT/cases.json"`.
The six ZvZ cases ending in home or bare use the same combat roster as
the corresponding line case. Compare home and bare in the same seed group.
The home version adds eight mining Drones at the main. Extra production
stays off. Verify the site, positions and mining_line in each capture.
Compare local results at resolution, since the home economy can continue
after the fight ends.

This control matters for 12PoolBot. Its downloaded micro routine needs
both workers and enemy units to run its combat simulation. Without workers
idle fighters can get scouting attack moves. In another controller, a
worker command was enough to make a completely passive army look active.
The league keeps the outcome for these runs and excludes passive controllers
from active comparisons. Check fronts.csv for accepted orders to the starting
group, local orders, first damage, survivors and reason. Conceding a site
can leave the whole army alive. An army with no orders can still win through
automatic targeting. Use those runs as controls and keep the recorded result.

### Can support arrive before the first casualty?

Use separate fresh output directories for each suite. Use the siege binary
built alongside each matchplay candidate. Append `--review` to check archived
captures against both binaries and the map without running SC2 again.

```sh
export PYTHONPATH="$A/pylibs:tools:tools/eval-loop"
python3 -B tools/eval-loop/screen_drill.py "$A" "$OUT/ambush" "$BASE_SIEGE" "$TEST_SIEGE" --ambush
python3 -B tools/eval-loop/screen_drill.py "$A" "$OUT/ramp" "$BASE_SIEGE" "$TEST_SIEGE" --ramp
python3 -B tools/eval-loop/screen_drill.py "$A" "$OUT/rally" "$BASE_SIEGE" "$TEST_SIEGE" --rally
python3 -B tools/eval-loop/screen_drill.py "$A" "$OUT/column" "$BASE_SIEGE" "$TEST_SIEGE" --column-guard
python3 -B tools/eval-loop/screen_drill.py "$A" "$OUT/advance" "$BASE_SIEGE" "$TEST_SIEGE" --advance
```

The Acropolis column drill uses two extra Command Centers to activate the
same guard assignment that left two Tanks with one Marine in TvT seed 6795.
Both Rust siege binaries need support for injecting allied town halls.
To isolate the policy, build the control with the same drill support.
Compare the line against the moving scout, short reserve, two Reaper raid
timings, three Banshee timings and the variations in infantry strength.
The computer controls the opposing units after they spawn. Follow the
actual contact in each replay. The added bases test guard assignment,
not expansion timing or income.

Check the first changed order in `results.json` and whether the recipients
were still idle at the guard post. Each `tank_deployments` row starts with
an accepted Siege Mode command. Compare the first observed deployed form,
nearby infantry and the first cooldown increase while deployed. A missing
increase can mean a lost Tank, lost contact or a short observation window.
A cooldown increase does not establish a hit. Check losses on both sides
through the cutoff, including the simultaneous fight at home.

The 14 Acropolis TvP advance cases use the two Tank positions and the
defenders seen at loop 7960 in seed 5271857. Units start at full health.
The first Tank starts mobile and the computer controls the defenders.
Start enemies together so delayed enemy spawns cannot land on the Tank.
Compare level, ahead and behind with the same eight Marines. The exposed
case moves only the lead Tank. Early, late and alone vary its support.
Scouts and heavy change the opposition. In the five follow cases the
infantry get three observations before their Tank arrives.

Read the first changed recipients in `difference.actors`. A
`tank_handoff` changes only the participating Tanks between Siege and
a point route. A `joint` result includes changes across both controllers.
Keep it separate when attributing gains to one action. Other command
sources, differing observations before the intervention, rejected orders
and ambiguous queues disqualify the comparison. Use `--review` with the
same paths to rescore saved games.

Compare `unsiege_order` with `first_mobile_again`. The first is an
accepted command and the second is a sampled unit type. The transition
can still occupy the Tank after that sample. Count a reversal without a
firing cue only after seeing both forms. Check `shot_cues` and
`distance_from_last_site` alongside friendly and enemy losses. A
deployment near the cutoff may lack time to fire. For professional
replays, compare type changes and killing blows over the same game clock.
Sparse tracker positions cannot establish vision or every shot.

Incorporeal uses the separation observed in the blocked third-base drill
at loop 6916 of seed 7233542. Put a lead Roach ahead of two others, vary
their spacing and the number of Zerglings, then add or remove a second
wave of defenders. For a quick check use `--cases late near lings`.
Compare the first Move, individual cooldown resets, first loss and the
full trade. A cooldown increase is evidence of firing. A surviving unit
that never fired contributes zero shooters. A late first shot may mean
the defenders left before the group arrived. Check worker kills too.

Use [the paired third-base runs](#blocked-third-base) with
`--case third-7233542 --case third-7233544` to test transfer. The short
drill recreates the initial spacing. The computer can take a different
route, especially when the attacking Roaches lose vision.

Ultralove recreates the order of sightings in the second ZvZ practice
opening. Vary the distance of 27 Zerglings from four Roaches, add pursuers,
remove support or leave one defender. Arrival means the first observation
within eight tiles of a mobile defender. It does not prove weapon contact
or an open path. Missing arrival leaves the loss count before support
unknown. Inspect casualties and damage to the opposing economy together.

Torches approximates the approach in AI Arena game 5230727. The scattered
attackers are the same in both cases. The thin defense has three Roaches.
The full defense has twelve with three arriving later. Verify the south
spawn and compare both outcomes before changing how units regroup. These
drills omit the rest of the ladder economy and earlier orders.

### Does a blocked expansion recover on the next attempt?

Run the builder suite with `--builder --cases blocked reblocked`. On
Acropolis the first Zergling appears at loop 6008. The second case adds
a Zergling on the same site at 6388, just before the control foundation
starts. Both use the same seed. Verify placement errors, builder tags,
escort orders and tracker starts. A second arrival does not guarantee
a second rejection. Keep unrelated new Command Center orders separate
from starts. This comparison requires an initial attempt at the original
site and cannot evaluate a plan that chose a different site from the outset.

## Compare recent wins and losses with the pro training split

Freeze a rating snapshot from rating_trends.py and collect each listed match as
a numeric ID followed by .SC2Replay in one directory. Include both internal
and external matches. From the repository root, with the arena Python libraries
available, run this after setting STUDY to a fresh directory outside the checkout.

```bash
ARENA="$HOME/sc2-local-arena"
RUNTIME="$ARENA/eval-loop/runtime"
python3 -B tools/eval-loop/recent_decisions.py \
  "$STUDY/ratings.json" "$STUDY/games" "$RUNTIME/play" "$STUDY/comparisons.json" \
  --html "$STUDY/recent.html" --review "$ARENA/replay-review-867078a6/situations"
```

The reader checks account start dates and both replay names. The report lists
zero-delta initialization failures with no result separately. A missing replay
for any played game stops the report. Filter by account, last verified archive at game start, actual
matchup, profile, both openings and outcome. Internal games contribute both
perspectives and are shown separately. The default view shows standard Rust
against external opponents.

Choose Building order in the Evidence menu to compare the start of each
building in the first six minutes with up to eight different pro games.
Matching uses the current start, matchup, base count, both openings so far,
live and pending structures and up to four previous starts. Proxy, early pool,
forge and multiple production openings stay separate. Allow two minutes of
drift and prefer the same patch when three games qualify. A comparison can
span patches without authorizing a timing grade.

Each row shows up to three subsequent starts. Simultaneous starts form a
single group. If at least two thirds of five or more examples agree on the
next structure and its copy number, inspect whether we already had that
many, started it later, or went three starts without it. Counts include live
and unfinished structures at the comparison point. A difference is a drill
candidate. Check the threat, supply and available resources before deciding
that the other order was better.

Run the following check against validation games with their entire patch
excluded from the reference set. Compare exact next starts against other
starts in the same matchup and half minute, then against the same building
in that half minute. The check omits queries with no later recorded start.
Windows within a game can overlap.

```bash
python3 -B tools/eval-loop/validate_build_paths.py "$RUNTIME/play"
```

Every contact uses decision_mining.extract and the decision_pairs matcher.
The JSON retains pro IDs, sides, ticks, samples and outcomes. Use the report
to find the first large loss at a base, inspect both players a minute before,
just before and after, then check the local replay. Sparse position samples can
miss units. Recent activity can include another visit by the same force.

The spending flag and the eight-worker threshold are review filters. Neither
is a gameplay constant. Cross-patch gas counts are descriptive and never enter
the score or training set. They require at least three distinct pro games,
matching three-minute openings for both sides and the existing economy
signature and distance filter. Separate repeated windows from independent
games. The pro validation split remains untouched.

## Retest gas production while defending expansions

Build the siege binary for each revision with native_trial.py. Use a fresh
output directory inside the local arena. Run from the checkout.

```bash
python3 -B tools/eval-loop/gas_pressure.py \
  "$BASELINE/siege" "$CANDIDATE/siege" "$OUTPUT"
```

Use the following suite to measure production during repeated attacks on
the natural. The ten pairs use three maps, TvZ Roaches or TvT Marines, and
different arrival times and group sizes. Each wave is synthetic. Loop limits,
spawn offsets and the opponent are fixed within a pair.

```bash
python3 -B tools/eval-loop/gas_pressure.py \
  "$BASELINE/siege" "$CANDIDATE/siege" "$OUTPUT" --production all
```

Read first_changed_commands and production_starts together. The first
records the first different accepted non-camera command. The second lists
Terran production, gas and base starts through the last shared sample.
A missing completion may be an interruption or ongoing work. Compare the
army across the full spending window as well as the endpoint. Check worker
and building losses and repeat the control when results swing. The
capacity_frames_full_run counters include the whole run. Compare them
directly only at matching run lengths. Danger counts observations where
growth was deferred, which can be the correct action during a defense.

The four tests use ladder map and race combinations with synthetic attacks
against a computer opponent. Use --seed 5229413 for two simultaneous attacks
in TvZ, 5230256 for mixed Terran infantry in PvT, 5230724 for two Marine
groups in ZvT or 5231300 for Stalkers after a Zerg rush. Each pair shares
its seed and wave locations. Saved reports are reused only after checking
the binaries, maps, settings and replay hashes. An early end before the
injection or a missing common sample fails the comparison.

Use --transfer both for the simultaneous Zergling raid during an SCV
transfer. Use --transfer all for eight variants including earlier and
later waves, single locations, Roaches, Stalkers and mixed Protoss units.
The starting positions come from seeds 5229448 and 5230276. Each game
runs for up to ten minutes. Compare worker and structure losses since
the scripted wave through the last common tracker sample. Count lost
completed buildings from tracker lifetimes. Enemy kill credit can miss a
burning Command Center. Report those two measures separately and exclude
construction cancellations from completed losses. Check the first
changed order. If it precedes the wave, inspect ordinary enemy pressure
and repeat without the injection before interpreting the difference.

Read the bank, army investment and worker count just before the attack and
at the last common tracker sample. Worker deaths include all losses through
that sample. Peak gas assignments and game results cover each full run.
Inspect rejected and delayed commands even in wins. Check the first changed
production command in the saved study frames. More gas alone is not a win.

The paired report also records the first changed accepted unit command,
excluding camera moves. Compare supply and production on the same tracker
ticks from two minutes before the injected attack through the last common
sample. A capped sample means food used reached food made below the maximum
of 200. This is a count of samples. It does not measure seconds blocked or
prove a funded order was waiting.

### Repeated Widow Mine attacks

Use the same command with --mines three for three successive attacks on
the main mineral line. Run --mines all for twelve paired cases. Both siege
binaries must accept Widow Mine spawns. When testing older gameplay, carry
the mine allowance in bin/siege.rs into the baseline drill harness and
verify its matchplay binary still matches the original.

The PvT cases come from the recurring threat in 5229679. The drill varies
arrival, placement, count and whether the Mines start burrowed. The other
four cases use different starts to check mineral line geometry across
races. SC2 adds Mines to the computer's forces even when its normal race
is Zerg or Protoss. Treat these as local drills. The first tick is the
injection time. Check the first visible Mine and the first accepted
response separately. Hidden enemies are absent from the player's view.

Use mine_exchange to compare deaths from Mines within 14.5 map units
of the starting hall through the last shared sample. Offsets are in game
loops after the first wave. Deaths after 224 loops can include another
drop. Look for repeated losses after the initial hit and check local Mine
deaths, army trades and worker recovery together. The tracker credits
a local kill regardless of whether the Mine came from the injected wave.

## Compare a local interaction across patches

Run recent_decisions.py as above. Its local comparisons are a second view
alongside existing grades. They do not alter training labels. Use the
coverage table to separate one or two examples from evidence in at least
three distinct games. Each replay contributes at most one local example.
The first death at contact is evidence for the following 30 seconds. It
cannot count as part of that outcome. A recorded attacker and victim can
identify an interaction between position reports, even if both sampled
armies are missing. Never assume those armies were empty.

The contact search preserves matchup, role, killer, victim and direction.
A sighting has its own search. Time, main versus expansion, other contacts,
static defense, repeated visits and observed forces affect the selection.
Inspect the differences and actual samples before turning an example into
a drill. A loss of more units can still be a good trade in resources.

When fewer than three games match, the report tries a wider search.
Use the evidence filter to isolate those cases. The "close" count is
the number of games found before widening. "Wider" labels the added
examples. Strict grades and the separate structural study stay unchanged.

For combat, keep the same first interaction, direction and base status.
Allow the usual twofold force difference to reach threefold and a
missing position report opposite up to six observed units. The clock can
drift by six minutes after minute four. Before then it can drift by one.
Reject disjoint sampled forces, a change in static defense presence or
large combined differences. Check the units that killed workers in the
next 30 seconds on both sides of the comparison. An initial sighting
can be a scout ahead of a different force. The different worker killers
filter requires known killers in both this game and the displayed pro
examples, with no unit type in common. It flags diverging outcomes for
review. It cannot tell whether the original decisions were equivalent.
Never use later kills to choose
a reference or assume the same follow-up.

For economy, use the original search through the first three minutes.
After that, compare different openings only with matching ready and
started base counts, similar recent worker production and the same flags
for worker loss and home pressure. Compare current and pending structures.
Keep proxies, fast pools, multiple early production buildings, unknown
openings and Forge first separate until six minutes. If three selected
economy games share the query build, use only those games. Apply the same
minimum to prefer that build for the clock baseline independently.
"Includes other game builds" refers to the selected local examples.
A build identifier is a proxy for patch compatibility.

For construction, inspect the actual and predicted starts side by side.
Use only the portion of each opening observed by the decision tick, up to
three minutes. Match ready bases, pressure, worker losses and production,
then compare structures already present and underway. The same structure
can be both present and pending. Starts count once per type per window.
The probabilities need not sum to one. They describe what pros started in
similar conditions and cannot set a patch-independent build deadline.

The worker death columns split the following 30 seconds into three
ten-second intervals, excluding the contact tick. Filter for losses after
ten seconds to find defenses where the last two intervals together exceed
every displayed pro example. This is a review filter. The selection of
examples never uses these counts.

### When the local situation matters more than the full game

Select Situational comparisons to see windows that still lacked three
references after the wider search. Stronger examples stay first. Each
game still contributes at most once. These comparisons can suggest a
drill. They leave strict grading and training labels unchanged.

For combat, keep the matchup, role, base status, static defense presence
and first interaction. Treat supporting unit mix, army size, nearby
buildings and time as differences that can add up. Reject force ratios
above six to one on either sampled side. When a sample is missing
opposite more than six units, require overlap on the other side.
Keep the one minute limit before minute four. Allow up to eight minutes
later in the game. Check both samples and the actual follow-up.

For economy, both observations must be at least six minutes into play
and within two minutes of each other. Require matching ready base
counts, home pressure and recent worker loss flags. Allow one more
base underway. Compare building inventories and production before
the decision. The building difference score adds absolute count
differences capped at three per type per game, counting pending
structures separately. The forecast gives equal weight to the usual
conditional estimate and the same-clock matchup frequency. Prefer
evidence from the same build. Review the sequence across patches
before setting deadlines.

### Check whether the comparison transfers

```bash
python3 -B tools/eval-loop/validate_local_comparison.py \
  "$RUNTIME/play" "$STUDY/cross-patch.json" --exclude-patch
```

The reference pool contains only training games. With the flag, each
validation game also excludes every reference from its own game build.
Compare errors on identical windows. Check rows with wider set to true
and construction_by_support separately. Rows with situational set to true
isolate the final search from the other wider comparisons. A stronger overall average can
hide weak predictions on newly covered cases. Lower is better. Combat uses Brier
scores for any subsequent worker damage or a negative net unit count in a
field fight. Worker production uses mean absolute error. The broad reference
is the same matchup, role, site and two-minute phase. The report compares
the closest eight, up to 24, and a combat estimate that blends the latter
with eight observations worth of the broad rate. These are repeated
observations in games. The two views of one raid are related.

Construction uses the sum of binary Brier scores over building types. Its
baseline is the matchup at the same clock tick. The conditional estimate
combines up to 24 local examples with the same-clock rate adjusted for how
many copies already exist and whether a copy is underway. Compare actual
starts on the ladder before proposing changes. A pro holdout does not
establish a ladder gain.

### Can workers leave a threatened mineral line without stopping a distant attack?

A worker can reach a safe patch and then die carrying minerals back. Check both legs
of the trip. In the Rust runtime an observed hazard can exclude a single worker from
a proposal. Look for `PredictedExposure` in the schedule trace. A replacement move
still needs event budget. Its value estimates replacement cost divided by one plus
the remaining escape margin in game loops. A shot, spell, construction reservation
or mine order elsewhere can still proceed. This estimate ranks rescues and is not a
calibrated prediction of death.

Use two frozen matchplay binaries and the same raider. Each case changes only the
angle of a Liberator at the starting mineral line. Three friendly Tanks engage away
from home. The Liberator deploys at loop 44 and receives its release order at 464.

```sh
for case in minerals minerals-north minerals-west
do
    python3 -B tools/eval-loop/liberator_drill.py "$case" "$before" "$after" "$raider" "$out/$case" --limit 1344
done
```

Inspect `comparison.json` for the first changed command, state drift, the confirmed
active zone, worker deaths, final hall assignments, minerals collected and Tank
losses. Use a fresh directory for repeats. Compare at 704 loops too. A short window
can reward leaving workers in danger because the survivors have yet to resume mining.
Check the two trial files for repeated Move and Gather on one worker. A scheduled
command or a successful acknowledgement alone cannot establish survival.

For pro comparisons use the same player's expansion contact and remote fight in
one game, similar clocks and facility counts, the same openings and hall stage.
Check new foundations separately from unit completions. A unit that finishes now
may have been ordered before contact. Separate targeted shots from point attacks
when evaluating a proposed dive on a splash unit. Use nearby losses, returned
value and structure damage together to decide whether another wave should follow.

## Replay predictions and drill checks

Run from the checkout with PyTorch and the local SC2 replay libraries on the Python path. The six-hour mothman-pro-advisor timer reads from the arena checkout, updates ratings and rewrites the construction, spell and map reports. Its storage condition skips work during disk pressure. The roster changes as games arrive. Freeze the output folder before an intervention.

```sh
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$HOME/sc2-local-arena/pylibs"
root="$HOME/sc2-local-arena/eval-loop/runtime"
review="$HOME/sc2-local-arena/replay-review-867078a6"
out="$root/pro-advisor"
python3 -B tools/eval-loop/pro_advisor.py "$out" --refresh "$root/play" "$root/rating-trends.json" "$review"
python3 -B tools/eval-loop/map_orders.py "$root" "$out/map-orders" --refresh "$review"
python3 -B tools/eval-loop/spell_advisor.py "$review/situations/index.json" "$out/spells"
python3 -B tools/eval-loop/tactical_advisor.py "$root/play/decisions/decisions.sqlite" "$root/checks/archive-2028/pairs" "$root/checks/strike-1613/actions" "$out/tactics"
python3 -B tools/eval-loop/tactical_advisor_drills.py "$root/drill-gallery/index.json" "$out/tactics/weights.json" "$out/tactics/drills"
python3 -B tools/eval-loop/spell_advisor_drills.py "$root/runs" "$out/spells/weights.json" "$out/spells/drills"
```

Use report.html for the construction comparison and map-orders/report.md for numbered base sites, lanes and first orders. The map and ground contact estimates require the pair and command archives above. Each replay supplies both sides to only one pro split. Tracker positions do not prove player vision. One order can select several units. A selected unit can fail to move, fail to fire or be redirected before attacking.

For a matched opening, pass the weights folder, output JSON and one or more trial.json paths to pro_advisor_drills.py. Each trial needs its matching trial.SC2Replay. The map script accepts the same paths after --drills. Compare outcomes across controls with identical map, seed and pressure. A lower probability error means closer imitation. It can coincide with a worse supply count or more losses. Keep a drill separate from training, including copies and repeated runs. Measure the first changed order, actual damage, position and worker survival before using a proposed change in the live bot.

Run cannon_review.py with an output directory and one or more replay directories for a step-through view of a designated attacker. The default name is printf. Classify self-credited removal of an unfinished structure as a likely cancel. Check the Probe trajectory before inferring a squeeze. For new layouts, run cannon_pockets.py on directories containing info.pb and 0.pb and save the output to a JSON lines file. Pass that file to cannon_pocket_drill.py with --enemy terran or --enemy zerg. Test both with and without --seal. A grid candidate needs actual foundations, a blocked outside Probe with the wall intact and an exit after cancellation. A successful query or accepted order is insufficient.

## Storage protection

The mothman-storage-guard user timer checks available space every 30 seconds. It records service invocations it froze under XDG_RUNTIME_DIR. Below 96 GiB, selected writers pause and timer jobs using storage_guard.conf skip starts. At 128 GiB the guard thaws the same invocations. It cannot stop unrelated workloads or guarantee space for a separate container. Check the user journal for the guard before restarting services. The guard never removes replays. The native trial builder releases scratch Cargo objects after copying its binaries.

Each manual micro duel checks the same reserve on the arena volume before
launching SC2. A blocked case writes its reason to the batch summary. Jobs
already running can continue writing. Staging maps, bot packages and native
executables uses copy on write when the filesystem supports it.

For training on Btrfs, enable transparent compression on the output parents
before creating new runs. This preserves the original observation bytes and
paths for replay readers. Existing subdirectories keep their own settings.

```sh
cd ~/sc2-local-arena/eval-loop/runtime
for dir in checks runs release play; do
    btrfs property set "$dir" compression zstd
    btrfs property get "$dir" compression
done
```

Use `df -h` for usable capacity. Check exclusive bytes with
`btrfs filesystem du -s` before removing a cache. Snapshot and package
directories can refer to the same disk blocks. Avoid recursively
recompressing shared files because this can break that sharing.

## Check stalled units against the pro motion model

Use a frozen local matchplay binary, a map in the SC2 installation and a
fresh directory outside the checkout. Set BIN, RUN and MOTION to absolute
paths. MOTION is the frozen motion_advisor JSON. Run from the checkout root
with the usual SC2 replay dependencies.

```bash
mkdir -p "$RUN"
for arm in control recovery; do
    extra=()
    if [ "$arm" = recovery ]; then extra+=(--route-recovery); fi
    python3 -B tools/eval-loop/native_match.py "$BIN" --race Terran \
        --opponent Protoss --difficulty 3 --map AcropolisAIE.SC2Map \
        --seed 5233444 --caps 540 260 900 --loop-limit 16128 --timeout 330 \
        --gas --expand --support-tech --wait-for-support --study-from 4 \
        "${extra[@]}" --replay "$RUN/$arm.SC2Replay" > "$RUN/$arm.json" || break
done
python3 -B tools/eval-loop/route_stalls.py "$RUN/control.json" \
    "$RUN/recovery.json" --motion "$MOTION" > "$RUN/paired.json"
```

All profiles now slow repeated idle attack moves. To measure that change,
run the same command with two frozen builds and omit the experimental flag.
The local flag also lets a stalled route request a nearby Depot opening
when safe. The ladder launch leaves it off. Keep the combat directive identical on both
sides. Use --until to shorten comparisons to a common loop divisible by four.
Match results and whole-game errors refer to each complete game.

Review delays before attributing them to blocked paths. The flag means a
tracked ground unit stayed within four map units of its first position for
30 seconds after a distant order. Check form changes such as sieging. A
repeat counts a unit receiving the same attack-move point again with less
than half a map unit of displacement since its last accepted unqueued order.
A group command can have both repeated and new recipients. Budget omissions
count proposals, including repeated ones.

Compare motion (sparse replay positions) with observed_motion (SC2 study
positions on the same 240-loop grid). Both use the same frozen weights,
numbered bases, relative lanes and accepted orders. The observation source
changes unit and contact coverage. Score the next 90 loops of commands
separately from position after 240 loops. Examine repeat_matches, other_matches
and crossing_matches with their own denominators. Compare arrivals with
the same-zone baseline. Agreement measures imitation. Check trade, worker
losses, rejected actions and the actual game outcome before promoting a change.

## Blocked third base

AI Arena game 5232825 had repeated Hatchery attempts on one site.
The replay leaves the obstacle unknown. In Rust, a delayed placement
refusal must identify one pending town hall order. Avoid its center for
ten game seconds. Exclude overlapping footprints only if the fresh query
still calls that center legal. A visible blocker may leave room to shift
along the same mineral line. A worker failing to reach the site does not
prove that the site is blocked. Inspect the worker and target in failed_sites.

Compare two frozen Rust siege builds. Use BEFORE and AFTER for their
paths, ARENA for the local arena root and OUT for a new checks directory.
Only the drill runner sees the injection locations. For the quickest test
use the Acropolis rush with a hidden obstacle and its visible Depot control.

```sh
python3 -B tools/eval-loop/expansion_refusals.py "$OUT/quick" \
  --run "$ARENA" "$BEFORE" "$AFTER" --case rush-hidden --case rush-depot
python3 -B tools/eval-loop/expansion_refusals.py "$OUT" \
  --run "$ARENA" "$BEFORE" "$AFTER" > "$OUT/pairs.json"
python3 -B tools/eval-loop/expansion_refusals.py "$OUT" --finish \
  --run "$ARENA" "$BEFORE" "$AFTER" > "$OUT/finish.json"
```

Omit --run and its three arguments to rescore. The 16 pairs include three
races, cancellation under pressure, a second obstruction during recovery
and four Incorporeal third bases. The longer --finish pairs repeat the
two persistent natural blocks. Count them separately. Check the first
changed command against the original bank and units. Compare army,
supply and workers including hidden workers at the last common checkpoint.
first_staffed requires local workers on two or three distinct mineral
lines at once. Compare estimated trades through the earlier finish and
inspect both final results, finish times and full-game refusals. A faster
expansion can weaken the next attack.

### Historical single-build experiment

Use the following comparison only with the archived siege executable
from before 2050f8872306. Current Rust builds handle delayed town hall
feedback in both arms. The old experimental flag now broadens that
feedback to other buildings.

Run from the repository with ARENA set to the local arena root, SIEGE
pointing to a frozen musl siege executable, OUT a new directory under the
arena, and MOTION pointing to frozen pro motion weights.

```sh
python3 -B tools/eval-loop/blocked_expansion.py "$OUT" --run "$ARENA" "$SIEGE" \
  --models "$ARENA/eval-loop/runtime/pro-advisor" "$MOTION"
```

Omit --run and its two paths to score existing captures. Keep overview.json
for each model before rescoring. The comparison checks the seed, map,
binary, waves, replay hashes and observations up to the first command change.
It counts all accepted Hatchery orders, including ordinary expansions.
Check the third Hatchery's completion and first reported non-transit worker.
Compare supply and army at the last shared checkpoint through eight minutes
or the earlier finish. Results and delayed errors cover each full game.

Use the same time limit for each pair's forecasts. Only complete 30-second
construction, 90-loop order and 240-loop arrival windows qualify. Lower
construction Brier score means better prediction. Inspect by_order for
each unit, compare arrivals with staying in the same zone and check actual
zone crossings separately. Contact models also report matched pro attack
choices. Sparse replay tracking and SC2 study observations differ in
coverage. Model agreement alone cannot establish the better decision.

## Turn an order discrepancy into a fight

Use order_formations.py to select both point attacks and direct attacks
from the same pro situation. The example selects Zerglings whose nearest
sampled mobile opponent was a Zergling within two map units. Unknown means
no qualifying order in the previous 90 loops. The nearest enemy at the
sample can differ from the target at command time.

```sh
arena="$HOME/sc2-local-arena"
runtime="$arena/eval-loop/runtime"
python3 -B tools/eval-loop/order_formations.py "$runtime" "$out/ling" \
  ZvZ Zergling Zergling --prior unknown
python3 -B tools/eval-loop/melee_contact.py "$arena/sc2-host" \
  "$out/ling/train" "$guards" "$out/pressure.json" --repeat
python3 -B tools/eval-loop/melee_contact.py "$arena/sc2-host" \
  "$out/ling/train" "$guards" "$out/faster.json" --counter 8
```

Use a fresh output directory outside the repository and the frozen Rust
guards executable. The miner uses cached tracker and command records from
the motion model. Each entry in events.json represents one unit receiving
an order. Count distinct replay, player and issue loop combinations as
well. A single group command can account for many samples. Training and
validation fixtures stay separate. The existing formation filters exclude
unsafe reconstructions and collapse identical local rosters before spawning.

The short pressure test selects pure Zergling fights and reports the mixed
formations it skips. Use study_formations.py for mixed forces and simultaneous
sites. The pressure test restores relative positions on Acropolis with fresh
units. Original health, upgrades, terrain and prior orders are unknown.
Both groups start with an attack-move toward the opposing center. The
opponent receives that order again every 16 loops by default. Set --counter
to zero to omit repeats. SC2's computer can also redirect the enemy.

The guard runs every four loops without a global action budget. The trial
leaves the initial order in place unless --trial supplies a second frozen
guard binary. Compare exact player observations through the first changed
input and use --repeat to require identical results in reverse run order.
Frame times are relative to the initial attack-move at game loop eight.
Guard order logs retain absolute game loops. Compare deaths, health,
cooldown rises and how many distinct units on each side came within two
map units. Nearby units can still be blocked. Keep multiple views of the
same professional battle together when interpreting outcomes.

## Search after an enemy base falls

Use the blocked expansion drill with the same flag on both recordings.
Compare the old and new after captures for seed 7233542 with route_stalls.py.
The first change in the search experiment came at loop 11372, after the
main Hatchery fell. Check the next destination, the first observation of
the remaining expansion and its destruction in the replay. Limit means the
game was still running. Also check recordings without the local site
avoidance experiment. No replay-specific positions enter the
search rule. The operation uses the same neutral resources available to
the expansion planner and current player vision.

### Which selected units can hit a clicked target?

A click on an enemy can apply to a mixed selection. For example, a
Hydralisk can shoot an Overlord and a Zergling cannot. Keep the raw
target order in the event log. Check the target's form at the issue
loop. For known ground-only weapons against airborne targets, mask the
order label in the motion model and retain any independently observed
arrival. The target kind is evidence for scoring and never an input
feature. The check covers known weapon mismatches only. It cannot
establish actual hits, detection, temporary lifts or changes of intent.

Rebuild examples from the replay archive when changing label rules.
Previously frozen examples have already discarded the target tag.

```sh
python3 -B tools/eval-loop/motion_advisor.py --runtime "$runtime" \
  --contact --dropout 0.35 "$out/clean"
python3 -B tools/eval-loop/blocked_expansion.py "$pairs" \
  --models "$runtime/pro-advisor" "$out/clean/motion.json"
```

For held-out comparisons, rescore the previous frozen weights on the
same corrected examples. Report the number of true direct orders among
all samples, top choices and correct direct choices separately. Check
zone changes against the stay-in-zone baseline. A better overall order
score can still hide poor recall on rare orders.

### Does the predicted opening help in combat?

Use a frozen lane model, the verified target model and the same unit data used
for target training. Train a separate classifier for the direction of a Move
click. Each label compares the next move in the 90-loop window with the vector
to the nearest opposing mobile unit within 12 tiles at observation time.
Clicks less than 45 degrees from that vector count as forward. Clicks less
than 45 degrees from the opposite vector count as back. Other clicks count as
lateral. Omit zero vectors. The click never enters the inputs. Replay tracker
contacts can include unseen enemies and positions can be stale.

```bash
python3 -B tools/eval-loop/move_direction.py "$runtime" "$out/direction"
mkdir -p "$out/follow"
for mu in PvZ TvZ ZvZ; do
  for spec in "8274 1.5 0.75" "8275 1.75 -0.75"; do
    read -r seed depth shift <<< "$spec"
    for response in advance feint; do
      extra=()
      if [[ $response == feint ]]; then extra=(--feint); fi
      python3 -B tools/eval-loop/first_attack.py "$home" "$out/targets" "$wire/data.pb" \
        "$out/follow/$mu-$seed-$response.json" --motion "$out/lanes/motion.json" \
        --matchup "$mu" --seed "$seed" --depth "$depth" --shift "$shift" \
        --press --follow "${extra[@]}" || exit 1
    done
  done
done
python3 -B tools/eval-loop/motion_opening_results.py "$out"/follow/*.json \
  --data "$wire/data.pb" --direction "$out/direction/direction.json" > "$out/follow.json"
```

Each start tests attack-move, one shared target chosen by the target model,
moving toward contact and pulling back. SC2 repeats all four in reverse order.
At loop 32 all friendly survivors attack-move toward the same objective.
The lane model sees the starting contact and both spawns. The scorer uses
the majority next order and, for Move, a majority direction from frame zero.
It looks up the measured outcome of that opening. It abstains on ties,
unsupported orders, lateral moves and moves without a direction model.
Compare model coverage and losses against matched_point. Compare the fixed
openings separately. The attack_only counts condition on a forced attack.

Check losses, full wipes and confirmed clears at loop 240 and again at loop
480 with --follow. A clear requires a surviving friendly unit and death
events for all enemies. A detonation also removes a Baneling. Net health
totals omit trials with missing enemies. Compare only matched visible pairs.
Arrival labels require a surviving unit at loop 240. If no unit changes
zones, use archived rotations to test the lane forecasts. Treat a feint and
advance from one formation as related trials. This test scripts a single
opening without the bot scheduler, upgrades or macro.

### Does firing at the same target help through the next volley?

Use two frozen Rust dispatchers and the target model and weapon data from
the opening drills. With --dispatcher alone both runs use the normal Rust
policy. Set --follow on both sides to continue issuing commands through the
last decision before loop 480. A final observation scores the outcome.
Keep cases in separate directories from summaries.

```bash
mkdir -p "$out/base" "$out/trial"
for name in base trial; do
  for mu in PvZ TvZ ZvZ; do
    for response in advance feint; do
      extra=()
      if [[ $response == feint ]]; then extra=(--feint); fi
      python3 -B tools/eval-loop/first_attack.py "$home" "$out/targets" "$wire/data.pb" \
        "$out/$name/$mu-$response.json" --matchup "$mu" --seed 8274 \
        --shift 0.75 --depth 1.5 --press --follow "${extra[@]}" \
        --dispatcher "$out/$name-dispatch" --caps 540 260 900 || exit 1
    done
  done
done
python3 -B tools/eval-loop/compare_volley.py "$out/base" "$out/trial" > "$out/paired.json"
```

To measure the optional Baneling policy on a single binary, add
--intercept-banelings to first_attack.py, pass the same directory twice to
compare_volley.py and add --arm intercept. For a captured formation, pass
--after and --hold-only to scheduled_formation.py to keep experimental
interception disabled for both binaries.

The comparison checks identical observations through the first changed
command. A target switch requires a direct replacement followed by the
observed order on the actor while both targets stay visible. A reversal
returns to the first target within eight loops. Counts are per actor.
Commands count a group once. Reversals can be intentional. Check clears,
wipes and deaths at the same horizon before interpreting fewer commands
as an improvement. A clear requires at least one friendly survivor and
confirmed deaths for the opposing group, including any self-detonations.

### Should defenders fall back to reinforcements?

Use the same frozen lane and Move direction models as in the opening test.
The following matrix pairs early and late support orders at two enemy
strengths. Use a fresh output directory and the Rust dispatch executable.
Choose joined or quiet and score each set separately.

```bash
rule=quiet
cases="$out/rally-$rule"
mkdir "$cases" || exit 1
catalog=(--save-data "$out/rally-$rule.pb")
for mu in PvZ TvZ ZvZ; do
  for rear in 1 4; do
    for delay in 0 96; do
      python3 -B tools/eval-loop/rally_drill.py "$home" "$out/trial-dispatch" \
        "$cases/$mu-$rear-$delay.json" --caps 540 260 900 --matchup "$mu" \
        --seed 8978 --reserve 2 --rear "$rear" --delay "$delay" \
        --return-after "$rule" "${catalog[@]}" || exit 1
      catalog=()
    done
  done
done
python3 -B tools/eval-loop/rally_results.py "$out/rally-$rule.pb" \
  "$out/lanes/motion.json" "$out/direction/direction.json" \
  "$cases"/*.json > "$out/rally-$rule.json"
```

All four alternatives use the same Rust scheduler and command limits. The
opposing group receives attack moves toward a passive depot while visible.
At the specified loop, surviving reserves get one attack move to the line.
Guards can fire before this order. Arrival records their first observed shot.

* Hold keeps the usual guard policy throughout.
* Volley orders the defenders halfway back once at least half of the original
  line have fired. Loss waits for the first confirmed defender death instead.
  Both require surviving support that has yet to fire.
* Retake starts like Volley. Once the support order is due and the fallback
  has happened, it sends surviving defenders back to the line once. Joined
  requires half the surviving reserves within four tiles of a defender.
  Quiet requires 32 loops without any observed member of the opposing group.

Each alternative must reproduce in reverse order. The scorer checks the
observations through each intervention, earlier commands, the issued order,
and build and visibility consistency. Use --reveal only in a separate
diagnostic run. Losing sight of an opponent affects scripted pressure.

The scorer applies the two networks offline to the shared observation just
before the Volley order. It uses the defenders' own recent orders, relative
positions and local contact features. Reserves contribute to counts. Their
orders and the scripted delay are absent. A strict majority of defenders must
each predict Move and back to select Volley. Otherwise keep Hold. The model
totals use those measured alternatives. The model_retake totals substitute
Retake for Volley. Return timing and the rally point are scripted. Compare
inputs_sha256 across cases to identify different situations with identical
defender features, ignoring tag order.

At loop 640 a clear requires a survivor and confirmed deaths for all opponents.
Unobserved opponents have neither a confirmed death nor a visible final
position. Line presence requires an original defender at or beyond one tile
behind the initial line along the drill axis. This measures position only.
A quick replacement means a direct attack reached at least one returning
defender within eight loops. Review the resulting trade before calling that
a mistake. Report outcomes by matchup and check whether a fixed choice per
matchup would do just as well.

### Does support change the right decision?

Use the same pro split and old contact models as above. Rebuild duel JSON with
duel_advisor.py from the original arena captures to include support, observed
damage and tracker outcomes. Here archive.json is an older batch of drills
and transfer.json is a separate batch with different replay hashes.

```bash
study="$out/support"
mkdir -p "$study"
python3 -B tools/eval-loop/support_training.py "$runtime" "$study/movement" \
  "$out/lanes/motion.json" "$out/direction/direction.json"
python3 -B tools/eval-loop/compare_motion.py "$out/lanes/motion.json" \
  "$study/movement/motion.json" "$study/orders.json" \
  "$out/archive.json" "$out/transfer.json" --orders-only
python3 -B tools/eval-loop/rally_results.py "$out/rally-quiet.pb" \
  "$study/movement/motion.json" "$study/movement/direction.json" \
  "$out"/rally-quiet/*.json > "$study/votes.json"
```

The added inputs describe local counts, approximate unit value, and the
orders and travel of allies more than four and at most twelve tiles away.
That ring includes allies on every side. Approach is relative to the
actor's current position. An order through the fight counts as approaching
even if the destination lies beyond the actor. No future arrival time is
available. Pro tracker positions can be sparse and include unseen enemies.
The replay and duel movement history uses the preceding 240-loop sample
when available. The rally fixture can use the initial ally positions at
shorter intervals. Remove --orders-only to also compare arrival predictions.
A match to a logged bot command does not establish that it was the right play.

### Would pulling the most endangered defender save the team?

Train a second model to predict an opponent-credited death in the next
90 loops at contact. Keep the future tracker evidence out of the inputs.
Exclude ambiguous removals such as ownership changes. The masked control
uses the same initialization with the additional features zeroed. Separate
the effects of the pro estimate and current health, shields and damage over
the past 16 loops. Calibration excludes every scenario ID in the test set.
The within-type score averages over observations with both deaths and
survivors of one type. For each observation, measure how often a later
casualty ranks above a survivor, giving half credit to tied predictions.

```bash
python3 -B tools/eval-loop/support_risk.py "$runtime" "$study/risk"
python3 -B tools/eval-loop/risk_drills.py "$study/risk" "$study/calibration.json" \
  --calibrate-on "$out/archive.json" "$out/transfer.json"
mkdir "$study/pull" || exit 1
for capture in "$out"/rally-quiet/*.json; do
  python3 -B tools/eval-loop/risk_pull.py "$home" "$out/trial-dispatch" \
    "$out/rally-quiet.pb" "$study/risk/support.json" "$study/calibration.json" \
    "$capture" "$study/pull/$(basename "$capture")" || exit 1
done
python3 -B tools/eval-loop/risk_pull_results.py "$out/rally-quiet" "$study/pull" \
  > "$study/withdrawals.json"
```

The branching test reuses the unmodified hold trial until the first
disagreement with at least two defenders alive, all in contact, and some
damage. Break equal health ties by stable tag order. Each alternative sends
one unit to the same meeting point and repeats in reverse order. Count
unchanged decisions separately. Compare losses of the selected actor and
the entire group in the next 90 loops, excluding earlier deaths. Also check
cumulative losses, clears and depot damage at loop 640. Predicting a likely
death and preventing a bad trade are separate tests.

### Does taking one short step help?

Repeat the branching test above with `--max-step 1.5` on risk_pull.py
to keep the same decision time but shorten the move toward the reserves.
SC2 rounds the destination to its coordinate grid. Use a fresh output
directory for each variant. Score each one with risk_pull_results.py.

For a separate test, add `--on-reload`. At the first eligible observation,
restrict both policies to damaged defenders with more than 5.5 loops of
weapon cooldown. Keep starts where both select the same unit. In that
case the drill executes the identical action twice for reproducibility
and reports one shared result. Check `agreements` before crediting the
model. The trigger time can differ from the disagreement test.

Compare the model pick with the rest of the team in every arm, including
when the health rule moved someone else. Sum positive drops in observed
health plus shields over the next 90 loops. Increases in cooldown estimate
shots fired. Four-loop samples can miss changes between observations.
These measurements cannot identify who targeted the actor. Check fresh
starts and the final objective before adopting a withdrawal rule.

### Can a small step change enemy targets without missing a shot?

Use a rally capture and its exact dispatcher and catalog. The first test with a
single enemy march at the start let the computer send units home before contact.
Instead keep the captured opening. For both arms pause scripted enemy orders from
the decision through the next 16 loops. The computer can still choose its own
orders. Compare enemy targets at the decision and every four loops afterward.

```sh
python3 -B tools/eval-loop/retarget_step.py "$home" "$out/trial-dispatch" \
  "$out/rally-quiet.pb" "$study/risk/support.json" "$study/calibration.json" \
  "$capture" "$study/step-01" --distance 0.75
```

Choose a damaged reloading actor from the original player view. Move away from
the nearest enemy and attack-move back to the original spot after four or eight
loops. The distance argument controls the destination, not actual displacement.
The drill repeats both arms in reverse, saves both replays and checks enemy
positions against live observations. Use the opposing replay only for scoring.
Count an attacker once if it targeted the actor at the decision and targeted
another teammate within 16 loops while the actor was alive. Read `next_shot`
as the first observed weapon cooldown increase. Compare both shots and team
casualties. Moving enemy fire to an ally can make the trade worse.

### Does recent command history improve forecasts?

Use the existing support networks trained on the same games as the control.
The additional inputs cover selection size, recency, frequency, repeated orders
and order type over the preceding 240 loops. The model still scores next order
type only when an order label exists. A missing label can mean no command or
incomplete evidence. Keep order, direction and arrival results separate.

```sh
python3 -B tools/eval-loop/support_training.py "$runtime" "$study/history" \
  "$study/movement/motion.json" "$study/movement/direction.json" --history
python3 -B tools/eval-loop/pro_advisor_drills.py "$runtime/pro-advisor" \
  "$study/history-drills.json" "$trial/fronts/"*.json \
  --observed --motion "$study/history/motion.json"
```

Compare models on identical samples and count wins and losses per replay.
Use a separate set of maps or tournaments for final transfer checks. For
arrivals include the fraction that stayed in the original zone. For targeting
include an estimate of the units that could reach firing range, the rest of
the squad's orders and likely friendly damage around each candidate.

### How often does a splash weapon kill allies?

```sh
python3 -B tools/eval-loop/pro_splash.py "$runtime" "$study/pro-splash.json"
```

This reads indexed professional matches with tracker and command data. Each
incident groups deaths credited to the same actor on the same loop. The unit
type identifies the source. It cannot identify a specific spell or prove
intent. Mixed incidents include deaths on both sides. The denominator excludes
shots without kills. Compare matchups separately. Recent direct orders use a
45-loop lookback. A selected group can include a Tank that did not fire.

For direct orders involving deployed Tanks, inspect `alternatives` separately.
Compare a sampled target with units of the same type within six tiles of it.
Keep cases where only some candidates have sampled allied ground units within
1.5 tiles. Use positions at most 45 loops old and count each chosen target
once per side and sampling interval. This is a proximity proxy. Sparse positions
cannot establish line of sight, weapon readiness or actual blast radius.

### Can the force reach a protected gun?

Build the trial with `cargo build --release --locked --manifest-path crates/mothman/Cargo.toml --features screened-assault --bin matchplay`.
Freeze the resulting executable separately. Run the Magannatha cases above
with `--shadow "$live"` and repeat both overlapping defenses. Normal builds
omit this experiment. The policy estimates time to reach a firing position and
time to kill a stationary weapon before redirecting a group off an unarmed
building. SC2 chooses the actual route. The estimate omits congestion and
splash. Recheck assumptions when a second gun arrives.

The first contact report tracks 240 loops from the first enemy Tank report.
The lowest observed health can miss the killing blow. Verify deaths from the
tracker. A retarget counts a later accepted attack by the same unit against a
different target while the original gun is still reported alive. It excludes
queued follow-ups and interrupted sequences. The study can record guns firing
through fog. Only the player controller's visibility check permits a direct
target order.

## What follows a direct target order?

Use the full pro command streams. A filtered list of attacks can turn an
intervening spell or an unreadable selection into apparent silence. The
extractor joins the existing decisions index, tracker pairs and command
inventory used by map_orders.py to the route-0722 event cache by replay
digest. The output file must be new. Reuse it until the input games or
label rules change. Run from tools/eval-loop with the arena Python path.

```bash
runtime="$HOME/sc2-local-arena/eval-loop/runtime"
checks="$runtime/checks"
out="$checks/order-study"
mkdir -p "$out"
python3 -B order_sequence.py "$runtime" "$out/pro.gz"
python3 -B sequence_advisor.py "$runtime" "$out/pro.gz" "$out" \
  --archive "$checks/medivac-0056/archive.json" \
  --drills "$checks/step-0916"/{fronts,repeat}/*.json
```

Each example starts at an explicit enemy target. Count a group once. The
first subsequent order to any surviving eligible member within 16 loops
determines the label. A repeat names the same target. A switch names another
living enemy. Quiet means no such command through the full window. The
other labels are move, attack-move, hold and Blink. Missing selections,
unclassified follow-ups, ambiguous same-loop replacements, deaths that end
the opportunity and truncated silent windows are excluded. Review the
exclusion counts in the extractor output. They can bias which fights remain.
Queued orders and compressed target updates can appear in these sequences.
Neither a command nor silence proves what a weapon did.

The current model sees the matchup, eligible unit type, target type and
selection features. Mark groups with multiple eligible unit types as mixed.
Inspect which member actually received the next order before assigning
individual credit. History adds up to seven preceding orders that share
recipients within 240 loops. Timing counts recent commands, same-target
orders and moves over 4, 16 and 48 loops. All three average three training
seeds. Only pro training games supply weights and vocabulary. Both sides
of a replay stay together. The map check refits without Alcyone, Oceanborn
or Site Delta and scores only validation games on those map families.

Read validation.json for per-matchup counts, confusion matrices, probability
errors and paired game changes. Check the quiet and switch scores separately.
Archive and drill scores measure agreement with accepted bot commands.
The coverage rows show the number of training games for the same matchup,
unit and target. This does not guarantee similar terrain or threats.

The two review files list disagreements with at least one training game,
sorted by game support then the difference in predicted probabilities.
Look up the tick in the linked capture. Verify overlap, weapon readiness,
incoming fire, target visibility and whether the existing order still held.
Try keeping the current order, changing targets or stepping during reload
from the same start. Measure shots, survival and damage to the whole group.
Check a different response and a different map before changing a controller.

For each repeat, compare the full sets of selected tags. The repeats and
training_repeats tables distinguish identical selections, strict subsets
and orders that add any recipient, including partial regrouping. These are
outcomes only. A group can repeat a target to bring more units into focus
fire. A new recipient might already have that order from another selection.
Check the observed order on each recipient before calling the input wasted.

## Should a group reissue an attack to units already on target?

Use the scheduled formation setup above with an Acropolis capture. Set
`arena` to its arena.json and choose the enemy attack point for that
formation. The example point below is the center of the initial defenders
in the tank and Marine drill against Roaches and Zerglings. Both armies
must be fully visible at the start. Run from the repository root.

```bash
home="$HOME/sc2-local-arena/sc2-host"
out="$HOME/sc2-local-arena/eval-loop/runtime/checks/recipient-study"
mkdir -p "$out"
export CARGO_TARGET_DIR="$HOME/sc2-local-arena/eval-loop/runtime/cargo-shared"
cargo build --release --locked --manifest-path crates/mothman/Cargo.toml --bin dispatch
cp "$CARGO_TARGET_DIR/release/dispatch" "$out/dispatch"
python3 -B tools/eval-loop/scheduled_formation.py "$home" "$arena" \
  "$out/dispatch" "$out/tanks.json" --recipients --press 76.23125 87.90595703125 \
  --seed 7101 --caps 540 260 900
python3 -B tools/eval-loop/recipient_exchange.py "$out/results.json" "$out/tanks.json"
```

Change the seed, enemy offset or attack point one at a time. Give each run
a distinct file. Pass all the resulting paths to recipient_exchange.py.
The three policies run forward and in reverse. The harness requires exact
repeats. Hold uses the normal controller. First applies the filter during
the first step containing an overlapping target order. All applies it on
every step. The filter leaves each existing attack in place and sends the
order to the remaining recipients. This can preserve queued work too.
All three use the same Rust dispatcher, scheduler caps and SC2 receipts.

The comparison checks initial state, sampled positions, orders, health,
cooldowns and earlier commands through the first intervention. It rejects
unrelated command changes on that step. Inputs for training are confined
to the features field. The omitted tags link to the trace for review.
Group changes in health and shields, deaths, kills and cooldown rises are
outcomes at 16 loops, 48 loops and the end of the fight. Net is enemy
durability lost minus allied durability lost. A missing net means the
evidence is incomplete. A cooldown rise estimates firing within the sample
interval and does not prove damage. The first and all arms may diverge
after the decision even when the next shot appears on the same sample.

For a learning study, keep every seed and variant of a formation together.
Score the first intervention separately from continuous filtering. The
latter measures a whole policy and cannot label a single actor's choice.
Count each fight once even when several recipients share the intervention.

Use `--warmup 16` with `--recipients` to leave the first 16 loops unchanged
in every arm. This allows observations before the choice. Neighbor positions
and movement use the line to the target as the forward axis. Motion and
durability changes refer to the previous four loops. Missing history stays
unknown. The comparison does not use enemy order or cooldown fields.

With at least two distinct source formations, run a small outcome baseline
on the saved examples. It estimates the change in net durability from
omitting repeats on the first overlapping step only.

```bash
python3 -B tools/eval-loop/recipient_value.py "$out/results.json" "$out/value.json"
```

The ridge regression leaves out one entire source capture at a time.
Training, standardization and scoring weight each capture equally.
Use one source capture per distinct formation. Avoid supplying copies or
other captures of the same setup. Compare model_mae with zero_mae, the
mean absolute error of predicting no difference. Lower is better.
The two policy scores are average changes relative to Hold. Positive
values favor the intervention. Compare them at every horizon. Missing
outcomes are excluded and counted. A favorable average on a few families
of fights needs more independent formations before use in play.

## Repair and compare replay selections

The pro sequence decoder applies partial removal masks to ascending full
unit tags. SC2 packs masks in 32-bit words. The header lengths for a
selection change and a control group recall differ. They require separate
alignment when reconstructing the byte that crosses each word boundary.
The recorded follow-up edits also remove stolen tags from their old groups.
Applying that change twice can silently select the wrong unit.

Run from the checkout root. Use a fresh output directory. These commands
compare with the original Dec 25 study and load its two decoder files for
the historical index. Generate future indexes alongside each new extract.

```bash
runtime="$HOME/sc2-local-arena/eval-loop/runtime"
checks="$runtime/checks"
out="$checks/selection-study"
mkdir -p "$out/before"
export PYTHONPATH="$HOME/sc2-local-arena/pylibs:$PWD/tools/eval-loop:$PWD/tools"
jj file show -r 9ed23c0d tools/eval-loop/volley_timing.py > "$out/before/volley_timing.py"
jj file show -r 9ed23c0d tools/eval-loop/choice_contacts.py > "$out/before/choice_contacts.py"
PYTHONPATH="$out/before:$PYTHONPATH" python3 -B -m sequence_comparison index "$runtime" "$out/before.gz"
python3 -B -m sequence_comparison index "$runtime" "$out/after.gz"
python3 -B -m order_sequence "$runtime" "$out/final.gz"
python3 -B -m sequence_advisor "$runtime" "$out/final.gz" "$out/final" \
  --archive "$checks/medivac-0056/archive.json" --drills "$checks/step-0916"/{fronts,repeat}/*.json
python3 -B -m sequence_comparison compare \
  --before "$checks/sequence-1000/orders.gz" "$out/before.gz" "$checks/sequence-1000/verified/model.json" \
  --after "$out/final.gz" "$out/after.gz" "$out/final/model.json" > "$out/comparison.json"
```

The comparison matches a unique direct command by replay, player, loop,
victim tag, selected tags, unit types and outcome. The original and
corrected cohorts share these commands but use each decoder's own history.
The identical-input subset also requires unchanged history. Compare the old
weights (`current`) to `retrained` on the same rows. Lower change Brier
scores indicate better probability estimates.

On Dec 25 all 4,035 original validation examples matched. Correct forecasts
rose from 2,006 to 2,025 after restoring command histories. Retraining kept
that count and improved predictions on additional examples from 3,237 to
3,399 of 7,263. A decoded selection still cannot prove execution. Of
72,572 direct commands, 453 lacked a living actor in the tracker on that
loop. Keep eligibility checks and use a fresh tournament before promotion.

## Learn reload decisions from paired SC2 fights

The training question is whether a reloading attacker should continue its order, step back one body diameter or switch to a different enemy already within nominal weapon reach. Choose the eligible actor with the lowest fraction of health and shields remaining. Preserve queues. Only the selected actor leaves group planning for that observation. The Rust scheduler still arbitrates the order. Compare the original controller separately because it may also redirect that actor.

Run from the repository root with an unused output path. The archive points to captured duels on this host. Preserve the binaries, test IDs, model digest, receipts and excluded runs outside the checkout.

```bash
arena="$HOME/sc2-local-arena"
runtime="$arena/eval-loop/runtime"
archive="$runtime/checks/medivac-0056/archive.json"
out="$runtime/checks/reload-study"
mkdir -p "$out"
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$arena/pylibs"
export OPENBLAS_NUM_THREADS=1
export CARGO_TARGET_DIR="$runtime/cargo-shared"
cargo build --release --locked --manifest-path crates/mothman/Cargo.toml --bin dispatch
cp "$CARGO_TARGET_DIR/release/dispatch" "$out/dispatch"
python3 -B -m action_study "$out/sources.json" --archive "$archive"
python3 -B -m action_batch "$arena/sc2-host" "$out/dispatch" "$out/sources.json" "$out/train" --two-step --jobs 4
python3 -B -m recipient_policy "$out/train/examples.json" "$out/first" --context --weapons
python3 -B -m recipient_q "$out/train/examples.json" "$out/q"
sha256sum "$out/first/policy.json" > "$out/frozen.sha256"
```

The first fully observed capture per scenario supplies positions and unit types. SC2 supplies the new game's health, upgrades and orders. The enemy follows a scripted approach. All branches restart on Acropolis and replay in reverse order. The study rejects mismatched prefixes, suppressed interventions, changes to unrelated actors at the intervention or disagreements between repeats. See receipts.json for exclusions. A command receipt proves acceptance. Inspect the trace to see whether the actor traveled, fired or took damage.

Features include target-relative positions, angular coverage, wing depth, nearby threats, attack range margins and 32 loops of history. Three candidate escape directions use the static pathing grid and observed hulls. Only the straight backstep is tested here. A static opening cannot predict moving blockers. Use the pre-command view for inference. A death, cooldown rise or later target choice is an outcome.

The first model estimates action effects and trains a contextual bandit from the measured alternatives. The two-step model backs up the estimated value of another eligible decision at least 12 loops later. A second decision can concern a different actor. An absent opportunity follows the default controller. Only the terminal gain counts. Leave whole source groups out, including alternate windows from a shared replay. Discard horizons with incomplete durability evidence in any required branch.

### Transfer to different compositions

Use a unit data response from the same SC2 build. For this archive, select the first available captured duel to supply it. Check the recorded digest before scoring. The new fixtures use mirrored ranks on common ground, without the catalog's upgrades or spell setup. They test transfer across army compositions. They cannot establish the original scenario's result.

```bash
python3 -B - "$out" <<'PY'
import json, sys
from pathlib import Path
from guard_focus import load_capture
out = Path(sys.argv[1])
first = next(iter(json.loads((out / "sources.json").read_bytes()).values()))
wire, _, _ = load_capture(Path(first), 4)
(out / "data.pb").write_bytes((wire / "data.pb").read_bytes())
PY
python3 -B -m action_catalog "$archive" tools/arena-scenarios.json "$out/data.pb" "$out/new.json"
python3 -B -m action_batch "$arena/sc2-host" "$out/dispatch" "$out/new.json" "$out/test" --controller --jobs 4
read -r digest rest < "$out/frozen.sha256"
python3 -B -m recipient_transfer "$out/first/policy.json" "$out/test/examples.json" "$out/transfer.json" --sha256 "$digest"
```

On Dec 25 the first and two-step studies reproduced each initial decision and outcome across 32 starts. Four starts lacked complete final durability. On the 25 remaining source groups, choosing by estimated gain averaged +23.95 net health and shields against the controller. Two-step fitted Q averaged +13.88 and the best fixed pair chosen on the training folds averaged +26.45. The second intervention helped three source groups and hurt eleven.

The frozen first-decision model scored -2.65 against the controller on 27 fully measured fresh compositions. The greedy bandit scored -6.12. Both medians were zero. Costs use the catalog prices of confirmed deaths and omit mining and production. Keep both policies advisory. Inspect congested retreats with blocked movement and lost firing range on fresh layouts before another promotion decision.

## When a group steps between attacks

Run these commands from the repository root with a new output folder. Use
the same decoded command and interaction archives as the selection study.
The study skips extraction if the output already has orders.gz. Reuse that
cache only for the same replay set and decoder. Each new study writes its
own all.jsonl. The native drills require SC2 build 75689 and local sockets.

```bash
runtime="$HOME/sc2-local-arena/eval-loop/runtime"
out=$(mktemp -d "$runtime/checks/formation-XXXXXX")
export PYTHONPATH="$HOME/sc2-local-arena/pylibs:$PWD/tools/eval-loop:$PWD/tools"
python3 -B -m formation_orders "$runtime" "$out" > "$out/pro.json"
home="$HOME/sc2-local-arena/sc2-host"
python3 -B -m formation_drill "$home" "$out/packed"
python3 -B -m formation_drill "$home" "$out/wide" --wide
python3 -B -m formation_drill "$home" "$out/kite" --kite
for d in packed wide kite
do
  python3 -B -m formation_results "$out/$d" > "$out/$d.json"
done
```

Read the three professional samples separately.

* Direct orders measure how many original living shooters get the next
  Move command. At least one must share the attack, movement and renewed
  attack orders. Following a sequence requires each gap to be at most
  22 loops. Repeated moves do not restart the time limit.
* The local sample also covers attack-move. At least two sampled shooters
  must share all three commands. Count at most one sequence per side per
  tracker sample. Compare the movement destination from the selected
  shooters' sampled center with the nearest sampled ground opponent
  between 2 and 10 units away. Forward means within 60 degrees of the
  enemy axis, back within 60 degrees of its reverse. Across covers the rest.
  The position snapshot precedes the move by up to 16 loops. Check the
  eight-loop subset for sensitivity to stale positions.
* Separate moves require different orders to allies within six units and
  a common enemy within ten. Compare both directions to the same axis.
  The trace follows the two tags through later selections. A repeated
  joint attack can restore a shared objective after a brief split.

These are command patterns. The tracker does not establish player vision,
exact locations at issue time, path clearance, firing times or the player's
intent. Do not turn command medians into weapon timers.

Each native case compares seven orders, then repeats them in reverse.
Reject divergent prefixes or repeats. The rear shooter must move forward,
the lead shooter back, and their order along the attack axis must reverse
by the time of the renewed attack command to count an exchange. Check
again at the lead shooter's next cooldown rise. Count all team cooldown
rises and compare net health and shield damage with the unchanged attack
at 48 and 120 loops. Exclude missing outcomes from that horizon only.
The trials use scripted orders and fresh units. They test the mechanism
separately from the deployed controller.

## Compare orders under the release limits

Use the replay's own APM for comparisons with other players. It is separate
from camera movement, orders sent, and the scheduler's accounting. Inspect
peak orders in sliding five and sixty second windows. A quiet replay cannot
tell us whether the bot wanted to send another command. For that, pair the
same start under both limits and inspect omitted proposals.

Run from the repository root with the local Arena archive and SC2 installed.
The output directory must be new. The relaxed control is for local tests only.

```bash
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks"
host="$arena/sc2-host"
out=$(mktemp -d "$checks/formation-fit-XXXXXX")
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$arena/pylibs"
export CARGO_TARGET_DIR="$out/target"
python3 -B -m replay_apm --root "$arena/replay-review-867078a6" --output "$out/apm.json"
cargo build --offline --locked --manifest-path crates/mothman/Cargo.toml --bin dispatch
cp "$out/target/debug/dispatch" "$out/control"
python3 -B -m formation_trial "$host" "$out/control" "$out/control" "$out/limits" --relax-trial
cargo build --offline --locked --manifest-path crates/mothman/Cargo.toml --bin dispatch --features formation
cp "$out/target/debug/dispatch" "$out/trial"
python3 -B -m formation_trial "$host" "$out/control" "$out/trial" "$out/packed"
python3 -B -m formation_trial "$host" "$out/control" "$out/trial" "$out/wide" --wide
```

For simultaneous production and combat, run the same siege executable
on both sides. Replace the second executable and omit `--relax-trial`
when comparing two policies at the normal limits.

```bash
cargo build --offline --locked --manifest-path crates/mothman/Cargo.toml --bin siege
siege="$out/target/debug/siege"
for scenario in magannatha-frequent magannatha-late incorporeal-frequent persephone-late
do
  python3 -B -m gas_pressure "$siege" "$siege" "$out/shared" --production "$scenario" --relax-trial
done
```

The blocked frame count covers the whole instrumented interval. The longest
completed wait reports elapsed loops, start, acceptance, producer tag and
ability. It requires uninterrupted budget omissions of that tag and ability
every four loops up to acceptance. Canceled proposals still contribute to
blocked frames. The trace cannot distinguish two placements of one ability
on the same builder. Inspect the first differing order and the casualty
count after the wave before concluding that a shorter wait helped.

The formation feature is a disabled comparator. It receives the available
abilities of the actual shooters. A readiness query includes resource and
cooldown restrictions. A buff can change movement before the next shot.
An ability can be ready and still have no target in range. The experiment
covers Blink, Storm, Force Field, Fungal Growth and observed Stim. It
does not simulate every ability. Test new effects with SC2 observations.

## Learn one movement decision and verify its consequences

Keep the control executable and map fixed. Use only training replay votes.
The drill replaces routine orders once during reload. It bypasses scheduling
for the experimental movement, so it cannot establish a fairplay result.
The Rust comparator above and the Python policy below are independent.

```bash
python3 -B -m formation_learning "$host" "$out/control" "$out/train"
python3 -B -m formation_model "$out/train" --fit "$checks/weave-1233/verified/all.jsonl" > "$out/frozen.json"
python3 -B -m formation_learning "$host" "$out/control" "$out/test" --model "$out/frozen.json" --pitch 1.85 --seed 9123
python3 -B -m formation_learning "$host" "$out/control" "$out/verify" --model "$out/frozen.json" --pitch 2.2 --extra-enemies 1 --seed 4931 --compare
python3 -B -m formation_learning "$host" "$out/control" "$out/confirm" --model "$out/frozen.json" --confirm Roach ling --seed 4931 --every-loop
python3 -B -m formation_model "$out/confirm"
OPENBLAS_NUM_THREADS=1 python3 -B -m sequence_forecast "$checks/portraits-1154/final.gz" --output "$out/forecast"
```

The first policy predicts the trade from nearby training starts. The second
requires both starts to improve and professionals to favor that direction.
Confirmation includes the two selected layouts. Separate them before making
any claim about new layouts. The optional every-loop scorer keeps decisions
four loops apart and reveals survivors only after the last decision. Check
the final damage, casualties, and cooldown rises together. The separate
sequence forecast measures follow-up probabilities on reused development
games. Its accuracy cannot establish that issuing an order improves play.

### Does the player's recent behavior improve the next order forecast?

Run after sequence_forecast with the same training split and a fresh output
directory. The baseline needs the installed film model.

```bash
OPENBLAS_NUM_THREADS=1 python3 -B -m sequence_tempo \
  "$checks/portraits-1154/final.gz" "$checks/weave-1233/verified/orders.gz" \
  "$arena/eval-loop/runtime/pro-advisor/film-orders.json" \
  "$out/forecast/candidate.pt" "$out/tempo" --jobs 8
```

Check first-choice accuracy, loss, and individual target switches together.
Use `--reload "$out/tempo/candidate.pt"` with a second output directory to
check saved weights. Keep the predictor offline until a paired drill shows
better decisions. The input includes the current click, so this forecast
cannot choose that click.
