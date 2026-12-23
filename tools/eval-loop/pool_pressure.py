"""Check the native ZvP 12 Pool exits in short SC2 pressure drills."""

import argparse
import json
import math
import subprocess
from pathlib import Path

from native_match import run_match
from native_opening import MAP, resolve_map

PROBE = 84
PYLON = 60
PHOTON_CANNON = 66
ZEALOT = 73
QUEEN = 126
CUTOFF_AFTER_SPAWN = 64
CONTACT_RADIUS = 5.0
# On the default Acropolis spawn, this strip has ground for the Queen
# and both attackers. The per-run placement check still applies.
DEFAULT_LATE_OFFSET = (33.0, 8.0)

CASES = {
    "worker_rush": 900,
    "cannon_rush": 1000,
    "natural_unsafe": 2688,
    "rush": 3696,
}


def scenario(case, late_offset=DEFAULT_LATE_OFFSET):
    tick = CASES[case]

    def wave(kind, count, dx, dy, ally=False):
        return {
            "tick": tick,
            "kind": kind,
            "count": count,
            "dx": dx,
            "dy": dy,
            "ally": ally,
        }

    if case == "worker_rush":
        return [wave(PROBE, 5, 4.0, -3.0)]
    if case == "cannon_rush":
        return [wave(PYLON, 1, 4.0, -3.0), wave(PHOTON_CANNON, 1, 4.0, 3.0)]
    if case == "natural_unsafe":
        return [wave(ZEALOT, 2, 4.0, -3.0)]
    dx, dy = late_offset
    # Keep the Zealots between the home breach and crossed-army perimeters.
    # A Queen provides player vision as soon as the wave appears.
    return [wave(QUEEN, 1, dx - 2.0, dy, ally=True), wave(ZEALOT, 2, dx, dy)]


def verify_exit(report, case, waves):
    """Require the injected contacts in the bot's observed frame at the exit."""
    result = {"opening_exit": report.get("opening_exit")}
    if report.get("twelve_pool") is not True:
        return {**result, "passed": False, "failure": "12 Pool was inactive"}
    setup = report.get("siege", {})
    if setup.get("waves") != waves:
        return {
            **result,
            "passed": False,
            "failure": "siege wave list differs from request",
        }
    home = setup.get("home")
    if (
        not isinstance(home, list)
        or len(home) != 2
        or not all(
            type(value) in (int, float) and math.isfinite(value) for value in home
        )
    ):
        return {**result, "passed": False, "failure": "missing observed home position"}

    spawn_tick = CASES[case]
    frames = report.get("study", {}).get("frames", [])
    baseline = next(
        (frame for frame in frames if frame["tick"] == spawn_tick),
        None,
    )
    if baseline is None or not isinstance(baseline.get("units"), list):
        return {
            **result,
            "passed": False,
            "failure": "missing observation before spawn",
        }
    prior_tags = {unit[0] for unit in baseline["units"]}
    exit_ = result["opening_exit"]
    valid_exit = (
        isinstance(exit_, list)
        and len(exit_) == 2
        and type(exit_[0]) is int
        and exit_[0] > spawn_tick
    )
    enemy_waves = [wave for wave in waves if not wave["ally"]]
    first_seen = None
    matched_at_exit = False
    for frame in frames:
        tick = frame["tick"]
        if tick <= spawn_tick or "units" not in frame:
            continue
        seen = []
        assigned = set()
        for wave in enemy_waves:
            x, y = home[0] + wave["dx"], home[1] + wave["dy"]
            tags = [
                tag
                for tag, enemy, kind, ux, uy, vitality, *_ in frame["units"]
                if enemy
                and kind == wave["kind"]
                and tag not in prior_tags
                and tag not in assigned
                and vitality > 0
                and math.hypot(x - ux, y - uy) <= CONTACT_RADIUS
            ][: wave["count"]]
            assigned.update(tags)
            seen.append({"kind": wave["kind"], "tags": tags})
        if all(
            len(contact["tags"]) == wave["count"]
            for contact, wave in zip(seen, enemy_waves, strict=True)
        ):
            if first_seen is None:
                first_seen = {"tick": tick, "contacts": seen}
            if valid_exit and tick == exit_[0]:
                matched_at_exit = True
                result["exit_contacts"] = seen

    result["first_visible_wave"] = first_seen
    if first_seen is None:
        failure = "complete enemy wave was never visible near the requested placement"
    elif not valid_exit:
        failure = "opening did not exit after the wave spawned"
    elif exit_[1] != case:
        failure = f"expected {case}, observed {exit_[1]}"
    elif not matched_at_exit:
        failure = "complete enemy wave was missing from the exit observation"
    else:
        return {**result, "passed": True}
    return {**result, "passed": False, "failure": failure}


