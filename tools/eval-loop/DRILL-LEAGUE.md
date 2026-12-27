# Compare tactical decisions across ladder bots

Use a frozen gameplay snapshot, a frozen copy of tools and a private arena copy of the bot packages. Each match runs two live controllers in a fresh SC2 game. The scenario and seed select a race-compatible opponent. The comparison requires matching opponent package hashes. The downloaded bot plays the same side as Mothman. A fixed-race bot only plays its own race. A Random bot gets each scenario's actual race. This does not test its choice of race.

## Run

Set ARENA to the arena directory containing bots/roster.json, maps and cache. Set RUNTIME to the evaluator runtime containing drill-gallery and checks. Set SNAPSHOT to the compiled gameplay snapshot with identity.json. Set PRO to the pro.gz file from drill_choices.py. Use an empty OUT directory outside the repo. Run these commands from the frozen tools/eval-loop directory.

```bash
python3 -B drill_catalog.py "$RUNTIME" "$OUT/catalog.json" --expansion "$OUT/extra.json"
for subset in catalog extra
do
  python3 -Bu drill_league.py --snapshot "$SNAPSHOT" --arena "$ARENA" --maps "$ARENA/maps" \
    --catalog "$OUT/$subset.json" --out "$OUT/$subset" --workers 12
done
```

Run the report alongside the workers. Omit --watch for one update.

```bash
python3 -Bu league_report.py --pro "$PRO" --out "$OUT/scoreboard" \
  "$OUT/catalog" "$OUT/extra" --watch 60
```

The catalogs retain map sources, exclusions and variants. Check defaulted_map before interpreting terrain-dependent drills. The expansion collects historical setups, including experiments. Distinct variants are correlated. Do not interpret a pooled record as a ladder rating.

One controller writes each output directory. Repeat its command to resume missing jobs. Finished errors stay recorded. To repeat a failed job, preserve the prior run and use a separate output directory with a subset of cases. The manifest checks catalog, runner, roster and snapshot identity. Keep bot package contents and maps fixed throughout the run.

## Interpret results

* progress.md counts verdict changes relative to Mothman. Check pairs.csv for each drill, net trade difference and accepted unit commands. A draw can be better than a loss. A no-damage draw can still be a bad decision. Positive trade differences favor the challenger. Trade is an estimate and does not measure objective success.
* Player one is called Mothman in the legacy arena winner field. Use challenger and p1_bot for identity. The CSV translates the field to win, loss or draw. Crashes, incomplete battles, extra production in a no-macro drill and passive fights are excluded from paired verdicts. Inspect runner.log when a bot fails. Some ladder bots assume they raised their army from workers.
* Matching a start, seed, unit mix and applied upgrades does not guarantee identical formation or timing. Confirm promising differences over repeats and against alternate responses. The proxy keeps the ladder client's opening observation and advances through empty setup frames internally. It normalizes game steps and map coordinates, ignores debug requests and blocks production commands in no-macro drills. This tests downloaded micro with each bot's normal strategic context and action budget. Check whether an action can be reproduced under Mothman's selection and camera rules.
* orders.csv counts differences on the same opening front with at least three shared pro game perspectives from one patch. Matching uses local armies, technology, distance and simultaneous activity. An empty file means insufficient shared evidence or no observed difference. later-review.csv shows same-tick differences for review only. The armies may already have diverged and some positions may be missing. The analysis files retain replay references, accepted orders and local consequences. A common choice is a hypothesis to test.
* Keep archived scripted runs separate from live comparisons. The Live tab shows names in scoreboard order. A recorded spell order does not prove the spell landed.

## Read Blink comparisons

Rebuild the pro index with the current drill_choices.py before comparing Blink. The report skips these comparisons for older indexes that lack selection counts. The analysis files record each observed Blink order with the replay loop, local Stalker count and full selection size. A single Blink order selects one local Stalker and no other unit. A group Blink order selects at least two Stalkers on the same front. A selection with just one local Stalker and additional units stays unclassified by size.

The attack_after_blink signal requires a later attack order from a Stalker on that front within the same four-second window. A teammate may give the attack. An order near the end of the window has little time for a follow-up. Review the next exchange and check actual displacements, weapon cooldowns and casualties before judging the decision. Replay orders alone cannot establish a successful cast or hit.

In exchanges.csv and the per-game analysis, each side's deaths are split by the recorded killer. The by_roster count covers units on the opposing front at the start of the window. The by_other count covers known killers absent from that set, including possible reinforcements or units missing from the position sample. The by_unknown count covers deaths without a killer tag. The arrays use the same order as deaths, with our losses first. These counts describe last hits and cannot attribute all damage to the killer.

## Which orders let the bot keep mining?

Generate a small catalog before running the league. It contains five reference setups and eighteen variants. Use the same snapshot and roster throughout.

```bash
python3 -B opponent_drills.py "$OUT/lines.json"
python3 -Bu drill_league.py --snapshot "$SNAPSHOT" --arena "$ARENA" --maps "$ARENA/maps" \
  --catalog "$OUT/lines.json" --out "$OUT/lines" --workers 4
```

