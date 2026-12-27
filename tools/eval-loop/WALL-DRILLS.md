# Building placement and wall control

Start with the race in the replay, including Random starts. Pick an
opposing race and both openings. Inspect the first site that differs,
then check whether the difference affected passage, income or defense.
An average distance from a town hall is a diagnostic, never a build target.

## Review replays

The production review service runs the layout comparison after it updates
the replay index. The HTML report works offline. Run from the repository
root with the same replay decoder environment as production review.

```sh
arena="$HOME/sc2-local-arena"
python3 -B tools/eval-loop/layout_review.py
google-chrome "$arena/replay-review-867078a6/situations/layouts.html"
```

The default view includes external standard and rush games since the first
recorded rush account game. This is a time window across releases. Use
the filters for individual accounts, wins, losses, openings, maps and
later starts. A game link opens the surrounding replay interval.

Use **Opening choices** to check the plan before interpreting a timing
gap. Each row keeps one played matchup and profile. Start with the
first new town hall or the first Barracks, Gateway or Spawning Pool.
An early Extractor attempt does not decide which of those came first.
Then pick a numbered start. This compares each observed foundation
with every pro side that reached that decision after the same tracked
buildings on the same map halves in order. The sequence stops at
simultaneous starts. Only prior starts enter the matching rule.

The default compares all opposing openings in that matchup. Use the
same opponent opening filter for a narrower retrospective check. A
player might have committed before scouting the opponent. The choice
table pools maps and patches from 2024 onward. Read the number of
distinct pro games as well as the side counts in mirrors. An unfinished
building can reflect a cancellation, damage or the end of the window.
Keep it as an attempt. The sequence timing table still requires both
sites to finish and pass the geometry checks.

Use **Wall geometry** for the first six minutes of games that reach
six minutes. Random is grouped by the race played. Match both openings
first. Select the wider group for sides with fewer than three such pro
games. Each side gets one vote against its own pro peers. Earlier finishes
remain in the activity and placement views. Shorter pressure drills use
the same observation cutoff for both sides.

Expand **Which buildings touch?** to compare specific building pairs.
The links open the interval when both buildings first stood together.
Two completed home-half buildings must coexist to grade layout. Gas
sites have fixed positions. Lifted and uprooted buildings stop counting
at departure. A chain needs three buildings connected by shared edges.
A gap is a single open tile between opposing faces. Both can occur away
from the entrance. The separate Depot comparison needs a completed
home Depot. It measures whether any Depot first lowered while touching
another building. Check actual paths, closure, enemy penetration and
reinforcement travel before concluding the wall worked.

Use **Compare standard and rush** or **Compare accounts** to see the
same placement and wall metrics for each played race and matchup.
Random games count under the race drawn. Sides without a selected start
stay in the side count. Missing wall evidence is shown separately from a
measured zero. Depot measures only apply to Terran. The building filters
change placement, while the wall phase changes door observations.

Choose **Since each account's latest upload** to exclude old recordings.
The window runs from each account's upload time through the most recent
complete roster check in the local ratings archive. Unknown dates are
excluded. Queued games can use an older build, so verify the release
before attributing a change to it. Read the number of sides in this
window before comparing an older cohort to current drills.

Each site uses up to eight distinct training games with the same matchup,
building type, occurrence, game phase, half of the map and nearest hall
role (main or another base). Both openings,
map, patch and season determine order of preference. At least three games
are needed to score a site. Check the opening and map counts before
generalizing. A building by the future natural can be far from the only
standing hall. A chain of touching buildings can still leave a bypass.

To check whether the first Barracks, Gateway or Pool was placed toward
the next base, compare its distance from the main with its distance from
the first new town hall. Include that hall only if it started on our
half and finished by six minutes. Use the original foundation even if
the Command Center later lifted. This retrospective comparison uses
the same spatial peers and reports the subset matching both opening
labels separately. Each local side gets equal weight. Pro games may
be reused, so read the distinct replay count alongside the percentages.

The first production comparison shows timing and placement together.
It retains the first Barracks, Gateway or Pool foundation, including a
cancel, even when the rest of the build or the site differs. Each side
needs three distinct pro training replays from 2024 onward with the same
played matchup, both known opening labels and the same phase relative to
six minutes. The report prefers the same map and patch and uses up to
eight peers. Check same-map coverage and the individual games before
inferring a walling problem. A foundation far from the standing main
could protect a future expansion or be part of a proxy. The evidence
records missing foundations, unknown openings and sparse references
separately. The same comparison runs on saved drills.

