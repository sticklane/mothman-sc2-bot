# How to choose and test a situation

The goal is a verified AI Arena rating of 1700 for each of the twelve entries, including Random and cheese. Use the ladder to choose problems. Use controlled SC2 starts to isolate decisions. Verify that improvements transfer to fresh games before changing a competition bot.

## Start here

Run from the repository root on the arena host. These commands use the existing review data. They leave the scheduler, release queue and neural weights alone.

```bash
arena="$HOME/sc2-local-arena"
python3 -B tools/eval-loop/situation_study.py "$arena" --batches 10
google-chrome "file://$arena/eval-loop/runtime/play/decisions/index.html#ladder-practice"
```

The first line of output is a new directory under `eval-loop/runtime/checks/situation-study-*`. Save its path with the experiment. The study takes a shared lock against the dashboard writer. A pending review means the prior refresh did not finish. Check the review job before using its output.

| File | What to inspect |
| --- | --- |
| `curriculum.json` | Coverage gained, rematches, offline prediction error and replay links for underpracticed defenses |
| `contacts.json` | Pairs of distinct bases, sampled unit indices and positions, time of each observation, losses and kill credit |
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

Planning freezes the current checkout with the evaluator's snapshot code and selects the configured baseline. It validates both arms and writes two plans plus `commands.json` under a fresh `checks/two-bases-*` directory. Record both snapshot names. To reproduce a plan use `--baseline NAME --candidate NAME` with the directory names from the plans. The candidate must contain this catalog and runner. For a change-specific test choose the immediately preceding bot snapshot as the baseline. The scheduler's default control may differ in many other respects.

When a local SC2 worker is available, run from the host with the normal Podman and Racket prerequisites. This uses one worker and runs arms sequentially outside the automatic queue.

```bash
python3 -B tools/eval-loop/parallel_practice.py "$arena" --seed 5207786 --run
```

The seed is a reproducible experiment choice. The runner pins the candidate harness and catalog for both arms, transfers only starting positions from the control, and targets each mineral line separately using the attacker's own vision. Keep `baseline/`, `candidate/`, replays, manifests and `comparison.json`. A missing natural, incomplete units, unpowered Battery, missing mining evidence, absent accepted attacks, differing fixtures or inconsistent worker totals invalidate the comparison. A failed comparison is not a draw.

Read `baseline_metrics.two_base` and `metrics.two_base`. Follow workers by starting cohort across evacuations. Check workers lost and active mining orders per starting worker over time at each line. Also check actual minerals gathered across both lines. The 1,080 net economy threshold doubles the existing single-line 540 convention for this diagnostic. It is uncalibrated. One line can subsidize a collapse on the other. Review the per-line changes before drawing conclusions.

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

The next agent should first inspect the most frequent uncovered cases, run the two-base pilot, check the two cohorts and orders in both replays, then test a single behavioral change against a frozen control. Keep diagnostic cases outside promotion evidence. Continue the normal release gates in [ROLLOUT.md](ROLLOUT.md). A positive result on one seed cannot authorize a weight change or ladder release.