A packaged Rust challenger needs `"continuous_clock": true` in its roster entry to check simulated time across setup. Its setup actions are suppressed and acknowledged as unsupported. Check that the bot actually issued accepted orders after play started. Keep related implementations together in train and validation splits.

* **Worker defense.** Compare a single attacking Probe with four or eight kiting Probes. Against eight, compare 75 and 100 minerals. Inspect the first accepted attack, group size and first production orders. Did an attack pull the builder off a gas order? Does the next worker resume the same job?
* **Recovery.** The four and eight attacker cases opt into `measure_recovery`. They keep playing to the time limit after the last attacker dies. Check minerals collected after clearance alongside the number of loops left. A blank means no observation, and zero minerals over a long window deserves review even after a clean hold. Compare totals only across equal windows in economy.csv. Look for eliminations in pairs.csv and the underlying arena.json.
* **Production.** Compare gatefixed and rushgate with the same Gateway, Pylon and defenders. Only the latter allows macro. Compare each bot to its paired control before comparing across scenarios. League seeds depend on scenario ID.
* **Runbys.** Change the screen or approach and check transfer to SCVs. In addition to worker kills, check losses, direct building targets and whether destroying the last building stopped the drill early.
* **Terran defense.** Move the Hellions nine tiles sideways. Check where the Marines fight and how many workers are lost before the Hellions can fire. Measure minerals over the full window.

The initial Acropolis comparison used public AI Arena packages. The 12PoolBot micro controller estimates losses before choosing a runby, combat or retreat. The Protoss bot really stops its opening and clears pending construction on worker rush detection. SmoothBrain estimates when combatants can contribute to a fight. These source observations motivate tests. Verify the actual orders in the drill before attributing results to a particular branch.


## How quickly does a raid pay off?

The extended runbys use a second building so a town hall loss need not end the game. Both sides continue to the requested deadline, even if one group dies. The opposing client supplies its own roster, town hall health plus shields and collected minerals. The measured economy starts on the first playable frame. Town hall and worker clearance times are the first observed game loop offsets. The replay tracker can record a death earlier within the preceding step.

* Use secondp and secondt to compare a guarded mineral line over 960 loops.
* Use screen, marines, flanking and detour to test stronger guards and alternate approaches over 672 loops. Chargez and charget check transfer to Charge Zealots over the same duration.
* Check runbys.csv for attacker losses, remaining town hall health, kills and actual defender income. The current pass threshold still reflects worker kills. Preserve separate objectives when choosing a change. Compare income only for complete windows that pairs.csv marks paired. An actual SC2 victory can end both the game and collection early. Review its end reason and replay separately.

## Do reinforcements get an order in time?

The six sc2-real-zvz-waves cases isolate a pattern from computer opening 5229046.
Four Roaches died before the main Zergling attack. These drills give control
of both groups immediately. They omit the economy, terrain and fog of that game.
Use the lines.json catalog above. Compare each controller on the same spawn
and seed with no displaced units.

* In line cases the 27 Zerglings start alongside the Roaches. In rear cases their starting x coordinate is 14 tiles farther back.
* Edge, mass and nest have 3/2, 5/4 and 7/6 enemy Roaches/Hydralisks respectively.
* Use accepted orders in p1_command_log relative to start_loop. Count distinct units reached before the first friendly death. Check replay losses on both sides, time to clear and surviving Roaches. A defender wipe can conceal a late dispatch.

On Acropolis seed 6791, 12PoolBot issued one order to all 31 units at the
start of edgerear. Mothman-Z gave its first 26 Zerglings orders at +256,
two loops after its fourth Roach died. In nestline Mothman cleared the
defenders and 12PoolBot lost its army. Test dispatch of idle support
separately from retargeting units already in combat.

The three sc2-real-pvz-waves cases keep the same defenses and split start
with four Stalkers and seven Zealots. Use them to test transfer across races.

In pairs.csv, ordered_units counts distinct starters with an accepted
command before the first loss of a starting unit. Compare against
starting_units for each side of the pair. first_loss_loop is relative to
the drill start. When the starting group takes no losses, first_loss_loop
is blank and orders count through the end. Missing order logs or incomplete
starting rosters leave all three fields blank. Check the duration, outcome
and trade before treating more orders as an improvement.

## Rotate the two slots

Use a private copy of the bot packages under the arena checks directory. The runner takes a compiled snapshot, the map directory, the frozen arena script and the scenario catalog. To retry a failed pairing, give a separate output folder and a JSON plan with case, seed, first, second and code for each duel.

```bash
python3 -B live_roles.py --snapshot "$SNAPSHOT" --runner "$RUNNER" --arena "$ARENA" --maps "$MAPS" --catalog "$CATALOG" --out "$OUT" --workers 4
```

The optional live-rivals directory under the arena root contains a frozen bots folder and live-rivals.json. The by_scenario lists override the by_race lists for tested roles. Each list contains package names. A missing compatible opponent stops the run. Paired scoring excludes games without accepted orders on both sides and quiet stalemates. A different rival hash invalidates the comparison. Rebuild the pool when packages change.
