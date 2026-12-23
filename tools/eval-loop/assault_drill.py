"""Recreate a short assault from a native match using one frozen player."""

import argparse
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from native_match import run_match
from native_opening import resolve_map, sha256, verify_models


def run(source, binary, arena, out, start, end, jobs, models=None):
    if source.get("counterattack") or source.get("detachment"):
        raise ValueError("expected a baseline source")
    if not 0 < start < end <= source["end_tick"] or start % 4 or end % 4:
        raise ValueError("invalid study window")
    game_map = resolve_map(arena, source["map"])
    if (
        sha256(game_map) != source["map_sha256"]
        or sha256(Path(source["replay_path"])) != source["replay_sha256"]
    ):
        raise ValueError("source map or replay hash mismatch")
    caps = [int(value) for value in source["caps"]]
    if caps != source["caps"]:
        raise ValueError("non-integral event caps")
    if source.get("neural", False) != (models is not None) or (
        models is not None and verify_models(models) != source.get("model_sha256")
    ):
        raise ValueError("supply the source model bundle")
    out.mkdir()

    def play(policy):
        result = run_match(
            binary,
            game_map,
            source["requested"],
            source["seed"],
            caps,
            source["opponent"],
            source["difficulty"],
            end,
            replay=out / f"{policy}.SC2Replay",
            study_from=start,
            gas=source.get("gas", False),
            expand=source.get("expand", False),
            cohesion=source.get("cohesion", False),
            models=models,
            counterattack=policy == "counterattack",
            detachment=policy == "detachment",
        )
        with (out / f"{policy}.json").open("x") as stream:
            json.dump(result, stream)
        return result["result"]

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        return list(pool.map(play, ("base", "counterattack", "detachment")))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--models", type=Path)
    parser.add_argument("binary", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("start", type=int)
    parser.add_argument("end", type=int)
    parser.add_argument("--jobs", type=int, choices=(1, 2, 3), default=1)
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    args = parser.parse_args()
    print(
        run(
            json.loads(args.source.read_text()),
            args.binary,
            args.arena_dir,
            args.out,
            args.start,
            args.end,
            args.jobs,
            args.models,
        )
    )
