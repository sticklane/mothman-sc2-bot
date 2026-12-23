"""Run an opt-in worker-pull pair with one frozen siege binary and one wave spec."""

import argparse
import json
import math
import subprocess
from pathlib import Path

from native_match import run_match
from native_opening import resolve_map, sha256
from pull_review import review


def write_json(path, value):
    path.write_text(json.dumps(value, allow_nan=False, indent=2) + "\n")


def run(
    spec,
    binary,
    arena,
    output,
    *,
    dy=0,
    timeout=180,
    yield_ground=False,
    break_chase=False,
):
    if yield_ground and break_chase:
        raise ValueError("choose one movement policy")
    map_path = resolve_map(arena, spec["map"])
    if sha256(map_path) != spec["map_sha256"]:
        raise ValueError("SC2 map hash differs from the drill specification")
    binary_hash = sha256(binary)
    # Native JSON emits caps as floats. The runner accepts integral caps only.
    if any(
        type(n) not in (int, float) or not math.isfinite(n) or int(n) != n
        for n in spec["caps"]
    ):
        raise ValueError("expected integral action caps")
    caps = list(map(int, spec["caps"]))
    anchor = spec["anchor"]
    if len(anchor) != 2 or not all(map(math.isfinite, anchor)):
        raise ValueError("drill anchor must contain two finite coordinates")
    if not math.isfinite(dy):
        raise ValueError("dy must be finite")
    waves = [dict(wave) for wave in spec["waves"]]
    first = next((wave for wave in waves if wave.get("ally") is True), None)
    if first is None:
        raise ValueError("the drill needs an allied wave")
    displaced = first["dy"] + dy
    if not math.isfinite(displaced):
        raise ValueError("offset makes the first allied wave position nonfinite")
    first["dy"] = displaced
    output = output.resolve()
    if not output.is_relative_to(arena.resolve()):
        raise ValueError("drill output must be under the local arena")
    output.mkdir()
    write_json(output / "spec.json", {**spec, "waves": waves})

    reports = []
    experiment = "break" if break_chase else "yield" if yield_ground else "pursue"
    for name in ("control", experiment):
        replay_path = output / f"{name}.SC2Replay"
        report = run_match(
            binary,
            map_path,
            spec["race"],
            spec["seed"],
            caps,
            spec["opponent"],
            spec["difficulty"],
            spec["limit"],
            timeout=timeout,
            gas=spec["gas"],
            expand=spec["expand"],
            study_from=spec["study_from"],
            waves=waves,
            at_opponent=True,
            pursue_worker=name == "pursue",
            yield_ground=name == "yield",
            break_chase=name == "break",
            replay=replay_path,
        )
        write_json(output / f"{name}.json", report)
        if report["siege"]["anchor"] != anchor:
            raise ValueError(
                f"{name} siege anchor differs from the drill specification"
            )
        if (
            report["binary_sha256"] != binary_hash
            or report["map_sha256"] != spec["map_sha256"]
        ):
            raise ValueError(f"{name} binary or map differs from the frozen drill")
        if (
            Path(report["replay_path"]).resolve() != replay_path
            or not report["replay_sha256"]
        ):
            raise ValueError(
                f"{name} replay evidence is missing or points outside its capture"
            )
        reports.append(report)

    control, candidate = reports
    if (
        control["siege"]["home"] != candidate["siege"]["home"]
        or control["player_id"] != candidate["player_id"]
    ):
        raise ValueError("drill arms have different home positions or player IDs")
    comparison = review(control, candidate, center=anchor)
    write_json(output / "comparison.json", comparison)
    return comparison


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("spec", type=Path)
    parser.add_argument("binary", type=Path, help="frozen siege executable")
    parser.add_argument("output", type=Path, help="new directory within the arena")
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument(
        "--dy", type=float, default=0, help="Y offset for the first allied wave"
    )
    parser.add_argument("--timeout", type=int, default=180)
    movement = parser.add_mutually_exclusive_group()
    movement.add_argument(
        "--break-chase",
        action="store_true",
        help="test stepping out of solo attacks only",
    )
    movement.add_argument(
        "--yield-ground",
        action="store_true",
        help="test movement while reloading in place of worker pursuit",
    )
    args = parser.parse_args()
    try:
        run(
            json.loads(args.spec.read_text()),
            args.binary,
            args.arena_dir,
            args.output,
            dy=args.dy,
            yield_ground=args.yield_ground,
            break_chase=args.break_chase,
            timeout=args.timeout,
        )
    except (
        KeyError,
        OSError,
        ValueError,
        TypeError,
        subprocess.SubprocessError,
    ) as error:
        parser.error(str(error))
    print(args.output.resolve() / "comparison.json")


if __name__ == "__main__":
    main()
