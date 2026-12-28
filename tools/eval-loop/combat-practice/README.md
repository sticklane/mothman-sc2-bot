# Combat practice across the roster

These Dec 27 fixtures exercise every ordered matchup with training
origins only. See the [results](../COMBAT-RESULTS.md) and the
[historical action breakdown](roster.md). Keep these four sets separate.

| File | What to measure |
| --- | --- |
| [supplement.json](supplement.json) | 25 distinct training origins, scaled rosters and open terrain. Compare accepted orders, losses, surviving units and decisions on the same inputs. |
| [parallel.json](parallel.json) | Five simultaneous bundles using 16 of those fights. Compare each site against its solo version. A bundle reuses the solo origins. |
| [related.json](related.json) | Seven additional rosters from previously used training games. Group them by replay when counting evidence. |
| [support.json](support.json) | Survival of unarmed support under fire. Exclude this case from the army win rate. |

The [match results](results.csv) and [site results](fronts.csv) cover the Dec 27 runs.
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

From the repo root, set `arena` to the local arena, `baseline` to a
staged Rust roster, `candidate` to the staged candidate, `rival` to a
frozen opponent roster and `work` to a fresh output directory.
[Build and stage the rosters](../PRO-MICRO.md#run-practice-and-learn-from-the-results)
first. Each run starts actual SC2 and retains its inputs.

```bash
scripts=tools/eval-loop
mkdir -p "$work"
common=(--maps-dir "$arena/maps" --mode live --rival-arena "$rival" --seed 8193 --jobs 4)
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
