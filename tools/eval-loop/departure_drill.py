"""Run a matched pair of opening attacks from a frozen local siege build."""

import argparse
import json
from itertools import pairwise
from pathlib import Path

from breakoff_review import compare as compare_builds
from departure_review import compare
from native_match import resolve_map, run_match

CASES = Path(__file__).with_name("departure_drills.json")


def pair(
    binary,
    arena,
    output,
    case,
    caps,
    *,
    shelter=False,
    baseline_binary=None,
    loop_limit=None,
    last_wave_offset=0,
    production=False,
):
    scenario = json.loads(CASES.read_text())[case]
    if production and baseline_binary is None:
        raise ValueError("production comparison requires a baseline build")
    if (loop_limit is not None or last_wave_offset) and baseline_binary is None:
        raise ValueError("timing variants require a baseline build")
    if loop_limit is not None:
        scenario["limit"] = loop_limit
    waves = scenario["waves"]
    waves[-1]["tick"] += last_wave_offset
    if (
        scenario["limit"] % 4
        or any(w["tick"] % 4 or not 4 <= w["tick"] < scenario["limit"] for w in waves)
        or any(a["tick"] > b["tick"] for a, b in pairwise(waves))
    ):
        raise ValueError("invalid wave timing or limit")
    arena = arena.resolve()
    output = output.resolve()
    if not output.is_relative_to(arena):
        raise ValueError("Keep reports under the local arena")
    game_map = resolve_map(arena, "AcropolisAIE.SC2Map")
    output.mkdir(parents=True)
    reports = []
    for arm in ("baseline", "trial"):
        report = run_match(
            baseline_binary
            if arm == "baseline" and baseline_binary is not None
            else binary,
            game_map,
            scenario["race"],
            scenario["seed"],
            caps,
            scenario.get("opponent", scenario["race"]),
            1,
            scenario["limit"],
            gas=True,
            expand=True,
            support_tech=True,
            study_from=4,
            at_opponent=True,
            shelter=shelter,
            waves=scenario["waves"],
            wait_for_support=baseline_binary is not None or arm == "trial",
            replay=output / f"{arm}.SC2Replay",
        )
        (output / f"{arm}.json").write_text(json.dumps(report))
        if report["siege"]["anchor"] != scenario["anchor"]:
            raise ValueError(
                "Unexpected spawn. The defense would face the wrong approach"
            )
        reports.append(report)
    result = (
        compare_builds(*reports, production=production)
        if baseline_binary is not None
        else compare(*reports)
    )
    result["case"] = case
    path = output / "comparison.json"
    path.write_text(json.dumps(result, indent=2) + "\n")
    return path


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("case", choices=sorted(json.loads(CASES.read_text())))
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument(
        "--caps", type=int, nargs=3, required=True, metavar=("APM", "EPM", "BURST")
    )
    parser.add_argument(
        "--shelter", action="store_true", help="Enable worker shelter in both arms"
    )
    parser.add_argument(
        "--baseline-binary",
        type=Path,
        help="Compare two siege builds with the same supported departure in both arms",
    )
    parser.add_argument(
        "--loop-limit", type=int, help="Override the comparison horizon in both builds"
    )
    parser.add_argument(
        "--last-wave-offset",
        type=int,
        default=0,
        help="Shift the last injected wave by this many loops in both builds",
    )
    parser.add_argument(
        "--production",
        action="store_true",
        help="Compare the first changed production decision between builds",
    )
    args = parser.parse_args()
    print(
        pair(
            args.binary,
            args.arena_dir,
            args.output,
            args.case,
            args.caps,
            shelter=args.shelter,
            baseline_binary=args.baseline_binary,
            loop_limit=args.loop_limit,
            last_wave_offset=args.last_wave_offset,
            production=args.production,
        )
    )
