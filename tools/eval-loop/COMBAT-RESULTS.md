# Rust combat results, Dec 27, 2026

**Keep the current ladder controller.** The pro-trained model won one
more solo drill than the released bot. Both struggled when several fights
shared a clock. Updating the three neural heads changed probabilities
without changing a command on the reserved comparison. No ladder gain
has been established. The experiments retained normal APM limits.

[Per-unit comparison](combat-practice/roster.md) · [Practice sets and rerun commands](combat-practice/README.md) · [Individual results](combat-practice/results.csv) · [Simultaneous fights](combat-practice/fronts.csv) · [Training](PRO-MICRO.md)

## What the replay comparison covers

We compared 20,436 historical Rust combat observations in 543 replays
with 33,538 observations in 168 held-out pro replays. Each order counts
once, split across eligible recipients. Match on ordered matchup, actor
form, nearest enemy type and distance band. Weight pro actions by the
Rust mix of matched situations. The roster includes 54 observed forms
across the three pro folds and Rust recordings. Historical Rust orders
cover only ten actor forms. Missing cells stay visible.

| Race | Rust votes matched | Direct target Rust / pro | Attack at point Rust / pro | Move back Rust / pro |
| --- | ---: | ---: | ---: | ---: |
| Terran | 51.7% | 68.4% / 4.6% | 10.5% / 46.5% | 12.5% / 21.4% |
| Protoss | 76.8% | 67.1% / 8.8% | 10.8% / 34.7% | 15.6% / 26.2% |
| Zerg | 63.4% | 76.6% / 4.7% | 9.1% / 45.1% | 7.6% / 25.9% |

All 18 actor and matchup comparisons with at least eight Rust games,
40 matched order votes and 20% coverage showed more direct targeting
and less point attacking. TvT matched only 0.8% of Rust votes on the
test fold. Do not generalize its small sample. Distances come from
sampled positions. Movement labels describe commands. A direct click
does not prove a shot or a kill. Player visibility, unit selection,
patches and recording cadence can differ.

## What the drills show

The local archive held 1,049 primary designs and 1,329 archived variants.
The replay inventory covered 1,187 pro origins. Local battle records were
available for 585, including 333 training origins. Among units represented
in those training contacts, count each matchup, side and unit form once.

| Coverage stage | Combinations covered |
| --- | ---: |
| Existing designs | 251 of 294 |
| 25 fresh training origins across all nine matchups | 286 of 294 |
| Seven related practice cases | 293 of 294 |
| One separate support survival check | 294 of 294 |

This measures roster presence. It does not establish that all abilities
were available, cast on the right target or used successfully. Five new
solo drills grant Blink or Storm based on nearby pro commands. Keep
casting opportunities, actual casts and outcomes separate.

We ran both Rust controllers against the same frozen pro-trained rival in
SC2 on Acropolis. The pro learner used the combat-only refit below.
One reversed ZvT start was repeated. All 38 comparisons matched spawn,
seed, starting types and rival hash. Only 13 of the 25 solo pairs
started combat on the same loop. These are training drills with scaled
rosters and one run per arm. They are descriptive.

| Drill | Released W-L-D | Pro learner W-L-D | Estimated trade, released / learner |
| --- | ---: | ---: | ---: |
| 25 solo | 14-10-1 | 15-9-1 | +2,537.5 / +3,162.5 |
| Five simultaneous bundles | 0-4-1 | 0-4-1 | −225 / −1,125 |
| Seven related cases | 4-3-0 | 4-3-0 | +712.5 / +1,525 |

Trade totals use the arena's estimate of opposing losses minus friendly
losses. Sixteen solo fights reappear in the bundles. Both controllers
won eight of those sixteen in isolation. In parallel, the released
controller won two sites, lost six and left eight unresolved. The learner
won two, lost eight and left six unresolved. Both converted only two of
their eight solo wins to site wins. The learner issued local orders at
all 16 sites. Giving a site an order alone did not preserve the win.
Solo and concurrent completion rules differ. Check each site's first
shot, damage and surviving force before diagnosing an attention problem.

