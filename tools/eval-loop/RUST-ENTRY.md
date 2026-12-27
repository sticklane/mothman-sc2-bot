# Rust entry drills

The catalog in `rust_entry.json` exercises the Mothman-PR, Mothman-TR
and Mothman-ZR ladder launchers. Each race has a separate roster with both
frozen packages. Each package plays the same scripted opponents.

## Run one pair of releases

The [scheduled comparison](SITUATION-TRAINING.md#compare-rust-releases) runs
all ten scenarios once per plan after the opening checks. To reproduce the
tactical batch alone, run this from the repository root with a new output
directory.

```bash
arena="$HOME/sc2-local-arena"
out="$arena/eval-loop/runtime/checks/rust-entry-$(date +%s%N)"
python3 -B tools/eval-loop/rust_practice.py "$out" --refresh ladder/refresh --batch 3
```

Read `comparison.json` for launcher hashes, worker kills, surviving
attackers, losses, attack orders and end reasons. Each run retains both
replays, the four-loop observations and each side's setup. These trials
compare the actual ladder launchers with synthetic opponents. The
defenders did not replay the original players' orders.

Compare the original Tanuki encounter with `entry-tanuki-full` to isolate
the Marine outside the Bunkers. Compare full with `entry-tanuki-light` to
change only the garrisons, from four to two Marines each. Their contents
are hidden from the attacker. Check the first order away, who receives it,
attacker survival and damage to the defense. The scripted SCVs can chase
the attackers, so worker kills alone are a poor measure of raid success.
Use fresh output directories for repeats. SC2 can vary movement even with
the same starting units, seed and first order.

## Stress the command limits

Use the same batch and the matching Rust dispatcher. The test reads the
captured observations and proposes a Move for a mobile unit selected in
the drill. Each side gets up to 64 proposals. The acknowledgements are
synthetic. A separate check shifts the observation clock to just before
and exactly at window expiry.

```bash
export CARGO_TARGET_DIR="$out/build"
cargo build --manifest-path crates/mothman/Cargo.toml --locked --bin dispatch
PYTHONPATH="$arena/pylibs:tools/eval-loop" PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python \
  python3 -B tools/eval-loop/entry_budget.py "$out" \
  --dispatch "$CARGO_TARGET_DIR/debug/dispatch" > "$out/entry-budget.json"
cargo test --manifest-path crates/mothman/Cargo.toml --locked --test scheduler --test scheduler_diagnostics
```

Compare the ordinary caps with an isolated one-event allowance for APM,
effective actions and the five-second burst. Refill occurs at 1,344
loops for each minute window and 112 loops for burst. The scheduler
tests cover the separate production exemption. Forwarded commands in
the original fights cannot tell us what the scheduler rejected. Use
the local match study's omissions for that question.

## Test Zerg air defense

Run this separate full-game test with two frozen Rust builds. In a new
directory outside the repository, set `control` and `candidate` to separate
arm directories. Run the following once per checkout, assigning `arm` to
the corresponding directory. Keep the binaries beside their captures.

```bash
mkdir -p "$arm"
cargo +nightly-2026-08-15 build --manifest-path crates/mothman/Cargo.toml \
  --locked --offline --release --bin siege --target x86_64-unknown-linux-musl \
  --target-dir "$arm/build"
cp "$arm/build/x86_64-unknown-linux-musl/release/siege" "$arm/siege"
```

With `arena` and `out` defined above, use the same paths on subsequent
reviews. The runner creates missing cases and validates existing ones.
Add `--review` to require saved trials and never launch a game. Use
`--cases split duo` for the two most damaging raids in the original run.
Use `--cases scouted_main scouted_natural edge` to compare early warning
with a surprise Banshee attack. Use `--cases heavy flank crossfire forward`
to test a mobile response against six Tempests.

```bash
PYTHONPATH="$PWD/tools:$PWD/tools/eval-loop:$arena/pylibs" \
  PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python \
  python3 -B tools/eval-loop/queen_defense.py "$arena" "$control" "$candidate" \
    --jobs 4 > "$out/queens.json"
```

Game 5239178 against PylonPils lost its first unit at the natural to
a Tempest about 5:09 into the game. Local seed 5239179 reproduces the
Zerg start at (175.5, 76.5) on Pylon. A built-in Protoss opponent plays
while the harness adds units at loops 6792 and 7784 in the main air
cases. The split drill adds a Banshee at the main alongside a Tempest
at the natural. The fast drill starts at 4280. Two ground controls
check the cost against Marines and Stalkers. These are variations on a
single location. Enemy decisions and vision from the replay are unknown.

The default run includes 23 cases. Seven extend play to loop 14784 to
allow a Lair, Spire and Corruptors to finish. In crossfire, later waves
attack both bases. The two scouted cases place a Banshee on the outbound
Zerglings' route at loop 4480 before the home raids at 6048 and 7840.
Check the first sighting in player vision. Spawning a flyer gives no
information to the player until it comes into view.

Compare the first changed orders, accepted Queen orders, Queen births
and locations at first contact. The contact field uses the first observed
enemy of a wave type from the arrival tick onward. Flyer kills include
all enemy units of those types, including any produced normally. Losses
use enemy kill credit. Compare them and estimated trades only through
the shared checkpoint. Read final results and end ticks separately.

Use `town_hall_losses.completed_lost` for completed bases lost in any
form. Read `air_transition` for first tech completions and confirmed
deaths of observed flyers. A flyer that vanishes into fog stays unresolved
unless the tracker records its death. Unseen attackers are outside this
count. The tracker is used only for scoring after play. Mining rates
are the latest shared samples at or before each checkpoint. Compare
collected resources separately from those rates. Compare charged APM
only when `charged_apm_at_common_endpoint` is true.

## When air units block a ground attack

Freeze two matchplay binaries and use the same raider for both. Set
`arena` to the local arena directory, `out` to a fresh check directory,
and `before`, `after`, and `raider` to absolute binary paths.

```bash
python3 -B tools/eval-loop/air_route.py "$before" "$raider" "$out/base" \
  --arena-dir "$arena" --limit 4300 --jobs 4
python3 -B tools/eval-loop/air_route.py "$after" "$raider" "$out/route" \
  --arena-dir "$arena" --limit 4300 --jobs 4 --shadow "$before"
python3 -B tools/eval-loop/air_pursuit.py "$before" "$raider" "$out/marine-base" \
  --arena-dir "$arena" --limit 6720 --jobs 4
python3 -B tools/eval-loop/air_pursuit.py "$after" "$raider" "$out/marine" \
  --arena-dir "$arena" --limit 6720 --jobs 4 --shadow "$before"
python3 -B tools/eval-loop/air_cover.py "$before" "$raider" "$out/cover-base" \
  --arena-dir "$arena" --limit 8064 --jobs 4
python3 -B tools/eval-loop/air_cover.py "$after" "$raider" "$out/cover" \
  --arena-dir "$arena" --limit 8064 --jobs 4 --shadow "$before"
```

Add `--review` to reuse completed trials without starting SC2. The shadow
gets the same observations as the candidate. Use it to locate the first
changed order. Compare the independent runs for losses, damage and actions.
Keep repeats and different limits in separate directories.

* **Air defense on Torches.** [5238095](https://aiarena.net/matches/5238095/)
  supplies the two Void Ray approaches in `south`. The drill uses injected
  Protoss units and attack moves with a scripted guest. Check the first
  Spore cooldown, the Queen's named targets, worker deaths, completed
  bases lost and miners still assigned. A construction order alone cannot
  establish that the Spore helped. `scouted` adds a visible Stargate and
  `scouted_quiet` omits the aircraft to measure the cost of a warning.
  Compare the time of first sight before attributing a response to the
  warning. Early victories can end between economy samples. Their missing
  final worker counts are null. Keep these games separate from fixed-time
  economy comparisons. Check other maps and Terran with `queen_defense.py`.

* **Roach reinforcements.** Match [5239439](https://aiarena.net/matches/5239439/)
  supplied five positions and a Banshee interception on Incorporeal. The
  fixture shifts the encounter 5,080 loops earlier. The Banshees start
  uncloaked and use automatic targeting. Count the five new Roaches
  separately. Two often defend at home. Arrival means coming within five
  map units of the ground objective at least once. Check both Starports
  and the whole team's losses. An unseen Starport has unknown health.
  Use `--limit 4048` for early damage and `--limit 4704` for follow-through.
  Only the longer trial accepts a confirmed early game result.
* **Marine pursuit.** Match [5238099](https://aiarena.net/matches/5238099/)
  inspired the Torches front. The city, timing and kiting are scripted.
  Compare `cross`, `double`, `release` and `still` with the ground controls.
  An accepted target order gives the recipient and distance. It does not
  establish a shot. Check sampled health plus shields, Marine losses and
  which production buildings survived. Neither fixture recreates a rated game.

## Test mineral line defense

Use the two frozen `siege` builds above. These Pylon trials compare a
warning at the natural with a surprise attack on an outer line. The
Protoss computer plays throughout. In `quiet` the last-step Banshee stays
outside vision, so ground attacks can still cause losses. Check deaths
credited to Banshees, total SCV deaths, completed bases lost, mining and
estimated trade through the common cutoff. Add `--review` to use saved
trials only.

```bash
export PYTHONPATH="$PWD/tools:$PWD/tools/eval-loop:$arena/pylibs"
export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python
mkdir -p "$out"
python3 -B tools/eval-loop/queen_defense.py "$arena" "$control" "$candidate" \
  --race Terran --jobs 3 > "$out/terran-air.json"
```

To isolate the evacuation decision, build `matchplay` in each checkout
using the same Cargo command above with `--bin matchplay` in place of
`--bin siege`. In the candidate checkout also add `--bin raider`. Copy
each binary from the release directory beside its own `siege`. Both arms
use the same candidate raider, which supports Banshees.

```bash
cases=(air solo pair flank mixed side thin guard both two screen reserve)
python3 -B tools/eval-loop/line_pressure.py "$control/matchplay" \
  "$candidate/raider" "$out/before" --arena-dir "$arena" --jobs 3 \
  --limit 2016 --cases "${cases[@]}" > "$out/before.jsonl"
python3 -B tools/eval-loop/line_pressure.py "$candidate/matchplay" \
  "$candidate/raider" "$out/after" --arena-dir "$arena" --jobs 3 \
  --limit 2016 --shadow "$control/matchplay" \
  --cases "${cases[@]}" > "$out/after.jsonl"
```

Use new directories for repeats or add `--review` to score existing
captures. The shorter cutoffs are 896 and 1408 loops. The full case list
also includes `far` and `held`. Each SC2 trial adds three Command Centers
on Persephone. The scorer verifies that 16 SCVs at each of two lines
had return orders before the raid. The other base offers refuge. The
simultaneous waves start near different lines and share a northern
attack-move destination. The scenario has no cloak or upgrades.

`first_change` compares orders on the candidate's observations. Follow
the original 32 tags for survival. A return order near another hall
does not confirm a deposit. Read collected minerals separately. Kill
credit includes replacement SCVs. A low death count can mask lost
bases or abandoned production, so compare the whole trial and repeat
variable cases.

### Can miners escape a moving ground force?

Use the paired commands above with a cutoff of 1408 and this case list.
Run twice in fresh directories. The original `side` attack starts at
y = 59. The offsets move only the two enemy groups. SC2 resolves their
spawn positions near a ridge, so some approaches split the Zerglings
and Roaches between the two lines.

```bash
cases=(turn-{54..58} side turn-{60..63})
```

Check `first_change` and the first defensive gather on each line. A
worker can reach another base and still die in pursuit. For the 16
original miners at each line, the two loss counts
`lost_after_near_receiving_hall` and `lost_without_near_receiving_hall`
plus `original_survivors` must sum to 16. A visit requires a sample
more than 15 units from the origin and within 10 of a different
grounded starting hall. A worker passing by can count. The subset
`lost_after_targeting_nearby_receiving_hall` also requires an order
targeting that hall. Compare all SCV deaths and income separately.
Extend the cutoff to 2016 to check for later losses, pairing each
scenario again at that cutoff.

### Can workers defend the line against a concentrated attack?

In [5238463](https://aiarena.net/matches/5238463/) two Drones appeared
first. A second group of 13 then killed 14 Probes before the first Zealot
finished. Start each Drone near its first visible position in the Protoss
view. The two groups are independent so removing the scouts leaves the
main attack on its original schedule.

```sh
python3 -B tools/eval-loop/probe_defense.py "$base" "$raider" "$out/base" \
  --arena-dir "$arena" --jobs 3
python3 -B tools/eval-loop/probe_defense.py "$candidate" "$raider" "$out/new" \
  --arena-dir "$arena" --shadow "$base" --jobs 3
```

Use the same raider on both sides. Add `--review` to check saved runs.
The shared group chooses a visible worker near the destination. In the
nearest group each Drone chooses a nearby worker. Both keep an acquired
target until it is lost. Compare these attacks with scouts alone and an
attack-move. Both groups can concentrate on one target even when that
target is hard to reach. The score `peak_focus` counts distinct attackers
ordered onto the same unit in one observation. It cannot measure hits or
how long the target stayed selected. The recorded opponent also switched
between gathering and attacking. That movement is absent from this drill.

Repeat in fresh directories with `--limit 4032` to check mining at three
minutes. Report assigned workers, minerals, first Zealot and both sides'
losses. For a different map and each defending race use
`worker_intrusion.py --race Protoss` with the same positional arguments,
then repeat with Terran and Zerg. The cases `line main side` vary the
approach. The remaining cases check small attacks and scouting.

### Did the intruder actually hit a worker and move away?

```sh
python3 -B tools/eval-loop/worker_intrusion.py "$base" "$raider" "$out/contact" \
  --arena-dir "$arena" --race Protoss --torches --limit 2688 --jobs 2 \
  --cases drone pass contact hit-walk
```

Repeat with `--standard` and each race in fresh directories. The last
two cases isolate one Drone from 5238463. Both keep targeting workers.
In `hit-walk` a cooldown rise in melee triggers a mineral order and a
return attack 12 loops later. The replay switched to a Gateway. This
variant isolates the movement. Require a nearby drop in the targeted
worker's health plus shields, movement toward the patch, and both
orders active on their intended targets. Treat the drop as correlated
evidence within four loops. The separate step-away measurement checks
separation from the victim.

Inspect `contact.first_hit.site` before comparing pulls. A matching
`victim_build_order` links the victim to the nearby hall's placement.
Compare those builders separately from workers at an established base.
For defenders, check recovery by worker tag. Seeing a Gather target
and then a hall target suggests a return trip. Only credit actual
deposits from the economy measurements.

For a started expansion, repeat this command for Protoss and Terran.
Use separate output directories for each race and build.

```sh
python3 -B tools/eval-loop/worker_intrusion.py "$base" "$raider" "$out/foundation-P" \
  --arena-dir "$arena" --race Protoss --standard --torches --limit 4704 --jobs 2 \
  --cases foundation foundation-walk foundation-pass
```

Check `builder` for the original worker tag, damage, clearance, replacement
orders and completion at the same site. The passing scout controls for
unnecessary responses. In the walking case, reject an attempt if the
guest never moved toward its patch. A threatened SCV can Halt construction
before gathering. The existing recovery controller assigns a replacement.
These orders use the normal arbitration and command budget.
The Dec 27 trial saved four of four attacked builders and completed
their structures. The control lost four builders. One invalid attacking
walk was repeated. Neither passing scout changed the response.

### Can the first wave fight together at home?

Replay starts [pylon](https://aiarena.net/matches/5238528/),
[north](https://aiarena.net/matches/5239429/) and
[south](https://aiarena.net/matches/5239191/) cover two Terran rush
losses and one win. Each attacker enters near its first visible position
at the next four-loop observation. The defending bot builds its army
normally. These drills reconstruct the attack without the enemy proxy
base, earlier vision or the opponent's original decisions.

```sh
for site in pylon north south; do
  python3 -B tools/eval-loop/ramp_defense.py "$site" "$base" "$raider" \
    "$out/base-$site" --arena-dir "$arena" --limit 4480 --jobs 3 \
    --cases combat worker advance early late
  python3 -B tools/eval-loop/ramp_defense.py "$site" "$candidate" "$raider" \
    "$out/new-$site" --arena-dir "$arena" --limit 4480 --jobs 3 \
    --shadow "$base" --cases combat worker advance early late
done
```

Use the same new raider for both sides of each comparison. For controls,
use separate directories, `--limit 4032` and `--cases zealots probes scout`.
Add `--review` to check existing recordings. The first two mixed cases
direct enemy Probes at fighting units or workers. The other three
attack-move on the recorded schedule or 128 loops earlier or later.

Check deaths of both types of attackers against the arrival list, then
compare defender losses, surviving miners and minerals collected. A clear
can still leave no economy. Before the first Marine death, count distinct
Marines with a rising cooldown. This estimates how many fired. A repeated
target order can add recipients without adding shots. Review each failed
pair separately and rerun both arms in new directories.

### Can defenders regroup after losing vision of an expansion?

Use the starting locations from [5238515](https://aiarena.net/matches/5238515/)
and [5238454](https://aiarena.net/matches/5238454/). The guest sends a
scripted Drone pull followed by Zergling reinforcements. These are
reconstructions. The defender plays its standard Zerg opening under fog.

```sh
for map in torches ultra; do
  python3 -B tools/eval-loop/pull_defense.py "$map" "$base" "$raider" \
    "$out/base-$map" --arena-dir "$arena" --jobs 3 --cases mass fast late
  python3 -B tools/eval-loop/pull_defense.py "$map" "$candidate" "$raider" \
    "$out/trial-$map" --arena-dir "$arena" --jobs 3 --cases mass fast late \
    --shadow "$base"
done
```

Give each run a fresh directory. Repeat a command with `--review` to
validate the recording. Omit `--cases` to include lighter attacks, a
single scout, pure Zerglings and no pressure. Set `--limit 5376` on
both sides to check the fourth minute. Only compare complete pairs
with the same start and attack. Count losses and surviving attackers
by tag. Check natural cancellation, surviving workers and mineral
assignments separately. A win may end before the final mining sample.

### Can the group finish the fight it started?

Use the same Pylon AIE map, raider and game length in each pair. Give
each run a fresh directory. The first drill recreates the approach
to Bastok's natural in [5239786](https://aiarena.net/matches/5239786/).
The second uses the proxy Cannon sites from
[5239187](https://aiarena.net/matches/5239187/). The raider scripts
the defense. SC2 resolves movement and combat.

```bash
for drill in natural_contact proxy_contact
do
    limit=536
    if [ "$drill" = proxy_contact ]; then limit=8064; fi
    args=(--arena-dir "$arena" --jobs 2 --limit "$limit")
    script="tools/eval-loop/$drill.py"
    python3 -B "$script" "$base" "$raider" "$out/$drill-before" "${args[@]}"
    python3 -B "$script" "$candidate" "$raider" "$out/$drill-after" "${args[@]}" --shadow "$base"
done
```

Repeat either command with `--review` to verify and rescore the saved
games. Compare `east` with `east-workers` to isolate the effect of
five SCVs screening nine Marines. The closer and heavier reinforcements
are separate cases. Check which orders changed, who died first and
whether the attackers still trade well against kiting Marines.

For the proxy, check the first visible Cannon, first observed damage,
casualties, workers, charged actions and time to clear **all** sites.
Damage while a Cannon is visible does not identify the weapon. The
shorter 5600-loop cutoff can hide delayed losses and repeated entries.
Keep the lone and paired Cannon cases to catch unnecessary retreats.

### When is it safe to replace workers?

Use the same frozen raider, map and limit in both arms. Supply paths
to the two builds, the raider, the local arena and a fresh output
directory. Repeat with `--race Protoss` or `--race Zerg`. Add `--rush`
on both runs to test a rush profile.

```bash
args=(--race Terran --cases turn-58 turn-55 side --limit 1408 --jobs 3 --arena-dir "$arena")
python3 -B tools/eval-loop/worker_replacements.py "$control/matchplay" \
  "$guest/raider" "$out/control" "${args[@]}"
python3 -B tools/eval-loop/worker_replacements.py "$candidate/matchplay" \
  "$guest/raider" "$out/candidate" --shadow "$control/matchplay" "${args[@]}"
```

`threatened_train_commands` counts accepted worker orders with at least
two scripted attackers within 11.5 units of the producer, including
larvae for Drones. Use `threatened_train_evidence` to locate the order.
Check births in the replay separately. The bot uses firing reach,
movement and local defense to judge danger. It defers new workers
there only while a safer completed base exists.

Compare `worker_losses_by_site` with the original miners' survival,
completed halls lost, mineral assignments and minerals collected.
A replacement can lead attackers back to the main. Check the path
of the attackers before the first changed command. The same raid
can split differently before the bot changes any order.

### Where do the miners go when a Command Center lifts?

Run the paired commands above at 1408 loops with the same two working
lines, the same empty western base and two or four Banshees attacking
from each direction.

```bash
cases=(exit-{nw,n,ne,e}-{2,4} exit-north)
```

The extra northern start shifts the attack three tiles west of
`exit-n-2`. It exposed a case where SCVs counted as defenders against
air units. Compare the first differing request, the actual lift order
and the miners' gather orders. The first difference may be the query
for available abilities. Read `hall_recovery` for the original hall.

Run the same commands again at 2464 loops in fresh directories after
changing the array with `cases=("${cases[@]/%/-rescue}")`. A squad
of 30 Marines arrives at loop 1416. Check landing, mineral assignments
and `scv_births_after_last_landing`. This field lists the tracker loops
of SCVs born at that exact producer after it landed. Also compare SCV deaths
and minerals at the same cutoff.

Both evacuation drills report `mineral_jobs` at the final observation.
Incoming workers reserve jobs, so they count toward assignments above
ideal and reduce vacancies. The count present within ideal excludes
workers still traveling and caps each line at its ideal. These are
mineral orders. Use collected minerals to measure income. A missing
final checkpoint leaves the job counts unavailable.

### Can guards protect miners while the other base is fighting?

Use the same two `line_pressure.py` commands above with a cutoff of
896 loops and these opt-in cases. Keep the original raider constant.

```bash
cases=(roach-north roach-south roach-both bane-north bane-roach)
cases+=("${cases[@]/%/-24}")
```

The script adds 13 Marines at the north line at loop 80. The suffix
changes this to 24. They have 220 loops to move before the attack.
Both lines start with 16 working SCVs. These are later expansion
defenses with the original base and a refuge also present. The
Banelings start on the ground. There is no transport or cargo.

Read `ground_response` alongside `hall_recovery`. A valid raid needs
an accepted destination for each attacker and a sighting near the
intended line within 12 loops of spawning. Sending attackers around
the west cliff can route both groups through the southern base.
Check the original reserve tags at spawn, the first accepted command
and the first weapon cooldown increase near each group. That increase
cannot identify the target. A missing final assignment after an early
game end stays unknown. Compare income and APM at equal cutoffs.

For a new candidate, test the single raid before adding the second
front. Compare which guards actually leave, including troops shared by
two perimeters. A faster arrival can still cost more defenders. Keep
the Roach-only control to catch changes unrelated to explosive contact.

### Can local guards stop an incoming drop?

Use the current scripted guest in both arms. The defender only sees
the aircraft and any troops that emerge. The guest records the roster
aboard its own transport. Use a fresh output directory for each trial.

```bash
for approach in west south east; do
  python3 -B tools/eval-loop/flight_drill.py "$control/matchplay" \
    "$candidate/raider" "$out/before-$approach" --arena-dir "$arena" \
    --approach "$approach" --jobs 4 > "$out/before-$approach.jsonl"
  python3 -B tools/eval-loop/flight_drill.py "$candidate/matchplay" \
    "$candidate/raider" "$out/after-$approach" --arena-dir "$arena" \
    --approach "$approach" --jobs 4 --shadow "$control/matchplay" \
    > "$out/after-$approach.jsonl"
done
```

Start with `--approach west --cases rear rear-empty rear-flyby rear-two`.
These separate the actual drop, the same approach without cargo, a
loaded transport passing the line and a simultaneous Roach attack
at the other base. The defender cannot see enemy cargo. Check that the
first changed command keeps any existing shots and goes to nearby
guards with anti-air weapons. The east approach tests guards already
between the aircraft and the miners.

The full run covers 30 loaded drops and four controls on Persephone.
It uses an unupgraded transport Overlord carrying Banelings, a Medivac
carrying Marines or a Warp Prism carrying Zealots. The Overlord is
slower than the one in game 5239785. Compare first observed damage,
landed tags and deaths aboard separately. A ship can die after
unloading. Add `--review` to recheck existing runs against original
binary hashes and the replay tracker. Check both lines for worker
losses, continued mining, guard survival and charged actions.

### Protect the builder and keep the main accessible

Use the frozen `matchplay` executables and the same frozen `raider` for
both arms. When reusing a baseline, keep its guest executable as well.
This TvT drill starts with the standard Terran economy, expansion and
support policy. SC2 plays the entire opening. The guest adds Reapers
without giving the defender any free units.

```bash
for seed in 789 790 791 792 793; do
  mode=()
  if [ "$seed" -ge 792 ]; then mode=(--reinforced); fi
  python3 -B tools/eval-loop/builder_raid.py "$control/matchplay" \
    "$candidate/raider" "$out/builder-before-$seed" --arena-dir "$arena" \
    --jobs 3 --seed "$seed" "${mode[@]}" > "$out/builder-before-$seed.jsonl"
  python3 -B tools/eval-loop/builder_raid.py "$candidate/matchplay" \
    "$candidate/raider" "$out/builder-after-$seed" --arena-dir "$arena" \
    --jobs 3 --seed "$seed" "${mode[@]}" --shadow "$control/matchplay" \
    > "$out/builder-after-$seed.jsonl"
done
```

In [5239402](https://aiarena.net/matches/5239402/), the first Reaper
appeared near (106.26, 61.67) at loop 2884 on Torches. Two Marines
had finished. Both were still out of range when the builder died at
3025. The same Reaper killed a second SCV at 4099.

The short cases run to loop 5000. The first contact varies between
one Reaper, two together, two approaches, a main attack and a raid
already inside the wall. The `auto` control leaves target choice to
SC2. Other cases prioritize workers in range. The reinforced cases
vary entry time and direction and send ten attackers by loop 5600.
They end at 6800. The guest does not cast grenades or copy the
opponent's retreats. Repeat both arms because identical requested
seeds can still produce different openings.

Use `--review` to recheck saved games. Look at the first action change
on the same observations, actual Depot transitions, and whether
defenders reached firing range. Check SCV losses alongside surviving
workers, mineral collection and whether the completed expansion
survived. A failed expansion can leave few workers exposed to the
follow-up. Keep command errors in the evidence even if review fails.

For a change to worker orders, repeat `--cases inside main` with fresh
seeds. Compare vespene and mineral income. A worker pulled off gas
can survive while the Refinery falls. The report counts accepted
support Gather orders once per selected worker. A repeat means the
same worker received the same target again within eight loops, with
no intervening accepted command for that worker. Inspect the order
trace before calling a repeat wasteful. SC2 can switch a loaded worker
to returning cargo on its own. A null first difference with a verified
shadow means both bots issued identical actions on the candidate's
observations. Separate those games when interpreting outcome changes.

### Defend against a second Reaper raid

Use the same `line_pressure.py` commands with a cutoff of 2016 and this
case list. Repeat under a fresh output directory to see how much the
first engagement varies.

```bash
cases=(reaper-alone reaper-near reaper-away cross-alone cross-near cross-away)
```

In [5238597](https://aiarena.net/matches/5238597/) on Pylon, Mothman-T
lost 14 Marines between waves of worker deaths. The later attacks
spread to both mining lines. This drill tests how many defenders can
respond to a second attack. It uses synthetic timing and terrain.

Six Marines face two Reapers in the north. At loop 720 eight Reapers
and two Hellions attack the north again in `reaper` or the south in
`cross`. The original Marines stay under bot control. The `alone`
condition adds no help. The other conditions add six Marines 12 loops
before the second raid, near its target or at the opposite line.

Use `covered-gas` with `reaper-away` to check the next construction
decision. Four additional Hellions approach two likely gas sites at
loop 1696. Keep the guest and starting side fixed. Repeat with a
fresh output directory because the earlier fights vary.

```bash
python3 -B tools/eval-loop/line_pressure.py "$candidate/matchplay" \
  "$candidate/raider" "$out/gas" --arena-dir "$arena" --jobs 2 \
  --limit 2016 --shadow "$control/matchplay" --cases reaper-away covered-gas
```

Check the `refinery` fields for accepted orders, builders, distinct
geysers and the first foundation seen in the tracker. Compare worker
losses and when building starts. An acknowledged order can still
fail on arrival. The review rejects games with command errors.
Keep the saved JSON and replay for those games. Check the host's
`stats.delayed_errors` and the target of each ability 320 command.

Read `return_raid` for survivors at the second spawn, each squad's
response and enemy kill credit before and after that observation.
Contact estimates firing from cooldown and proximity. Consult
`completed_halls_lost` for all completed bases destroyed, including
deaths without an enemy last hit. Check each line's `hall_survived`
and original workers alongside minerals. The first line may have
evacuated before the second wave arrives.

Run `cases=(cross-four cross-six)` at the same cutoff. These keep the
first squad and replace the second attack with four or six Reapers.
Check whether the Marines change fronts in time to fire. Compare this
with the single and simultaneous air attacks below. Splitting off the
smallest group that could win can leave nearby support idle.

### Check whether a lifted base recovers

Use fresh directories and change both limits above to 2464. Keep the
same attacker and control executable.

```bash
cases=(cross-alone-rescue cross-near-rescue reaper-alone-rescue reaper-near-rescue)
```

At loop 1416 the drill adds 30 Marines by the threatened base. This
isolates whether the bot can resume production once help arrives.
The bot does not have to produce or route those reinforcements.

Read `hall_recovery` for the original Command Center's takeoffs,
landings, first accepted SCV order after each landing and worker
assignment at cutoff. A surviving flyer cannot mine.
`operating_at_cutoff` means grounded with workers assigned. Check
SCV births in the tracker and total minerals separately. An accepted
order can be interrupted and worker assignments do not prove deposits.

### Test whether defenders can leave the other base

Keep the 2464-loop limit. Run the same four cases for both binaries.

```bash
cases=(cross-free reaper-free cross-busy reaper-busy)
```

At loop 1416 the opposite base gets 18 Marines. The busy variant also
sends six Reapers to that base. The earlier raid and the landing site
stay fixed within each pair. Read `reclaim_response` for the first
accepted point order by members of the new squad and their contact at
each line. Contact uses nearby weapon cooldown changes. Check the
replay for the targets. Compare `hall_recovery`, worker and defender
deaths, and minerals across both bases before judging the rescue.

`reclaim_response.routes` follows the same reinforcement tags. It
counts accepted point attacks once per command, then counts each
Marine whose destination changed before reaching the old one. A move
inside the same mineral line or a shot at a specific unit does not
count as a switch. Check for new sightings before calling a switch
wasteful. Report charged events and replay APM separately.

To check worker escape routes, run both binaries at 2016 loops with
`cases=(side mobile-both mobile-both-24)`. Repeat identical starts.
Watch where the first redirected miners go, including whether workers
pass each other between two attacked bases. Check the next wave for
casualties, base losses and minerals collected. A different result on
a run with no shadow command difference can reflect variation in SC2.

For a separate check on worker escapes use 2016 loops and
`cases=(pursuit pursuit-pair solo pair)`. These swap Reapers for
Banshees at the same approach, singly and in pairs.

### Compare simultaneous air attacks

Run both commands above with fresh output directories, 2016 loops and
`cases=(mobile-north mobile-south mobile-both mobile-both-24)`.
The single attacks establish what each site can hold alone. The two
simultaneous cases send three Banshees to each of two distinct targets.
They start with 12 or 24 reserve Marines. The scorer checks the reserve
location and the attack orders so a misplaced group or a shared target
cannot silently turn the test into a different fight.

Read the first response order, arrival near the hall and first nearby
weapon cooldown increase separately. A cooldown increase suggests a
shot and cannot identify the victim. Check both halls, original workers,
total losses and minerals. Review the recorded result and end loop
before comparing totals, since a victory can end a trial early.
Repeat both arms when the same orders produce different outcomes.

## Replay basis

- Game 5232955 versus Tanuki on Persephone. Six Zealots received a point attack toward the enemy main at loop 3525. Two Bunkers at tracker coordinates (64, 35) and (69, 36) completed at 2707 and 2751. At 4560 four tracked Marines coincided with each Bunker and a ninth was nearby. Marine last hits killed all six opening Zealots between loops 4529 and 5522. They killed one enemy and zero workers in the first 45 seconds. The fixture supplies two four-Marine garrisons, one free Marine and four synthetic SCVs.
- Game 5234294 versus LoremIpsum on Ley Lines. Six Zealots received the same kind of opening attack at loop 3489. The first casualty at 4522 was a Zergling around (45, 58). The wave killed 26 enemies including 18 workers over 45 seconds and all six survived through 6:00. The fixture supplies two local Lings, one Queen and eight synthetic Drones behind them.

### Terran at a defended entrance

Game 5237558 on Ley Lines lost the first 13 Marines by loop 4938.
The drill uses the two observed Bunker sites, two Marines in each,
four mobile Marines and four SCVs. The cargo split and screen are
scripted. Count surviving Bunkers even when Marines survive the cutoff.

Game 5237600 on Incorporeal had six selected Marines target a Zealot
at loop 4501. Nine Probes died by loop 5238. The drill isolates the
first contact, with six Probes and the Nexus behind the Zealot.
The two subsequent Adepts are absent. The scripted workers fight.
Check `p2_end_types` for the Nexus because the arena can stop once
the last armed defender dies.

### Zerg on the Pylon slope

Game 5234140 versus Zuli used Random rush and drew Zerg. Use the Zerg
rush launcher to fix the race. All 12 original attackers died on the
slope at (156 to 158, 78 to 80). Lings killed six, Queens two and a
relocated Spine four. There was no withdrawal.

Keep the northwest start. Two defending Ling positions come from target
snapshots at different loops. The attack formation, two more Lings and
the Queen placement are estimates. The Spine uses the observed root
command, which the drill snaps to (165, 81). The mobile control removes
only that structure. No workers are present. Compare surviving units,
whether the defenders fell and when the Spine became visible.

Across four matched pairs, four of 96 attackers survived with the
Spine. Across two mobile pairs, 37 of 48 survived. The center tile of the Spine
first passed the visibility check at the first casualty or up to 75 loops
later in the eight defended runs. The raw unit display flag appeared
earlier in every defended run. The actual replay cannot establish that timing.
The scripted Spine accounted for a larger share of kills than the real
one. Use these trials to test decisions on new vision. See the local
`reentry-1622/zerg/` reports for inferred positions and captures.

### Test whether to finish a defense

The smaller Pylon variant starts six Lings against a single Ling and a
Spine. The opposing Ling drew the first target order in both comparison pairs. After a casualty,
check the building target and any point order behind it. SC2 can add a
return move after acquiring a target. A queued command from the player
must survive even if the resulting order list looks the same.

The Magannatha control uses the position (55, 116) from Solar against
Reynor, replay 28313ddaf7e1 at loop 10442. A supporting Roach killed the
Spine in that game. The drill varies local strength with eight attacking
Lings and three defending Lings. The force sizes, placement around the
Spine and orders are synthetic. The seed pins a local map test, separate
from the pro replay ID. Keep the buried Creep Tumor. Without it the Spine
lost health at loop 136 before contact. In the corrected trials the Spine
had 300 HP at first sight and creep covered all four cells by loop 144.
A surviving Tumor alone can end the drill with `ko_unarmed_only`.

Count surviving attackers and check `p2_end_types` for each objective.
The first attempt retained 17 of 40 Lings on Magannatha versus eight in the
control but destroyed one of five Spines versus three. Rust 6000b1e3516a
allows one full enemy reload when estimating whether a close fight can
finish. In five runs it cleared five Spines and kept 11 Lings. No Move
was issued in those five runs. Earlier targeting varied. Neither result
isolates a causal effect on clearance. In two smaller Pylon trials it
withdrew and kept four and three Lings versus two each on the control.
All four Spines survived.

The subsequent scheduled run lost all eight attackers on Magannatha
without withdrawing. Across the six runs per package, Rust cleared
five Spines versus four. In the mobile control it kept nine versus 12.
Neither side saw a structure, and the first different targeting preceded
any casualty. Two further pairs kept 19 of 24 on each build. All six mobile attacks cleared the defenders. Treat these
as repeated trials of the same setup. See `contact-1658/report.md` and
`contact-1658/pro/exact.md` under the local checks directory.

### Export decision windows

From the root with `arena` and `out` set as above, run

```bash
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$arena/pylibs"
PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python python3 -B tools/eval-loop/static_contact_examples.py \
  "$out"/entry-*/*/arena.json > "$out/contact.jsonl"
```

Use only `inputs` for decision features. Each local group records health,
cooldowns, current orders and the last accepted input strictly before the
sample. A ground route estimates terrain access within 12 cells and
ignores moving obstructions and unit radii. The first raw sighting,
tile confirmation, mobile contact and subsequent local casualties can
overlap. Use `outcome` to score the following 90 loops, including an input
issued on the decision loop. A complete window with no command may mean
that an existing order continued. Exclude incomplete windows from rates
of withheld orders. Hold out entire replay families together when scoring
a learned policy. Closely related variants share their layout.

The frozen pro movement predictor lacks a static defense input. Across
eight Pylon captures it favored Move for 67 of 76 Lings at tile confirmation
but only one Ling had a labeled follow-up. It also favored Move in the
mobile controls. The model cannot infer the benefit or direction of
withdrawal from this signal. Keep the exported windows separate from
the pro command labels.

## Verify the first decision

SC2 may draw the opposite starting side even with a fixed seed. Reject
unmatched spawns. If the harness exhausts its filtered lobby draws and
plays the opposite side, the worker keeps it under `rejected/` and runs
only that arm once more. A second mismatch fails the batch. In early trials one Zealot entered with eight shields
in one run and 44 in the other. The shared spawn now gives both players
a first observation before combat. Require matching owner rosters,
positions, health, energy, weapon readiness and cargo. The harness
retains unit tags for tracing, but tags can differ across games.
Use `opening_condition` for this comparison. A spell energy adjustment
can delay `fight_snapshots.start` until the next observation.

Keep the 45-second window open through periods without damage.
Elimination can end the trial sooner. A withdrawal may be followed by an
attack along the same route, so a quiet interval alone cannot establish
that survivors escaped. Compare repeated runs before attributing a
difference to policy. Identical opening rosters still allow different
target choices.

The saved pro opening cohort had no five-Zealot starts by 3:30 among
197 comparable early Gateway sides. The construction model does not
predict combat orders. Inspect the first melee loss, the destination of
the next order and whether the group returns to a defended position.
See the local `schedule-1550/entry/decision.md` for competitive bot
references and the movement evidence.

## Track the route after withdrawal

Allow both sides through setup before releasing control at loop 128 in
the seeded entry scenarios. Discard a pair if one side starts at 64 and
the other at 128. Check the opening conditions as well as the clock.

With the observations retained, export one row per recipient of an
accepted point order. Use the output directory from the run above.

```bash
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$arena/pylibs"
PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python python3 -B tools/eval-loop/route_exposure.py \
  "$out"/entry-*/*/arena.json > "$out/routes.jsonl"
```

Each row records completed defenses known to the player at the decision.
The distances use the straight line to the ordered point. The actual path
can bend around terrain and units. Enemy Bunker occupancy stays unknown.
Keep `later_outcome` out of model inputs. It records a newly acquired
defense target through the observation just before the next accepted
command. Missing observations or an empty defense history leave the
outcome unknown.

For Rust 13d27d2c48de, two runs of the original Bunker drill and two
variations showed 13 such acquisitions on the previous build and zero
observed on the candidate. Both builds had 24 unknown rows. The candidate
kept 16 of 24 Zealots alive versus five but killed 13 workers versus 16.
In the rerun, two Zealots received a direct attack order at loop 172,
before the first death at 176. Four of five survivors withdrew. The
previous build withdrew all five. That earlier divergence limits what
the pair can tell us about the patrol change. Both runs of the open
drill kept all six and killed eight workers on both builds.
These variations share a starting scenario. Of seven professional
Zealot contacts with Bunkers in 606 replays, only two had sampled exits
and both were later in the game. Neither showed a sampled return.
The current movement model cannot score a decision to withhold an order.
See `reentry-1622/pro/findings.md` and `reentry-1622/pro/hazard_learning.md`.
