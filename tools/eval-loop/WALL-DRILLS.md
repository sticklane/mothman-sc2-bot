# Rehearse opening choices from pro replays

Run from the repository root with an existing replay archive and decision index.

```bash
play="$HOME/sc2-local-arena/eval-loop/runtime/play"
out="$HOME/sc2-local-arena/eval-loop/runtime/checks/wall-drills"
python3 -B tools/eval-loop/wall_drills.py "$play" "$out"
python3 -B tools/eval-loop/wall_drills.py "$play" "$out/check" --actions "$out/reference.json"
```

Use `prompts.json` for practice. Each entry gives the map, spawn, matchup, prior friendly starts, standing sites and decision loop. A base block supplies the opposing expansion site as the objective. Inspect `cases.json` afterward for the replay SHA, players, actual choice, enemy opening and nearby loss counts for the preceding and following 20 seconds. Tracker contacts may be sparse and do not establish what a player could see.

Replace the reference file in the second command with a JSON object keyed by every prompt ID. Use a recorded foundation or sampled guard position, for example `{"kind":"ShieldBattery","x":111,"y":135,"tick":4889,"until":5288}`. Coordinates are integer tracker cells. Include the first loop after occupancy in `until` for battery and base blocks. Use `null` for an omitted action. Read individual differences in `scores.json`. The reference run checks the scorer. It does not measure a bot.

| Task | What the comparison checks |
| --- | --- |
| Order | Next kind, tile and delay for the first six supported starts. Simultaneous starts are ambiguous and skipped. |
| Wall | The placement preserves the original face contacts in a group of at least three buildings and clears prior friendly footprints. |
| Guard | A ground unit occupies the observed one-tile gap at the same sample as a nearby enemy. |
| Battery | A short-lived unfinished Shield Battery covers both rows of a two-tile gap. Compare covered loops and release timing. |
| Block | The blocker overlaps the footprint of a later enemy town hall. Compare covered loops and release timing. |

The first command writes `controls.json` for the observed choice, one tile east and about four seconds later. Counts are separate by year, patch, build, matchup and task. A single start can test both order and placement. The miner uses only pro training games from 2024 onward, through six minutes and before a recorded lift or uproot.

These drills check geometry and timing against a frozen scene. SC2 still has to verify resources, power, creep, terrain, lowered Depots, pathing and combat. An unfinished Battery can disappear from cancellation or damage. A later town hall confirms the site without proving how much expansion time was lost.