The stricter sequence comparison is grouped by account and played matchup. For
Terran and Protoss compare the time from first Depot or Pylon completion
to the first Barracks or Gateway start. For Zerg compare the first new
Hatchery start to the first Pool start. A negative Zerg interval means
Pool first. A side needs both structures complete through six minutes.
Match the tracked order through the later start, each site's role, the
distance between sites and each position relative to its nearest base.
The spatial tolerance is five tiles. Later starts cannot change this
prefix. Simultaneous foundations leave the prefix ambiguous.

The first sequence column requires three different pro replays with the
same opposing opening label. The wider column keeps the same own sequence
and site checks but allows other opposing openings. Each comparison
uses up to eight replays. Positive start differences mean our building
started later. When the report gives a reason for missing coverage,
check the individual placement view before drawing a timing conclusion.

The wall table defaults to six minutes. Select the whole game to include
later contact. Each metric needs an observation in the selected window
on our side and in three distinct pro replays of that matchup. Opening
labels must be known on both sides to count as a match. Wider comparisons
are marked. Weight each matched pro rate by the number of observations
on our side so both rates have the same matchup mix. A Depot transition
is an observed type change. The same
Depot can switch many times. Expand the placement and door tables by
opening to separate the same matchup's different plans. A row without
door observations stays in the matchup denominator and is omitted from
the breakdown. Guard and contact rates use simultaneous
tracker samples. Missing positions hide some guards. The engine drills
can confirm an order and a crossing by the same unit.
See `layouts.json` for site coordinates, peer identities, samples and
coverage errors. Cache entries are replaced when the extractor changes.

Scheduled Rust opening batches write their own `layouts.json` next to
`comparison.json`. Check each profile's previous and candidate replays
by the race drawn, including Random. The report checks both replay
hashes and uses only the professional training split for comparisons.
`opening_peers` stores the observations behind the wall rates. In each
game, `choices[0]` records expansion versus production. The remaining
indices count foundation starts from one. Each decision includes
`all` and `same` references for the full matchup and the same opposing
opening. The raw counts include unfinished starts. An
unavailable reference index leaves a diagnostic error in this file.
The gameplay results remain usable. The combat-only batch has no build
order to compare.

The timing table pools replay sides by played race and matchup. Expand
the account table to separate standard and rush play. In the second
hall table, expand the two opening labels before interpreting a pooled
rate. Multiple early Barracks and a standard expansion can put the
first Barracks on different elevations even against the same opening.

## Exercise a wall during construction

Freeze a Zerg host and compare two local guest binaries. Set `host`,
`previous` and `candidate` to the three executable paths. Run one
comparison per defender spawn. Use a fresh directory for each change
of binaries, map, race, seed or cutoff. The defender uses standard gas,
expansion and coordinated departure. Terran and Protoss also request
support tech. Use `--race Terran` for a Depot wall and `--race Zerg`
for a mirror.

```sh
run=$(mktemp -d "$HOME/sc2-local-arena/eval-loop/runtime/checks/wall-XXXXXXXX")
python3 -B tools/eval-loop/wall_pressure.py --opponent "$host" \
  --baseline "$previous" --candidate "$candidate" --race Protoss \
  --map LeyLinesAIE_v3.SC2Map --seed 5233450 --spawn 155.5 133.5 \
  --until 5104 --attempts 8 --out "$run" > "$run/review.json"
```

The script checks the two starting halls, initial banks and rosters,
Pool receipt, first-wave births and accepted launch against the home
position. A seed alone can produce opposite spawns or different birth
loops. Unpaired attempts are retained. A missing strict pair exits 1.
Read the first observed differences even for a strict pair. Early unit
positions and commands can differ. Repeat the control to estimate noise.

By default the host plays the scripted 12 Pool. Use `--rush-goal` for
the opening used by the Zerg ladder rush profile, including a Random
rush that drew Zerg. The two policies have different launch conditions.
To compare attacking binaries add `--vary-attacker`. In this mode
`--opponent` supplies the fixed defender. The race and spawn always
describe that defender. Keep the same flags when regrading saved runs.

