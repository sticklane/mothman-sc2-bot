"""Run a matched pair of opening attacks from a frozen local siege build."""

import argparse
import json
from pathlib import Path

from departure_review import compare
from native_match import resolve_map, run_match

CASES = Path(__file__).with_name("departure_drills.json")


def pair(binary, arena, output, case, caps, *, shelter=False):
    scenario = json.loads(CASES.read_text())[case]
    arena = arena.resolve()
    output = output.resolve()
    if not output.is_relative_to(arena):
        raise ValueError("Keep reports under the local arena")
    game_map = resolve_map(arena, "AcropolisAIE.SC2Map")
    output.mkdir(parents=True)
    reports = []
    for arm in ("baseline", "trial"):
        report = run_match(
            binary,
            game_map,
            scenario["race"],
            scenario["seed"],
            caps,
            scenario["race"],
            1,
            scenario["limit"],
            gas=True,
            expand=True,
            support_tech=True,
            study_from=4,
            at_opponent=True,
            shelter=shelter,
            waves=scenario["waves"],
            wait_for_support=arm == "trial",
            replay=output / f"{arm}.SC2Replay",
        )
        (output / f"{arm}.json").write_text(json.dumps(report))
        if report["siege"]["anchor"] != scenario["anchor"]:
            raise ValueError(
                "Unexpected spawn. The defense would face the wrong approach"
            )
        reports.append(report)
    result = compare(*reports)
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
    args = parser.parse_args()
    print(
        pair(
            args.binary,
            args.arena_dir,
            args.output,
            args.case,
            args.caps,
            shelter=args.shelter,
        )
    )
