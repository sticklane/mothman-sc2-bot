"""Score worker safety, mining and the distant attack in one SC2 drill."""

import argparse
import json
from pathlib import Path

from assault_study import frames, replay, score
from duel_review import lobby_seed
from native_duel import run_duel, validate_front_evidence
from native_opening import resolve_map, sha256
from target_switches import squad_focus

MAP = "IncorporealAIE_v4.SC2Map"
LIMIT = 704
# Guest waves are (type, count, x, y). The two Zerg approaches put the
# attackers on opposite sides of the mining route back to the main.
WAVES = {
    # Contact explosives approach a working mineral line from different angles.
    "blast": [(9, 5, 88, 26)],
    "blast-side": [(9, 5, 99, 34)],
    "blast-inside": [(9, 5, 103, 23)],
    "blast-split": [(9, 3, 88, 26), (9, 2, 101, 32)],
    "blast-mixed": [(9, 3, 90, 26), (105, 6, 88, 26)],
    # In 5223935, 5229484 and 5230254 miners targeted Zerglings while
    # Banelings were visible. Send the Zerglings ahead and vary the cover.
    "blast-screen": [(105, 4, 92, 24), (9, 3, 87, 26)],
    "blast-pincer": [(105, 4, 92, 24), (9, 3, 99, 34)],
    "blast-escort": [(105, 4, 92, 24), (9, 3, 87, 26), (110, 2, 89, 26)],
    "blast-pair": [(9, 2, 88, 26)],
    "blast-pack": [(9, 8, 88, 26)],
    "blast-far": [(9, 5, 85, 29)],
    # Vary the strength and angle of a visible melee approach independently.
    # The front and split waves have equal numbers. The inside wave arrives
    # between the miners and home, where a straight escape is dangerous.
    "swarm": [(105, 24, 88, 26)],
    "thin": [(105, 4, 88, 26)],
    "flank": [(105, 24, 99, 34)],
    "inside": [(105, 16, 103, 23)],
    "claws": [(105, 12, 88, 26), (105, 12, 101, 32)],
    "zealots": [(73, 6, 90, 26)],
    "stalkers": [(74, 10, 96, 30)],
    "line": [(49, 6, 96, 30)],
    "light": [(49, 3, 96, 30)],
    "side": [(49, 6, 89, 26)],
    "crossfire": [(110, 4, 95, 20), (688, 2, 94, 19)],
    "mix": [(110, 4, 104, 25), (688, 2, 104, 27)],
}
PARALLEL = ("parallel", "growth")
CASES = (*WAVES, *PARALLEL)


def scenario(case):
    """Model match 5228135 before the first SCV death at loop 5132.

    Tracker positions show six Reapers at the expansion at loop 5280,
    with our Reaper across the map. Wave starts and timing are synthetic.
    """
    home = [123.5, 24.5]
    front = []

    def place(tick, ally, kind, count, x, y):
        front.append(
            {
                "tick": tick,
                "ally": ally,
                "kind": kind,
                "count": count,
                "dx": x - home[0],
                "dy": y - home[1],
            }
        )

    place(8, True, 18, 1, 96.5, 25.5)
    if case == "growth":
        # Activate the expansion reserve before the distant squad arrives.
        # Keep all workers and both fights in their original positions.
        place(8, True, 18, 1, 67.5, 25.5)
    place(12, True, 45, 7, 99, 23)
    place(252, True, 48, 6, 115, 23)
    place(144, True, 49, 1, 56, 128)
    if case in PARALLEL:
        place(144, True, 48, 6, 46, 132)
    for wave in WAVES["line" if case in PARALLEL else case]:
        place(180, False, *wave)
    return {
        "home": home,
        "natural": [102, 21],
        "focus": False,
        "advance": True,
        "waves": [],
        "front": front,
    }


def groups(samples, case, *, forward=7):
    """Check that the expansion is actually mining before the attack."""
    sample = samples[-1]
    gather = {
        tag
        for s in samples
        for c in s["commands"]
        if c["code"] == 1 and c["ability"] == 3666 and c["target"]
        for tag in c["tags"]
    }
    ours = [u for u in sample["units"] if not u[1]]
    miners = {u[0] for u in ours if u[2] == 45 and u[3] < 110}
    distant = {u[0] for u in ours if u[2] in (48, 49) and u[3] < 70}
    if (
        sample["tick"] != 168
        or len(miners) != 7
        or sum(u[2] == 18 for u in ours) != (3 if case == "growth" else 2)
        or not miners.issubset(gather)
        or len(distant) != (forward if case in PARALLEL else 1)
    ):
        raise ValueError("missing expansion miners or distant squad")
    return miners, distant


