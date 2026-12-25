"""Run paired live Rust controllers on identical first volleys."""

import argparse
import json
import runpy
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from formation_drill import ACTORS, BUILD, MAP, OPPONENTS, client, play
from native_opening import sha256
from volley_controller import ScheduledGuards


def release_caps():
    # Read the same profile the release packager passes to matchplay.
    archive = runpy.run_path(
        str(
            Path(__file__).resolve().parents[2]
            / "crates/mothman/tools/native_archive.py"
        )
    )
    _, caps = archive["load_caps"](archive["FAIRPLAY_SOURCE"], "Random")
    return tuple(map(float, caps))


class Guard(ScheduledGuards):
    def __call__(self, rpc, obs, tags):
        from s2clientprotocol import query_pb2 as q

        request = q.RequestQuery(
            abilities=[q.RequestQueryAvailableAbilities(unit_tag=t) for t in tags]
        )
        result = rpc(query=request).query
        ids = [
            (r.unit_tag, r.unit_type_id, [a.ability_id for a in r.abilities])
            for r in result.abilities
        ]
        if sorted(i[0] for i in ids) != sorted(tags):
            raise ValueError("incomplete ability query")
        (self.folder / f"{obs.game_loop}.ready").write_text(json.dumps(ids))
        return super().__call__(rpc, obs, tags)


def compare(args):
    args.kind, args.race = ACTORS[args.unit]
    args.map = MAP
    path = args.out / f"{args.unit}-{args.foe}-{args.shift}-{args.kite}.json"
    rows = {}
    with (
        tempfile.TemporaryDirectory(dir=args.out) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        for arm in ("control", "trial", "trial", "control"):
            factor = 10 if arm == "trial" and args.relax_trial else 1
            caps = tuple(x * factor for x in args.caps)
            guard = Guard(getattr(args, arm).resolve(), Path(tmp), caps)
            try:
                r = play(rpc, args, arm, bool(rows), guard)
            finally:
                guard.close()
            if rows.setdefault(arm, r) != r:
                raise ValueError(f"{path} changed on repeat")
    a, b = rows.values()
    if a["at"] != b["at"] or any(
        a["frames"][t] != b["frames"][t] for t in a["frames"] if t <= a["at"]
    ):
        raise ValueError(f"{path} unmatched first volley")
    with path.open("x") as f:
        json.dump(
            {
                "build": BUILD,
                "seed": args.seed,
                "caps": args.caps,
                "relax_trial": args.relax_trial,
                "hashes": args.hashes,
                "rows": rows,
            },
            f,
        )
    return path.name, a["orders"] != b["orders"]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("home", "control", "trial", "out"):
        p.add_argument(name, type=Path)
    p.add_argument("--jobs", type=int, choices=range(1, 11), default=6)
    p.add_argument("--seed", type=int, default=7129)
    p.add_argument("--wide", action="store_true")
    p.add_argument(
        "--relax-trial",
        action="store_true",
        help="Test the same binary with tenfold budgets in the second arm",
    )
    args = p.parse_args()
    args.caps = release_caps()
    args.out.mkdir()
    paths = (args.control, args.trial, args.home / "Maps" / MAP)
    args.hashes = [sha256(f) for f in paths]
    if args.relax_trial and args.hashes[0] != args.hashes[1]:
        p.error("cap comparison needs identical binaries")
    cases = [
        argparse.Namespace(**vars(args), unit=u, foe=f, kite=k, shift=s)
        for u in ACTORS
        for f in OPPONENTS
        for k in (False, True)
        for s in (0, 1.3 if args.wide else 0.65)
    ]
    with ProcessPoolExecutor(args.jobs) as pool:
        for item in pool.map(compare, cases):
            print(item, flush=True)
    if args.hashes != [sha256(f) for f in paths]:
        raise RuntimeError("controller or map changed")


if __name__ == "__main__":
    main()
