"""Mine mixed siege lines and compare the ordering of real mode changes."""

import argparse
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

from drill_comparison import (
    HALF,
    OUTPUT,
    RADIUS,
    contacts,
    exclusion,
    load,
    perspective,
    position_samples,
    save,
    unit,
)
from mix_drills import arena_module
from play_review import parse
from spell_drills import check_spawn, field_units
from tactics import _verdict

MODES = {"LurkerMP": "LurkerMPBurrowed", "SiegeTank": "SiegeTankSieged"}


def transitions(game, tick, side, initial, mobile, length=HALF):
    """Follow only the original group. A new birth invalidates a reused index."""
    tracked = dict(initial)
    events = []
    for t, owner, name, x, _, tag in game["born"]:
        if tag not in tracked or not 0 < t - tick < length:
            continue
        if x is not None or owner != side or name not in (mobile, MODES[mobile]):
            del tracked[tag]
        elif tracked[tag] != name:
            tracked[tag] = name
            events.append([t - tick, tag, "mobilize" if name == mobile else "deploy"])
    return events


def lines(game, key, names, upgrades):
    positions = position_samples(game)
    for site in contacts(key, game, None):
        tick = site["loop"]
        x, y = site["xy"]
        for side in (1, 2):
            scene = perspective(site, side)
            if scene["role"] != "field" or not scene["enemy"]:
                continue
            for mobile, deployed in MODES.items():
                if not all(scene["our"][unit(n)] for n in (mobile, deployed)):
                    continue
                sample = positions[tick]
                armies = field_units(game, scene, sample, names, upgrades)
                if not armies:
                    continue
                initial = {
                    i: n
                    for i, (p, n, px, py) in sample.items()
                    if p == side
                    and n in (mobile, deployed)
                    and math.dist((x, y), (px, py)) <= RADIUS
                }
                # Keep examples of holding position. Do not require a toggle to score.
                yield {
                    "id": f"sc2-line-{key[3:15]}-{tick}-{side}-{x}-{y}-{mobile.lower()}",
                    "source": "pro-tracker",
                    "category": "burrow-micro"
                    if mobile == "LurkerMP"
                    else "ability-mastery",
                    "tier": "regression",
                    "description": f"Mixed {mobile} line on {game['map']} at loop {tick}",
                    "max_loops": 560,
                    "fast_core": False,
                    "reference": dict(
                        scene,
                        mobile=mobile,
                        changes=transitions(game, tick, side, initial, mobile),
                    ),
                    **armies,
                }


def first_change(pro, local, contact, enemy):
    # Report evidence gaps separately from behavioral differences. A draw with
    # no visible opponent cannot tell us how the bot handled the pro's fight.
    if contact is None:
        return "unknown vision"
    if contact["first"] is None:
        return "no contact"
    if not contact["opening"]:
        return "delayed contact"
    if contact["opening"] != enemy:
        return "partial contact"
    if not pro or not local:
        return "no paired change"

    def first_moves(events):
        return {event[2] for event in events if event[0] == events[0][0]}

    return "same" if first_moves(pro) == first_moves(local) else "different"


def assess(row, folder):
    rec = json.loads((folder / "stream.jsonl").read_text())
    verdict, _ = _verdict({"opponent_mode": "dummy"}, rec)
    if rec["id"] != row["id"] or verdict not in ("win", "loss", "draw"):
        raise ValueError(f"{folder}: {verdict} or wrong drill")
    (path,) = (folder / "replays").glob("*.SC2Replay")
    game = parse(path)
    if game["names"] != [rec["bot"], rec["p2_bot"]]:
        raise ValueError(f"{path}: player mismatch")
    births = defaultdict(lambda: [Counter(), Counter()])
    for t, side, name, x, y, tag in game["born"]:
        if t > 0 and x is not None and side in (1, 2):
            births[t][side - 1][unit(name)] += 1
    spawn = check_spawn(row, births)
    ref = row["reference"]
    mobile = ref["mobile"]
    initial = {
        tag: n
        for t, p, n, x, y, tag in game["born"]
        if t == spawn and x is not None and p == 1 and n in (mobile, MODES[mobile])
    }
    length = min(HALF, rec["loops_simulated"])
    pro = [e for e in ref["changes"] if e[0] < length]
    local = transitions(game, spawn, 1, initial, mobile, length)
    contact = rec.get("player_contact")
    expected = Counter()
    for name, count, *_ in row["p2_units"]:
        expected[name] += count
    return {
        "id": row["id"],
        "build": game["build"],
        "revision": rec["rev_id"],
        "span": length,
        "pro": pro,
        "local": local,
        "contact": contact,
        "first_change": first_change(pro, local, contact, expected),
        "end": rec["end_reason"],
        "missing_actors": ref["after"]["absent"],
        "result": verdict,
        "margin": rec["win_margin"],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--results", type=Path)
    args = parser.parse_args()
    if args.results:
        catalog = json.loads(args.catalog.read_text())
        rows = [assess(s, args.results / s["id"]) for s in catalog["scenarios"]]
        save(args.results / "line-results.json", json.dumps(rows, indent=2))
        print(
            len(rows), "verified starts", dict(Counter(r["first_change"] for r in rows))
        )
        return
    arena = arena_module()
    names = {unit(n): n for n in arena.UNIT_IDS}
    keys = {
        r["key"]
        for r in json.loads((args.play / "players.json").read_text())["rows"]
        if r["year"] in (2025, 2026)
    }
    rows = []
    for key in sorted(keys):
        game = load(args.play, key)
        if not exclusion(game):
            rows.extend(lines(game, key, names, arena.UPGRADE_SPECS))
    if not rows:
        raise SystemExit("No eligible mixed siege lines")
    save(args.catalog, json.dumps({"schema_version": 3, "scenarios": rows}, indent=2))
    errors = arena.validate_scenarios(arena.load_scenarios(str(args.catalog)))
    if errors:
        raise ValueError(errors)
    print(len(rows), "drills", args.catalog)


if __name__ == "__main__":
    main()
