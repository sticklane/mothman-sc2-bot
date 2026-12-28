# Learn local combat decisions from pro replays and SC2 practice

[Current results](COMBAT-RESULTS.md) · [Full roster](combat-practice/roster.md) · [Run the combat sets](combat-practice/README.md)

The default Rust bots keep their current combat policy. The Cargo feature
`pro-micro` runs a frozen imitation policy. The feature `drill-feedback`
uses the same encoder and the three heads fitted to drill outcomes. Both
use the normal command scheduler, targeting checks and APM limits.
The optional `drill-choices` feature tests an additional direct attack
preference. Leave this feature off for ladder games. It lost more workers
in the first repeated evaluation.
Training needs Python 3.11 or newer, NumPy and PyTorch. Rust inference runs without Python.
Use [same-location controls](combat-practice/README.md#compare-the-same-fights-alone-and-in-parallel)
to check simultaneous fights before treating a lost site as a training label.

## What the models decide

A replay example describes one actor and the nearest sampled enemy within
12 map units. Inputs include both unit types, a recent order, friendly and
enemy counts, workers, distance and the local formation. The seven labels
are a direct target, attack at a point, movement toward, away or sideways,
hold and Blink. The label is the first eligible order issued in the next
36 loops. Each order has total weight one, divided across the eligible
recipients. Discard dead actors, form changes and invalid direct targets.

The three races share a 32-unit hidden layer. A separate linear head learns
each race's command distribution. The actor type selects the head, including
when a Random bot resolves its race. Rare or unsupported actors use the
existing controller. Only two decisions can change in this experiment.

* Use point attacks for routine fire when more than one target is in range.
  Preserve lethal volleys, contact threats, siege safety, intercepted orders,
  queues and active direct attacks.
* Allow a short step back or sideways during a reload if the normal planner
  has no step, both weapons reach, the path is clear and the actor stays in range.

The automatic attack check considers nearby hazards at the shooter and
destination and along the movement path. When retaining an existing
point order, use its actual destination. A hazard across the map should
leave this choice alone.

The action-family model does not select a particular target, trigger Blink or direct a
retreat. The replay tracker has sparse global positions and incomplete health,
cooldown and vision information. In the game the bot uses its own observation.
Disagreement can reflect missing state or a different role. Check the
first changed order and what happened at both bases.

## Train from the saved corpus

Run in the repository root. Pick a fresh output directory. The historical
order archive preserves its original split. The modern importer checks
hashes, removes overlaps, logs omissions and holds out the 2026 cohort.
[Battle comparisons](BATTLE-HISTOGRAMS.md) explains how to rebuild the contact index.

```bash
arena="$HOME/sc2-local-arena"
runtime="$arena/eval-loop/runtime"
checks="$runtime/checks"
work=$(mktemp -d "$checks/micro.XXXXXXXX")
scripts="$PWD/tools/eval-loop"
export PYTHONPATH="$PWD:$PWD/tools:$scripts:$arena/pylibs"
export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python OPENBLAS_NUM_THREADS=1
export CARGO_TARGET_DIR="$runtime/cargo-shared"
old="$checks/weave-1233/verified/orders.gz"
index="$checks/return-1223/mechanics/professional.jsonl"
battles="$checks/restart-1414/hist-study/battles.json"
python3 -B "$scripts/micro_orders.py" "$index" "$old" \
  "$runtime/play/decisions/decisions.sqlite" "$work/modern.gz"
python3 -B "$scripts/micro_imitation.py" "$work/older.gz" "$old"
python3 -B "$scripts/micro_imitation.py" "$work/recent.gz" "$work/modern.gz"
python3 -B "$scripts/train_micro.py" "$work/pro" "$work/older.gz" "$work/recent.gz"
python3 -B "$scripts/micro_sparring.py" "$battles" "$work/pro/splits.json" "$work/practice.json"
python3 -B "$scripts/micro_sparring.py" "$battles" "$work/pro/splits.json" "$work/exam.json" \
  --fold test --per-matchup 1
```

Inspect the split counts, validation loss, confusion matrices and pooled
baseline in `evaluation.json`. A shorter `--max-lag` in the extractor tests
sensitivity to the age of the observation. Use the training and validation
sets for changes. Reserve test replays for reporting.

### Check representation across the roster

Set `rust_contacts` to the compressed historical Rust actor rows with
the `ladder` split, in the same format as the pro contact rows.
Use the training split to identify opportunities. Keep the test audit
for reporting. The Markdown shows how often each order family occurs.
The JSON retains the nearest enemy and distance bands behind the averages.

```bash
for split in train validation test; do
  python3 -B "$scripts/micro_roster.py" "$work/roster-$split" \
    --pro "$work/older.gz" "$work/recent.gz" --rust "$rust_contacts" --pro-split "$split"
done
for power in 0 0.25 0.5 1; do
  python3 -B "$scripts/train_micro.py" "$work/roster-model-$power" \
    "$work/older.gz" "$work/recent.gz" --balance "$power"
done
```

The optional balance exponent divides training weights by the number of
order votes in the matchup and actor group raised to that power. Counts
have a floor of ten. Zero reproduces the default. Validation, test and
runtime eligibility keep their original weights. Inspect each matchup's
`actors` entries for game counts, order weights, top action accuracy and
log loss. A form can appear as context without enough training data to
control it.

## Run practice and learn from the results

Use an isolated checkout for a new weight export. In that checkout, copy
`$work/pro/policy.json` to `crates/mothman/src/defense/pro_micro.json`
before compiling. The committed weights already support both features.
The local example uses the archived native race profiles. Point the two
variables below at the current verified arena and immutable runner snapshot
when changing builds. The launcher refuses to overwrite output directories.

```bash
baseline="$checks/unlock-1514/drills"
snapshot="$arena/snapshots/eval-loop/candidate-b3183eb0c1a1135ffbac"
build_micro_policy() {
  cargo +nightly-2026-08-15 build --offline --locked --release -j 5 \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl \
    --bin matchplay --features "$1"
  python3 -B "$scripts/micro_duels.py" stage "$baseline" \
    "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/matchplay" "$2"
}
run_micro_cases() {
  python3 -B "$scripts/micro_duels.py" run "$@" --maps-dir "$arena/maps" \
    --repo-dir "$snapshot" --jobs 4 --two-base-release-loop 380
}
build_micro_policy pro-micro "$work/frozen"
run_micro_cases "$baseline" "$work/practice.json" "$work/base"
run_micro_cases "$work/frozen" "$work/practice.json" "$work/imitation" --start-from "$work/base"
live=(--mode live --rival-arena "$work/frozen")
run_micro_cases "$baseline" "$work/practice.json" "$work/live-base" "${live[@]}"
run_micro_cases "$work/frozen" "$work/practice.json" "$work/live-imitation" \
  "${live[@]}" --start-from "$work/live-base"
python3 -B "$scripts/micro_feedback.py" "$work/pro" "$work/learner" \
  --contacts "$work/older.gz" "$work/recent.gz" \
  --contrast "$work/base" "$work/imitation" "$baseline" "$work/frozen" \
  --contrast "$work/live-base" "$work/live-imitation" "$baseline" "$work/frozen"
```

The live opponent uses its own observations and controls both fronts.
The default scripted opponent follows the fixture's attack plan. Use
`--profile-suffix R` or `--rival-profile-suffix R` for native rush profiles.
A live opponent may skip a front. The launcher reports a failed validation
and retains the evidence. Review failures before using any surviving pairs.

`micro_feedback.py` requires a training origin, the same case, spawn,
seed, rosters, upgrades, rival and duration, plus pressure on both lines.
Replay and receipt hashes must agree. It excludes the original 27 catalog
cases by origin, duplicate replays and unpriced deaths. See
`feedback.json` for excluded pairs, score differences and model changes.

## Check the orders before assigning credit

Use `--contrast LEFT_RUN RIGHT_RUN LEFT_ARENA RIGHT_ARENA` for new pairs.
It executes the named native packages locally and uses a loopback socket.
Use only trusted builds. Install the Python packages `websockets` (13 or
later) and `s2clientprotocol` in the analysis environment. Each package
must first reproduce its own complete request stream byte for byte. The
other package then sees those same observations up to its first different
request. Responses after that decision belong to the original game.

Check a proposed update against a complete, valid two-base run first.
The batch report lists cases with any changed request. Inspect the first
difference for a tactical change before spending another game on the case.
Use single-case mode for incomplete runs or for a closer look at one base.

```bash
python3 -B "$scripts/duel_replay.py" --batch "$work/live-base" \
  "$baseline" "$work/frozen" --out "$work/changes.json"
case_dir=$(find "$work/live-base" -mindepth 1 -maxdepth 1 -type d -name 'practice-tvz-*' -print -quit)
python3 -B "$scripts/duel_replay.py" "$case_dir" \
  "$baseline/bots/Mothman-T/Mothman-T" "$work/frozen/bots/Mothman-T/Mothman-T" \
  --out "$work/first-change.json"
python3 -B "$scripts/guard_progress.py" "$case_dir" > "$work/lines.json"
```

Each run must show the reverse switch on the same base, actor type,
nearest enemy type and elapsed game loop. Credit only accepted recipients
of those changed orders. A different camera request, a new target within
the same command family, a missing order, or just a different final score
cannot supply this signal. Move direction comes from the actual receipt.
The report lists the switches and skipped pairs. The older `--pair` mode
credits whole trajectories and can still load historical captures without
transcripts. Keep those counts separate. Every race needs usable examples.

The fixed release is for isolated two-base defenses on a four-loop step.
At release 380 the workers spawn at 364, Gather at 368 and the combatants
spawn for the first owner observations at 380. The runner rejects late
setup and early shots. Facing can still vary. The line report follows each
starting cohort, measures worker hits, and uses cooldown rises as evidence
of firing during the first 112 loops. Replaying orders verifies a choice.
Only fresh games can test its effect on the outcome.

Score each affected base independently. Estimate the trade by assigning
tracker deaths to the closer town hall. Add five minerals per local deposit
and subtract friendly replacement costs from enemy replacement costs.
Worker deaths enter once. Skip transfers, unpriced kills, unverified worker
losses and totals that disagree with the actual mined minerals. Skip ties
on a base even if the game result differs. Opposite outcomes at two bases
can provide separate examples from one pair. They share the same game.
Each example still includes the rest of that fight and its reinforcements.
The older whole-game option uses total mined minerals and both fronts.
Trade value estimates combine minerals and gas. The optimizer increases
the relative log likelihood of eligible accepted actions from the higher
scoring side of the comparison. It normalizes each example and caps extreme reward weights.
Only the race heads change. Retain a step only if the mean KL divergence
from the pro policy on training examples stays within 0.005 and pro
validation log loss rises at most 0.5%. These are experiment settings.
Repeat unstable cases before changing the live controller.

## Check transfer and choose the next drills

Copy `$work/learner/heads.json` to
`crates/mothman/src/defense/pro_feedback.json` in the isolated checkout.
Keep the original encoder and the frozen opponent unchanged during comparison.

```bash
build_micro_policy drill-feedback "$work/updated"
run_micro_cases "$baseline" "$work/exam.json" "$work/control" "${live[@]}"
run_micro_cases "$work/frozen" "$work/exam.json" "$work/reference" \
  "${live[@]}" --start-from "$work/control"
run_micro_cases "$work/updated" "$work/exam.json" "$work/candidate" \
  "${live[@]}" --start-from "$work/control"
python3 -B "$scripts/micro_outcomes.py" "$work/control" "$work/reference" \
  "$work/candidate" --out "$work/comparison.json"
python3 -B "$scripts/micro_sparring.py" "$battles" "$work/pro/splits.json" \
  "$work/next.json" --round "$work/practice.json" "$work/learner/feedback.json" --per-matchup 1
run_micro_cases "$work/frozen" "$work/next.json" "$work/next-reference" "${live[@]}"
run_micro_cases "$work/updated" "$work/next.json" "$work/next-candidate" \
  "${live[@]}" --start-from "$work/next-reference"
python3 -B "$scripts/micro_feedback.py" "$work/pro" "$work/second" \
  --contacts "$work/older.gz" "$work/recent.gz" \
  --contrast "$work/base" "$work/imitation" "$baseline" "$work/frozen" \
  --contrast "$work/live-base" "$work/live-imitation" "$baseline" "$work/frozen" \
  --contrast "$work/next-reference" "$work/next-candidate" "$work/frozen" "$work/updated"
```

Each new practice selection uses the largest mean shortfall per matchup.
It matches unit types on the affected front, using both fronts for older
records. Both battles still run. Pass the union of previously played
training cases when the feedback report covers multiple rounds. Where no shortfall was observed, sample new high-value
contacts. Replay positions, force sizes and terrain are adapted for practice.
The two real mining bases run on Acropolis. The catalog also includes
`expansion_contacts.json` with worker raids, hall focus and ability controls.
Keep those cases for scripted evaluation. A live opponent chooses its own
targets and ignores the scripted hall switch.

Compare worker losses, army trades, mining, command distribution and both
halls separately. Match the exact opening with `micro_transfer.py` where
possible. Same seed and spawn can still produce different facing and release
timing. Repeat unstable outcomes and audit the receipt before attributing a
gain. Only training cases can select new practice or update weights.

### Train on combat at the affected base

Use `--combat` with `--contrast` for new combat fits. Supply one or more
sets of runs and their original packages. Keep the pro encoder fixed and
fit the three race heads. Historical `--pair` recordings lack the two-way
command check and cannot enter this fit.

```bash
python3 -B "$scripts/micro_feedback.py" "$work/pro" "$work/combat" \
  --contacts "$work/older.gz" "$work/recent.gz" --combat \
  --contrast "$work/live-base" "$work/live-imitation" "$baseline" "$work/frozen"
```

At the first verified switch, start a ten-second clock on that front.
Count enemy-credited deaths of nonworker units by location, excluding
buildings. Subtract friendly losses from enemy losses at estimated
replacement cost. Average that running advantage over 224 loops. For
example, killing a Marine halfway through the window adds 25. Killing
it one quarter of the way through adds 37.5. Earlier kills matter even
if the final counts match. Shots, damage to survivors and spell effects
without kills need separate inspection.

Read `line_rewards` in `feedback.json` with its top-level `reward` field.
For `army_value_10s`, `score` is that average. The report also records
the trade at five seconds, ten seconds and the end, plus the final local
score including mining. Exclude incomplete windows, ties and advantages
that reverse at ten seconds, at the end or in the final local score.
Income can veto a bad outcome. It cannot create a combat preference.
The second base never supplies the first base's reward.

Check `practice_scores` per race before launching another replay batch.
The preferred action scores compare the model's first choice with the
better arm. The change fraction covers both arms. Each preference
contributes equal weight. A better probability can leave every first
choice unchanged. Verify the actual Rust request with `duel_replay.py`.
An output directory contains experimental weights. Building the Cargo
feature alone uses the checked-in snapshot. To exercise a new fit, stage
its `heads.json` with the matching source encoder in an isolated copy
before building.

For evaluation, `micro_outcomes.py` reports the same army metrics from
release across all fronts on a shared set of priced, complete windows.
Check the starting side, opponent build and exact setup counts. Compare
both controllers on identical transcripts before attributing any change
in trades to the model. Reruns can vary even with identical policies.

### Decide which behavior to keep

Compare each defending roster in `by_defender_roster` before using the
combined result. Mixed groups count once. Check that the proposed order
actually changed for the intended unit. Keep a narrower change when
worker survival, army trades or mining improve without losing the
objective. A tied pass count can still be useful progress. Check the
affected units against another active opponent and replay unaffected
units on the same inputs. Keep measuring regressions separately.
[The Marine trial](COMBAT-RESULTS.md#when-marines-should-shoot-a-baneling)
illustrates the comparison.

### Learn from the fight where an order changed

Pass `--local-only` to the training sampler to ignore old whole-game
preferences when selecting the next fights. It still excludes every
previous training origin. For the largest shortfall in each matchup,
prefer a new formation with the same defender and nearest enemy types at
the affected base. Use roster overlap to break ties. The evidence field
`repeated_contact_types` describes the roster. Verify actual proximity
and orders separately. A new opponent composition can change the answer.

```bash
python3 -B "$scripts/micro_sparring.py" "$battles" "$work/pro/splits.json" \
  "$work/next-local.json" --round "$work/practice.json" "$work/learner/feedback.json" \
  --local-only --per-matchup 1
```

Each `micro_feedback.py` fit also writes `choices.json`. A comparison can
vote only for an accepted opening switch between a target and a point on
a credited base. Skip mixed actor and nearest-enemy pairs at that base.
Count one vote per source replay and unit pairing. Conflicting repeats
abstain. Keep at least two net independent votes for direct attacks.
An empty list leaves every neural decision alone.

For an isolated trial, copy the learner's `heads.json` and `choices.json`
to `crates/mothman/src/defense/pro_feedback.json` and
`crates/mothman/src/defense/pro_choices.json` together. Build
`drill-feedback` and `drill-choices` against that same source. The latter
can keep the controller's direct target when the model proposes an
attack at a point and the actor has no recent recorded command.
This condition can recur later in a game. Test whether the orders change
on both recorded streams. The runner rejects reversed starting sides
even if the map and seed agree. Retain these failures in the run log.

In the Dec 27 practice round, 12 training pairs gave seven additional
base preferences. The refit changed probabilities without changing
commands on 11 valid learner recordings. The extra preference changed
six of them. In two separate PvZ test scenarios repeated three times,
it lost 75 Probes versus 48. In two repeats the natural's score fell
while the team score rose. Keep test outcomes out of the next fit.
See `slide-1734/report.md` under the arena checks directory.

## Learning which enemy to shoot

A direct attack can agree with the pro command family and still hit a
different enemy. The optional Rust feature `target-rank` scores a fresh
ranged volley inside the existing focus planner. It preserves active
attacks on candidates, finishing shots, siege safety, reloads, shared blast
responses and the default choice within a unit type. It has no command
channel of its own. The same scheduler and APM limits apply.

The extractor uses the latest strictly earlier tracker sample within 36
loops. Each unqueued click counts once. A candidate needs a selected shooter
with a compatible weapon in estimated reach. Dead units and units changing
form during the gap are excluded on both sides. Integer positions, base
weapon ranges and a one-tile allowance for combined radii approximate a
shot. A replay sample cannot establish player vision, actual readiness or
upgrade effects. Rust uses observed units and the planner's real reach tests.

Fit a conditional logit on enemy type, shooter count, nearest and mean
distance, exposure to return fire and prior targeting. Choose regularization
and shared or race-specific coefficients by validation log loss before
applying practice. Test scores estimate click agreement among recoverable
orders. Tied maxima split credit equally. The paired interval in `gain_95`
resamples whole games with equal game weights. The repeat baseline prefers
previously clicked targets, then more shooters, then the nearest shooter.

Use the shell variables and functions above. SciPy is needed for the fit.
Use a separate build workspace when testing new weights. Keep the packaged
control, frozen pro opponent and all candidate packages for input replay.

```bash
catalog=$(find "$work/live-base" -name data.pb -print -quit)
splits="$work/pro/splits.json"
python3 -B "$scripts/target_samples.py" "$splits" "$catalog" "$work/picks.gz" \
  "$old" "$work/modern.gz" > "$work/coverage.json"
python3 -B "$scripts/target_rank.py" "$work/picks.gz" "$work/aim"
python3 -B "$scripts/micro_sparring.py" "$battles" "$splits" "$work/mixed.json" \
  --targets "$catalog" --round "$work/practice.json" "$work/learner/feedback.json"
cp "$work/aim/policy.json" crates/mothman/src/defense/target_rank.json
build_micro_policy target-rank "$work/pro-targets"
run_micro_cases "$baseline" "$work/mixed.json" "$work/left" "${live[@]}"
python3 -B "$scripts/duel_replay.py" --batch "$work/left" \
  "$baseline" "$work/pro-targets" --out "$work/target-changes.json"
```

Inspect the first request differences. Skip unchanged starts. Pass one
`--name` per changed case if only a subset merits a challenger game.

```bash
run_micro_cases "$work/pro-targets" "$work/mixed.json" "$work/right" \
  "${live[@]}" --start-from "$work/left"
python3 -B "$scripts/target_rank.py" "$work/picks.gz" "$work/fit" --splits "$splits" \
  --contrast "$work/left" "$work/right" "$baseline" "$work/pro-targets"
cp "$work/fit/student.json" crates/mothman/src/defense/target_rank.json
build_micro_policy target-rank "$work/student"
python3 -B "$scripts/micro_sparring.py" "$battles" "$splits" "$work/next-targets.json" \
  --targets "$catalog" --round "$work/practice.json" "$work/learner/feedback.json" \
  --round "$work/mixed.json" "$work/fit/report.json"
```

Run fresh paired starts for the student. Repeat all earlier `--contrast`
arguments on each fit and supply the combined training catalog to
`--round` when one report covers several batches. Add `--test` only for
a frozen evaluation. `--targets` requires a ranged defender and two enemy
types on the same front. It reports uncovered matchups. The smaller
teaching sets are intentionally separate from the exam.

Each preference requires the reverse switch on the other recording at the
same elapsed loop, base, shooter type and nearest enemy type. Both targets
must be visible near that base. The shooter must be ready. Within 36 loops the
first observed weapon cooldown rise must coincide with the selected
enemy in the shooter's engaged target field. Discard replacements before
that shot, missing units and ambiguous fire. A discharge can still miss or
hit after the target dies. Check the per-arm `shots` in
`report.json`. Keep an active choice eligible through windup only if
every proposed shooter already aims there and the same choice still wins.
Score only the affected base and exclude unreconciled losses and deposits.
The two sides provide separate observations of one choice. One replay
origin has a total training weight of one across all repetitions.
`policy.json` proposes shots. `student.json` also requires a positive mean
local trade and net score change for each shooter and ordered target-type
pair. Average repeats within a source replay before comparing origins.
Missing evidence preserves the existing choice. Inspect `switch_results`
and the paired games for sample size and transfer before promotion.

## Learn when to move workers between bases

Use two trusted native packages that differ only in the worker decision.
Keep the same frozen pro-trained opponent. Set `worker_trial` to the staged
arena with the proposed earlier mineral walk. The example uses the
training catalog and shell functions above.

```bash
run_micro_cases "$baseline" "$work/practice.json" "$work/miners" "${live[@]}"
run_micro_cases "$worker_trial" "$work/practice.json" "$work/move" \
  "${live[@]}" --start-from "$work/miners"
python3 -B "$scripts/worker_feedback.py" "$work/pro/splits.json" "$work/walks.json" \
  --contrast "$work/miners" "$work/move" "$baseline" "$worker_trial"
python3 -B "$scripts/micro_sparring.py" "$battles" "$work/pro/splits.json" \
  "$work/next-miners.json" --round "$work/practice.json" "$work/walks.json" \
  --per-matchup 1
```

Repeat `--contrast` for additional runs of this policy pair. Use the union
of the played training cases with `--round`. The next drill prioritizes
similar units at the starting base where the two policies differed most
in team score. Both fights still run.

Each package must reproduce its own command stream. On both recordings
the first change must add the same immediate gather order at the same
loop offset, for workers matched by release position, targeting the same
patch. The trial must show SC2 accepting it and every worker taking that
order at the next sample. Starting formations and mining jobs must match.
Unit facing may still vary. The report records exact setup equality
separately. A match supports a practice preference, with no guarantee of
causation.

Count deaths at the worker's original base even after a transfer. Require
replay deaths to agree with the starting groups and delivered loads to
reconcile with total minerals. Prefer an order only if the group loses
fewer workers, total worker deaths do not increase and team score improves.
Team score adds minerals gathered to estimated net replacement value
including buildings. Average repeats within each replay before voting.
A tie or no usable votes keeps the original policy.

This binary choice guides practice. It does not update the combat heads
or enable the candidate on the ladder. Check both halls on held-out games
and compare the command streams in both directions. Report games where
neither policy changes an order separately. Never fit on those exams.
