# Testing changes while the ladder stays stable

Keep pushing verified source to main. Leave the four ZIPs alone until the release worker has evidence for a challenger. A ZIP push without matching evidence fails upload selection. Manual dispatch is a separate recovery tool and skips automatic selection.

The original Protoss, Terran, Zerg and Random entries are the reference. Their four v2 counterparts test a challenger. The four cheese entries keep their builds through a normal rollout. A general ladder result cannot establish a cheese improvement.

## How to read a trial

The release worker pins the reference and candidate in runtime/release/trial.json. Source work continues independently. After each external or screening batch, the same SC2 worker slot runs both frozen snapshots against its external opponents on the same maps and seeds. Both arms use the v2 entry names and standard profiles. The regular batch retains its original bot assignments, including cheese. This consumes more SC2 time per rotation without increasing peak parallelism. Look in runtime/release/trials for jobs, summaries, replays and the event log. Trial results stay separate from ordinary reports. When two rotations overlap, the worker skips a match only if that pair already counted for the same two builds. Failed games can run again.

New trials use coverage-v2. Each batch queues up to two rotations of twelve pairs together on the same six workers. This keeps short matches running while slower ones finish. The second rotation balances opponents afresh and includes the first rotation in the running exposure counts. Both are selected before any results arrive. Invalid starts can be replaced in the next batch. The final batch stops at the remaining sample size. Existing coverage-v1 trials keep one rotation per batch.

At the first 48 valid external pairs, compare both versions once. Count an improved result as a gain, a worse one as a loss. Require positive average score change and a one-sided exact sign test at 0.05. Each actual race and each v2 entry needs four pairs, with no drop exceeding five percentage points. Random appears under its own entry and the race played, and contributes once to the overall score. Common opponents and maps can make outcomes dependent. This is a screening rule and cannot establish an Elo gain.

Between batches the worker checks whether the challenger could still pass if every remaining pair improved. If even that result has a sign test p-value above 0.05, the worker retires the challenger and records the bound in `best_case_p_value`. The next trial requires different gameplay. Replays and scores stay in the trial history. An unreadable or mismatched run suspends this check. Promotion always requires all 48 pairs.

Each completed trial batch and each release check refreshes runtime/release/decision.json. The dashboard also compares scheduled gas structures with observed starts and collection in regular games, including wins. All 12 entries need at least ten verified external games started after their respective uploads. The latest listing must be complete and at most 30 minutes old. A timestamp establishes activity only. An upload change, insufficient evidence or a broken read holds promotion.

A listed timeout can have a valid replay and an official winner. Check both player names, races, result slots and a positive replay length for `PLAYER1TIMEOUT` and `PLAYER2TIMEOUT`. Report a verified timeout separately. It contributes neither a game toward the ten required starts nor a result to the recent performance sample. An unreadable replay, mismatched winner, unknown result type or inconsistent listing still blocks promotion.

For a listed `PLAYER1CRASH` or `PLAYER2CRASH`, also check that the failed slot belongs to the opponent and that the replay shows our entry winning. Exclude the game from both recent results and exposure. The listing supplies the crash reason. The replay verifies the players and outcome. A crash by our bot, a generic crash without a player slot or a contradictory record still holds promotion.

## Checking step latency

The release worker sets PLT_CS_COMPILE_LIMIT=1000000 before compilation. Racket CS can otherwise interpret parts of the largest modules. To reproduce the check, use a fresh bytecode directory so an older build cannot supply the modules.

```sh
(
    set -eu
    cache=$(mktemp -d)
    trap 'rm -rf -- "$cache"' EXIT
    export PLTCOMPILEDROOTS="$cache:" PLT_CS_COMPILE_LIMIT=1000000
    raco make -j 3 tests/w36-runtime-perf-and-creep-test.rkt
    raco test --direct tests/w36-runtime-perf-and-creep-test.rkt
)
```

## What moves

The release worker tests the frozen revision and attaches hashes and evidence in ladder/challenger.json. Only v2 changes on this push. Verification reads back all 12 checksums and active flags. After another exposure check, a negative external Elo change on any v2 entry keeps v1 unchanged. Otherwise the worker dispatches v1 with the same verified archives and checks all 12 again. A negative check ends that trial. Interrupted v1 dispatches require reconciliation against the recorded job to avoid a second upload.

The one-time recovery replaces the exact four broken gas archives with the tested gas fix. All subsequent package sets follow the challenger path. Check runtime/release/reference.json, pending.json and verified.json before investigating an interrupted release.
