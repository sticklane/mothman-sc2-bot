"""Build field drills from pro pairs retrieved by local replay interactions."""

import argparse
import json
import math
from collections import Counter, defaultdict
from functools import lru_cache
from pathlib import Path

from drill_comparison import perspective, unit
from mine_fights import position_samples
from mix_drills import arena_module
from play_review import clean, parse, save
from replay_archive import OUTPUT, load
from spell_drills import SpawnMismatch, check_spawn, field_units
from tactics import _verdict


def candidates(games):
    for game in games:
        for a in game["attacks"]:
            site = a["peers"].get("direct")
            if a["role"] == "field" and site and site["overlap"] >= 2 / 3:
                yield (
                    site,
                    {
                        "mid": game["mid"],
                        "loop": a["loop"],
                        "tags": a["tags"],
                        "pair": a["pair"],
                    },
                )


def build(work, play):
    games = json.loads((work / "audit.json").read_text())["games"]
    return write_drills(work, play, candidates(games))


def write_drills(work, play, matches, *, parallel=False):
    arena = arena_module()
    names = {unit(n): n for n in arena.UNIT_IDS}
    result = {}
    centers = defaultdict(list)

    @lru_cache(maxsize=1 if parallel else None)
    def replay(key):
        game = load(play, key)
        return game, position_samples(game)

    # Preserve the original study order. Group the larger archive by replay.
    ordered = sorted(matches, key=lambda z: -z[0]["overlap"])
    if parallel:
        ordered.sort(key=lambda z: z[0]["key"])
    for s, local in ordered:
        key, tick, p = s["key"], s["loop"], s["side"]
        sid = f"sc2-pair-{key[3:15]}-{tick}-{p}"
        points = centers[sid]
        if points and (
            not parallel or any(math.dist(s["xy"], xy) < 32 for xy in points)
        ):
            continue
        game, samples = replay(key)
        scene = perspective(
            dict(s, armies=list(map(Counter, s["armies"])), bases=[]), p
        )
        armies = field_units(game, scene, samples[tick], names, arena.UPGRADE_SPECS)
        if not armies:
            continue
        if parallel:
            sid += "-" + "-".join(map(str, s["tags"]))
        points.append(s["xy"])
        result[sid] = {
            "id": sid,
            "category": "regression",
            "tier": "regression",
            "description": f"{local['pair'][0]} vs {local['pair'][1]} on {s['map']} at loop {tick}",
            "source": "pro-tracker",
            "max_loops": 560,
            "fast_core": False,
            "reference": {"local" if parallel else "ladder": local, "pro": s},
            **armies,
        }
    if not result:
        raise ValueError("no supported pro field matches")
    out = work / "pair-drills.json"
    save(
        out,
        json.dumps({"schema_version": 3, "scenarios": list(result.values())}, indent=2),
    )
    errors = arena.validate_scenarios(arena.load_scenarios(str(out)))
    if errors:
        raise ValueError(errors)
    print(len(result), "drills", out)
    return list(result.values())


def trial(folder, row):
    rec = json.loads((folder / "stream.jsonl").read_text())
    verdict, _ = _verdict({"opponent_mode": "dummy"}, rec)
    if (
        rec["opponent_mode"] != "dummy"
        or rec["id"] != row["id"]
        or verdict not in ("win", "loss", "draw")
    ):
        raise ValueError(f"invalid result in {folder}")
    (replay,) = (folder / "replays").glob("*.SC2Replay")
    births = defaultdict(lambda: [Counter(), Counter()])
    locations = defaultdict(list)

    def record(e):
        tick = e["_gameloop"]
        side = e.get("m_controlPlayerId")
        if tick > 0 and side in (1, 2) and e["_event"].endswith(".SUnitBornEvent"):
            name = unit(clean(e["m_unitTypeName"]))
            births[tick][side - 1][name] += 1
            locations[tick].append((side, name, e["m_x"], e["m_y"]))

    game = parse(replay, on_tracker_event=record)
    if game["names"] != [rec["bot"], rec["p2_bot"]]:
        raise ValueError(f"wrong players in {folder}")
    tick = check_spawn(row, births)
    return {
        "build": rec["rev_id"],
        "result": verdict,
        "margin": rec["win_margin"],
        "seed": rec["duel_seed"],
        "map": game["map"],
        # The same seed and army coordinates can still put the player's
        # starting town hall on the opposite side, reversing a retreat.
        "bases": game["bases"],
        "opening": rec["player_contact"]["opening"],
        "first_contact": rec["player_contact"]["first"],
        "spawn": sorted(locations[tick]),
        "replay": str(replay),
    }


def assessment(a, b):
    if any(set(r.get("bases") or {}) != {"1", "2"} for r in (a, b)):
        return "missing starts", ["bases"]
    differences = [
        k for k in ("seed", "map", "bases", "opening", "spawn") if a[k] != b[k]
    ]
    if differences:
        return "different starts", differences
    if a["first_contact"] is None or b["first_contact"] is None:
        return "missing contact", []
    return "combat", []


def compare(work, results):
    catalog = {
        r["id"]: r
        for r in json.loads((work / "pair-drills.json").read_text())["scenarios"]
    }
    config = json.loads((results / "config.json").read_text())
    rows = []
    ids = config["ids"]
    if (
        not ids
        or len(ids) != len(set(ids))
        or config["baseline"] == config["candidate"]
    ):
        raise ValueError("need unique drills and two distinct builds")
    for sid in ids:
        row = catalog[sid]
        try:
            a, b = [
                trial(results / arm / sid, row) for arm in ("baseline", "candidate")
            ]
        except SpawnMismatch as exc:
            rows.append({"id": sid, "excluded": str(exc)})
            continue
        if (a["build"], b["build"]) != (config["baseline"], config["candidate"]):
            raise ValueError("wrong frozen revisions")
        category, differences = assessment(a, b)
        rows.append(
            {
                "id": sid,
                "baseline": a,
                "candidate": b,
                "category": category,
                "differences": differences,
            }
        )
    save(results / "results.json", json.dumps(rows, indent=2))
    print(
        Counter(
            (r["baseline"]["result"], r["candidate"]["result"])
            if r.get("category") == "combat"
            else r.get("category", "excluded")
            for r in rows
        )
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--results", type=Path)
    args = parser.parse_args()
    if args.results:
        compare(args.work, args.results)
    else:
        build(args.work, args.play)
