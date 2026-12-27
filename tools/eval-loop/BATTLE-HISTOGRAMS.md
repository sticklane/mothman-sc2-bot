# Where to add battle practice

The Dec 27 snapshot covers 556 external ladder games across eight Rust accounts, 585 professional games from 2025 and 2026 and 546 live drill replays across 500 scenarios. Ladder games span builds from Dec 24 00:02 to Dec 27 20:29 UTC. They predate the worker defense release on Dec 27. Ladder and drills report client 4.10.0. Professional replays report 5.0.14 or 5.0.15. Check mechanics and balance separately before porting a case.

## Defend a working expansion with a second fight underway

| Home expansion | Ladder | Professional | Drills |
|---|---:|---:|---:|
| All exchanges | 2,522 | 6,551 | 22 |
| Another exchange starts far away | 1,457 | 3,894 | 2 |
| Net loss of at least 500 | 1,333 | 1,393 | 4 |
| At least four friendly workers lost | 874 | 1,572 | 3 |

The 22 drill exchanges come from 20 replays. The catalog may contain other scenarios with no qualifying casualties. For a first exercise, filter expansion-windows.csv to PvP, opposing Stalkers and a second fight. Start before the first loss. Reconstruct both positions, mining, production orders, energy, upgrades and visible threats from the replay. Use both successful and failed holds. Vary whether the attackers commit or leave. Score the first response, net trade, lost mining time, next production cycle and the other fight over the next 90 seconds. See [nine practice examples](PRO-PRACTICE.md).

## Separate the state of the game from defensive execution

Across mains and expansions Rust lost at least 500 net resources in 2,041 of 3,710 exchanges (55.0%). Professionals did so in 1,600 of 8,271 (19.3%). Late base destruction and games already lost can dominate this comparison.

The file home-comparison.csv groups by ordered matchup, main or expansion, three-minute intervals and friendly army value before contact. Value bands start at 0, 500, 1,500, 3,000 and 6,000 estimated resources. Each group needs five distinct professional replays. For each covered Rust exchange use the professional loss rate of its group, then average those rates over covered Rust exchanges. This keeps the mix of covered states fixed.

The comparison covers 1,462 of 3,710 Rust exchanges (39.4%). Rust lost 500 or more in 567 (38.8%) against a weighted professional rate of 25.0%. PvP was 67 of 117 (57.3%) against 24.7%. ZvT was 83 of 224 (37.1%) against 35.2%. Opposing strength, position, opening, upgrades and remaining income can still differ. Exchanges repeat within games. These are descriptive rates.

## Separate ability access from execution

| Own race | Rust fielded the precursor or caster | Rust unlocked | Professional unlocked | Pro issued order |
|---|---:|---:|---:|---:|
| Terran, Marine and Stim | 179/181 | 0/181 | 223/306 | 221 |
| Protoss, Stalker and Blink | 175/183 | 0/183 | 370/542 | 353 |
| Zerg, Roach and Ravager for Bile | 190/192 | 0/192 | 184/322 | 181 |

The last column counts player-games with an order. One professional replay has unreadable commands. Unlock means completed research or a fielded Ravager at any point. An order can fail, and a researched upgrade can have no remaining caster. The [ladder launch path](../../crates/mothman/src/bin/matchplay/launch.rs) sets research_stim to false. Test whether the production plan funds the appropriate upgrade before grading combat micro. Use normal APM limits and compare the unit or expansion delayed by the purchase.

## Replay evidence and limits

* A priced, enemy-credited casualty starts an exchange. Later losses join the nearest start within 18 map units and less than 30 game seconds. A distant exchange starts at least 25 units away within 12 seconds in either direction. No-loss engagements are invisible. The exercise or game may end before the window closes.
* We count both professional perspectives (16,364 exchanges, 32,728 views), only our ladder side (17,950) and Rust player one in audited live drills (1,002). Professional net trades mirror one another before filtering. In drills, game outcome is unknown. Use trade result instead.
* Local unit types include victims and credited last hitters. Army composition uses live tags across the map before the first loss. Net trade uses estimated enemy minus friendly mineral and gas replacement costs from loss_sources.py.
* Nearby orders require a known target point from eight seconds before the first loss through the exchange. Each order goes to one group. The all-abilities view counts player-games with catalogued orders, including self casts. Local filters in that view select games. Each game contributes its full command history within the recorded interval.

## Regenerate

From the repository root, use the local replay environment and the saved manifests. The first command below regenerates the dashboard, battle records and both CSV files from cached evidence. Use the last command only for a full reparse in a directory containing the two input manifests.

```sh
arena="$HOME/sc2-local-arena"
checks="$arena/eval-loop/runtime/checks"
study="$checks/restart-1414/hist-study"
export PYTHONPATH="$PWD:$PWD/tools:$PWD/tools/eval-loop:$arena/pylibs"
export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python
python3 -B tools/eval-loop/battle_histograms.py "$study"
python3 -B -m unittest test_battle_histograms
python3 -B tools/eval-loop/battle_histograms.py "$study" --index "$checks/return-1223/mechanics/professional.jsonl"
```

Each JSONL input supplies path and replay SHA256 in sha or game. The professional index supplies year. For ladder.jsonl include id, name, matchup and outcome. For live.jsonl include scenario, name, match, side, exercise_start and exercise_end in loops. Use the latest audited run per root and run with verified live controllers and training eligibility. Repeated fronts collapse to one replay by digest. The parser verifies each file against its manifest. Use separate output directories to retain historical samples.
