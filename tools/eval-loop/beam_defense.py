"""Recreate a mineral-line Oracle attack with a real Pulsar Beam in SC2."""

import argparse
import json
from pathlib import Path

from assault_study import frames, replay, score
from duel_review import lobby_seed
from native_duel import run_duel, validate_front_evidence
from native_opening import resolve_map, sha256

MAP = "PersephoneAIE_v4.SC2Map"
LIMIT = 1400
CONTACT = 160
# Local replay edfcaed1, Mothman-PC vs Thssprtssbt. The Stalker was at
# (93,97) at loop 4800 and the Oracle at (34,149) at 5040. The actual
# approach is unknown between samples. Test two different approaches.
CASES = {
    "forward": ("Protoss", (74, 1, 93, 97)),
    "ramp": ("Protoss", (74, 1, 57, 130)),
    "home": ("Protoss", (74, 1, 39, 145)),
    # SKillous on Alcyone, aedd9746 at loop 6000. Move the cluster
    # relative to this Nexus and let the bot decide whether to stay.
    "four": ("Protoss", (74, 4, 34, 143)),
    "marines": ("Terran", (48, 4, 93, 97)),
    "probes": ("Protoss", None),
    "scvs": ("Terran", None),
    "drones": ("Zerg", None),
}


def scenario(case, flank):
    home = [37.5, 145.5]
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

    _, force = CASES[case]
    if force:
        place(100, True, *force)
    place(CONTACT, False, 495, 1, *((26, 149) if flank else (35, 135)))
    return {
        "home": home,
        "natural": [34, 149],
        "focus": False,
        "advance": True,
        "waves": [],
        "front": front,
    }


def review(path, case, flank, rush):
    match = json.loads(path.read_bytes())
    host, guest = match["host"], match["guest"]
    raid = path.with_suffix(".raid")
    spec = scenario(case, flank)
    if (
        json.loads(raid.read_bytes()) != spec
        or not sha256(raid) == host["raid_sha256"] == guest["raid_sha256"]
        or host["map"] != MAP
        or host["map_sha256"] != guest["map_sha256"]
        or host["opponent_binary_sha256"] != guest["binary_sha256"]
        or guest["opponent_binary_sha256"] != host["binary_sha256"]
        or host["race"] != CASES[case][0]
        or guest["race"] != "Protoss"
        or host.get("rush_goal", False) is not rush
        or host["player_id"] + guest["player_id"] != 3
        or not host["seed"] == guest["seed"] == 6791
        or guest["result"] != "Limit"
        or not guest["end_tick"] == host["loop_limit"] == LIMIT
        or host["stats"]["delayed_errors"]
        or host["stats"]["rejected"]
    ):
        raise ValueError("unexpected raid conditions or failed commands")
    validate_front_evidence(guest["raid"], spec["front"], advance=True)
    samples = frames(host)
    game = replay(host)
    tag, tick = next(iter(guest["raid"]["beam_confirmed"].items()))
    if not CONTACT + 8 <= tick < LIMIT or not any(
        unit[0] == int(tag) and unit[1] and unit[2] == 495
        for sample in samples[tick // 4 :]
        for unit in sample["units"]
    ):
        raise ValueError("expected a visible Oracle after beam activation")
    workers = {45, 84, 104}
    miners = {
        u[0]
        for u in samples[CONTACT // 4]["units"]
        if not u[1] and u[2] in workers and u[7]
    }
    base = host["checkpoints"][0]["bases"][0]
    if not miners or base["patches"] != 8 or not base["assigned"]:
        raise ValueError("expected a working mineral line before the attack")
    moves = [
        s["tick"]
        for s in samples[CONTACT // 4 :]
        for c in s["commands"]
        if c["code"] == 1 and c["ability"] == 16 and miners.intersection(c["tags"])
    ]
    losses = score(game["kills"], host["player_id"])
    diff = (host.get("shadow") or {}).get("first_difference")
    return {
        "case": case,
        "flank": flank,
        "rush": rush,
        "binary": host["binary_sha256"],
        "guest": guest["binary_sha256"],
        "lobby_seed": lobby_seed(host["replay_path"]),
        "beam_confirmed": tick,
        "first_change": diff and diff["tick"],
        "first_move": min(moves, default=None),
        "move_commands": len(moves),
        "losses": dict(losses["losses"]),
        "workers_lost": losses["worker_losses"],
        "minerals_collected": host["score"]["collected_minerals"],
        "charged_events": host["stats"]["charged_events"],
        "assigned_by_loop": {
            s["tick"]: s["bases"][0]["assigned"] for s in host["checkpoints"]
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("arena", "binary", "guest", "output"):
        parser.add_argument(key, type=Path)
    parser.add_argument("case", choices=CASES)
    parser.add_argument("--rush", action="store_true")
    parser.add_argument("--flank", action="store_true")
    parser.add_argument("--shadow", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    path = args.output / "match.json"
    raid = path.with_suffix(".raid")
    raid.write_text(json.dumps(scenario(args.case, args.flank)))
    match = run_duel(
        args.binary,
        resolve_map(args.arena, MAP),
        host_race=CASES[args.case][0],
        guest_race="Protoss",
        guest_binary=args.guest,
        seed=6791,
        gas=True,
        expand=True,
        host_rush_goal=args.rush,
        loop_limit=LIMIT,
        study_from=4,
        raid=raid,
        shadow=args.shadow,
        replay=path.with_suffix(".SC2Replay"),
    )
    path.write_text(json.dumps(match))
    print(json.dumps(review(path, args.case, args.flank, args.rush), indent=2))


if __name__ == "__main__":
    main()