def checked(path):
    case = path.stem
    match = json.loads(path.read_bytes())
    host, guest = match["host"], match["guest"]
    spec = scenario(case)
    raid = path.with_suffix(".raid")
    if (
        json.loads(raid.read_bytes()) != spec
        or not sha256(raid) == host["raid_sha256"] == guest["raid_sha256"]
        or host["race"] != "Terran"
        or guest["race"] != "Zerg"
        or host["map"] != MAP
        or host["map_sha256"] != guest["map_sha256"]
        or host["opponent_binary_sha256"] != guest["binary_sha256"]
        or guest["opponent_binary_sha256"] != host["binary_sha256"]
        or host["seed"] != 6791
        or guest["seed"] != host["seed"]
        or host["player_id"] + guest["player_id"] != 3
        or guest["result"] != "Limit"
        or guest["end_tick"] != LIMIT
        or host["loop_limit"] != LIMIT
        or host["stats"]["rejected"]
        or host["stats"]["delayed_errors"]
    ):
        raise ValueError("unexpected expansion drill settings or action errors")
    validate_front_evidence(guest["raid"], spec["front"], advance=True)
    samples, game = frames(host), replay(host)
    return host, game, samples


def review(path):
    case = path.stem
    host, game, samples = checked(path)
    miners, away = groups(samples[:43], case)
    final = samples[-1]["units"]
    side = host["player_id"]
    escape_orders = [
        [s["tick"], tag]
        for s in samples[45:]
        for c in s["commands"]
        if c["ability"] == 3666 and c["code"] == 1
        for tag in c["tags"]
        if tag in miners
    ]
    enemy_base = [u[5] for s in samples[45:] for u in s["units"] if u[1] and u[2] == 86]
    diff = (host.get("shadow") or {}).get("first_difference")
    return {
        "case": case,
        "binary": host["binary_sha256"],
        "guest": host["opponent_binary_sha256"],
        "lobby_seed": lobby_seed(host["replay_path"]),
        "first_change": diff and diff["tick"],
        "own": score(game["kills"], side),
        "enemy": score(game["kills"], 3 - side),
        "minerals": host["score"]["collected_minerals"],
        "events": host["stats"]["charged_events"],
        "gather_orders": escape_orders,
        "original_miners_at_main": sum(u[0] in miners and u[3] > 114 for u in final),
        "attackers_still_forward": sum(u[0] in away and u[3] < 60 for u in final),
        "distant_focus": squad_focus(host["study"], 168, LIMIT, away),
        "lowest_observed_hatchery_hp": min(enemy_base, default=None),
    }


def run(arena, binary, raider, output, case, shadow=None):
    output.mkdir(parents=True, exist_ok=True)
    raid = output / (case + ".raid")
    path = output / (case + ".json")
    if path.exists() or raid.exists():
        raise FileExistsError("choose a fresh output directory")
    raid.write_text(json.dumps(scenario(case)))
    match = run_duel(
        binary,
        resolve_map(arena, MAP),
        host_race="Terran",
        guest_race="Zerg",
        seed=6791,
        loop_limit=LIMIT,
        gas=True,
        expand=True,
        study_from=4,
        raid=raid,
        guest_binary=raider,
        shadow=shadow,
        replay=path.with_suffix(".SC2Replay"),
    )
    path.write_text(json.dumps(match))
    return review(path)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("arena", "control", "candidate", "raider", "output"):
        parser.add_argument(name, type=Path)
    parser.add_argument("case", choices=CASES)
    args = parser.parse_args()
    if not args.output.resolve().is_relative_to(args.arena.resolve()):
        parser.error("output must be under the arena")
    results = [
        run(args.arena, binary, args.raider, args.output / arm, args.case, shadow)
        for arm, binary, shadow in (
            ("control", args.control, None),
            ("candidate", args.candidate, args.control),
        )
    ]
    print(json.dumps(results, indent=2))