The paired report includes worker and unit losses, cumulative income at
the shared cutoff, guard orders, Depot toggles and the first accepted
army attack targeting the opponent's start. In `layouts`, every saved
defender in the attempt list is compared to pro training sides in the
played matchup, even if the wave timings differ. `attacker_layouts`
does the same for the reversed matchup. Use replay hashes to
find the strict pair. Door activity on both sides ends at the earlier
of the drill limit and six minutes. Wider comparisons and sparse evidence
are labeled. Pass `--saved-only` to regrade the same receipts, including
after repairing a missing layout index or supplying `--reference`.

The live run stops on the first strict pair at the requested spawn.
Use `--saved-only` to score all existing attempts through the specified
attempt limit. Read `matched_results` for both spawns, grouped first by
start, then launch loop and composition, then the complete wave receipt.
Each shared group has equal weight. Repeated replay hashes within an arm
count once. Missing groups have no loss estimate. Check for reversals
between these comparisons before making a release decision.

In each attempt, `pressure` links accepted orders to unit tags. Check
the defenders at each mineral line when the launched units first come
into view. A unit near a hall may be starting to leave. Look at its
current order and distance to the minerals. Worker counts from the
observation omit workers hidden in gas buildings. Tracker deaths with a
known killer distinguish the original attackers from reinforcements.
Use the per-metric coverage alongside averages.

For Terran, `terran_main_approaches` records the first sample for each
launched tag within 14.5, 11.5 and 8 tiles of the original Command
Center. These are nested distance bands. A unit beside a ramp can
enter the widest band while still outside the wall. The same-loop
building observations and replay lifetimes distinguish an intact
raised or lowered wall from a removed piece. Missing evidence stays
unknown. Inspect the path before calling a close approach a breach.

For a planned Terran wall, `terran_precontact_depot_overlap` checks
newly observed Marines until first sight of the launched wave, excluding
the sight frame. It uses a nominal 0.375 tile Marine radius and a
two-tile square at each planned Depot center. Compare the number of
distinct Marines overlapping on first observation with all overlapping
Marine and site samples. Check `pre_foundation_samples` for a rally
that could obstruct construction. Totals stay unknown if the wave was
never sighted. This geometry alone cannot establish a failed raise.

In `first_wave_routes`, compare a return order with the observed path.
A return means an accepted, unqueued attack or move from outside the
host's starting area to within 14.5 tiles of its center. An arrival
means a launched unit came within that radius of any defender hall,
including foundations. These distances use both players' recorded
positions for retrospective scoring. They do not prove a path was open
or an attack connected. A scout can draw the entire attack back even
when both launch receipts match. Check arrival, worker losses and
completed expansions together.

`first_wave_exchange` attributes kills and losses by type to the original
launch tags through the shared cutoff. It counts enemy-credited deaths.
Reinforcements of the same type do not inherit the first wave's credit.
Missing killer tags cannot establish a kill by that wave.

Use `first_wave_targets` to check what each original attacker was
directly ordered to hit. This requires an accepted, unqueued attack and
a target visible to the attacker. For every directly targeted building,
check nearby defenders, observed durability, foundation completion and
removal, and exact kill credit separately. An attack-move can acquire
and kill a building without any direct order. A durability drop alone
does not identify who hit it. Keep summoned units such as Broodlings
separate when counting the economic damage.

Worker orders and proximity are separate observations. Proximity means
the two units came within two tiles, regardless of whether a hit landed.
The mineral-line subset uses the nearest grounded hall and known patch
locations. Missing geometry leaves the line classification unknown.

Record the first guard Move, Hold and shot, any path around the ends,
and losses on **both** sides at the common cutoff. A unit occupying the
door can still watch attackers bypass it. Keep the completed-wall movement
drill separate from the opening under attack.

## Compare quiet openings

Use the same frozen split as the roster comparison. Placement considers
both sides of each replay, including other production sequences. The
roster comparison keeps its opening requirement. The command writes
`layouts.md`, `layouts.json` and `opening-pairs.json` alongside the pace report.

```sh
python3 -B tools/eval-loop/maxout_pace.py "$matrix" "$reference" "$output" --split validation
```

