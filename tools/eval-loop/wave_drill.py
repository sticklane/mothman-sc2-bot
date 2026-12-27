"""Run the Magannatha ranged-defense encounter with a timed Marine reinforcement."""

import argparse
import json
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from math import dist
from pathlib import Path

from assault_study import frames as study_frames
from assault_study import replay
from native_match import resolve_map, run_match
from native_opening import sha256
from play_review import parse

ARENA = "MagannathaAIE_v2.SC2Map"
SEED = 5228800
HOME = (141.5, 38.5)
TARGET = (38.5, 141.5)
RELIEF = (39.93, 110.06)
ARRIVALS = {"unchanged": None, "early": 4512, "late": 4688}
LIMIT = 8064
CAPS = [540, 260, 900]
SURVIVOR_TICKS = (4668, 4700, 4752, 4800, 5000, 5200)
NAMES = {48: "Marine", 73: "Zealot", 74: "Stalker"}
TARGET_NAMES = NAMES | {
    59: "Nexus",
    60: "Pylon",
    62: "Gateway",
    63: "Forge",
    72: "WarpGate",
}


def scenario(case):
    arrival = ARRIVALS[case]
    if arrival is None:
        return None
    # The source trailing Marine passed through this measured position
    # near loop 4548. Force an earlier or later entry from the same point.
    return [
        {
            "tick": arrival,
            "kind": 48,
            "dx": RELIEF[0] - TARGET[0],
            "dy": RELIEF[1] - TARGET[1],
            "count": 1,
            "ally": True,
        }
    ]


def front_units(frame):
    visible = dict(frame.get("enemy_cells", ()))
    return {
        u[0]: u
        for u in frame.get("units", ())
        if u[2] in NAMES
        and u[3] < 52
        and u[4] > 101
        and u[5] > 0
        and (not u[1] or visible.get(u[0]) == 2)
    }


