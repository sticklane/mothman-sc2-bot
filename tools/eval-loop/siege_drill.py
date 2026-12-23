"""Turn visible attackers in a local match replay into a construction drill."""

import argparse
import json
import math
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from native_match import run_match
from native_opening import resolve_map, sha256
from observe_workers import client, observe


def collect(samples, kinds, radius):
    """Spawn each enemy once, on entering the local window under player vision."""
    home = None
    seen = set()
    waves = []
    for sample in samples:
        if home is None:
            halls = [
                u
                for u in sample["units"]
                if not u[1]
                and u[2]
                in (
                    "Nexus",
                    "Hatchery",
                    "Lair",
                    "Hive",
                    "CommandCenter",
                    "OrbitalCommand",
                    "PlanetaryFortress",
                )
                and u[7]
                and not u[6]
            ]
            if len(halls) != 1:
                raise ValueError(
                    "select a window beginning with one finished home base"
                )
            home = halls[0][3:5]
        for unit in sample["units"]:
            tag, enemy, name, x, y, structure = unit[:6]
            if not enemy or tag in seen or structure or name not in kinds:
                continue
            if math.dist(home, (x, y)) > radius:
                continue
            seen.add(tag)
            waves.append(
                {
                    "tick": sample["tick"],
                    "kind": kinds[name],
                    "count": 1,
                    "dx": round(x - home[0], 2),
                    "dy": round(y - home[1], 2),
                    "ally": False,
                }
            )
    if not waves:
        raise ValueError("no visible ground attackers in the selected window")
    return {"home": home, "waves": waves}


def mine(match, arena, start, end, radius):
    from s2clientprotocol import sc2api_pb2 as sc

    if (
        not 0 < start < end <= match["end_tick"]
        or start % 4
        or end % 4
        or not math.isfinite(radius)
        or radius <= 0
    ):
        raise ValueError("invalid observation window or radius")
    path = Path(match["replay_path"])
    level = resolve_map(arena, match["map"])
    if sha256(path) != match["replay_sha256"] or sha256(level) != match["map_sha256"]:
        raise ValueError("source map or replay hash mismatch")
    with (
        tempfile.TemporaryDirectory(dir=arena) as tmp,
        client(arena / "sc2-host", tmp) as rpc,
    ):
        samples = list(
            observe(
                rpc,
                path,
                level.read_bytes(),
                {"side": match["player_id"], "capture_forces": True},
                sample_ticks=range(start, end, 4),
                exact=True,
            )
        )
        if len(samples) != (end - start) // 4:
            raise ValueError("replay ended before the requested window")
        units = rpc(data=sc.RequestData(unit_type_id=True)).data.units
        kinds = {
            u.name: u.unit_id
            for u in units
            if any(w.type in (1, 3) and w.range > 0 for w in u.weapons)
        }
    return {
        **collect(samples, kinds, radius),
        "source_replay": match["replay_sha256"],
        "race": match["race"],
        "opponent": match["opponent"],
        "map": match["map"],
        "map_sha256": match["map_sha256"],
        "seed": match["seed"],
        "caps": match["caps"],
        "start": start,
        "end": end,
        "radius": radius,
        "gas": match["gas"],
    }


def run(
    spec,
    binary,
    arena,
    out,
    *,
    limit=None,
    offset=0.0,
    guards=None,
    race=None,
    recall=False,
    reserve=False,
    steady=False,
    at_opponent=False,
):
    level = resolve_map(arena, spec["map"])
    if sha256(level) != spec["map_sha256"]:
        raise ValueError("drill map has changed")
    start = spec["start"]
    limit = spec["end"] if limit is None else limit
    if limit < spec["end"] or limit % 4 or not math.isfinite(offset):
        raise ValueError("invalid cutoff or displacement")
    waves = [{**w, "dy": w["dy"] + offset} for w in spec["waves"]]
    if guards:
        kind, count = guards
        waves.insert(
            0,
            {
                "tick": start,
                "kind": kind,
                "count": count,
                "dx": 3.0,
                "dy": -6.0,
                "ally": True,
            },
        )
    caps = [int(v) for v in spec["caps"]]
    if caps != spec["caps"]:
        raise ValueError("expected integer caps")
    out.mkdir()
    (out / "source.json").write_text(json.dumps(spec, indent=2))

    def arm(name):
        report = run_match(
            binary,
            level,
            race or spec["race"],
            spec["seed"],
            caps,
            spec["opponent"],
            1,
            limit,
            gas=spec["gas"],
            study_from=start,
            waves=waves,
            recall=recall,
            shelter=name == "shelter",
            reserve=reserve if steady else name == "reserve",
            steady=name == "steady",
            at_opponent=at_opponent,
            replay=out / f"{name}.SC2Replay",
        )
        setup = report["siege"]
        if setup["home"] != spec["home"]:
            raise ValueError("source base differs from the drill start")
        anchor = setup.get("anchor")
        if at_opponent and (
            setup.get("at_opponent") is not True
            or not isinstance(anchor, list)
            or len(anchor) != 2
            or not all(type(v) in (int, float) and math.isfinite(v) for v in anchor)
            or anchor == setup["home"]
        ):
            raise ValueError("missing opponent wave anchor")
        return name, report

    with ThreadPoolExecutor(max_workers=2) as pool:
        experiment = "steady" if steady else "reserve" if reserve else "shelter"
        reports = list(pool.map(arm, ("baseline", experiment)))
    if (
        at_opponent
        and reports[0][1]["siege"]["anchor"] != reports[1][1]["siege"]["anchor"]
    ):
        raise ValueError("opponent wave anchor differs between drill arms")
    for name, report in reports:
        report["source_replay"] = spec["source_replay"]
        (out / f"{name}.json").write_text(json.dumps(report))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    modes = parser.add_subparsers(dest="mode", required=True)
    capture = modes.add_parser("mine")
    capture.add_argument("match", type=Path)
    capture.add_argument("start", type=int)
    capture.add_argument("end", type=int)
    capture.add_argument("--player", choices=["host", "guest"])
    capture.add_argument("--radius", required=True, type=float)
    pair = modes.add_parser("run")
    pair.add_argument("spec", type=Path)
    pair.add_argument("binary", type=Path)
    pair.add_argument("out", type=Path)
    pair.add_argument("--limit", type=int)
    pair.add_argument("--offset", type=float, default=0.0)
    pair.add_argument("--guards", type=int, nargs=2, metavar=("KIND", "COUNT"))
    pair.add_argument(
        "--reserve",
        action="store_true",
        help="test keeping a home guard instead of shelter placement",
    )
    pair.add_argument(
        "--steady",
        action="store_true",
        help="compare reload targeting with the same reserve and recall settings",
    )
    pair.add_argument("--recall", action="store_true")
    pair.add_argument(
        "--at-opponent",
        action="store_true",
        help="treat wave offsets as relative to the unique opponent map start",
    )
    pair.add_argument("--race", choices=["Terran", "Protoss", "Zerg"])
    args = parser.parse_args()
    if args.mode == "mine":
        match = json.loads(args.match.read_text())
        if args.player:
            match = match[args.player]
        print(
            json.dumps(
                mine(match, args.arena, args.start, args.end, args.radius), indent=2
            )
        )
    else:
        run(
            json.loads(args.spec.read_text()),
            args.binary,
            args.arena,
            args.out,
            limit=args.limit,
            offset=args.offset,
            guards=args.guards,
            race=args.race,
            recall=args.recall,
            reserve=args.reserve,
            steady=args.steady,
            at_opponent=args.at_opponent,
        )


if __name__ == "__main__":
    main()
