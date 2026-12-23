# Mothman Rust migration

This crate runs offline comparisons and a real SC2 defense experiment. The
ladder builds still run Racket. Keep the Racket code, its test fixtures and
the Lean models as independent references while migrating each controller.

## What runs where

* `world` decodes raw observation, game data and map responses. Enemy fog
  snapshots and blips are excluded. `perception` indexes a borrowed frame
  in four-tile cells. The runtime shares this index between assigned groups.
* `defense` proposes shots, recovery moves, hazard escapes and pursuit.
  `tactics` checks an observed recovery path. A routine squad proposal
  cannot interrupt recovery. An escape or ready shot can. The policy is
  responsible for proving readiness to itself before requesting an override.
* `runtime` combines the groups with external proposals. `scheduler` admits
  commands under rolling event limits, filters unit membership through
  `arbitration` and leaves camera actions free. `actions` encodes SC2
  protobufs and validates replies. An emitted order spends event budget.
  Only an accepted primary updates history. Deferred errors and observed
  movement still need reconciliation.
* `economy` reserves physical production slots and settles admitted work
  against minerals, gas and half-supply. The caller supplies prices and
  compatible parents. Production strategy and the actual macro loop still
  run in Racket.
* `features`, `neural` and `owm` port the Goal Cortex inputs, its forward
  pass, and the opponent predictor with its physical decoder. Tests export
  the existing trained parameters from Racket. The bot still needs causal
  feature tracking, belief blending, directive generation and live wiring.

## Test and replay

From the repository root, set `CAPTURE` to a saved drill directory with
`timeline.json`, and set `PYTHONPATH` to include the SC2 Python client.
Use an isolated Racket bytecode directory outside the repository.

```bash
export ARENA="$HOME/sc2-local-arena"
export CAPTURE="$ARENA/eval-loop/runtime/checks/dive-2005"
export CARGO_TARGET_DIR="$ARENA/rust-build"
export PYTHONPATH="$ARENA/pylibs:tools:tools/eval-loop"
export MOTHMAN_TIMELINE="$CAPTURE/timeline.json"
export MOTHMAN_DEFENSE_CAPTURE="$CAPTURE"
export TMPDIR="$(mktemp -d "$ARENA/racket-test.XXXXXXXX")"
export PLTCOMPILEDROOTS="$TMPDIR:"
cargo fmt --manifest-path crates/mothman/Cargo.toml --check
cargo clippy --locked --manifest-path crates/mothman/Cargo.toml --all-targets -- -D warnings
cargo test --locked --manifest-path crates/mothman/Cargo.toml -- --include-ignored
python3 -B -m unittest test_branch_drill test_drill_orders test_rust_dispatch
cargo xtask benchmark "$MOTHMAN_TIMELINE"
cargo xtask replay --first-divergence "$MOTHMAN_TIMELINE" \
    "$CAPTURE/timelinesplit389.json" "$CAPTURE/timelineresume392.json"
```

The default Cargo tests are portable. The full suite above runs the optional
Python, Racket and capture comparisons. The benchmark times protobuf decoding
and defense planning separately, excluding disk I/O. It does not measure a
full match. Replay checks the original requests against the proxy, then
applies Rust recovery exclusions to previously funded home-defense attacks.
All other commands come from the original trace. It compares every frame
to the revised controller, exits nonzero on differences and reports the
first change per game when requested. Later observations are fixed even
when the two controllers disagree. The eight historical captures still
show differences in targeting, follow-up movements and offscreen protection.

## Proof checks

