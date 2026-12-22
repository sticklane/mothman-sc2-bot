# Controller contracts

## Squad withdrawal

A Roach squad sees a second base four frames after starting a retreat from sieged tanks. In the old controller the alternate target could override the withdrawal in retreat mode. In commit mode the withdrawal won. With the same observations the squad switched every four frames and reset its state timer each time.

The registry now decides whether to release the withdrawal before choosing a mode. The alternate route can release an existing withdrawal outside the siege clearance distance when stealth, tank assembly, caster retreat and loss trends allow it. A fresh collapse can still start a withdrawal. The controller regression in [w40-squad-cohesion-test.rkt](../../tests/w40-squad-cohesion-test.rkt) varies distance, tank count and reserves. It checks state and entry time, then moves one squad clear and checks which base it attacks. The existing cannon test guards against trapping a squad in retreat.

## Check a change

From the repository root, with Racket and Lean installed, run

```sh
racket tools/verification/check-squad.rkt
```

Elan reads the version in [lean-toolchain](lean-toolchain). The checker reads the Racket forms in [squad-registry.rkt](../../lib/tactics/squad-registry.rkt), compares the generated section of [Squad.lean](Squad.lean) and invokes Lean with warnings treated as errors. If a change is intentional, run

```sh
racket tools/verification/check-squad.rkt --refresh
jj diff tools/verification/Squad.lean
racket tools/verification/check-squad.rkt
```

Review any new predicate and its mapping in the reader. Refresh only regenerates the definitions. Preserve a failing example in the production controller tests. After the project audit, run the regression in an isolated test snapshot with

```sh
bash tools/racket-lane-test.sh withdrawal --raco-test tests/w40-squad-cohesion-test.rkt
```

## What the proof covers

- For every ordinary field mode, a forced withdrawal rules out commit. This holds across any finite sequence of ticks where withdrawal stays active. A retreat stays a retreat unless the outnumbered defense rule takes priority.
- The proof checks both sides of the decision. An eligible, exposed, unrecovered squad with an active withdrawal inside the siege boundary stays back during minimum dwell under ordinary defense. A clear redirect can commit from retreat when the recommendation agrees and higher priority defenses are inactive.
- The model extracts the release and latch conditions and the leading rules for each of four modes. Lower priority choices can return any mode. Time, distances, recovery, recommendation and the prior latch are inputs. The proof assumes the reader translates these expressions correctly. It excludes earlier role and endgame overrides, timer persistence, command delivery and the tactical quality of a choice. The Racket tests exercise concrete observations and persistence.

## Camera rotation

Run `racket tools/verification/check-camera.rkt` to check [Camera.lean](Camera.lean). The reader checks the budget predicate and the minute length against their Racket forms. The correspondence between these forms and the Lean definitions is manually reviewed.

At 62 jumps per minute the scheduler allows ten jumps in the initial burst, sets aside four for emergencies and replenishes one every 28 game loops. For every stretch ending with a proposed jump, count both endpoints. The amount above the burst must fit the elapsed time at the sustained rate. The history covers the last minute. If an emergency or another kind of jump exceeded this pace, the next field transfer can resume after one full interval. The existing hard cap, visibility, priority and dwell rules still apply.

The proof shows that either admission path preserves the bound on each previously compliant stretch, starting from one jump. This leaves at least four slots in a minute of paced rotations. Other kinds of jumps can spend the reserve. The proof also bounds how long this gate alone can hold a request after the last jump. It does not prove that any particular bid wins.

[Field exchange tests](../../tests/field-exchanges-test.rkt) exercise the scheduler over three minutes of two to five concurrent fights, with and without pending work, balanced and unequal priorities, and a burst of emergency visits. They check both camera gaps and time between visits to each individual location.

## Design and next step

[Anthropic's Rattle](https://github.com/anthropics/rattle) uses contracts and proofs in [AnTT](https://github.com/anthropics/rattle/tree/main/antt). It is an unmaintained research preview. [Anthropic and Theorem](https://www.anthropic.com/research/formal-verification) separately used existing tests to specify safety properties under explicit assumptions. Here a real controller test motivates the contract, Racket supplies the priority order, and [Lean checks the proof](https://lean-lang.org/doc/reference/latest/ValidatingProofs/).

Next connect camera visits to command delivery with two simultaneous fights and a production request. Track camera location, group membership, active subgroup, selection, budget, pending command, acknowledgment and timeout. Check that a new selection needs vision through the camera, an existing group can act offscreen, and a failed command frees its reservation. Test eventual service only under explicit assumptions about available budget and competing priorities. Replay any counterexample through the actual scheduler. Use drill outcomes and comparable pro situations to assess which legal action to choose.
