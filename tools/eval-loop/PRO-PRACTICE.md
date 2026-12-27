# Practicing the decision after first contact

**Start with the Adept feint, the Hellion split and the two-way base trade.** Give the defender the same information before the opponent chooses a branch. Change which attack commits, then let both economies run for another 90 seconds. A response that saves one line by emptying the other should be visible immediately.

This is a research brief for the Rust drill team. The checkpoint reader is read-only. The variations and scores below are proposals. No new drills are registered here.

## Where the current exercises stop

The Dec 27 live practice catalogs in `checks/full-live-1421/{core,extra}.json` contain 975 distinct cases. Of the 330 with two or more configured fights, 272 permit macro. All 272 cap the exercise at 960 loops or less, about 43 seconds at Faster speed. None explicitly sets starting energy or specifies an expected ability. Casters can still act. Actual casts require a separate measurement. Four cases schedule paired raids and 14 specify home production.

The indexed pro sample contains 585 unique replay files, 416 from 2025 on 5.0.14 and 169 from 2026 on 5.0.15. In **275 games**, a player lost workers at least 25 map units apart within 12 seconds, with both workers within 10 units of their own completed, grounded town halls. **185 games** had the same pattern across opposing players. The categories overlap in 129 games. Tightening the screen to eight seconds and 32 units leaves 164 and 162 games respectively.

These are searches for practice material. Deaths reveal neither what players saw nor whether the workers were mining. They miss clean saves and include some collapses at the end of a game. A location and a timestamp cannot establish what the player intended. Check the defender's view before using an episode for grading.

### How to practice like a strong opponent

