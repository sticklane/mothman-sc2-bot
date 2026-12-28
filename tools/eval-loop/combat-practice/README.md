# Combat practice across the roster

These Dec 27 fixtures exercise every ordered matchup with training
origins only. See the [results](../COMBAT-RESULTS.md) and the
[historical action breakdown](roster.md). Keep these five sets separate.

| File | What to measure |
| --- | --- |
| [supplement.json](supplement.json) | 25 distinct training origins, scaled rosters and open terrain. Compare accepted orders, losses, surviving units and decisions on the same inputs. |
| [parallel.json](parallel.json) | Five simultaneous bundles using 16 of those fights. Compare each site against its solo version. A bundle reuses the solo origins. |
| [related.json](related.json) | Seven additional rosters from previously used training games. Group them by replay when counting evidence. |
| [support.json](support.json) | Survival of unarmed support under fire. Exclude this case from the army win rate. |
| [transfer.json](transfer.json) | Nine simultaneous matchups with three sites each. The 27 training replays are distinct and exclude the earlier sets. No site needs a special research grant. |

The [match results](results.csv) and [site results](fronts.csv) cover the Dec 27 runs.
For a fairer comparison, use the [new solo controls](paired.csv)
and [first 128 loops](early.csv). They use the original site locations.
The source map, patch, side, game loop and nearby commands explain
where a roster came from. Tracker casualties sample the fight. They do
not establish the complete army, ability readiness or the right action.
Counts and locations are adapted for practice. Concurrent fights can
come from different games. The layouts share a clock. Their original outcomes are independent of the bundle.

## Reproduce the combat learner

The [three heads](combat-heads.json) use the [frozen encoder](../../../crates/mothman/src/defense/pro_micro.json)
with SHA-256 `c96bbb965e826d2517506fbd9041da601099c2fa54c75ae780e4af9a0725835f`.
The heads are in Terran, Protoss, Zerg order. They are separate from
the prior `drill-feedback` snapshot. Build them in a fresh directory.
The original trials used the controller at 41bb1e754faa. Current code
also checks local hazards, so compare actual orders when using it.

```bash
mkdir -p "$work/learner"
cp -R crates/mothman/{src,Cargo.toml,Cargo.lock} "$work/learner/"
cp tools/eval-loop/combat-practice/combat-heads.json "$work/learner/src/defense/pro_feedback.json"
cargo +nightly-2026-08-15 build --locked --release --target x86_64-unknown-linux-musl \
  --manifest-path "$work/learner/Cargo.toml" --target-dir "$work/build" --bin matchplay --features drill-feedback
python3 -B tools/eval-loop/micro_duels.py stage "$baseline" \
  "$work/build/x86_64-unknown-linux-musl/release/matchplay" "$work/learner-arena"
candidate="$work/learner-arena"
```

## Replay the fixtures