Read the two tables separately. The first allows similar layouts across
openings. The second checks the roster opening on both sides and keeps
each pro's timing and two sites together. Compare Depot completion to
Barracks start, Pylon completion to Gateway start, or Hatchery start to
Pool start. The last column counts pros who started production earlier
with a shorter interval. Use the replay IDs to check worker travel,
income and spacing. Center distance does not measure walkable distance.
An earlier production start can cost worker time or leave a gap.

For a paired change verify the actual spawn, map and opening on each
replay. A repeated seed alone can produce the opposite spawn. Keep these
games in the full results and separate them from same-spawn timing deltas.

Here `matrix` is the named drill matrix JSON, `reference` is the pro
reference JSON and `output` is a fresh directory outside the checkout.
Keep the pro split fixed across variants. Quiet games exercise geometry
and build execution. Use a live opponent to evaluate closure under pressure.

## Exercise a packaged bot

List cases with `python3 -B tools/eval-loop/wall_engine.py`. Use an immutable
harness snapshot, a staged roster under `$roster/bots` and a new output
directory per trial. Capture the starting position and pin it on repeats.

```sh
python3 -B tools/eval-loop/wall_engine.py --repo "$snapshot" \
  --arena "$roster" --maps "$arena/maps" --case depot-cycle --bot Mothman-T \
  --seed 789 --expected-spawn 142.5 33.5 --out "$run/depot-south"
```

Use `protoss-door` with Mothman-P for the Zealot door. Also run
`depot-unblock`, `incomplete-wall` and `expansion-block`. Inspect the
captured orders, replay and `non_combat_metrics` in `arena.json`.
Require observed closure, no breach, release by the same actor and allied
combat units leaving after release. A surviving blocker or a successful
game result alone does not prove a deliberate denial. Record the army's
objective before diagnosing a jam. Rush accounts can be waiting for a
different wave size or unit type than the fixture provides.

### Check passage through a raised Depot

The combat unblock case can finish with a threat still in range. Use
`depot-passage` to test release on a clear south ramp. Its snapshot
must contain `terran-raised-ramp-egress`. Both Depots start raised.
The score in `passage.json` requires a successful Lower order, a lowered
observation on the same Depot tag and at least six of the twelve original
Marines observed approaching, crossing both halves and leaving the footprint
while it stays open. Read the count even on a pass.

```sh
PYTHONPATH="$arena/pylibs" PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python \
  python3 -B tools/eval-loop/wall_engine.py --repo "$snapshot" \
  --arena "$roster" --maps "$arena/maps" --case depot-passage --bot Mothman-TR \
  --seed 789 --out "$run/raised-egress"
PYTHONPATH="$arena/pylibs" PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python \
  python3 -B tools/eval-loop/wall_passage_drill.py --sc2 "$arena/sc2-host" \
  --race Terran --unblock --out "$run/held-vs-released"
```

The scripted pair gives one Marine the same approach and destination
in both runs. Only the tested Depot opens in the release arm.

## Isolate the geometry in SC2

Use a fresh path for each output. These controls issue scripted orders.
They measure physical passage, placement and unit birth independently of
the bot's decisions.

```sh
for race in Terran Protoss
do
  python3 -B tools/eval-loop/wall_passage_drill.py --sc2 "$arena/sc2-host" \
    --race "$race" --out "$run/passage-$race"
done
python3 -B tools/eval-loop/wall_passage_drill.py --sc2 "$arena/sc2-host" \
  --race Protoss --north --out "$run/pylon-approach"
python3 -B tools/eval-loop/expansion_clear_drill.py --sc2 "$arena/sc2-host" --out "$run/pad"
python3 -B tools/eval-loop/production_exit_drill.py --sc2 "$arena/sc2-host" --out "$run/birth"
```

To test a Rust plan, set `trial` to a native opening receipt with the
initial home in its study frames. Use the same map file and SC2 build.

```sh
python3 -B tools/eval-loop/wall_passage_drill.py --sc2 "$arena/sc2-host" \
  --plan "$trial" --out "$run/plan"
```

The drill checks the map hash and spawn, places completed buildings
on the planned slots and orders one tagged Zergling from the outside
end of the passage toward home. It uses Gateways for Protoss production
footprints. One arm keeps the Depots raised or the Zealot in place.
The other orders a release at loop 64. Check arrival at the inside end
even when the unit went around the designated gap. The result measures
that route through a staged wall. Check real openings separately for
missing buildings, damage, repairs and delayed commands.