- Change one decision and replay the consequences. Blizzard describes replaying a turning point with [Take Command](https://news.blizzard.com/en-gb/article/10054757/new-replay-and-resume-features-coming-in-heart-of-the-swarm). For bot practice reconstruct the relevant state, then run two live controllers. The reader locates events. The engine still needs a reconstruction.
- Rotate maps and opponents. Clem described how map geometry affected his [Katowice preparation](https://www.monsterenergy.com/en-us/gaming/team-liquids-clem-on-top-of-the-world-winning-esl-masters-starcrafts-new-patch-and-iem-katowice/) and why he values [competition against different players](https://teamliquid.com/articles/clem-wins-homestory-cup-28). Tune against one partner and test the same decision against an unfamiliar one.
- Keep a second duty alive. The [Multitasking Trainer](https://www.curseforge.com/sc2/maps/multitasking-trainer) combines base management, defense and remote unit control. Substitute a real economic obligation such as an inject, a warp-in or a production queue under pressure. Track the next delivery or completion.
- Test whether observation actually matters. [SMACv2](https://arxiv.org/abs/2212.07489) showed that time-only policies could score surprisingly well on some fixed SC2 combat benchmarks. Randomize geometry and hidden choices. Compare with a controller that repeats the same opening orders regardless of what the enemy does.

## Nine training examples

The table uses the first qualifying pair of home losses per player, requires another 90 seconds of replay after the second loss, then selects the largest local-in-time worker loss among eligible training games for each matchup. Exclude source IDs found in the current catalog. Selection favors unusually severe losses. Windows include 120 loops on either side of the pair. Counts cover the player's enemy-credited worker deaths everywhere in that window. The final column proposes a new variation to test.

| Matchup and defender | Map and source ID | Game loops | Worker deaths by last hit | Change the opponent's decision |
|---|---|---:|---|---|
| PvP · Zoun | Tokamak · `2afbe9fd3abf` | 18852 to 19306 | 18 Stalker, 14 Dark Templar | Blink pressure stays visible. Move the DTs between lines or withhold them. Vary Observer position and whether a cannon is powered. |
| PvT · ShoWTimE | Tokamak · `d93fc85b6117` | 11284 to 11770 | 10 Marine, 9 sieged Tank | Split bio from siege pressure or reinforce the guns. Compare evacuation routes and whether the defender can reopen the base. |
| PvZ · Krystianer | Winter Madness · `2a0aaab03730` | 15091 to 15597 | 17 Lurker, 11 Ling, 4 Hydra | Threaten two lanes, then either burrow or send Lings past the line. Preserve detection and an exit path. |
| TvP · Remarcable | Pylon · `e5ee84a909bf` | 21285 to 21789 | 14 Zealot | Split Zealots or concentrate them. Test gate closure, reinforcement passage and safe reopening. |
| TvT · ratgameplay | 10000 Feet · `3842c25367c3` | 9573 to 9888 | 6 Liberator, 2 Tank | Move the zone after the first evacuation or keep it while tanks advance. Reward keeping a usable mining line and a safe reinforcement path. |
| TvZ · Maru | Ultralove · `c14ed949cfe1` | 14902 to 15177 | 21 Ling | Keep a visible Ling pack at the entrance. Split a second group through, turn away, or force a delayed breach. Vary the local reserve. |
| ZvP · Shino | Magannatha · `4668205080ca` | 8209 to 8695 | 22 Adept | Complete the shade, cancel, or split destinations. Test moving Drones only as far as necessary while Queens retain the option to inject. |
| ZvT · Reynor | Tokamak · `1dae40a9fb31` | 7192 to 7617 | 17 Hellion | Turn at the choke or dive either line. Test body blocking, short sidesteps and spreading workers across safe mineral patches. |
| ZvZ · Solar | Magannatha · `74d1a9bcc130` | 9951 to 10458 | 23 Roach | Let the second group reinforce the first or pivot to another base. Test when to leave a screen and when to commit reinforcements. |

### Include successful defenses and partial successes

On Ley Lines, trigger against Solar (`3fa31309891d`, loops 12320 to 12980) lost one Probe and no Nexus while killing 17 Lings and two Mutalisks. A Cannon and a Stalker each killed a Mutalisk. Vary whether the static defense finishes before arrival. On Incorporeal, Reynor against Solar (`fb6665828817`, 12560 to 13104) lost no Drones or Hatcheries but did lose 16 Roaches, two Overlords and a Queen. Vary the army split and track whether the defense still holds the next attack. These are separate games with different armies. Neither supplies a universal target.

## What the drill should force the player to decide

**First set, identical starts.** Extend the existing `sc2-def-rd34-pvz-cannon-ling-feint` and `sc2-def-rd35-pvz-cannon-ling-rush` pair. Keep the first visible path and timing identical. An independent controller selects a direct dive, a turn into another mineral line or a retreat into macro. Give the defender only the normal observation. Log the first time the branches become distinguishable. Reject any comparison that leaks the branch through the initial state, scenario name, build selection or opponent metadata. Allow appropriate caution before the reveal. Measure its cost in no-attack runs.

**Second set, scarce resources.** Keep the unit types fixed. Change whether detection can arrive, whether the defender has energy now or will have it after contact, and whether a safe retreat exists. On the same geometry try two simultaneous threats, then a delayed third. Run the corresponding single-front controls and a macro-only control. A cast should earn credit through its effect. A scan that reveals no target may still be valuable if it rules out a route and prevents an unnecessary evacuation. Preserve normal APM rules and the existing production and camera exemptions.

**Third set, decide when to stop attacking.** All three examples below are AI Arena losses under the prior Rust deployment. They use the ladder's 4.10.0 replay protocol. Compare decision points and relative resource constraints across patches. Recompute build times, ranges and spell availability in the actual drill engine.

| Source | Observed turning point | Practice branches |
|---|---|---|
| [5238108, Random rush as Protoss](https://aiarena.net/matches/5238108/) | Zealots killed a Core at 3:29 and a Pylon at 3:35. An Immortal killed a Zealot at 3:58. We had 19 workers at both 4:03 and 6:04. | Re-enter against an isolated tech structure, rotate away from the Immortal, or bank the damage and resume production. Give the opponent an alternate branch without the Immortal. |
| [5240474, Zerg rush](https://aiarena.net/matches/5240474/) | Lings killed a Command Center at 3:10. By 4:00 we had lost 12 Lings. Supply recovered to 78 vs 71 at 7:01, then fell to 57 vs 78 by 8:06. | Run two checkpoints. After the CC kill, choose between exit, reinforcements and Drone production. At the later clash, vary the opponent's counterattack and test trade quality and remax. |
| [5240516, Terran rush](https://aiarena.net/matches/5240516/) | A Marine killed an SCV at 1:51. We lost 13 Marines through 4:00, including five in about five seconds from 3:22. | Begin before the commitment. Vary how many defenders become visible, reinforcement distance and whether an escape lane is open. Compare staging, withdrawing and committing. |

The timeline suggests tests. It does not identify a unique cause for any loss.

## Score a decision, then score its consequences

1. **Before the reveal** record the visible cues, known tech, upgrades, cooldowns, available energy, gathering orders, bank and production queues. Keep hidden state for the evaluator only. A simple baseline should be unable to predict the branch from the shared prefix.
2. **At the reveal** measure time to the first relevant accepted order, movement or cast confirmation, targeting, path congestion and interrupted attacks. Mark cases where no action was needed or where the stimulus never became visible. Inspect commands during the interval rather than equating higher APM with better play.
3. **At 15, 45 and 90 seconds** report worker and army losses, base survival, delivered resources, active production, available supply, and the opponent's losses. Compare by base or front where measured. A score counter is player-wide. Use per-worker returns for local delivery timing and keep assignment counts separate. Treat game end as terminal and truncated observations as missing.
4. **Compare the paired differences.** Keep both arms on the same map, orientation, initial roster, branch and opponent version. Run the single-front control with the same local state. If both single fronts improve and the combined case regresses, inspect action conflicts and attention allocation. If one front regresses alone, inspect that local behavior. If defenders arrive and win but income stalls, inspect spending, routing and worker reassignment.
5. **Test transfer.** Hold out whole replay families, nearby variations and related opponents. Change actual terrain and approach paths, preserve realistic worker and resource layouts and include both sides of the drill. Show paired outcomes by matchup, effective independent replay count and losses as well as wins. Use the trained model as a prediction to test. A model prediction or agreement with a losing pro action is never the success criterion.

## Coverage and reproducibility

The table counts player perspectives. Each replay supplies two perspectives. The same-player column requires two separated worker deaths for that player. The last requires one worker loss per player near their respective halls. Categories may overlap.

| Matchup | Perspectives | Same player | Opposing players |
|---|---:|---:|---:|
| PvP | 228 | 62 | 78 |
| PvT | 170 | 49 | 50 |
| PvZ | 144 | 46 | 50 |
| TvP | 170 | 26 | 50 |
| TvT | 32 | 8 | 6 |
| TvZ | 104 | 23 | 28 |
| ZvP | 144 | 45 | 50 |
| ZvT | 104 | 43 | 28 |
| ZvZ | 74 | 18 | 30 |

Of the 275 games with two home locations, 201 have a 90-second follow-up for at least one first qualifying pair. The reader found 186 such training perspectives and 40 validation perspectives before checking catalog references. Thirteen of the 112 validation replay IDs occur in scenario metadata across 131 cases. We have no evidence that training consumed those cases. Thirty-four validation games have the required follow-up and no 12-character replay hash match in either catalog. Audit the original pack, derived clips, series, opponent families and previous tuning before treating them as unseen. Never feed validation results back into the same evaluation.

Run from the repository root using the existing arena runtime. No games launch. The output includes full replay hashes, sides, patches, map names, witness pairs, timing windows, credited attackers, catalog references and validation candidates. Each witness gives the loop, victim side, unit type and tracker coordinates. Use the index to locate the raw replay. For the sensitivity check append `--seconds 8 --distance 32`.

~~~sh
R="$HOME/sc2-local-arena/eval-loop/runtime"
C="$R/checks/full-live-1421"
python3 -B tools/eval-loop/practice_research.py \
  "$R/checks/return-1223/mechanics/professional.jsonl" \
  "$R/practice-evidence.json" --catalog "$C/core.json" "$C/extra.json"
~~~
