# Local evaluation scheduler

For combat, start with [results across the roster](COMBAT-RESULTS.md),
[model training and drill feedback](PRO-MICRO.md) and the
[investigation queue](INVESTIGATIONS.md).

The service runs [paired Rust tests](SITUATION-TRAINING.md#compare-rust-releases)
across the eight profiles. Create `runtime/rust-practice.json` under the
installed scheduler with a `project` entry pointing to the absolute path
of the checkout. A missing file blocks launches. The scheduler writes the
Rust practice panel to `~/sc2-local-arena/eval-loop/runtime/index.html#rust-practice`.
See the [runbook](RUNBOOK.md) for service controls.

For replay selection, practice coverage and paired two-base drills, see [How to choose and test a situation](SITUATION-TRAINING.md). Run these tools from the checkout.

## Historical Racket trials

The trial and self-play schedules below apply to `run-legacy` only.

The evaluator can run a separate batch of up to 24 paired games after a screen, external, attack or defense batch. It uses the same SC2 worker slot. Only coverage-v2 trials use the extra attack and defense slots. They select standard v2 entries from the frozen external plan. Parent scores, our cheese profiles, self-play games and reserved confirmations stay out of the release sample.

Check `runtime/release/status.json` for the frozen commit and verified pair count. The dashboard shows games in flight for each build. After both arms finish, `runtime/release/decision.json` lists exclusions and the release decision. The same two builds must complete 48 valid pairs for promotion. A trial can stop early if even winning every remaining pair would fail the sign test.

## Local self-play

Each defense batch keeps the three scheduled cheese defenses and any repeat of a previous regression. Up to two spare match slots go to practice against standard Protoss, Terran and Zerg opponents from the frozen control ZIPs. The local source version plays first in each game. Mirror games use a different entry name for the opponent. Both arms face the same ZIP, map and seed.

With two slots, the rotation schedules all 12 entries against all three races in 18 batches. With one it takes 36. The next pass changes maps and seeds. Confirmation maps stay reserved. The extra games may lengthen a batch even when they run in parallel.

Check `runtime/runs/*-defense/fixtures.json` for the `selfplay` cohort. Match the fixture to `comparison.json` to see whether both games were comparable. Check `ladder_worker.baseline_zip_pins` in the two summaries if the opponent failed verification. Never count these practice games toward a release or a ladder rating.

## Prerequisites

- Linux with Python 3.10 or newer for the scheduler, Bash, Git and `tar`. The host service also uses systemd user services and `flock`. Combat practice and model training use Python 3.11 or newer.
- The bot checkout at `~/repos/mothman-sc2-bot` and an existing `~/sc2-local-arena` with its bot roster and packages, maps, and Python replay libraries.
- Podman and a local copy of `docker.io/aiarena/arenaclient-combined:v0.8.0` for SC2 lanes.
- Legacy Racket trials require Racket and `raco`, the portable runtime under `ladder/.cache/racket_runtime` and the portable configuration under `ladder/.cache/portable-etc`.
- Space for snapshots, logs, and replays. The scheduler and manual micro duels check for 96 GiB free on the arena volume before starting a job.

## Install or update

From the bot checkout containing this package, run:

```sh
python3 -B tools/eval-loop/install.py
```

The installer copies an explicit list of source, configuration, and service files into `~/sc2-local-arena/eval-loop`. It leaves runtime state, input data, and reports in place. An installation with differing files reports their names before copying anything. Review the differences before running `install.py --update`, which authorizes replacement of those allowlisted files, including any edited policy and incident configuration. Drain and stop the installed scheduler before updating source or policy. See [RUNBOOK.md](RUNBOOK.md) for the service and foreground controls.

## Create the pinned control archive for legacy Racket trials

Reuse an existing `~/sc2-local-arena/eval-loop/runtime/base-ec090125` created from commit `ec090125`. For a fresh arena, run the following in Bash. Jujutsu handles normal version control. Use Git for this archive because Jujutsu has no archive command.

```bash
(
  set -euo pipefail
  repo="$HOME/repos/mothman-sc2-bot"
  runtime="$HOME/sc2-local-arena/eval-loop/runtime"
  base="$runtime/base-ec090125"

  mkdir -p "$runtime"
  if [[ -e "$base" || -L "$base" ]]; then
    printf 'Pinned base already exists at %s\n' "$base" >&2
    exit 1
  fi

  stage=$(mktemp -d "$runtime/.base-ec090125.XXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  git -C "$repo" archive --format=tar ec090125 -- \
    bots builds compiler config.json data info.rkt ladder lib main.rkt \
    run.py sc-bot scripts sim tools | tar -xf - -C "$stage"

  mkdir -p "$stage/ladder/.cache"
  cp -a -- "$repo/ladder/.cache/racket_runtime" \
    "$repo/ladder/.cache/portable-etc" "$stage/ladder/.cache/"
  test -x "$stage/ladder/.cache/racket_runtime/bin/racket"
  test -f "$stage/ladder/.cache/portable-etc/config.rktd"
  mv -T -- "$stage" "$base"
)
```

The archive supplies the pinned source and control ZIPs. The portable runtime and configuration are host prerequisites. The candidate comes from the live checkout, and the scheduler writes frozen copies to the arena snapshot directory.

## Optional reference data

Place a prepared professional reference JSONL at `~/sc2-local-arena/eval-loop/inputs/reference.jsonl` for the professional comparison section of local reviews. If you have the historical `inputs/legacy.jsonl`, a matching `archetypes.json`, and the original replay files referenced in those inputs, you can generate it with `python3 -B reference.py` from the installed directory. This command regenerates the reference file. Simulation and paired comparisons can run without this reference. Check the attempt's `report_error.json` if optional review generation fails.

## Run the installed scheduler

```sh
cd ~/sc2-local-arena/eval-loop
./start-host.sh
python3 -B scheduler.py status
```

For a foreground session, run `python3 -B scheduler.py run` from that directory. Launch the scheduler and its workers from the installed arena directory. See the [runbook](RUNBOOK.md) for admission controls, log paths, and the monitor.

## Check a local fight against the actual orders

From the bot checkout, run the reader on a completed run directory, a player log, or a final arena.json file. Choose a new output path outside the repository.

```sh
python3 -B tools/eval-loop/squad_outcomes.py "$run" --jsonl "$run/contacts.jsonl"
```

Local source matches and drills enable MOTHMAN_TRACE_SQUADS. Older logs have no observations. Each opening records the squad, visible local enemies, forecast if available, and that frame's orders. The next observation at least eight seconds later measures how much of each original unit's starting HP remains. A missing unit needs a confirmed death before it can count as a loss. Transfers out of worker defense are attached to the original contact even if the fight ends before the follow-up.

To investigate a loss, first check whether the proposed order passed the action budget and matched a command SC2 accepted for that actor and target. Acceptance alone cannot establish execution. Check the replay for subsequent orders and the local outcome. For workers, inspect the last defenders released with enemies in the base, their HP, and whether SC2 accepted a gather command.

Use complete windows without shared units or ambiguous orders for comparisons. The independent flag screens for those conditions within one match. Still split by match and starting position, and hold out entire scenario families when evaluating a model. A forecast error alone cannot establish that choosing the opposite action would help. Test that change on paired starts in SC2 before giving it control.
