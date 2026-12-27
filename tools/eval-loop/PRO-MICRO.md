# Learn local combat decisions from pro replays and SC2 practice

The default Rust bots keep their current combat policy. The Cargo feature
`pro-micro` runs a frozen imitation policy. The feature `drill-feedback`
uses the same encoder and the three heads fitted to drill outcomes. Both
use the normal command scheduler, targeting checks and APM limits.
Training needs Python, NumPy and PyTorch. Rust inference runs without Python.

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

The model does not select a particular target, trigger Blink or direct a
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
    --repo-dir "$snapshot" --jobs 4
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
  --pair "$work/base" "$work/imitation" --pair "$work/live-base" "$work/live-imitation"
```

The live opponent uses its own observations and controls both fronts.
The default scripted opponent follows the fixture's attack plan. Use
`--profile-suffix R` or `--rival-profile-suffix R` for native rush profiles.
A live opponent may skip a front. The launcher reports a failed validation
and retains the evidence. Review failures before using any surviving pairs.

`micro_feedback.py` requires a training origin, the same case, spawn,
seed, rosters, upgrades, rival and duration, plus pressure on both lines.
Replay and receipt hashes must agree. It excludes the original 27 catalog
cases by origin, ties, duplicate replays and unpriced deaths. See
`feedback.json` for excluded pairs, score differences and model changes.

Each game scores minerals mined plus the replacement cost of enemy losses
minus friendly losses credited in the replay. Worker deaths enter once.
Trade value estimates combine minerals and gas. The optimizer increases
the relative log likelihood of eligible accepted actions in the higher
scoring trajectory. It normalizes by game and caps extreme reward weights.
Only the race heads change. Retain a step only if the mean KL divergence
from the pro policy on training examples stays within 0.005 and pro
validation log loss rises at most 0.5%. These are experiment settings.
A preference describes the whole game. Individual orders can be incidental.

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
  --contacts "$work/older.gz" "$work/recent.gz" --pair "$work/base" "$work/imitation" \
  --pair "$work/live-base" "$work/live-imitation" \
  --pair "$work/next-reference" "$work/next-candidate"
```

Each new practice selection uses the largest mean shortfall per matchup,
then prefers fresh professional replays with matching unit types on each
side of each front. Where no shortfall was observed, sample new high-value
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
