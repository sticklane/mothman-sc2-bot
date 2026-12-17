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

In both runs the bot selects the units and decides when to act. At the opening observation the arena substitutes one action. One group attack-moves to the centre of visible enemies or moves an equal distance away. Both targets must be legal under the terrain screen. Surrounds without a clear direction, conflicting selections, delayed orders and modified health or energy starts are skipped. All subsequent orders come from the bot. This measures the effect of a single opening instruction under the continuing policy.

Read `comparison.json` alongside both arm reports. Positive trade delta means attack lost less relative resource value over eight seconds or an earlier knockout. Look at remaining HP, final winner and signed forward movement too. Avoiding contact can preserve units while surrendering ground. The no-contact field measures the absence of observed deaths and net damage at the endpoints. Healing can hide damage.

Each comparison keeps the assigned outcome even if SC2 rejected an order. The execution subset requires acceptance and every selected tag showing the matching active order within two observations before a replacement. A shot can resolve before an observation. Treat this subset as a diagnostic. Do not use it to discard bad outcomes.

For later learning, only `inputs` contains the pre-order bot view. It records own units, visible enemies and zero-based selection indices into the sorted own roster. Unit fields follow `OpeningTrial.key` in `tools/opening_trial.py`. The other player's owner view is for matching and scoring only. Hold whole scenarios out together across seeds and revisions. Repeated games from the same start are not independent samples.
