# Compare tactical decisions across ladder bots

Use a frozen gameplay snapshot, a frozen copy of tools and a private arena copy of the bot packages. Each match is a fresh SC2 drill against the scripted opponent. The downloaded bot plays the same side as Mothman. A fixed-race bot only plays its own race. A Random bot gets each scenario's actual race. This does not test its choice of race.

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
* For isolated follow-ups pass --command-control passive or --command-control no-move-after-attack to sc2-tactics-arena.py on a selected, seeded dummy duel. The first suppresses all player-one unit commands. The second suppresses Move after the first attack request, even for other units. These interventions preserve automatic fire and are for diagnosis only. Use an unmodified control with the same seed and --start-file pointing at the control's starts.json from the league case directory. Check p1_start_xy and suppressed_orders.

## Read Blink comparisons

Rebuild the pro index with the current drill_choices.py before comparing Blink. The report skips these comparisons for older indexes that lack selection counts. The analysis files record each observed Blink order with the replay loop, local Stalker count and full selection size. A single Blink order selects one local Stalker and no other unit. A group Blink order selects at least two Stalkers on the same front. A selection with just one local Stalker and additional units stays unclassified by size.

The attack_after_blink signal requires a later attack order from a Stalker on that front within the same four-second window. A teammate may give the attack. An order near the end of the window has little time for a follow-up. Review the next exchange and check actual displacements, weapon cooldowns and casualties before judging the decision. Replay orders alone cannot establish a successful cast or hit.

In exchanges.csv and the per-game analysis, each side's deaths are split by the recorded killer. The by_roster count covers units on the opposing front at the start of the window. The by_other count covers known killers absent from that set, including possible reinforcements or units missing from the position sample. The by_unknown count covers deaths without a killer tag. The arrays use the same order as deaths, with our losses first. These counts describe last hits and cannot attribute all damage to the killer.
