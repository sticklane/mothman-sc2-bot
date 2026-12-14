# Local evaluation

From a normal host terminal under the arena account, run

    cd ~/sc2-local-arena/eval-loop
    ./start-host.sh
    python3 -B scheduler.py status

The script checks Podman, the cached image and systemd before handing off. It waits for the running scheduler to drain and starts a user service enabled at login. Open runtime/dashboard.html for the dashboard with replay review running. The scheduler also writes runtime/index.html. If work must continue after logout, enable lingering with loginctl enable-linger for the arena account. Sleep suspends work.

For a foreground session use python3 -B scheduler.py run. The exclusive lock disallows duplicate schedulers. Use scheduler.py pause and resume to control admission. Stop the user service with systemctl --user stop mothman-local-eval.service. Use scheduler.py stop to drain a foreground instance. Check runtime/status.json, runtime/events.jsonl and the attempt's worker.log before treating a result as current.

The scheduler checks source every minute. Keep runtime/base-ec090125, the pinned control archive plus the host's portable Racket runtime and configuration. Native daemon helpers copy, prune, compile and check container availability. Exact scenario IDs and paired manifests use the underlying snapshot runners directly because the legacy tier queue cannot accept them. The old daemon stays paused. Nothing deploys or requests rated games.

One CPU pair runs at a time. Macro and histogram refresh per revision and hourly. Each arm gets 900 seconds. Failed jobs back off from one minute to an hour. Blocks stay pinned until both arms finish. Partial attempts retain evidence and retry both arms. New work stops below 40 GiB free. Archive old runs before this reserve is reached.

SC2 checks the local arena image and existing SC2 containers every two minutes while waiting. One paired SC2 job can run at a time. Each revision gets a screen and targeted drills. Other jobs rotate through tactical, external, attack and defense panels. Only a complete, positive screen opens reserved confirmation. Check individual comparisons for invalid matches and behavior failures. Local ladder reports include media jobs. GPU rendering and Sites publication remain separate. The 900 questions are coverage targets. They do not establish execution of every strategy.

## Dashboard and tournament downloads

In a host terminal with internet access, run

    python3 ~/sc2-local-arena/eval-loop/host_replays.py

This verifies three 2024 tournament archives against the checksums published at [SC2ReSet](https://zenodo.org/records/14963356), queues them for the reviewer, and attempts native SC2 video for the current highlights if a graphics device is available. Use --download-only to skip service startup and rendering. The reviewer refreshes runtime/dashboard.html, updates the playlist after each sweep and compares previously reviewed games again when the reference pool changes. Tactical clips show tracker deaths and building locations. Their scope differs from the nearby 30-second pro comparison.

Local game totals use only completed pairs for the displayed revision. The AI Arena panel reads dated competition snapshots in runtime/ratings. Each JSON report contains at (UTC), run_id and bots with name, active, elo and updated (last upload). If a more recent match is available under prod_aiarena it falls back to each bot's latest archived match. Check the source and date. For non-macro mineral defense drills, the worker count comes from the arena report or enemy-attributed deaths in a single replay with a matching enemy wave and complete time window. The combat result remains unchanged.

## Opponent map compatibility

The local Mulebot package lacks Acropolis placement data. Its placement fallback crashes at 78 seconds. The map rule in policy.json keeps Mulebot in the rotation and uses Pylon for those games. Remove the rule once the package can play both Acropolis starts.

The schedule lists the requested maps. Before either bot plays, pair.py records the effective matches and any map replacements in the job's fixtures.json. Both arms use that file, with the original opponents, seeds and strategies. Only screen, attack and external games are eligible. Reserved confirmation maps and opponents are excluded. A crash still invalidates the pair.

## Matching starting positions

The same requested SC2 seed can give the two bots different starting locations. For new paired ladder jobs the candidate harness checks its own town hall at game loop zero before it forwards the join responses. It uses the reference fixture's position and actual race, including the race rolled by Random. It only retries a confirmed mismatch at loop zero. A fixed race gets up to three retries and Random gets up to eight. The last lobby always plays. The summary records rejected starts and the reference summary hash.

The final scoring checks still require both observed positions, the same actual race, a fixed opponent race and a completed, uncapped game. Older snapshots without the check still work. A matching start does not establish identical in-game randomness.

## Tracking the 1,700 target

Track all twelve competition entries separately. Protoss, Terran, Zerg and Random each have two standard entries and a cheese entry. The two standard entries share a source package but may have different uploads and histories. A win by one entry does not verify the others.

The reviewer refreshes `runtime/performance.html` from `prod_aiarena/run_*/aiarena-replays` during each archive sweep. Place each new download in its own run directory with the original match metadata and replay names. The tracker deduplicates by match ID and replay content. It requires pregame opponent Elo and a matching replay with both player names, actual races and classified strategies. It excludes technical failures and self-play. Select an entry, race or date range, then select a matchup or archetype to inspect the games behind the estimate. These estimates are historical. Only the dated standings on the main dashboard count toward the goal.

## Comparing two orders

Run `python3 run_clips.py --orders inputs/probe-defense.json` from the installed evaluation directory to rebuild the two annotated clips on this machine. The file contains manually reviewed orders from the local replay archive. Each clip starts at the selected order. The gold marker stays at its original map coordinates even when the target moves. Green always marks the defender. The casualty counts cover a rectangle extending 14 tiles horizontally and 10 vertically from the center in each direction. These examples do not affect the paired game score.

For another decision, supply a JSON object with `question`, `seconds`, `test` and two entries in `examples`. Each entry needs the replay SHA-256 in `sha`, defender slot in `side`, starting game loop in `loop`, `center` as [x, y], `order` as [x, y, caption], and text for `title`, `label`, `decision` and `note`. Verify the order against the command events. Tracker data supplies deaths and building locations.

## Replay review

Open runtime/play/index.html in Chrome. The separate mothman-replay-review.service runs play_library.py under the arena user. The scanner looks for local SC2Replay files under the home directory, skips symlinks and development or credential directories, hashes changed files, and checks again two minutes after each sweep. Keep the generated SQLite database and scripts in runtime/play. They contain local game records. The monitor never uploads them. Unsupported games are listed in coverage.json.

Put trusted professional tournament ZIPs in ~/sc2-local-arena/eval-loop/inputs/pro-packs/. Each ZIP is an explicit assertion of professional provenance. Member names are ignored. Standard LotV 1v1 recordings from these packs supplement the named reference pool. Duplicate bytes contribute only once. Review import.json in the pack directory for rejected entries. Do not put mixed ladder archives there.

The review compares local encounters even in wins. Outcome flags identify cases to investigate. Casualties influence encounter detection, so comparisons are retrospective and cannot establish causation. A ground incursion may be part of a frontal attack. Tracker coordinates cannot prove pathability. Cross-patch examples may have different units and mechanics.

Future targeted plans keep the original controls and rotate up to four additional catalog drills for recurring issues seen in at least three recordings. Confirmation games are excluded from the practice queue. Each plan saves its replay evidence in details.json. Completed drill comparisons feed the practice queue. No bot logic or promotion criteria are changed.
