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

**Next test.** The drill disables macro. Check full games for the same failure with macro enabled. Track the original workers after the threat leaves, whether a safe mineral patch is available, which controller owns each worker, and the first accepted gather order and deposit. Check both successful defenses and losses. If workers remain assigned to a finished defense, test releasing them in the operations controller. If they are free but receive no gather order, inspect economic reassignment. If only the isolated drill stalls, repair the drill before scoring recovery. Hold back fresh games for validation.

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
