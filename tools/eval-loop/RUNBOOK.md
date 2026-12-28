# Local evaluation

Configure [Rust practice](SITUATION-TRAINING.md#compare-rust-releases) before starting the service. The default scheduler only runs Rust comparisons. Old Racket jobs remain archived.

From a normal host terminal under the arena account, run

    cd ~/sc2-local-arena/eval-loop
    ./start-host.sh
    python3 -B scheduler.py status

The script checks Podman, the cached image and systemd before handing off. It waits for the running scheduler to drain and starts a user service enabled at login. Open runtime/dashboard.html for the dashboard with replay review running. The scheduler also writes runtime/index.html. If work must continue after logout, enable lingering with loginctl enable-linger for the arena account. Sleep suspends work.

For a foreground session use python3 -B scheduler.py run. The exclusive lock disallows duplicate schedulers. Use scheduler.py pause and resume to control admission. Stop the user service with systemctl --user stop mothman-local-eval.service. Use scheduler.py stop to drain a foreground instance. Check runtime/status.json, runtime/events.jsonl and the attempt's worker.log before treating a result as current.

## If the scheduler appears idle

Check `runtime/status.json` for a recent `heartbeat` before trusting
`disk_blocked`, `sc2_blocker`, `intake_error` or `active`. The service
can show as running while systemd has frozen its processes.

```bash
systemctl --user show mothman-local-eval.service -p ActiveState -p SubState -p FreezerState
df -h ~/sc2-local-arena/eval-loop/runtime
python3 -B scheduler.py status
```

The scheduler admits new jobs with at least 96 GiB free. Preserve active
work and replay evidence when reclaiming space. If `FreezerState=frozen`,
check for coordinated host maintenance before resuming the service.
The guard resumes its own paused services at 128 GiB free.
After recovery verify that the heartbeat advances and a Rust lane starts
or the status explains why it is waiting.

## Keep builds and captures small

Create new studies under `runtime/checks` to inherit the host's transparent
compression. Reuse existing recordings for command comparisons. Launch
a fresh SC2 game when a decision changes or when measuring variation.
Group results by defending roster before combining race totals.

Use `native_trial.py` for a frozen Rust build. It exports the binary and
a source manifest, then releases its private Cargo target. For one-off
test builds, use a temporary target per source tree, disable incremental
compilation and remove that target when its owner finishes. Keep the
executable used for each replay, the source revision and the results.
Use the same Rattle cache path across proofs. The proof runner locks
its shared Bazel output directory.

Keep pro databases, models, replays, source history and active capture
directories intact. Inspect physical usage using the
[storage checks](SITUATION-TRAINING.md#storage-protection).

## Legacy Racket scheduler

The drill floor, league credit and batch rotation in this section apply to `scheduler.py run-legacy`.

For intensive drill practice run `python3 -B scheduler.py drills-first` in the installed directory. Use `python3 -B scheduler.py balanced` to restore the ordinary rotation. The service reads `runtime/drills-first` every cycle and finishes active work. The setting survives restarts. Check `drills_first`, `practice_seconds` and `drill_floor_seconds` in `runtime/status.json`.

In this mode every full-match batch, including a confirmation or failed attempt, spends the shared match slot. Before another can start, successful targeted, rotating and registered league drills must accumulate at least 24 hours of worker time and at least 19 times the previous full batch duration. Idle time and CPU simulation do not count. A fresh targeted drill suite gets priority. Repeating the catalog cannot open the slot early. A batch can include several games and a release trial. Release decisions can take longer. The required evidence stays the same.

To include a separate bot sweep, run `python3 -B league_practice.py runtime/checks/<run>/full` from the installed directory. This pins the existing drill_league plan. During drills-first mode the next two-minute SC2 probe checks completed pairs against the same starting conditions and accepted-order rules as the league report. It counts only the common interval guaranteed by the worker timestamps and duel timer. Concurrent seconds count once across workers. The scheduler ignores time before its last SC2 job finished and never reuses credited intervals after a restart. Delayed results can leave small gaps.

Check `league_practice` in `runtime/status.json` for cumulative seconds across registrations, last increment and cutoff. Only `practice_seconds` tracks the current match budget. A changed manifest or unreadable result sets `league_error` and withholds the increment. League results do not satisfy any release pairs, replace the targeted suite or grant access while another SC2 container is active.

For a long bot sweep on the same host, add `--workers 12 --share-evaluator "$HOME/sc2-local-arena/eval-loop/runtime"` to the `drill_league.py` command. This is separate from registering practice time. The sweep stops launching games in the minute before a blocked evaluator rechecks the containers. In-flight games finish normally. During target and drill batches the sweep reserves eight of the twelve slots for the evaluator. During other SC2 batches it starts no games. The evaluator still checks container occupancy itself. This is a launch limit, so a duel already in progress can outlast a change of limits.

Check the sweep log for `league_slots` and `running`. Missing or unreadable status suspends new launches. A paused or stale evaluator with no active SC2 job leaves the full sweep budget available. An active SC2 job retains its reservation even with a stale heartbeat. After an evaluator crash, check the worker processes and recover the scheduler to reconcile its status. To resume a sweep use the same inputs and output directory. Only completed status files skip a duel.

The scheduler admits one SC2 batch at a time. Within each batch it uses one worker per four available hardware threads, up to six ladder games or eight tactical duels. The two arms run in order with the same limit. The second arm must match the first arm's starting positions and Random rolls. Check the actual ladder concurrency in each summary and the tactical worker count in each manifest. Direct worker calls still default to a single worker.

The scheduler checks source every minute. Keep runtime/base-ec090125, the pinned control archive plus the host's portable Racket runtime and configuration. Native daemon helpers copy, prune, compile and check container availability. Exact scenario IDs and paired manifests use the underlying snapshot runners directly because the legacy tier queue cannot accept them. The old daemon stays paused. Nothing deploys or requests rated games.

One CPU pair runs at a time. The macro and histogram suites each run once per revision. A completed comparison records regressions and waits for new inputs. A missing comparison still triggers a retry. Each arm gets 900 seconds. Failed jobs back off from one minute to an hour. Blocks stay pinned until both arms finish. Partial attempts retain evidence and retry both arms. New work stops below 96 GiB free. Archive old runs before this reserve is reached.

SC2 checks the local arena image and existing SC2 containers every two minutes while waiting. One paired SC2 job can run at a time. Each revision gets a screen and targeted drills. Other jobs rotate through tactical, external, attack and defense panels. Only a complete, positive screen opens reserved confirmation. Check individual comparisons for invalid matches and behavior failures. Local ladder reports include media jobs. GPU rendering and Sites publication remain separate. The 900 questions are coverage targets. They do not establish execution of every strategy.

Follow-up games keep the original screen's snapshots and plan even when a new edit enters evaluation. The schedule shows the revision and completed pairs for each queued panel. A worker failure retries the interrupted batch. A changed input or invalid comparison ends the panel and leaves a record in `runtime/events.jsonl`. A completed panel means every planned pair ran successfully. Check the individual game outcomes before drawing conclusions about strength.

Each attack batch keeps the two openings attempted least recently. The third slot goes to a changed opening when possible. The planner compares each profile in builds/cheese with its snapshot from the last completed attack batch that used it. It records those runs in the attack plan under `rotation.changed_since`. A missing snapshot leaves the opening in normal rotation. Check comparison.json for valid pairs before evaluating a change. An attempted game can still be invalid.

After a gameplay change the first attack batch can include one extra pair from the most recent completed batch. The planner picks the largest valid score drop still in the active schedule with the same build, opponent, map and seed. If there is no eligible drop, it retries the shortest candidate loss that both versions lost in the regular rotation. It skips games already due in that batch. The recheck field in fixtures.json identifies the previous run. Treat this repeat as a diagnostic when reviewing results. It does not advance the rotation or count as independent confirmation.

The four regular external matches keep their slots. After a gameplay change, the planner checks the latest screen for a regression, then regular external batches for an unreviewed regression, oldest first. A loss shared by both versions on the latest screen comes next. A second diagnostic slot can retry the shortest core game that both builds lost. It checks the two most recent screens, oldest first, so a regression review cannot displace that game when a new screen finishes. Check `recheck` and `shared_loss` in `fixtures.json` for the source. Both rematches preserve the map, seed and build selection. The planner skips reserved confirmation maps and opponents, uses each review slot once per source batch and excludes bonus games except for the single defense follow-up below.

On even external batches, the second diagnostic slot first checks for a defense where the candidate lost at least five more workers than the control in the first 30 seconds of contact. Both games must have the same result, including wins. The planner matches the opponent opening, matchup, base type and lead threat. First contacts must be within 30 seconds of each other. It checks training replays only and prefers earlier attacks. On odd batches it uses this rule only if there is no shared loss to review.

Once new defense problems have had their turn, one more test is available if the first rematch still lost more workers than its control and worker defense code has since changed. Both pairs must qualify against the current training data in runtime/play/decisions/decisions.sqlite. All four replay hashes must differ. The opening, first threat and base type must match across pairs. The original pair must still meet the five-worker threshold. The planner records the first rematch as the source and keeps the original run in defense_evidence.original_run. A follow-up cannot queue another follow-up.

For these rematches, `defense_recheck` identifies the source run and `defense_evidence` records each replay hash, contact time in game loops and worker losses. Check whether saving workers also kept the base alive. These games are diagnostics and do not count as independent confirmation.

A paired ladder game counts only when both players issued commands in both replays. The worker maps replay user IDs to players and checks for orders. Camera movement and selections do not count. A missing stream or undecodable mapping is reported separately from a player issuing no commands. Archived reviews can apply a command-checks.json file in each arm when its checksum matches the original summary. These exclusions also apply to rematches and opponent model training.

## Dashboard and tournament downloads

For DreamHack Dallas, EWC and FEL Cracow 2025 use

    python3 ~/sc2-local-arena/eval-loop/host_replays.py --recent --download-only

These [Spawning Tool listings](https://lotv.spawningtool.com/replaypacks/) link to Google Drive. The downloader checks ZIP integrity and replay membership. There is no published checksum. If Drive requires browser access, save the ZIP from the printed link in the pro inbox. Existing files are preserved.

For more recent games, check the [HomeStory Cup XXVIII](https://drive.google.com/drive/folders/1FjGpYfSrMAwFnAQStWFYF6QQUyQyPwtX) and [XXVII](https://drive.google.com/drive/folders/1kDCbcPtj7NGB0M8oGvgHGgT0n_vXaLsa) folders. Drive serves these as folders, so the single-file downloader skips them. Select the tournament replays and download as a ZIP. Check that it contains replay files directly or in subdirectories. Extract any nested ZIPs before import.

The [CranKy Ducklings archive](https://www.patreon.com/CranKyDucklings/sitemap) lists [KungFu Cup 2026 weeks 10 and 11](https://www.patreon.com/CranKyDucklings/posts/replay-pack-cup-162636502) as patch 5.0.15. Access may require membership. Verify the replay headers and keep custom formats and balance mods out of the pro inbox. For older examples, check whether dropping 2024 changes the verdict in Decisions before using a raid or defense to justify a change.

Recent organizer releases checked on December 14, 2026

| Source | Access and handling |
| --- | --- |
| [KungFu Cup 2026 Grand Finals](https://www.patreon.com/CranKyDucklings/posts/replay-pack-cup-177565462) and [RSL London Offline Finals](https://www.patreon.com/ReviveSC2/posts/london-offline-177023989) | Both listings are locked. Check for standard 5.0.17 games in authorized copies. [Blizzard's patch notes](https://news.blizzard.com/en-us/article/24309308/starcraft-ii-5-0-17-patch-notes) document the return to 12 starting workers. Verify each header. |
| [Korean Starcraft League 89](https://www.patreon.com/KoreanStarcraftLeague/posts/ksl-89-replay-159440908) and [GSL 2026 Season 1 finals](https://www.patreon.com/GSL/posts/2026-gsl-s1-ro-4-158655424) | Locked. These are candidates for early 2026. Check actual play dates and matchups before counting coverage. |
| [Wardi's end of 2025 pack](https://www.patreon.com/warditv/posts/2025-christmas-146984716) | Locked. Separate tournament games from custom games before import. |
| [SC2 Tools tournament catalog](https://sc2tools.com/changelog) | Also lists ISSL Premier Playoffs and the Stellar Fest 2 online qualifier. Follow organizer links and check eligibility. A listing does not demonstrate file access. |

For specialist cheese, [Zuka's Printf series](https://www.youtube.com/watch?v=DdHta3UewTA) is useful for manual review. No public human vs human Printf pack was verified. The [March 2026 Printf recording](https://drop.sc/replay/27118468) is against an AI. The [May 2026 Tourmaline example](https://lotv.spawningtool.com/90219/) has a download link and a tagged cannon rush, but it is Master vs Diamond. Keep both out of pro training. A player name or Forge alone does not prove a cannon rush. Inspect the location and timing of actual Cannon starts and the defender's response.

In a host terminal with internet access, run

    python3 ~/sc2-local-arena/eval-loop/host_replays.py

This verifies three 2024 tournament archives against the checksums published at [SC2ReSet](https://zenodo.org/records/14963356), queues them for the reviewer, and attempts native SC2 video for the current highlights if a graphics device is available. Use --download-only to skip service startup and rendering. The reviewer refreshes runtime/dashboard.html, updates the playlist after each sweep and compares previously reviewed games again when the reference pool changes. Tactical clips show tracker deaths and building locations. Their scope differs from the nearby 30-second pro comparison.

Local game totals use only completed pairs for the displayed revision. The AI Arena panel reads dated competition snapshots in runtime/ratings. Each JSON report contains at (UTC), run_id and bots with name, active, elo and updated (last upload). If a more recent match is available under prod_aiarena it falls back to each bot's latest archived match. Check the source and date. For non-macro mineral defense drills, the worker count comes from the arena report or enemy-attributed deaths in a single replay with a matching enemy wave and complete time window. The combat result remains unchanged.

## Dashboard footage and results

Open `runtime/index.html` to review paired results. Both the schedule and the history open an offline comparison page. Read exclusions before comparing results. The scheduler data downloads remain available below the schedule.

On a host with graphics support, `start-host.sh` enables `mothman-highlights.timer`. Its separate worker renders the current playlist through the local SC2 client. It retries incomplete footage without holding the replay reviewer or scheduler. Check `journalctl --user -u mothman-highlights.service` for errors. To refresh immediately run `systemctl --user start --no-block mothman-highlights.service`. Replay studies retain their annotated diagrams. Only SC2 video and frames from that video appear in the main players.

For each fight, watch how units arrive, whether support stays in range and where survivors move. Compare the recorded orders with deaths, production and the matching pro windows. Verify the camera follows the group described, especially during simultaneous raids. Use the actual build on each side, since a frozen opponent may still have a defect that was fixed later.

## Mining after an evacuation

For mineral-defense drills, compare minerals_gathered and workers_lost on both arms before interpreting the win or loss. With mining_uptime_basis set to active-order, mining_uptime_pct counts observations where the first order is a mining or return command, divided by observations of the starting number of workers. A move with cargo or a queued gather behind a move earns no credit. Older reports counted carrying minerals alone. Keep those percentages separate.

idle_mineral_carriers_end counts workers with a mineral cargo and no orders at the last sample. max_idle_cargo_loops is the longest interval between the first and last consecutive such samples for one worker. A single sample has duration zero. Check the replay for a continuing attack before treating a pause as a mistake. Neither metric changes the pass threshold.

## Opponent map compatibility

The local Mulebot package lacks Acropolis placement data. Its placement fallback crashes at 78 seconds. The map rule in policy.json keeps Mulebot in the rotation and uses Pylon for those games. Remove the rule once the package can play both Acropolis starts.

The schedule lists the requested maps. Before either bot plays, pair.py records the effective matches and any map replacements in the job's fixtures.json. Both arms use that file, with the original opponents, seeds and strategies. Only screen, attack and external games are eligible. Reserved confirmation maps and opponents are excluded. A crash still invalidates the pair.

## Game limits

Routine pairs have 30 minutes of game time and 900 seconds of wall time per game. Confirmation pairs have 45 minutes and 1,350 seconds. Both arms read the same limit from fixtures.json. Archived schedules without that setting retain the previous 25 minutes and 720 seconds. The proxy can save a replay and report a tie when the wall timer expires. Scorecards and model training exclude both sides of those pairs, including older games with a timeout recorded in the controller log. Archived files remain unchanged.

## Matching starting positions

The same requested SC2 seed can give the two bots different starting locations. For new paired ladder jobs the candidate harness checks its own town hall at game loop zero before it forwards the join responses. It uses the reference fixture's position and actual race, including the race rolled by Random. It only retries a confirmed mismatch at loop zero. A fixed race gets up to six retries and Random gets up to 25. After 180 seconds spent discarding mismatched starts, the next lobby plays. The last lobby always plays. The summary records rejected starts and the reference summary hash.

The final scoring checks still require both observed positions, the same actual race, a fixed opponent race and a completed, uncapped game. Older snapshots without the check still work. A matching start does not establish identical in-game randomness.

Check `runtime/opening-pairs.html` for the opponent's requested strategy and actual first building starts, completions and credited kills. This section follows both replays through the end of each scored defense pair, including games without an identifiable two-minute opening. Look for the relevant attack in the replay before treating a win as evidence of a successful defense. A scheduled Nydus game can end without a Worm.

## Tracking the 1,700 target

Track all twelve competition entries separately. Protoss, Terran, Zerg and Random each have two standard entries and a cheese entry. The two standard entries share a source package but may have different uploads and histories. A win by one entry does not verify the others.

The reviewer refreshes `runtime/performance.html` from `prod_aiarena/run_*/aiarena-replays` during each archive sweep. Place each new download in its own run directory with the original match metadata and replay names. The tracker deduplicates by match ID and replay content. It requires pregame opponent Elo and a matching replay with both player names, actual races and classified strategies. It excludes technical failures and self-play. Select an entry, race or date range, then select a matchup or archetype to inspect the games behind the estimate. These estimates are historical. Only the dated standings on the main dashboard count toward the goal.

## Comparing two orders

Run `python3 run_clips.py --orders inputs/probe-defense.json` from the installed evaluation directory to rebuild the two annotated clips on this machine. The file contains manually reviewed orders from the local replay archive. Each clip starts at the selected order. The gold marker stays at its original map coordinates even when the target moves. Green always marks the defender. The casualty counts cover a rectangle extending 14 tiles horizontally and 10 vertically from the center in each direction. These examples do not affect the paired game score.

For another decision, supply a JSON object with `question`, `seconds`, `test` and two entries in `examples`. Each entry needs the replay SHA-256 in `sha`, defender slot in `side`, starting game loop in `loop`, `center` as [x, y], `order` as [x, y, caption], and text for `title`, `label`, `decision` and `note`. Verify the order against the command events. Tracker data supplies deaths and building locations.

## Replay review

Open runtime/play/index.html in Chrome. The separate mothman-replay-review.service runs play_library.py under the arena user. The scanner looks for local SC2Replay files under the home directory, skips symlinks and development or credential directories, hashes changed files, and checks again two minutes after each sweep. Keep the generated SQLite database and scripts in runtime/play. They contain local game records. The monitor never uploads them. Unsupported games are listed in coverage.json.

After each CPU batch the worker checks for completed arena comparisons and pro packs. When the regular reviewer holds its lock, the worker leaves it in charge. Otherwise it processes finished batches and the pro inbox, then updates the decision report, practice queue and dashboard. The SC2 queue runs independently. Check runtime/play/completed-inputs.json for the last successful fallback sweep and each CPU run's worker.log and replay_error.json for failures. To run one pass from the installed directory, use `python3 -Bu play_library.py --completed`. The regular service still covers recordings elsewhere on disk.

Put trusted professional tournament ZIPs in ~/sc2-local-arena/eval-loop/inputs/pro-packs/. Each ZIP is an explicit assertion of professional provenance. Member names are ignored. Standard LotV 1v1 recordings from these packs supplement the named reference pool. Duplicate bytes contribute only once. Review import.json in the pack directory for rejected entries. Do not put mixed ladder archives there.

The review compares local encounters even in wins. Outcome flags identify cases to investigate. Casualties influence encounter detection, so comparisons are retrospective and cannot establish causation. A ground incursion may be part of a frontal attack. Tracker coordinates cannot prove pathability. Cross-patch examples may have different units and mechanics.

Future targeted plans keep the original controls and rotate up to four additional catalog drills for recurring issues seen in at least three recordings. Confirmation games are excluded from the practice queue. Each plan saves its replay evidence in details.json. Completed drill comparisons feed the practice queue. No bot logic or promotion criteria are changed.

## Review simultaneous decisions

For worker damage comparisons the miner takes the last position per tracker index in the 240 loops ending at the decision. It counts non-scout unit samples within 18 map units. Both observations must include the named threat. The larger attacking sample can have at most twice the units of the smaller one. This tolerance limits comparisons between small raids and large assaults. Samples can be stale or incomplete and do not establish army strength. Unscored losses remain available for review.

Within each build preference, the matcher prioritizes the same mix of defense, raid and field contacts already active within 30 seconds before taking eight games. The parallel review recomputes worker damage using only matching activity when three distinct pro games remain. The table counts eligible training games against other bots and flags each game once per situation, even in wins. A contact can belong to the same fight. Follow a game link for its first qualifying shortfall and the matching pro examples.

The opening threat is the unit type observed at contact. Expand the worker losses in a decision to see which units actually got the kills afterward. The tracker can miss the killer or credit a finishing shot after several units attacked. Each entry in `outcome.workerHits` records elapsed loops and the credited unit type, grouped by victim side in the same order as `outcome.worker`. Missing killers count as unknown. These records never affect matching or the inputs to the damage forecast.

The full worker loss remains the score. For a defense drill the opening unit type must account for a strict majority of those deaths and exceed the pro median for total worker losses. The broad and parallel queues check their own medians independently. This conservative filter can miss mixed attacks. Review the withheld cases before deciding whether a different drill is warranted. Raid drills measure missed opportunities and do not require the attacker to have killed a worker.

After controls and scheduled tests, the planner rotates up to three extra drills for these recurring problems and one for the rest of the archive. Either pool can fill unused slots. Each local drill isolates one engagement. Use full games to assess simultaneous control. See `replay_evidence` in the plan's `details.json` for the exact decisions and pro references behind the choice.

The reviewer reads the UTC play date from each replay, including qualifiers filed under a later event year. It favors 2025 and 2026 among close tactical matches. Games from 2024 provide additional examples. Other years, unknown versions, patch 5.0.16 and starts without 12 workers per player stay out of the reference pool. See the excluded hashes and reasons in `runtime/play/players.json`.

Expand the pro game count in Decisions to see how often each year contributes. Each distinct replay counts once even when many decisions use it. When at least three recent games remain, the reviewer recomputes the raid or defense median without 2024 and links any changed flags. This check keeps the original matches fixed. A change can reflect the players or maps in the sample as well as the patch. It does not alter training labels or the practice queue.

Compare who scouts, how players split attention across bases, and how they react to a runby. Worker losses across builds can suggest a drill. Unit trades, production, expansion timing and the six and eight minute benchmarks require matching base builds. Inspect map geometry and spawn before judging a wall. Matching client builds alone cannot establish identical balance mods. Offline worker loss forecasts use arena build 75689, with pro examples restricted to 2025 and 2026.

Open `runtime/play/decisions/index.html` in Chrome, or follow **Decisions in parallel** from replay review. Select a mark to see the other windows that overlap it. A pro link opens the matching decision from the same player's perspective. The older replay view describes whole encounters and can use their outcomes to find peers. Only the decision view supplies evidence for new practice plans.

The replay service runs the miner after each archive sweep. To refresh once from the installed tools, run `python3 -B decision_review.py`. Use `--watch` for an independent reader of an existing archive. Readers share a lock. The initial pass can take several minutes. The SQLite index, per-game scripts and model weights stay in `runtime/play/decisions/`. PyTorch on CPU is optional for the forecasts.

### Evidence and limits

- When the first evidence at a base consists only of attacker deaths, the timeline records those losses separately. A dead Zergling alone cannot tell us whether it was scouting or raiding. A live attacker sample or a defending casualty on the same tick opens a response window. Later contact starts its own window. Isolated losses provide no pro comparison, training target, concurrent pressure or practice vote.

- Each base or field contact starts with a tracker sample or an attributed death. The snapshot includes that tick. Damage is counted strictly afterward until 30 seconds from the start. Deaths near a fallen base stay with its defense or open a separate window at the former site. A scout contact is a clue about presence. It cannot establish what either player saw.
- Every 30 seconds from minute one through minute ten, an economy snapshot records bases, recent worker production and losses, recent home pressure and any observed Zerg opening. The next interval includes worker births and the names, coordinates and times of building starts. These counts cannot recover resources, orders or whether a wall was impassable.
- Comparisons require a complete window. Each distinct training reference can vote once, with three to eight games needed for a median. The archive uses the replay digest for splitting and deduplication. Roughly one fifth of whole games go to validation. Confirmation games, drills and nonstandard games stay out. Bot self-play and unrelated players supply no training cases or drill votes.
- Inspect `games`, `sides`, `cases` and `pairs` in `decisions.sqlite`. A case is identified by `sha, side, seq` within an extraction version. Each reference in `pairs.refs` contains the digest, side, game loop and sequence. Changes to the training reference set trigger rematching. Increment the extractor or matcher version when its semantics change.
- `practice.json` selects existing scenario IDs for the next unfrozen plan. `arena.json` contains their definitions for the tactics arena. These tests exercise related skills. They do not reconstruct hidden game state. Review the other recurring issues and schedule-to-foundation delays before changing the engine.
- Open `recovery.html` beside the decision viewer to compare the ten seconds after the first recorded worker death. This separate benchmark matches the killer, matchup, site type, starting deaths, prior losses and approximate game time. Force sizes may differ. Only overlapping cases with matching activity and a majority of follow-up deaths credited to the initial killer above the pro median can nominate a drill. Each group needs three distinct evaluation training games against outside opponents. The drill tests a local defense under controlled conditions. The usual 540 net economy threshold is a scenario setting, not a pro measurement.
- `recovery.sqlite` caches events in `reactions` and scores for eligible archive and loop games in `scores`. Join by replay digest and use the side and sequence in each JSON entry to look up the original contact. Increment `decision_recovery.VERSION` when changing extraction or ranking. Keep the ten-second comparison separate from the original contact score.
- `decision_risk.examples` yields both bot and pro defense samples with replay keys. The offline models predict whether another worker dies at that site. `risk.json` records feature order, weights and held-out Brier scores. Use `decision_risk.predict` with the snapshot and the appropriate weights. Pass `local=True` for the model with the three concurrency counts masked. Replay evidence can include information hidden by fog of war. These forecasts never change live actions.

## AI Arena publication

Use the [Rust refresh tool](../native_refresh.py) and the
[AI Arena workflow](../../.github/workflows/deploy-aiarena.yml) for Rust.
Local practice never publishes a bot. Leave `mothman-release.timer` disabled.
That timer builds the retired Racket packages. The files in `runtime/release/`
record its history.

## Opponent estimation

From the source tree, run `python3 -B tools/eval-loop/owm_dataset.py ~/sc2-local-arena/eval-loop/runtime` and save stdout to a JSON file outside the repository. Pass its path and a fresh output directory to `racket tools/train-local-owm.rkt`. Regenerate older manifests to include the bot name and the log hash. The loader verifies both files and scores only the named bot's perspective. It keeps opponents disjoint and excludes self-play, wrong-patch games and timeouts.

New logs record the exact opponent model inputs and decoder bounds at each belief report. For older recordings the trainer uses confirmed bases and gas, ignores inferred upgrades and reconstructs vision from the tracker. Check the recorded and reconstructed groups separately. The trainer adjusts only the upgrade output. The other outputs and hidden layers stay frozen.

Use `racket tools/train-local-owm.rkt --recorded-only MANIFEST OUTPUT` to train and score on the recorded inputs alone. Use a different output directory for each fit. Compare that result with the recorded subset of the mixed fit, including the per-opponent cross-validation scores. Check how many games and opponents each covers. A large improvement on reconstructed inputs can hide a regression on recorded inputs.

Use `--recorded-v2-only` to evaluate games played after the fix for double-counted upgrades. Version 2 records one count for each upgrade and keeps planning estimates separate. The older `recorded` group preserves the inputs the bot actually used. The trainer rejects logs that mix versions. Compare `by_upgrade_evidence` in both the holdout and cross-validation results. Check missed research (`none_seen`, `partly_seen`) separately from overcounts (`above_tracker`). Frame averages give longer games more weight. Game averages count each replay once within a group. A replay can appear in several groups.

Reports marked `tracker-research-v2` include research such as Warp Gate, Burrow and Baneling speed that the older replay labels missed. Compare both models against the same labels. In tactical training, a sighting or a casualty no longer discloses the opponent's upgrade count. A visible Warp Gate still provides evidence of its own research. Tracker sightings lack the numeric weapon and armor levels a live bot can inspect.

Use `--pro-corpus DIR` on `tools/train-goal-cortex.rkt` to fit a selected replay directory. Keep validation games out of that directory. Set `--weights-out` to an experiment file outside the repository. The trainer rebuilds old v1 datasets and replaces their caches after successful extraction. Use a fresh `--dataset-cache` path when changing files within a directory or refreshing the bot replay archive.

In the policy report, `val_bce.pre_retrain` is the current bot and `val_bce.trained_w71` is the selected blend. The optimizer's raw fit and the fixed prior are separate references. If no blend passes the selection checks the trainer stops before writing any weights.

After the fit, run `racket tools/check-policy-replays.rkt WEIGHTS TRAINING_DIR EVALUATION_DIR` with the locally generated weights module and the two pro replay directories. Score each patch separately. The checker rejects shared files by content and scores the recorded behavior of both players without fitting a critic. It averages within each game before averaging across games. The JSON groups decisions by matchup, situation, race and replay. Lower cross-entropy means closer agreement with the replay labels. Validate wins and losses separately in SC2.

Check metrics by matchup, bot, opponent and visibility. A missing matchup means there is no evidence for it in the final holdout. The separate cross-validation report leaves each training opponent out in turn. Never count those games as extra final validation games. Check performance on recent pro builds separately and run paired games before promoting a candidate. Training writes only to the experiment directory.

The macro ledger decides whether a unit, building or upgrade can be funded. Placement owns buildable terrain, power and construction constraints. Tactical code executes movement, evacuation and repair orders. Keep these constraints out of learned labels. Historical tracker forecasts can use information hidden by fog of war, so they cannot directly provide live control inputs.

## Comparing tactical decisions across builds

The first target run uses a fresh seed. Odd-numbered target jobs also draw a new seed. Each positive even-numbered job tries to repeat the previous completed target job against the same frozen control. The rotating breadth lane always uses fresh seeds. Job numbers start at zero.

The baseline requests the previous starts only for shared, previously valid scenarios. The runner, catalog, scenario definition, map bytes, image setting and step size must match. Newly selected scenarios take the game's assigned start. The candidate requests the actual baseline starts for the entire current batch. Only coordinates go into the runner's start file.

Check the job's retest-plan.json for requested starts and retest.json for observed comparisons. The latter records both candidate results, their metrics, any control score change and exclusion reasons. A changed control result warns that the same setup can produce different play. The matched count excludes any mismatch in either arm across the two runs. An unavailable or incompatible archive leaves a reason in retest-skipped.json. The ordinary within-run comparison.json remains independent. Retests are diagnostic and never count as confirmation games.

## Production replay review

Use **Started after the latest upload across all entries** to compare games in a shared time window. This filter uses the newest upload time across the 12 entries, including when v1 stays unchanged. Games already underway during an upload stay in the full review. Start times cannot establish the package that the match runner loaded.

Open `~/sc2-local-arena/replay-review-867078a6/situations/index.html`. The user timer checks AI Arena five minutes after each run. It covers all 12 bot entries in competition 38 since 2026-12-16 14:42 UTC. Each player has a separate review in games between Mothman bots. Version filters refer to bot entries. They cannot identify the exact uploaded build that played a given game.

Install from the repository root with the existing arena Python dependencies in `~/sc2-local-arena/pylibs`. The service uses this checkout and writes only to the arena directory.

    systemctl --user link "$PWD/tools/eval-loop/mothman-production-review.service"
    systemctl --user enable --now "$PWD/tools/eval-loop/mothman-production-review.timer"

Run an immediate check with `systemctl --user start mothman-production-review.service`. Check freshness with `journalctl --user -u mothman-production-review.service -n 10`. Stop polling with `systemctl --user disable --now mothman-production-review.timer`.

The importer revisits unavailable replays and lists failures in `coverage.json`. Finished unrated games with replay files receive reviews. Initialization failures without files appear separately. The reviewer checks each expected match and player against the published index. Missing reviews, duplicate entries and analysis errors make the service fail and retry on the next timer run. A command decoding failure preserves the tracker timeline.

The importer reuses tracker data only when both replay and decoder match. Losses exclude explicitly identified hallucinations and preserve kill credit after detonation. The reviewer requires exactly one economy sample at the start of every interval. It compares every friendly worker death loop from the selection decoder with the imported timeline, including simultaneous deaths. A mismatch appears as `WorkerEvidenceMismatch` and prevents a successful review.

Both tracker decoders must agree on every opposing player kill used by the encounter extractor. The comparison uses the game loop, victim side and type, position, killer type and number of identical records. It follows changes in unit control and preserves the last type of a dead attacker by its full tag. A recycled index cannot inherit that credit. The dashboard counts verified combat losses once per match, excluding the temporary units in `play_review.OMIT`. The per-player timeline keeps the full imported totals. If the decoders disagree, the review reports the first conflicting loop and retries on the next poll.

The same encounter extractor runs for library and production games. Production also records economy decisions in every 30-second interval through the final game loop, including quiet periods. Army value swings include new production. Opponent information is retrospective. Check scout vision and orders before attributing an outcome to policy.

The reviewer keeps both players from a replay together and processes up to four matches at once during a backfill. Every poll checks each report against its saved digest and rebuilds missing or damaged pages. If evidence is missing, changed or incomplete, the reviewer reads the replay again.

Every verified combat death must belong to exactly one encounter per perspective. The contact shows deaths on its opening loop in the context and subsequent deaths in the outcome. Each side lists the game loop, victim type, coordinates and killer type. Simultaneous identical deaths retain their full count.

Open **Bases lost / destroyed** to check every town hall killed by the other player, including unfinished bases and attacks where all workers survived. **Town hall lost without nearby worker deaths** filters for losses with no friendly worker deaths within 18 tiles during the 30 seconds before and after the loss. The site is where the building died. Gaps and completed defenses use the evidence available 30 seconds earlier. Check native playback for troop position, power and movement of lifted structures.

Use **Town hall lost by either side without enemy credit** to find completed halls that died without a tracker kill for the opposing player. These count toward the owner's bases lost, including in low-income intervals. They are excluded from enemy destruction totals and combat losses. The tracker records the final building type and location. Check playback before inferring a cause such as burning. An unknown enemy unit still counts as a verified combat loss when the tracker credits the opposing player. Uncredited unfinished halls are excluded because construction can be canceled.

Select **Outside opponents only** to exclude games against the other listed Mothman bots. Under **Army value before worker losses**, use **First across all bases** to count each qualifying perspective once, even when several sites came under attack. The site groups below it can overlap. For a loss, check both the army committed and the income in the two minutes before the first qualifying interval, then follow the timestamps to examine the orders.

Use **Compare recurring situations** to compare games by role, site and unit or opening. The game filters apply first. For example, search for `defend expansion` to find threats across expansions. Each timestamp opens the exact contact, including simultaneous contacts at different sites. Each bot perspective contributes one game result per group regardless of how many times the situation occurred. Groups overlap. Do not add their win and loss totals or interpret a game result as the outcome of an individual fight.

Use **Army value before worker losses** to distinguish a sudden loss from a longer decline. It takes the first defense per site type and perspective where at least five of our workers died within the encounter, including its first game loop. A single blast can qualify. The encounter lasts up to 30 seconds. The army comparison uses the latest sample available at each interval boundary. A negative value means our total army was worth less. Open the earlier intervals to check spending and trades. Army value cannot establish what was visible or which force was stronger at the base.

Each row shows separate kill credit for the first loop and for later deaths. The linked unit labels the initial contact using only evidence through that loop. The site total compares only later killers to that label. A sieged tank matches a Siege Tank contact. The tracker records finishing blows and can miss the killer. Unknown killers count toward losses and never match the contact. Other units of the same type can receive credit.

Production review checks each side's worker deaths against the tracker by game loop, victim side, killer type and count. First-loop deaths appear in `context.initialWorkerKillers`. Each later death appears in `outcome.workerHits` with a positive offset from the contact loop. Missing, duplicated or mistimed deaths fail the review and trigger a retry on the next poll.

The two-minute breakdown estimates army investment from each side's change in SC2 current army score plus army losses. The comparison also includes the change in army production in progress. This counts new commitments and avoids counting the completion of earlier orders twice. Economy and technology use the same calculation with their respective scores. Cancellations and morphs can produce negative changes. Active forces are a separate SC2 score.

Each 30-second interval shows the same production comparison. Boundary scores use the latest available sample at or before each cutoff. The opening comparison starts from game loop one when both players have initial scores there. Income and bank averages use tracker samples after the start through the end of the interval. Supply counts exclude the 200 cap. Empty army production and capped supply are observations, and neither proves that a production order was possible. Missing boundary scores or no new sample on either side leave the comparison unavailable.

Use **Sustained low income per worker** to find stretches of at least 30 seconds where every tracker sample shows at least 24 workers collecting under 32 combined minerals and gas per worker per minute. Runs cross interval boundaries and stop at a missing sample. The thresholds are for replay triage only. Check worker orders, depleted mineral lines, transfers, threats and open jobs in native playback before attributing the drop to idle workers. Worker and base losses cover the displayed time range.

Use the shared Move filter to find a single Move that selected at least five workers killed within ten seconds while a completed town hall was alive. A lifted building counts. Each burst counts once even if the group received repeated orders. The game view lists complete same-loop selections before each worker death, including bursts after the last base fell. Missing selection evidence cannot rule out an order. The replay alone cannot establish that an order executed or what the bot saw.

Three other filters use the same full selections across the whole replay, including games without a worker loss burst.

- Obstacle orders count Attack commands selecting our Banelings and targeting a neutral obstacle at that loop. Repeated commands can select the same units.
- Bunker losses count distinct SCVs killed by the enemy within 45 seconds after their last Bunker order. At least two must target the same point with no friendly Bunker start within one coordinate on each axis between each request and death. This catches repeated attempts at home as well as forward sites.
- Air vs ground orders count direct attacks that include Corruptors, Phoenixes or fighter-mode Vikings against known enemy ground forms. Colossi are valid anti-air targets and are excluded. Check for temporary lifts and inspect selection tags before attributing a loss to the order.

The dashboard warns when the displayed review is over 15 minutes old. If the feed drops a previously finished perspective or reports it as unfinished in the same review window, its earlier result stays visible. Publication reports the discrepancy as a coverage gap and returns a failure status. Check the next refresh for recovery.

The shared destination change filter finds bursts where two or more later casualties share both an earlier point Move and a subsequent point Move toward a different target. The review matches full worker tags individually, including after a group splits. It compares successive recorded point Moves at the displayed precision. Intervening commands, pathing and changed hazards can make a new destination appropriate.
