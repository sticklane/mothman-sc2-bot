"""Turn a visible parallel field setup into SC2 trials with isolated controls."""

import argparse
import json
import math
from pathlib import Path

from archive_review import read
from drill_comparison import RADIUS, unit
from mine_fights import scenario
from mix_drills import arena_module, isolated_drill
from pair_audit import STEP, matchup
from pair_vision import visible
from parallel_setups import study_id
from play_review import OMIT, save
from spell_drills import UPGRADES


def center(points):
    """Translate the group into the nine-unit spawn disk without scaling."""
    box = [(min(axis) + max(axis)) / 2 for axis in zip(*points)]

    def fits(pt):
        return all(math.dist(pt, q) <= 9 for q in points)

    if fits(box):
        return box
    # A feasible center lies in the intersection of radius-nine circles
    # around all units. Check the two boundaries set by each pair.
    for a in points:
        for b in points:
            d = math.dist(a, b)
            if d > 18:
                raise ValueError("formation exceeds spawn radius")
            if not d:
                continue
            h = math.sqrt(81 - d * d / 4) / d
            pt = [
                (a[0] + b[0]) / 2 + (a[1] - b[1]) * h,
                (a[1] + b[1]) / 2 + (b[0] - a[0]) * h,
            ]
            # Prefer a little clearance over floating-point tangency.
            inset = [0.995 * x + 0.005 * y for x, y in zip(pt, box)]
            if fits(inset):
                return inset
            if fits(pt):
                return pt
    raise ValueError("formation exceeds spawn radius")


def field(site, frame, names):
    if site["role"] != "field":
        raise ValueError("needs a base objective")
    units = [u for u in frame if visible(u) and math.dist(u[3:5], site["xy"]) <= RADIUS]
    if any(u[5] or u[2] in OMIT or unit(u[2]) not in names for u in units):
        raise ValueError("unsupported local unit or structure")
    x, y = center([u[3:5] for u in units])
    return {
        f"p{p + 1}_units": [
            [names[unit(u[2])], 1, u[3] - x, u[4] - y] for u in units if u[1] == p
        ]
        for p in (0, 1)
    }


def controls(row):
    for i in range(len(row["fights"])):
        lead = {
            **row,
            "id": row["id"] + f"-lead{i}",
            "fights": row["fights"][i:] + row["fights"][:i],
        }
        yield lead
        yield isolated_drill(lead)


def build(root, study, scores, arena):
    if scores["study_id"] != study_id(study):
        raise ValueError("score the current study first")
    names = {unit(n): n for n in arena.UNIT_IDS}
    rows, skipped = [], {}
    for rec in scores["results"]:
        job = rec["job"]
        side, key = job["side"], job["sha"]
        frames = None
        plans = study["replays"][key]["setups"]
        for plan, result in zip(plans, rec["setups"], strict=True):
            tick = plan["tick"]
            sid = f"sc2-parallel-{key[:12]}-{side}-{tick}"
            match = result.get("matched")
            if result["tick"] != tick:
                raise ValueError("study and scores disagree")
            if result["status"] != "observed" or not match or match["tick"] != tick:
                skipped[sid] = "no complete match at setup"
                continue
            if frames is None:
                frames = read(root / "vision/out" / (job["mid"] + ".json.gz"))["frames"]
                game = read(root / "sites" / (key + ".json.gz"))
            frame = frames[tick // STEP]
            if frame["tick"] != tick:
                raise ValueError("missing setup frame")
            fights = []
            try:
                for i, site in enumerate(match["sites"]):
                    opt = plan["options"][site["index"]]
                    source = {
                        "drill_id": sid + f"-{i}",
                        "key": key,
                        "loop": tick,
                        "side": side,
                        "peer": opt["peer"],
                    }
                    fights.append(
                        {"source": source, **field(site, frame["units"], names)}
                    )
                row = scenario(matchup(game, side), fights, "observed")
                row.update(id=sid, source="mixed-drills")
                research = next(
                    x["upgrades"] for x in game["sites"] if x["loop"] == tick
                )
                for p, player in enumerate((side, 3 - side)):
                    race = row[("our_race", "enemy_race")[p]]
                    row[f"p{p + 1}_upgrades"] = sorted(
                        n
                        for n, spec in arena.UPGRADE_SPECS.items()
                        if spec[0] == race
                        and UPGRADES.get(n, n) in research[player - 1]
                    )
                arena.parse_fights(row)
            except ValueError as exc:
                skipped[sid] = str(exc)
                continue
            rows.extend(controls(row))
    return rows, skipped


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("study", type=Path)
    args = parser.parse_args()
    study = json.loads((args.study / "contacts.json").read_text())
    scores = json.loads((args.study / "scores.json").read_text())
    arena = arena_module()
    rows, skipped = build(args.archive, study, scores, arena)
    save(args.study / "skipped.json", json.dumps(skipped, indent=2))
    for name, scenarios in (("drills", rows[::2]), ("alone", rows[1::2])):
        out = args.study / (name + ".json")
        save(out, json.dumps({"schema_version": 3, "scenarios": scenarios}, indent=2))
        if scenarios:
            errors = arena.validate_scenarios(arena.load_scenarios(str(out)))
            if errors:
                raise ValueError(errors)
    print(len(rows), "scenarios,", len(skipped), "setups skipped")


if __name__ == "__main__":
    main()