def contact_report(frames, game, side, relief_tag):
    live = [front_units(frame) for frame in frames]
    contact = next(
        (
            frame["tick"]
            for frame, units in zip(frames, live, strict=True)
            if {u[1] for u in units.values()} == {True, False}
        ),
        None,
    )
    if contact is None or frames[-1]["tick"] < contact + 700:
        raise ValueError(
            "the rush did not reach a visible front for a full contact window"
        )

    orders = Counter()
    relief_orders = []
    pylon_orders_with_visible_stalker = 0
    relief_near_stalker = None
    samples = []
    end = contact + 700
    for frame, units in zip(
        frames[contact // 4 : end // 4 + 1],
        live[contact // 4 : end // 4 + 1],
        strict=True,
    ):
        marines = [u for u in units.values() if not u[1]]
        stalkers = [u for u in units.values() if u[1] and u[2] == 74]
        relief = units.get(relief_tag)
        if (
            relief_near_stalker is None
            and relief
            and any(dist(relief[3:5], s[3:5]) <= 6 for s in stalkers)
        ):
            relief_near_stalker = frame["tick"]
        if (frame["tick"] - contact) % 20 == 0:
            samples.append(
                {
                    "tick": frame["tick"],
                    "marines": len(marines),
                    "stalkers": [[u[0], u[5]] for u in stalkers],
                    "marines_within_six_of_stalker": sum(
                        any(dist(m[3:5], s[3:5]) <= 6 for s in stalkers)
                        for m in marines
                    ),
                }
            )
        visible = dict(frame.get("enemy_cells", ()))
        targets = {
            u[0]: u
            for u in frame["units"]
            if u[1] and u[2] in TARGET_NAMES and u[5] > 0 and visible.get(u[0]) == 2
        }
        for cmd in frame["commands"]:
            if cmd["code"] != 1:
                continue
            target = targets.get(cmd.get("target"))
            if relief_tag in cmd["tags"]:
                relief_orders.append(
                    [frame["tick"], cmd["ability"], cmd.get("target"), cmd.get("point")]
                )
            if target and cmd["ability"] in (23, 3674):
                issued = sum(tag in units and not units[tag][1] for tag in cmd["tags"])
                orders[TARGET_NAMES[target[2]]] += issued
                if target[2] == 60 and stalkers:
                    pylon_orders_with_visible_stalker += issued
    return {
        "contact": contact,
        "accepted_target_orders": {
            name: count for name, count in orders.items() if count
        },
        "pylon_orders_with_visible_stalker": pylon_orders_with_visible_stalker,
        "relief_orders": relief_orders,
        "relief_within_six_of_stalker": relief_near_stalker,
        "samples": samples,
        "casualties": [
            [t, "allied" if owner == side else "enemy", name, x, y, killer]
            for t, owner, name, x, y, killer, *_ in game["kills"]
            if contact < t <= end and x < 52 and y > 101
        ],
    }


def stalker_window(frames, replay_path, side):
    """Keep replay-confirmed deaths distinct from loss of Terran vision."""
    births = {}
    deaths = {}

    def observe(event):
        kind = event["_event"].rsplit(".", 1)[-1]
        tick = event["_gameloop"]
        if kind not in ("SUnitBornEvent", "SUnitDiedEvent"):
            return
        tag = (event["m_unitTagIndex"] << 18) | event["m_unitTagRecycle"]
        if kind == "SUnitDiedEvent" and tag in births:
            deaths[tag] = tick
        elif (
            kind == "SUnitBornEvent"
            and event["m_controlPlayerId"] == 3 - side
            and event["m_unitTypeName"] == b"Stalker"
            and tick <= SURVIVOR_TICKS[0]
        ):
            births[tag] = tick

    parse(replay_path, on_tracker_event=observe)
    if frames[-1]["tick"] < SURVIVOR_TICKS[-1]:
        raise ValueError("run ended before the survivor window")
    window = {}
    for tick in SURVIVOR_TICKS:
        frame = frames[tick // 4]
        cells = dict(frame.get("enemy_cells", ()))
        # Replay tracker events and raw observations share the low 32 bits
        # of the unit identity. Raw tags from this build carry a high word.
        reported = {
            u[0] & 0xFFFFFFFF: u
            for u in frame["units"]
            if u[1] and cells.get(u[0]) == 2
        }
        pylons = [u for u in reported.values() if u[2] == 60 and u[5] > 0]
        rows = []
        for tag, birth in births.items():
            death = deaths.get(tag)
            alive = death is None or death > tick
            u = reported.get(tag) if alive else None
            rows.append(
                {
                    "tag": tag,
                    "born": birth,
                    "alive": alive,
                    "death": death,
                    "visible_health_and_shield": u[5] if u else None,
                    "visible_xy": u[3:5] if u else None,
                    "visible_pylons": [[p[0], *p[3:5], p[5]] for p in pylons],
                }
            )
        window[tick] = rows
    return window


def review(case, host):
    game = replay(host)
    side = host["player_id"]
    if (
        host["map"] != ARENA
        or host["race"] != "Terran"
        or not all(host[key] for key in ("gas", "expand", "rush_goal"))
        or dist(game["bases"][str(side)][1:], HOME) > 1
        or dist(game["bases"][str(3 - side)][1:], TARGET) > 1
        or host["caps"] != CAPS
        or host["requested"] != "Random"
        or host["opponent"] != "Protoss"
        or host["difficulty"] != 3
        or host["seed"] != SEED
        or host["study"]["start"] != 4
        or host["loop_limit"] != LIMIT
        or host["score"]["player_id"] != side
    ):
        raise ValueError("run differs from the source match settings")
    frames = study_frames(host, allow_terminal=True)
    arrival = ARRIVALS[case]
    relief_tag = None
    if arrival is not None:
        if host["siege"]["waves"] != scenario(case) or host["siege"]["anchor"] != list(
            TARGET
        ):
            raise ValueError("unexpected reinforcement schedule or map anchor")
        before = {u[0] for u in frames[arrival // 4]["units"]}
        relief = [
            u
            for u in frames[arrival // 4 + 1]["units"]
            if not u[1]
            and u[2] == 48
            and dist(u[3:5], RELIEF) <= 1
            and u[0] not in before
        ]
        if len(relief) != 1:
            raise ValueError("the scheduled reinforcement was not uniquely observed")
        relief_tag = relief[0][0]
    return {
        "case": case,
        "binary_sha256": host["binary_sha256"],
        "replay_sha256": host["replay_sha256"],
        "result": host["result"],
        "end": host["end_tick"],
        "launch": host["rush"]["exit"],
        "reinforcement_tick": None if arrival is None else arrival + 4,
        "reinforcement_tag": relief_tag,
        "stalker_survivor_window": stalker_window(frames, host["replay_path"], side),
        **contact_report(frames, game, side, relief_tag),
    }


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("siege", "matchplay", "out"):
        parser.add_argument(arg, type=Path)
    parser.add_argument("--arena-dir", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument(
        "--cases", choices=tuple(ARRIVALS), nargs="+", default=tuple(ARRIVALS)
    )
    parser.add_argument("--review", action="store_true")
    args = parser.parse_args()
    if len(set(args.cases)) != len(args.cases) or args.jobs < 1:
        parser.error("use distinct cases and a positive job count")
    arena = resolve_map(args.arena_dir, ARENA)
    map_digest = sha256(arena)
    matchplay_digest, siege_digest = sha256(args.matchplay), sha256(args.siege)

    def play(case):
        path = args.out / (case + ".json")
        waves = scenario(case)
        if args.review:
            host = json.loads(path.read_bytes())
        else:
            recording = path.with_suffix(".SC2Replay")
            if path.exists() or recording.exists():
                raise FileExistsError("choose a fresh output directory")
            host = run_match(
                args.matchplay if waves is None else args.siege,
                arena,
                "Random",
                SEED,
                CAPS,
                "Protoss",
                3,
                LIMIT,
                replay=recording,
                gas=True,
                expand=True,
                rush_goal=True,
                study_from=4,
                waves=waves,
                at_opponent=waves is not None,
            )
            path.write_text(json.dumps(host))
        if (
            host["binary_sha256"]
            != (matchplay_digest if waves is None else siege_digest)
            or host["map_sha256"] != map_digest
        ):
            raise ValueError("run differs from the supplied binary or map")
        return review(case, host)

    args.out.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(args.jobs) as pool:
        for result in pool.map(play, args.cases):
            print(json.dumps(result), flush=True)
    if "unchanged" in args.cases:
        before = json.loads((args.out / "unchanged.json").read_bytes())["study"][
            "frames"
        ]
        for case in args.cases:
            if ARRIVALS[case] is None:
                continue
            current = json.loads((args.out / (case + ".json")).read_bytes())["study"][
                "frames"
            ]
            print(json.dumps(compare_wave(before, current, case)), flush=True)


def compare_wave(before, current, case):
    """Reject an intervention if either side had already diverged."""
    expected = ARRIVALS[case] + 4
    first = {
        label: next(
            (a["tick"] for a, b in zip(before, current) if a.get(key) != b.get(key)),
            None,
        )
        for label, key in (
            ("observations", "digest"),
            ("commands", "commands"),
            ("units", "units"),
        )
    }
    if first["units"] != expected or any(
        tick is not None and tick < expected for tick in first.values()
    ):
        raise ValueError(
            f"{case} did not isolate the reinforcement at {expected}: {first}"
        )
    return {
        "comparison": ["unchanged", case],
        "first_differing_loop": first,
        "same_prefix_through_spawn_request": True,
    }


if __name__ == "__main__":
    run()