## What the model learned

Across 48 two-base training pairs, 19 yielded 27 verified front
preferences. Seven were Terran, nine Protoss and eleven Zerg. We skipped
eleven pairs with unresolved base scores, ten with no usable combat
advantage, six without a reciprocal change and two without pressure on
both fronts. Team scoring preferred the opposite choice three times and
tied eight times. Some pairs contributed two fronts. No pair had identical
recorded starts. Ten had different facing or release state and nine
lacked complete snapshots.

The new loss rewards earlier army kills on the affected front. Later
reversals and damage to that base can veto the reward. The three heads
reproduced byte for byte. Their top action did not change on the
training decisions. Weighted top-choice agreement with held-out pros
was 50.08% Terran, 39.75% Protoss and 49.78% Zerg.

For a separate test, 14 new and two recurring reserved scenarios
covered all nine matchups. We repeated one reversed start and excluded
one ZvT with no pressure on the main. On the 15 valid observation
streams, the learner changed 12 opening requests versus the released
controller and **zero** versus the previous learner. Replaying the new
learner's streams through the previous one also yielded zero changes.
Fresh plays passed 12 of 15 economy checks for the released controller
and 10 of 15 for each learner. None of the three-way starts matched
exactly. These outcome differences cannot establish a refit benefit.

### Coverage weighting

Training used 27,061 pro orders. We tried reducing the influence of
common actor and matchup combinations. Validation and test weights
stayed unchanged. Lower log loss is better.

| Inverse frequency exponent | Validation log loss | Test log loss | Mean test loss across 60 groups with eight or more games |
| --- | ---: | ---: | ---: |
| 0, original | 1.38722 | 1.38278 | 1.33610 |
| 0.25 | 1.38837 | 1.38559 | 1.33210 |
| 0.5 | 1.39765 | 1.38685 | 1.33247 |
| 1 | 1.41411 | 1.41440 | 1.34930 |

The smallest correction helped 32 of those 60 groups but hurt pooled
prediction and changed no requests on the previous learner's 15
recordings. Keep the original training weights by default. Ranking only
the two shooting options also changed no requests. Reserving the
estimated lethal volley and freeing surplus shooters changed two of 26
valid training recordings. No shared combat win has been demonstrated.

## Changes and limits

* The optional pro controller now checks hazards at the shooter, along
  the shot's movement path and at the actual attack point. A remote
  hazard no longer vetoes point acquisition on another front. The games
  above predate this change. The hazard tests cover path, endpoints,
  retained orders and unit radius.
* The model predicts seven order families. It can change routine point
  acquisition and fallback movement during a reload. Rust still owns
  target identity, lethal volleys, melee approach, escapes, casts and
  Blink. Random uses the resolved race. These panels used standard
  profiles and do not establish results for rush or Random accounts.
* The final seven roster gaps in two-sided fights involved Colossus,
  Mothership, Widow Mine, Corruptor on both sides, Infestor and
  Overlord Transport. Their cases reuse training origins. A separate
  Viper diagnostic revealed that the ordinary combat rubric ended the
  game before the first action. The new survival rubric follows original
  tags. In one run the released bot retained both Vipers, the learner
  lost both, and neither issued an order. Automatic movement was visible.
  A trial adding 16 moves also lost both. We removed that rule.
* No individual target override was promoted. Verify improvement across
  the full roster first. Keep unit-specific handling for residual errors
  supported by evidence about that unit's mechanics.

The local run directory is
`~/sc2-local-arena/eval-loop/runtime/checks/foundation-1801/`.
See `combat/confirmed/feedback.json`, `combat/valid.json`,
`combat/roster-*/evaluation.json` and `pro/roster/` for detailed evidence.
The repository includes the drill inputs, action breakdown and compact
result tables. [The experimental combat heads](combat-practice/combat-heads.json)
are available for comparison. Raw replays and staged binaries stay local.