Use Python 3.11 or newer with the [arena dependencies](../README.md#prerequisites).
From the repo root, set `arena` to the local arena, `baseline` to a
staged Rust roster, `candidate` to the staged candidate, `rival` to a
frozen opponent roster and `work` to a fresh output directory.
[Build and stage the rosters](../PRO-MICRO.md#run-practice-and-learn-from-the-results)
first. Each run starts actual SC2 and retains its inputs.
The commands below use the current runner. The original combat tables
and same-location controls used the local archive. To select that runner,
add the following options to `common` before the loop on the archive host.

```bash
archived=(--runner "$arena/eval-loop/runtime/checks/aim-1557/arena2.py"
          --repo-dir "$arena/snapshots/eval-loop/candidate-b3183eb0c1a1135ffbac")
```

```bash
scripts=tools/eval-loop
mkdir -p "$work"
common=(--maps-dir "$arena/maps" --mode live --rival-arena "$rival" --seed 8193 --jobs 4)
# For the archived runner only, uncomment the next line.
# common+=("${archived[@]}")
for set in supplement parallel related support; do
  cases="$scripts/combat-practice/$set.json"
  python3 -B "$scripts/micro_duels.py" run "$candidate" "$cases" "$work/$set-trial" "${common[@]}"
  python3 -B "$scripts/micro_duels.py" run "$baseline" "$cases" "$work/$set-control" "${common[@]}" \
    --start-from "$work/$set-trial"
done
```

Check each summary for failures and compare spawn, opponent digest,
rosters, upgrades and seed. A matching seed alone cannot fix differences
in facing or release time. Inspect release snapshots before attributing
a trade to a specific command. These are open fights. Keep them separate
from the two-base trainer, which requires reconciled mining lines.

## Check local support in simultaneous fights

Use the same live rival and settings as above. Run one pair of games per
matchup for each seed. The candidate must reproduce the observed spawn.

```bash
cases="$scripts/combat-practice/transfer.json"
for seed in 6029 8193; do
  opts=(--maps-dir "$arena/maps" --mode live --rival-arena "$rival" --seed "$seed" --jobs 3)
  control="$work/support-base-$seed"
  trial="$work/support-trial-$seed"
  python3 -B "$scripts/micro_duels.py" run "$baseline" "$cases" "$control" "${opts[@]}"
  python3 -B "$scripts/micro_duels.py" run "$candidate" "$cases" "$trial" "${opts[@]}" --start-from "$control"
  python3 -B "$scripts/micro_cycles.py" "$cases" "$work/support-$seed.csv" --pair "$seed" "$control" "$trial"
done
```

The first 128 loops measure each starting unit's weapon cooldown rises,
departures and attack orders targeting more than 12 tiles from its site.
A rise can indicate a shot. Missing cooldown samples leave gaps. The
trade estimate uses the shorter game in each pair. Each site keeps its
own verdict. The three sites in a game share the same controller.

## Compare the same fights alone and in parallel

Run after the fixture loop in the same shell. Each isolated control keeps
one site's armies, reserves the space taken by earlier formations and
inherits the parent bundle's spawn through `start_from_id`. Keep the
original opponent and controller packages for each arm.

```bash
bundles="$scripts/combat-practice/parallel.json"
python3 -B "$scripts/micro_parallel.py" "$bundles" "$work/alone.json" --isolate
python3 -B "$scripts/micro_duels.py" run "$baseline" "$work/alone.json" "$work/alone-control" \
  "${common[@]}" --start-from "$work/parallel-control"
python3 -B "$scripts/micro_duels.py" run "$candidate" "$work/alone.json" "$work/alone-trial" \
  "${common[@]}" --start-from "$work/parallel-trial"
arms=(--arm released "$work/alone-control" "$work/parallel-control"
      --arm learner "$work/alone-trial" "$work/parallel-trial")
python3 -B "$scripts/micro_parallel.py" "$bundles" "$work/paired.csv" "${arms[@]}"
python3 -B "$scripts/micro_parallel.py" "$bundles" "$work/early.csv" "${arms[@]}" --loops 128
```

The scorer checks replay hashes against captures, engine, map, seed,
rosters, applied upgrades, opponent digest and starting tags. It rejects
an isolated control if the recorded placement or spawn differs. Check
the staged controller binaries separately. The recorded profile name
alone cannot identify the candidate build. For a retrospective review
of ordinary solo runs, supply the supplement directories as the solo
inputs. Those rows have `placement_verified=False`.

Read the site verdict separately from the material score. The verdict
can freeze on concession. The material score follows the units that
started there, including deaths elsewhere. It ignores replacements.
The shared window ends at the shortest elapsed duration for that site
across all supplied arms. A fixed window rejects short observations.
The arena's points thresholds grade the trade at that window. No deaths
means a draw. The gap is the closest pair of opposing unit centers in
the opening snapshot. Cooldown resets and order times are relative to
release. Compare absolute release loops before drawing conclusions.

## Rebuild coverage from the local archive

Set `runtime` to the scheduler runtime, `battles` to its battle export,
`splits` to the fitted model's splits.json, `data` to a captured SC2
data.pb response, and `older` and `modern` to the compressed order
streams. Regenerating against a changing catalog can select new fights.

```bash
python3 -B "$scripts/drill_catalog.py" "$runtime" "$work/catalog.json" --expansion "$work/archived.json"
inputs=("$battles" "$splits" "$data")
catalog=(--catalog "$work/catalog.json" --catalog "$work/archived.json")
python3 -B "$scripts/micro_coverage.py" "${inputs[@]}" "$work/main" "${catalog[@]}" \
  --orders "$older" --orders "$modern"
catalog+=(--catalog "$work/main/supplement.json")
python3 -B "$scripts/micro_coverage.py" "${inputs[@]}" "$work/related" "${catalog[@]}" --related --per-matchup 20
catalog+=(--catalog "$work/related/supplement.json")
python3 -B "$scripts/micro_coverage.py" "${inputs[@]}" "$work/support" "${catalog[@]}" --support
```

A pass with no eligible cases writes its coverage report only. Omit
missing catalogs in the following pass. Judge the support case on
survival and movement. Its presence says nothing about effective casting.
