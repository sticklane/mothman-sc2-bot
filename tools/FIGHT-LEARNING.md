# Does a better forecast pick a better order?

Run from the repository root on a machine with NumPy, Racket and the arena replay libraries. The tools read archived games. They do not change the bot, promotion criteria, or the running scheduler. Store outputs outside the repository.

```bash
export PYTHONDONTWRITEBYTECODE=1 OPENBLAS_NUM_THREADS=1
arena="$HOME/sc2-local-arena"
runs="$arena/eval-loop/runtime/runs"
out=$(mktemp -d "$arena/eval-loop/runtime/checks/learning-XXXXXXXX")
export PYTHONPATH="$arena/pylibs${PYTHONPATH:+:$PYTHONPATH}"
python3 tools/eval-loop/fight_history.py "$runs" --estimate-energy > "$out/history.jsonl"
python3 tools/learn_fights.py --history "$out/history.jsonl" > "$out/forecast.json"
python3 tools/eval-loop/fight_orders.py "$out/history.jsonl" > "$out/orders.jsonl"
python3 tools/learn_fights.py --history "$out/orders.jsonl" > "$out/choices.json"
```

For owner observations use `python3 tools/learn_fights.py --runs "$runs" > "$out/health.json"` once independent categories are available. Keep this cohort separate. It measures changes in pooled health and shields by unit type. The tracker study measures starting units removed, misses partial damage and assumes full initial health. Its opening coordinates come from birth events. Dropping `--estimate-energy` tests sensitivity to the estimated starting energy. Neither cohort observes a counterfactual.

## Reading the scores

- Each test fold holds out an entire category, both arms and all versions. Training also excludes shared scenario IDs, replay paths and pairs of unit type sets, even across different army counts or reversed sides. Each scenario has equal total weight. The number of repeats is not the number of independent experiments.
- The trade is enemy losses minus friendly losses divided by both armies' initial value. Lower mean absolute error is better. Direction ignores zero observed trades and counts an abstention as a miss. Balanced accuracy averages gain and loss recall. Check both. A conservative policy can look strong in a sample full of losses.
- Compare the simulator against zero trade, the training mean, starting army value, a linear correction of the simulator, ridge regression and an eight-unit neural network. The network uses three fixed seeds. Combined adds the simulator estimate. With orders adds the first order per unit on the first game loop after setup. An issued order does not establish execution. Research, mode changes and fog can all affect outcomes.
- Check `paired.ranking` in the choices report. Both arms must share a run, scenario, recorded composition, positions, terrain, upgrades and estimated energy. Quantized positions can hide differences. Only pairs with different order features and different observed trades enter this ranking. Compare independently scored positions, direct paired training and always choosing one arm. Reversing arms negates the paired prediction. Check both raw correct counts and the scenario-weighted rate.
- The bots can act differently throughout the next eight seconds. This is a diagnostic of predictive information, not an isolated test of a single action. A controlled follow-up should vary only the order under test on the same build and seed and evaluate on fresh starts before using it in play.

## Testing one opening order in SC2

After each targeted or rotating tactics batch, the existing SC2 worker runs six additional paired fights from the same frozen candidate. Find the plans, raw observations, replays and comparisons under `runtime/order-trials/<batch>/`. These games are separate from promotion and ordinary replay mining. The experiment uses only the scripted arena opponent. It cannot change an Arena bot.

The first rotation plan repeats the six original controls with extra retreat space. Afterward each batch takes one field sample per controlled race from each of two sources. Pro training games span 2024 through 2026, with newer samples preferred at equal exposure. Local training games must pass the paired replay review in `owm_dataset` and exclude reserved opponents. Selection counts earlier plans, including skipped fights, and favors distinct replays, unit groups and matchups regardless of results. If there are too few eligible groups for the six slots, the controls run again.

The batch's `plan.json` records the replay SHA, player side, case sequence, tick, location, year, build and sampled counts. Only those counts transfer into the private `catalog.json`. These are synthetic open-field fights with two to ten basic ground units per side, full health and no upgrades. Starting offsets are 3.5 tiles for melee and 4.5 for ranged units on either side of centre. They do not reconstruct the player's orders, original formation or patch balance. For cross-validation keep each `family` in one fold using `family_fold`. Swapping sides or changing counts preserves that fold. Keep fixed controls separate.

In both runs the bot selects the units and decides when to act. At the opening observation the arena substitutes one action. One group attack-moves to the centre of visible enemies or moves an equal distance away. For open terrain the trial searches for extra pathable space behind the bot before spawning either army. Regular drills retain their original sites. Both arms screen the same two paths before assignment. Check each skipped trial for the reason and any blocked grid cell. Surrounds without a clear direction, conflicting selections, delayed orders and modified health or energy starts are skipped. All subsequent orders come from the bot. This measures the effect of a single opening instruction under the continuing policy.

Read `comparison.json` alongside both arm reports. Positive trade delta means attack lost less relative resource value over eight seconds or an earlier knockout. Look at remaining HP, final winner and signed forward movement too. Avoiding contact can preserve units while surrendering ground. The no-contact field measures the absence of observed deaths and net damage at the endpoints. Healing can hide damage.

Each comparison keeps the assigned outcome even if SC2 rejected an order. The execution subset requires acceptance and every selected tag showing the matching active order within two observations before a replacement. A shot can resolve before an observation. Treat this subset as a diagnostic. Do not use it to discard bad outcomes.

For later learning, only `inputs` contains the pre-order bot view. It records own units, visible enemies and zero-based selection indices into the sorted own roster. Unit fields follow `OpeningTrial.key` in `tools/opening_trial.py`. The other player's owner view is for matching and scoring only. Hold whole scenarios out together across seeds and revisions. Repeated games from the same start are not independent samples.

## Does the bot misjudge an army after losing sight of it?

Use the same arena and output directories as above. These two experiments train on the bot's recorded v2 inputs. The replay tracker supplies the outcomes. The loader checks the split and skips reserved records before opening their files. Each training opponent takes a turn as the test opponent. The experiments write only metrics and leave the deployed weights alone.

```bash
python3 tools/eval-loop/owm_dataset.py "$arena/eval-loop/runtime" > "$out/games.json"
racket tools/train-local-owm.rkt --army-cross-validation "$out/games.json" "$out/army"
racket tools/train-local-owm.rkt --army-cross-validation --spread-only "$out/games.json" "$out/spread"
```

The first run tunes the median, upper spread and unweighted army ratio. The second tunes only the spread. Check that all median predictions stay unchanged in the second run. Army value weights gas at 1.5 times minerals.

Read `leave_one_training_opponent_out` in each `metrics.json`. Compare the current network with the retrained network on the same frames. In `paired_by_matchup`, each game has one vote within each visibility group it entered. A game can enter several groups. Visible means some army value is in sight. Lost contact means only remembered army value remains. The last group includes both first contact yet to come and expired memories.

For the median estimate, compare mean absolute error. Lower is better. For the upper estimate, check both coverage near 80% and lower pinball loss. A shortfall of 100 costs 80 and an excess of 100 costs 20. Raising every estimate can improve coverage while increasing the loss. Review cases where visible army value exceeded the tracker total. Unit accounting or timing discrepancies can put the label below the model's minimum prediction.

These scores measure the network before the bot blends in other evidence. Check fresh opponents and paired full games before using a change in play. An improvement in prediction alone cannot tell us which order to issue.
