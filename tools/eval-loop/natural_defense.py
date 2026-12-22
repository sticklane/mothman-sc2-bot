"""Build and score the replay 5221244 natural defense drills."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path

REPLAY_SHA = "1ea1b884c470c9692234b6273672bc6ee3afb823636542bbf6f8a4ebbbdeff9c"
MAP = "MagannathaAIE_v2.SC2Map"
ANCHOR = (117.5, 28.5)
NAMES = {
    "Colossus": "colossus", "Immortal": "immortal", "Sentry": "sentry",
    "Archon": "archon", "HighTemplar": "high-templar",
    "Disruptor": "disruptor", "Marine": "marine", "Marauder": "marauder",
    "SiegeTankSieged": "siege-tank-sieged",
}
VALUES = {
    "colossus": 500, "immortal": 375, "sentry": 150, "archon": 400,
    "high-templar": 200, "disruptor": 300, "marine": 50, "marauder": 125,
    "siege-tank-sieged": 275,
}


def relative(kind, x, y):
    return [kind, 1, round(x - ANCHOR[0], 3), round(y - ANCHOR[1], 3)]


def build(replay, folder):
    from clips import _streams
    from pair_events import extract

    digest = hashlib.sha256(replay.read_bytes()).hexdigest()
    if digest != REPLAY_SHA:
        raise ValueError("Replay digest mismatch")
    with _streams(replay) as (archive, header, protocol):
        tracker = archive.read_file("replay.tracker.events")
        data = extract(protocol.decode_replay_tracker_events(tracker), ())

    units = data["units"]
    positions = []
    tanks = []
    for loop, tag, x, y in data["positions"]:
        owner, _, kind, _, _, _, changes = units[tag]
        kind = next((k for t, k in reversed(changes) if t <= loop), kind)
        if loop == 15120 and 95 <= x <= 120 and 29 <= y <= 44 and kind in NAMES:
            positions.append([owner, NAMES[kind], x, y, tag])
        if loop == 15360 and owner == 1 and kind == "SiegeTankSieged" and 95 <= x <= 105 and 35 <= y <= 45:
            tanks.append([owner, NAMES[kind], x, y, tag])
    observed_friend = [relative(k, x, y) for p, k, x, y, _ in positions if p == 2]
    bio = [relative(k, x, y) for p, k, x, y, _ in positions if p == 1]
    tank_entries = [relative(k, x, y) for _, k, x, y, _ in tanks]
    if (len(observed_friend), len(bio), len(tank_entries)) != (6, 17, 2):
        raise ValueError("unexpected contact or support composition")

    # The 15005 selection and 14973 Nova report identify the other units.
    # These four positions fill out the formation as explicit test inputs.
    reconstructed = [
        ("immortal", 109, 38), ("immortal", 112.5, 39.5),
        ("sentry", 112.5, 37.5), ("disruptor", 115, 35.8),
    ]
    local_sites = [("nexus", *ANCHOR), ("warp-gate", 114.5, 34.5)]
    objectives = [relative(*row) for row in local_sites]
    defenders = observed_friend + [relative(*item) for item in reconstructed]
    # Move only the defender formation to test a shorter initial commitment.
    dx, dy = relative("unused", ANCHOR[0] + 2, ANCHOR[1] - 3)[2:]
    back = [[k, n, round(x + dx, 3), round(y + dy, 3)] for k, n, x, y in defenders]

    base = {
        "our_race": "Protoss", "enemy_race": "Terran",
        "source": "replay-extract", "tier": "regression",
        "origin_match_id": "5221244", "category": "kiting-concave",
        "replay_origin": list(ANCHOR), "terrain": "natural-expand", "map": MAP, "max_loops": 320,
        "p1_energy": {"sentry": 75, "high-templar": 75},
        "p1_upgrades": ["PsiStorm", "ThermalLance", "ProtossGroundWeapons2", "ProtossGroundArmors1"],
        "p2_upgrades": ["Stim", "CombatShield", "ConcussiveShells",
                        "TerranInfantryWeapons2", "TerranInfantryArmors1"],
    }
    cases = [
        {**base, "id": f"5221244-natural-{name}", "description": desc,
         "p1_units": objectives + line, "p2_units": attackers}
        for name, desc, line, attackers in (
            ("contact", "Hold the natural at the reconstructed contact line", defenders, bio + tank_entries),
            ("set-back", "Hold from a line three tiles closer to the natural in map Y", back, bio + tank_entries),
            ("no-tanks", "Hold the contact line with the same bio and no Tank lane", defenders, bio),
        )
    ]
    folder.mkdir(exist_ok=True, parents=True)

    def write(name, data):
        (folder / name).write_text(json.dumps(data, indent=2) + "\n")

    write("cases.json", {"scenarios": cases})
    write("starts.json", {case["id"]: [141.5, 38.5] for case in cases})
    write("evidence.json", {
        "sha256": digest, "replay_base_build": header["m_version"]["m_baseBuild"],
        "contact_loop": 15120, "observed_units": positions,
        "tank_position_loop": 15360, "observed_tanks": tanks,
        "reconstructed_defenders": reconstructed, "objective_centers": local_sites,
        "replay_objective_loss_loops": {"warp-gate": 15259, "nexus": 15410},
    })


def rollup(row, case):
    placement = row.get("formation_check") or {}
    if (placement.get("center") != list(ANCHOR) or placement.get("displaced") != []
            or row.get("win_type") == "invalid_setup"):
        raise ValueError("unverified natural or displaced formation")
    expected = [Counter() for _ in range(2)]
    for census, key in zip(expected, ("p1_units", "p2_units")):
        for kind, count, *_ in case[key]:
            census[kind] += count
    for n, census in enumerate(expected, 1):
        if Counter(row[f"p{n}_start_types"]) != census:
            raise ValueError(f"wrong starting census for player {n}")
    if row["end_reason"] not in {"max_loops", "ko_eliminated", "mutual_eliminated"}:
        raise ValueError(f"unexpected end reason {row['end_reason']}")
    if row["end_reason"] == "max_loops" and row["end_loop"] - row["start_loop"] != case["max_loops"]:
        raise ValueError("wrong scoring horizon")
    if row["p1_start_xy"] != [141.5, 38.5]:
        raise ValueError("unexpected start position")
    own, enemy = row["p1_end_types"], row["p2_end_types"]

    def retained(report, census):
        total = sum(VALUES[k] * n for k, n in census.items() if k in VALUES)
        alive = sum(VALUES[k] * min(n, report.get(k, 0)) for k, n in census.items() if k in VALUES)
        return alive / total

    nexus, gate = (bool(own.get(k)) for k in ("nexus", "warp-gate"))
    kept = retained(own, expected[0])
    cleared = 1 - retained(enemy, expected[1])
    accepted = row.get("p1_ability_accepted")
    spells = {"guardian_shield": "76", "storm": "1036", "force_field": "1526", "nova": "2346"}
    return {
        "accepted_orders": None if accepted is None else {
            name: accepted.get(ability, 0) for name, ability in spells.items()
        },
        "scenario": case["id"], "nexus_alive": nexus, "gate_alive": gate,
        "defender_value_retained": round(kept, 3), "attacker_value_removed": round(cleared, 3),
        "score": round(50 * nexus + 20 * gate + 20 * kept + 10 * cleared, 1),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    actions = parser.add_mutually_exclusive_group(required=True)
    actions.add_argument("--score-report", type=Path)
    actions.add_argument("--replay", type=Path)
    args = parser.parse_args()
    if not args.score_report:
        build(args.replay, args.folder)
        return
    cases = {c["id"]: c for c in json.loads((args.folder / "cases.json").read_text())["scenarios"]}
    rows = json.loads(args.score_report.read_text())["scenarios"]
    if not rows:
        raise ValueError("arena report has no scenarios")
    for row in rows:
        key = row.get("id") or row.get("scenario_id")
        if key not in cases:
            raise ValueError(f"unexpected scenario {key}")
        try:
            print(json.dumps(rollup(row, cases[key])))
        except ValueError as exc:
            raise ValueError(f"{key}: {exc}") from exc


if __name__ == "__main__":
    main()