Use [Anthropic Rattle](https://github.com/anthropics/rattle/tree/3237c1496bb7566637d2bacf51c67d8c984d4e56)
revision 3237c1496bb7566637d2bacf51c67d8c984d4e56. Point `ANTT_ROOT` at the
checkout's `antt` directory. Build the two tools with its pinned nightly.

```bash
(cd "$ANTT_ROOT" && cargo build --locked --release -p antt -p antt-core)
export PATH="${CARGO_TARGET_DIR:-$ANTT_ROOT/target}/release:$PATH"
cargo xtask verify
```

The checker creates a fresh project, checks the AnTT proofs and asks
`antt-core` to recheck with the native natural number extension. The
decision and acknowledgement checks instantiate every input of the finite
Rust kernel. The budget lemmas assume a funded reservation and a valid
subset receipt. They establish natural-number conservation under these
assumptions. Rust receipt validation, the surrounding scheduler, tactical
facts, foreign code and the final binary do not have machine-checked proofs.
Rattle compilation is a separate milestone.

## Paired live defense

Use an immutable Racket snapshot for both sides. Build a static experiment
binary outside the source tree. Give every build its own run directory.

```bash
export BASE="$ARENA/snapshots/sentry-0239/core-game-guard396"
export RUN="$(mktemp -d "$ARENA/guards.XXXXXXXX")"
rustup target add --toolchain nightly-2026-08-15 x86_64-unknown-linux-musl
cargo +nightly-2026-08-15 build --locked --release --bin guards \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl
cp "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/guards" "$RUN/guards"
cargo xtask drill reaper-defense "$BASE" "$BASE" --rust-guards "$RUN/guards" \
    --keep-guard-spells --seed 789 --reapers 7 --flank --split \
    --horizon 560 --from-release > "$RUN/flank.json"
cargo xtask compare "$RUN/flank.json"
```

In the example above the Python harness controls the game, scripted raiders and action transport.
Racket controls worker orders on both sides. The candidate assigns Adepts
to Rust, except on ticks where the optional spell flag retains a Racket
Shade cast. Without that flag the Rust guards do not cast. This tests
unconstrained guard decisions, outside the combined scheduler. Count the
requests as well as survival. Restart verification checks initial state,
actions and resulting observations. The comparison rejects mismatched
builds, duplicate starts, failed restarts and rejected commands. A missing
enemy can be out of vision. Count confirmed deaths using SC2 events and
report the number of trials that supplied those events.

## Send the combined orders through Rust

Build the dispatch binary and run the same fixture. These rates come from
the default pro fairplay profile in the Racket bot.

```bash
cargo +nightly-2026-08-15 build --locked --release --bin dispatch \
    --manifest-path crates/mothman/Cargo.toml --target x86_64-unknown-linux-musl
cp "$CARGO_TARGET_DIR/x86_64-unknown-linux-musl/release/dispatch" "$RUN/dispatch"
cargo xtask drill reaper-defense "$BASE" "$BASE" --rust-guards "$RUN/dispatch" \
    --dispatch-caps 540 260 900 --keep-guard-spells --check-stale-target \
    --seed 1155284125 --reapers 7 --flank --split --from-release \
    --horizon 560 > "$RUN/dispatch.json"
cargo xtask compare "$RUN/dispatch.json"
```

The Rust process reads each raw observation from release onward. It plans
defense, combines those proposals with the already admitted Racket worker
and spell orders, and schedules a single batch. For this experiment each
group costs one event and has equal value. The rolling Rust windows start
empty at release. The existing Racket controllers also saw the setup frames.
Python checks each outgoing selection and relays the encoded Rust request
unchanged. Both arms send the scripted raiders separately on the same loop.
Only the original candidate trajectory uses the live dispatcher. Restarts
play back recorded actions and require matching states and results.

The optional stale target check runs after scoring, using a new dispatcher
and a worker that survived. It tries to attack a confirmed dead Reaper,
then issues a move. The check reports the two result codes separately. If
no dead target or worker exists, the check reports that it was unavailable.
Only a rejection followed by success qualifies as verified.

Before promotion, integrate live macro and belief updates, check
simultaneous locations in real SC2, and cover all nine matchups, Random,
variant and cheese profiles. Retain the existing release gates and verify
all twelve live entries before retiring any Racket implementation.