def write_json(path, data):
    with path.open("x") as stream:
        json.dump(data, stream, indent=2, allow_nan=False)
        stream.write("\n")


def run(
    binary,
    out,
    arena,
    map_name,
    cases,
    *,
    until=None,
    seed=789,
    late_offset=DEFAULT_LATE_OFFSET,
):
    arena = arena.resolve()
    out = out.resolve()
    repository = Path(__file__).resolve().parents[2]
    if not out.is_relative_to(arena) or out.is_relative_to(repository):
        raise ValueError(
            "output must be under the arena and outside the working repository"
        )
    cutoff = {
        case: CASES[case] + CUTOFF_AFTER_SPAWN if until is None else until
        for case in cases
    }
    if any(limit % 4 or limit <= CASES[case] + 4 for case, limit in cutoff.items()):
        raise ValueError(
            "--until must include a post-spawn observation for every selected case"
        )
    if not all(math.isfinite(value) for value in late_offset):
        raise ValueError("--late-offset must be finite")
    level = resolve_map(arena, map_name)
    out.mkdir(parents=True, exist_ok=True)
    verdicts = []
    for case in cases:
        folder = out / case
        folder.mkdir()
        waves = scenario(case, late_offset)
        study_from = CASES[case] - 4
        write_json(
            folder / "scenario.json",
            {
                "case": case,
                "seed": seed,
                "map": map_name,
                "study_from": study_from,
                "until": cutoff[case],
                "waves": waves,
            },
        )
        try:
            report = run_match(
                binary,
                level,
                race="Zerg",
                seed=seed,
                caps=[540, 260, 900],
                opponent="Protoss",
                difficulty=1,
                loop_limit=cutoff[case],
                twelve_pool=True,
                gas=True,
                expand=True,
                study_from=study_from,
                waves=waves,
                replay=folder / "match.SC2Replay",
            )
            write_json(folder / "match.json", report)
            result = verify_exit(report, case, waves)
        except (ValueError, OSError, subprocess.SubprocessError) as error:
            result = {"passed": False, "failure": str(error), "opening_exit": None}
        verdict = {"case": case, **result}
        write_json(folder / "result.json", verdict)
        print(json.dumps(verdict), flush=True)
        verdicts.append(verdict)
    return verdicts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    parser.add_argument("--map", default=MAP)
    parser.add_argument(
        "--case", action="append", choices=CASES, help="repeat to select cases"
    )
    parser.add_argument(
        "--until", type=int, help="last game loop for all selected cases"
    )
    parser.add_argument("--seed", type=int, default=789)
    parser.add_argument(
        "--late-offset",
        type=float,
        nargs=2,
        default=DEFAULT_LATE_OFFSET,
        metavar=("DX", "DY"),
    )
    args = parser.parse_args()
    try:
        verdicts = run(
            args.binary,
            args.out,
            args.arena,
            args.map,
            list(dict.fromkeys(args.case or CASES)),
            until=args.until,
            seed=args.seed,
            late_offset=args.late_offset,
        )
    except (ValueError, OSError) as error:
        parser.exit(2, f"{error}\n")
    return 0 if all(verdict["passed"] for verdict in verdicts) else 1


if __name__ == "__main__":
    raise SystemExit(main())