The north test recreates a stalled Stalker. The original Pylon blocks
access from inside even after the Zealot leaves. Moving the Pylon by
one tile must restore paths to both the door and the objective while
keeping the Gateways, Core and Battery powered. Confirm the Stalker
crosses only after release. This test isolates a particular base layout.
The planner reserves walkable cells along the open route within one
production footprint of a planned wall. In a squad drill also check
whether the first shooter stops at the mouth. Compare its movement and
weapon cooldown, follower crossings and total damage to the target. A
single unit crossing does not establish that an army can pass.

### Check which ally is blocking an attack

Use the Ley Lines PvT formation when an attacker has a path but stays
behind its allies. Run from the repository root with a new output path.

```sh
arena="$HOME/sc2-local-arena"
run="$arena/eval-loop/runtime/checks/contact-$(date +%Y%m%d-%H%M%S)"
PYTHONPATH="$arena/pylibs" python3 -B tools/eval-loop/passage_contact.py \
  --sc2 "$arena/sc2-host" --out "$run"
```

The scripted SC2 drill holds the attack point fixed. Compare a clear
route to five stationary allies. Leave them in place, advance the ally
beside the attacker or advance the one directly ahead. Repeat those
three tests with a Pylon added beside the formation. The Pylon is a
test obstruction. The original incident involved moving allies.

Read `summary.json` alongside the seven replays. Progress at 56 and
192 loops is measured along the original attack direction from the
initial position. Arrival requires the attacker to come within one tile
of the goal. An arrival at loop zero means it was already there when
the intervention started. The drill checks that each layout started
from matching positions.

Then compare two frozen bots on the original start. Verify the enemy
opening, first changed order and positions. Track both the blocked unit
and the shooter, including cooldown resets, nearby threats, actual
losses and time to finish. A scripted crossing alone cannot show that
moving the shooter during combat was worth the cost.

## Rehearse opening choices from pro replays

Run from the repository root with an existing replay archive and decision index.

```bash
play="$HOME/sc2-local-arena/eval-loop/runtime/play"
out="$HOME/sc2-local-arena/eval-loop/runtime/checks/wall-drills"
python3 -B tools/eval-loop/wall_drills.py "$play" "$out"
python3 -B tools/eval-loop/wall_drills.py "$play" "$out/check" --actions "$out/reference.json"
```

Use `prompts.json` for practice. Each entry gives the map, spawn, matchup, prior friendly starts, standing sites and decision loop. A base block supplies the opposing expansion site as the objective. Inspect `cases.json` afterward for the replay SHA, players, actual choice, enemy opening and nearby loss counts for the preceding and following 20 seconds. Tracker contacts may be sparse and do not establish what a player could see.

Replace the reference file in the second command with a JSON object keyed by every prompt ID. Use a recorded foundation or sampled guard position, for example `{"kind":"ShieldBattery","x":111,"y":135,"tick":4889,"until":5288}`. Coordinates are integer tracker cells. Include the first loop after occupancy in `until` for battery and base blocks. Use `null` for an omitted action. Read individual differences in `scores.json`. The reference run checks the scorer. It does not measure a bot.

| Task | What the comparison checks |
| --- | --- |
| Order | Next kind, tile and delay for the first six supported starts. Simultaneous starts are ambiguous and skipped. |
| Wall | The placement preserves the original face contacts in a group of at least three buildings and clears prior friendly footprints. |
| Guard | A ground unit occupies the observed one-tile gap at the same sample as a nearby enemy. |
| Battery | A short-lived unfinished Shield Battery covers both rows of a two-tile gap. Compare covered loops and release timing. |
| Block | The blocker overlaps the footprint of a later enemy town hall. Compare covered loops and release timing. |

The first command writes `controls.json` for the observed choice, one tile east and about four seconds later. Counts are separate by year, patch, build, matchup and task. A single start can test both order and placement. The miner uses only pro training games from 2024 onward, through six minutes and before a recorded lift or uproot.

These drills check geometry and timing against a frozen scene. SC2 still has to verify resources, power, creep, terrain, lowered Depots, pathing and combat. An unfinished Battery can disappear from cancellation or damage. A later town hall confirms the site without proving how much expansion time was lost.
