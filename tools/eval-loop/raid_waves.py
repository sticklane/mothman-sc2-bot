"""Build native siege waves from first sightings in a saved player-vision capture."""

import argparse
import json
import math
from pathlib import Path

from pull_drill import write_json

SELF, ENEMY, VISIBLE = 1, 4, 1
TOWN_HALLS = {18, 59, 86, 100, 101, 130, 132}


def point(unit):
    return unit.pos.x, unit.pos.y


def ground_kinds(catalog, kinds):
    mobile = {
        entry.unit_id: entry.name
        for entry in catalog
        if entry.movement_speed > 0
        and 8 not in entry.attributes
        and any(w.type in (1, 3) and w.range > 0 for w in entry.weapons)
    }
    missing = set(kinds) - mobile.keys()
    if not kinds or missing:
        raise ValueError(
            f"select mobile ground attacker types; unsupported IDs {sorted(missing)}"
        )
    return {kind: mobile[kind] for kind in kinds}


def collect(frames, kinds, start, end):
    main = natural = None
    sightings = {}
    player = None
    for expected, frame in zip(range(0, end + 1, 4), frames, strict=True):
        if frame.game_loop != expected:
            raise ValueError(f"expected player observation at loop {expected}")
        if player is None:
            player = frame.player_common.player_id
        if not player or frame.player_common.player_id != player:
            raise ValueError("capture observer changed or is missing")
        units = frame.raw_data.units
        halls = [
            u
            for u in units
            if u.alliance == SELF
            and u.unit_type in TOWN_HALLS
            and not u.is_flying
            and u.health > 0
        ]
        if expected == 0:
            if len(halls) != 1:
                raise ValueError("expected one observed friendly starting town hall")
            main = {"tag": halls[0].tag, "xy": point(halls[0]), "tick": expected}
        if natural is None:
            expansions = [u for u in halls if u.tag != main["tag"]]
            if len(expansions) > 1:
                raise ValueError("unable to identify a unique first friendly natural")
            if expansions:
                hall = expansions[0]
                natural = {"tag": hall.tag, "xy": point(hall), "tick": expected}
        for u in units:
            if (
                u.unit_type in kinds
                and u.alliance == ENEMY
                and u.display_type == VISIBLE
                and not u.is_blip
                and not u.is_flying
                and u.health > 0
            ):
                sightings.setdefault(
                    u.tag,
                    {
                        "tag": u.tag,
                        "kind": u.unit_type,
                        "xy": point(u),
                        "tick": expected,
                    },
                )
    if natural is None:
        raise ValueError("first friendly natural was never observed")
    found = sorted(
        (s for s in sightings.values() if start <= s["tick"] <= end),
        key=lambda s: (s["tick"], s["tag"]),
    )
    if not found:
        raise ValueError("no selected first sightings in the requested window")
    if len(found) > 64:
        raise ValueError(
            "select a shorter window or fewer types for the 64-wave siege limit"
        )
    return player, main, natural, found


def delta(a, b):
    return a[0] - b[0], a[1] - b[1]


def transform(sightings, main, natural, target_home, target_natural):
    original = delta(natural, main)
    target = delta(target_natural, target_home)
    norm = math.hypot(*original) * math.hypot(*target)
    if not math.isfinite(norm) or norm == 0:
        raise ValueError("main and natural must be distinct finite points")
    cos = sum(a * b for a, b in zip(original, target, strict=True)) / norm
    sin = (original[0] * target[1] - original[1] * target[0]) / norm
    waves, positions = [], []
    for sighting in sightings:
        x, y = delta(sighting["xy"], natural)
        offset = (x * cos - y * sin, x * sin + y * cos)
        dx, dy = (d + a for d, a in zip(offset, target, strict=True))
        waves.append(
            {
                "tick": sighting["tick"],
                "kind": sighting["kind"],
                "count": 1,
                "dx": dx,
                "dy": dy,
                "ally": False,
            }
        )
        positions.append(
            {
                **sighting,
                "natural_offset": [x, y],
                "spawn_xy": [target_home[0] + dx, target_home[1] + dy],
            }
        )
    return waves, positions


def generate(capture, kinds, start, end, *, home=None, natural=None):
    from s2clientprotocol import sc2api_pb2 as proto

    if not 0 <= start <= end or start % 4 or end % 4:
        raise ValueError("window must use nonnegative four-loop ticks in order")
    if (home is None) != (natural is None):
        raise ValueError("specify both target home and target natural")

    def response(name):
        return proto.Response.FromString((capture / f"{name}.pb").read_bytes())

    info = response("info").game_info
    names = ground_kinds(response("data").data.units, kinds)
    frames = (response(tick).observation.observation for tick in range(0, end + 1, 4))
    player, src_home, src_natural, seen = collect(frames, names, start, end)
    target_home = src_home["xy"] if home is None else tuple(home)
    target_natural = src_natural["xy"] if natural is None else tuple(natural)
    waves, positions = transform(
        seen, src_home["xy"], src_natural["xy"], target_home, target_natural
    )
    return waves, {
        "source_capture": str(capture.resolve()),
        "source_player": player,
        "map_name": info.map_name,
        "map": info.local_map_path,
        "step": 4,
        "first_sighting_window": [start, end],
        "kinds": names,
        "source_home": src_home,
        "source_natural": src_natural,
        "target_home": target_home,
        "target_natural": target_natural,
        "offset_origin": "target_home",
        "sightings": positions,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "capture", type=Path, help="directory containing info.pb, data.pb and loop PBs"
    )
    parser.add_argument(
        "output",
        type=Path,
        help="wave JSON filename; a .meta.json sidecar is also written",
    )
    parser.add_argument(
        "--kind",
        type=int,
        action="append",
        help="repeat for each SC2 unit type (default Reaper 49)",
    )
    parser.add_argument("--start", type=int, default=4)
    parser.add_argument("--end", type=int, required=True)
    parser.add_argument("--home", type=float, nargs=2)
    parser.add_argument("--natural", type=float, nargs=2)
    args = parser.parse_args()
    try:
        waves, metadata = generate(
            args.capture,
            args.kind or [49],
            args.start,
            args.end,
            home=args.home,
            natural=args.natural,
        )
        write_json(args.output, waves)
        write_json(args.output.with_suffix(".meta.json"), metadata)
    except (ImportError, OSError, ValueError) as error:
        parser.error(str(error))
    print(
        json.dumps(
            {"waves": len(waves), "first": waves[0]["tick"], "last": waves[-1]["tick"]}
        )
    )


if __name__ == "__main__":
    main()
