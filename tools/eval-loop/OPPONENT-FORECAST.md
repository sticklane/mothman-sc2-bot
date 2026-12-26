# Opponent forecasts under fog of war

Use the replay model to ask what one side could infer when a decision was made.
This is offline evidence. No inference result orders a unit, changes a build
or consumes APM.

## What reaches the model

The observer runs the replay with fog enabled for one player. Every 16 loops
we read identified units from that player's raw view. We exclude radar
blips and unidentified cloaked units. At each 15-second boundary the input
contains the game clock, our completed and in-progress counts by type,
visible enemy counts, last sighting ages, peak simultaneous counts and
newly observed enemy tags per type. Worker counts also distinguish which
player's observed, completed town hall is closest within the existing
base radius. A third category covers workers away from any such hall.
Each category retains its peak across the last 15 seconds. A scouting
worker in our mineral line and a worker beside its own Hatchery need not
imply the same income. Tags only deduplicate observations.
No tag value, name, result, map, replay length, opponent race from metadata
or hidden tracker fact is a feature. The initial sample is at 15 seconds.

A separate pass reads the other player's tracker state at the observation
time and 15, 30, 45 and 60 seconds later. The two collection rates are
resources per minute. They and active workers use the last stats sample at
or before each target, at most 159 loops old. Gas counts include completed
live gas buildings. Army counts include completed combat and support units,
normalize modes and exclude plain Overlords, summons and construction.
The research catalog excludes cosmetic markers. Review it on patch changes.
Missing labels and horizons beyond game end contribute no loss.

Each model shares two hidden layers across the five horizons. It fits scaled
absolute error for economic quantities, a robust loss on log unit counts
and binary cross entropy for completed upgrades. The control trains the
same heads on our units, our buildings and the clock. Model selection uses
validation loss. Train once with worker locations and once without them.
For each output family, select the lower error on all eligible validation
samples across the five horizons. Use mean absolute error for the economy,
summed count error for the army and Brier score for research. Export the
selected outputs in one network. Whole replay hashes stay in one split. The report also
isolates games against names absent from training. Identity overlap is
possible across different account names. This is a replay holdout, with
no guarantee that training games predate test games.

## Run again

Use Python with the project's replay dependencies, NumPy and PyTorch for
training. The numeric weights need NumPy for inference. Run these commands
from the repository root. The files under the arena are private local
evidence and can be replaced with new captures and manifests.

```sh
A="$HOME/sc2-local-arena"
D="$A/eval-loop/runtime/checks"
V="$D/swarm-1535"
ARC="$D/archive-2028"
LAB="$V/estimator"
OUT="$V/repeat"
OLD="$D/return-1223/growth/ladder-analysis/replays.jsonl"
NEW="$D/funds-1446/fresh/score/replays.jsonl"
PRO="$D/flow-1121/guarded/production/reference.json"
export PYTHONPATH=".:tools:tools/eval-loop:$A/pylibs"
export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python
export OMP_NUM_THREADS=5 OPENBLAS_NUM_THREADS=4
mkdir -p "$OUT"
python3 -B tools/eval-loop/enemy_vision.py "$ARC/vision" "$OUT/train.jsonl" \
  --pins "$LAB/all.pins.json" --jobs 8
python3 -B tools/eval-loop/enemy_forecast.py train "$OUT/train.jsonl" \
  "$OUT/counts" --fast --epochs 18 --seed 7331 --without-location
python3 -B tools/eval-loop/enemy_forecast.py train "$OUT/train.jsonl" \
  "$OUT/spatial" --fast --epochs 18 --seed 7331
python3 -B tools/eval-loop/enemy_forecast.py select "$OUT/train.jsonl" \
  "$OUT/counts" "$OUT/spatial" "$OUT/models"
python3 -B tools/eval-loop/enemy_vision.py "$V/observer" "$OUT/held.jsonl" \
  --ladder "$OLD" "$NEW" --count 0 --jobs 6
python3 -B tools/eval-loop/scout_contacts.py "$PRO" "$OLD" "$ARC/pairs" \
  "$OUT/contacts.json" --target-workers 6
python3 -B tools/eval-loop/enemy_review.py "$OUT/train.jsonl" "$OUT/held.jsonl" \
  "$OUT/models" "$OUT/review" --contacts "$OUT/contacts.json"
```

Open `review/index.html` for the time slider and `review/report.md` for
the comparison. The JSONL inputs contain the hidden targets. The prediction
command needs only a player-view capture and the weights.

```sh
MID=385d05f502fc8195e66aa6e20233c383df0b5982e9de31f1acd722708b67856d-2
python3 -B tools/eval-loop/enemy_forecast.py predict "$LAB/selected/vision.npz" \
  "$V/observer/out/$MID.json.gz" 300
```

Set `MID` to a capture's replay digest followed by a hyphen and its
observer player number. Predictions are fractional counts and research
probabilities. Do not turn small positive counts into confirmed sightings.
On CPUs without accelerated lower precision matrix multiplication omit
`--fast`. The exported weights remain single precision.

For a new sample replace `--pins` with `--ladder "$OLD" "$NEW" --count 8400
--archive "$ARC/archive.sqlite"`. Pin every external test game before
sampling. The archive grows, so save the generated observer list beside
the weights. The extractor skips internal matches, MicroDummy opponents
and recordings too short for one sample. Compare requested and usable
views. Missing frames within a capture fail extraction.

## Read the comparison

Recent tournament replays require engine builds unavailable to our local
player observer. Compare the frequency of explicit enemy-unit targets using
the same game-event channel on both sides. Each player contributes ten
30-second windows in the first five minutes. Weight directed pro matchups
to the Rust distribution. A command targeting a worker establishes contact.
Income still has to be estimated. Seeing a mineral line without issuing a target
command is common. The paired Rust table measures this difference.
The direct-target study uses the larger historical ladder manifest with a
precomputed unit index. The forecast study also accepts newer observers.

## After a major trade

```sh
python3 -B tools/eval-loop/remax.py "$PRO" "$OUT/late" --ladder "$OLD" "$NEW" --jobs 6
python3 -B tools/eval-loop/remax_report.py "$OUT/late"
```

Read `late/report.md` alongside the paired before and after records in
`late/fights.jsonl`. Army recovery, returning to 200 supply, and introducing
a new advanced type are different outcomes. The report discloses
which fights have enough follow-up. A new unit may have been paid for
before the exchange. Inspect the first order, morph and completion
before treating it as a response. Do not infer a deliberate sacrifice
from casualties alone.
