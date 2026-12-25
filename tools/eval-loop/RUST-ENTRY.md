# Rust entry drills

The catalog in `rust_entry.json` exercises the exact Mothman-PR and
Mothman-ZR ladder launchers. Each race has a separate roster with both
frozen packages. Each package plays the same scripted opponents.

## Run one pair of releases

The [scheduled comparison](SITUATION-TRAINING.md#compare-rust-releases) runs
all four scenarios once per plan after the opening checks. To reproduce the
tactical batch alone, run this from the repository root with a new output
directory.

```bash
arena="$HOME/sc2-local-arena"
out="$arena/eval-loop/runtime/checks/rust-entry-$(date +%s%N)"
python3 -B tools/eval-loop/rust_practice.py "$out" --refresh ladder/refresh --batch 3
```

Read `comparison.json` for launcher hashes, worker kills, surviving
attackers, losses, attack orders and end reasons. Each run retains both
replays, the four-loop observations and each side's setup. These trials
compare the actual ladder launchers with synthetic opponents. The
defenders did not replay the original players' orders.

## Replay basis

- Game 5232955 versus Tanuki on Persephone. Six Zealots received a point attack toward the enemy main at loop 3525. Two Bunkers at tracker coordinates (64, 35) and (69, 36) completed at 2707 and 2751. At 4560 four tracked Marines coincided with each Bunker and a ninth was nearby. Marine last hits killed all six opening Zealots between loops 4529 and 5522. They killed one enemy and zero workers in the first 45 seconds. The fixture supplies two four-Marine garrisons, one free Marine and four synthetic SCVs.
- Game 5234294 versus LoremIpsum on Ley Lines. Six Zealots received the same kind of opening attack at loop 3489. The first casualty at 4522 was a Zergling around (45, 58). The wave killed 26 enemies including 18 workers over 45 seconds and all six survived through 6:00. The fixture supplies two local Lings, one Queen and eight synthetic Drones behind them.

### Zerg on the Pylon slope

Game 5234140 versus Zuli used Random rush and drew Zerg. Use the Zerg
rush launcher to fix the race. All 12 original attackers died on the
slope at (156 to 158, 78 to 80). Lings killed six, Queens two and a
relocated Spine four. There was no withdrawal.

Keep the northwest start. Two defending Ling positions come from target
snapshots at different loops. The attack formation, two more Lings and
the Queen placement are estimates. The Spine uses the observed root
command, which the drill snaps to (165, 81). The mobile control removes
only that structure. No workers are present. Compare surviving units,
whether the defenders fell and when the Spine became visible.

Across four matched pairs, four of 96 attackers survived with the
Spine. Across two mobile pairs, 37 of 48 survived. The first observation
of the Spine occurred at the first casualty or up to 75 loops later
in the eight defended runs. The actual replay cannot establish that timing.
The scripted Spine accounted for a larger share of kills than the real
one. Use these trials to test decisions on new vision. See the local
`reentry-1622/zerg/` reports for inferred positions and captures.

## Verify the first decision

SC2 may draw the opposite starting side even with a fixed seed. Reject
unmatched spawns. In early trials one Zealot entered with eight shields
in one run and 44 in the other. The shared spawn now gives both players
a first observation before combat. Require matching owner rosters,
positions, health, energy, weapon readiness and cargo. The harness
retains unit tags for tracing, but tags can differ across games.
Use `opening_condition` for this comparison. A spell energy adjustment
can delay `fight_snapshots.start` until the next observation.

Keep the 45-second window open through periods without damage.
Elimination can end the trial sooner. A withdrawal may be followed by an
attack along the same route, so a quiet interval alone cannot establish
that survivors escaped. Compare repeated runs before attributing a
difference to policy. Identical opening rosters still allow different
target choices.

The saved pro opening cohort had no five-Zealot starts by 3:30 among
197 comparable early Gateway sides. The construction model does not
predict combat orders. Inspect the first melee loss, the destination of
the next order and whether the group returns to a defended position.
See the local `schedule-1550/entry/decision.md` for competitive bot
references and the movement evidence.

## Track the route after withdrawal

Allow both sides through setup before releasing control at loop 128 in
the seeded entry scenarios. Discard a pair if one side starts at 64 and
the other at 128. Check the opening conditions as well as the clock.

With the observations retained, export one row per recipient of an
accepted point order. Use the output directory from the run above.

```bash
export PYTHONPATH="$PWD/tools/eval-loop:$PWD/tools:$arena/pylibs"
PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python python3 -B tools/eval-loop/route_exposure.py \
  "$out"/entry-*/*/arena.json > "$out/routes.jsonl"
```

Each row records completed defenses known to the player at the decision.
The distances use the straight line to the ordered point. The actual path
can bend around terrain and units. Enemy Bunker occupancy stays unknown.
Keep `later_outcome` out of model inputs. It records a newly acquired
defense target through the observation just before the next accepted
command. Missing observations or an empty defense history leave the
outcome unknown.

For Rust 13d27d2c48de, two runs of the original Bunker drill and two
variations showed 13 such acquisitions on the previous build and zero
observed on the candidate. Both builds had 24 unknown rows. The candidate
kept 16 of 24 Zealots alive versus five but killed 13 workers versus 16.
In the rerun, two Zealots received a direct attack order at loop 172,
before the first death at 176. Four of five survivors withdrew. The
previous build withdrew all five. That earlier divergence limits what
the pair can tell us about the patrol change. Both runs of the open
drill kept all six and killed eight workers on both builds.
These variations share a starting scenario. Of seven professional
Zealot contacts with Bunkers in 606 replays, only two had sampled exits
and both were later in the game. Neither showed a sampled return.
The current movement model cannot score a decision to withhold an order.
See `reentry-1622/pro/findings.md` and `reentry-1622/pro/hazard_learning.md`.
