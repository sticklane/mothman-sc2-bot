"""Run and review a paired native Protoss defense against saved raid waves."""

import argparse
import json
import math
import subprocess
from pathlib import Path

from native_duel import run_duel
from native_match import run_match
from native_opening import resolve_map, sha256
from pull_drill import write_json
from raid_defense_review import NEXUS, REAPER, review

GUARD_EXPERIMENTS = ("early_pair", "boost_pair", "guard_step", "natural_battery")
ARM_EXPERIMENTS = (
    *GUARD_EXPERIMENTS,
    "pylon_only",
    "escort_battery",
    "pair_supply",
    "pair_budget",
    "split_fire",
)


def configured(value, metadata, key, default=None):
    return metadata.get(key, default) if value is None else value


def validate_arm(
    report,
    name,
    *,
    tick,
    home,
    natural,
    seed,
    expected_map,
    expected_binary,
    replay,
    duel,
    guard_expansion,
    arm_experiments,
):
    if (
        report["map_sha256"] != expected_map
        or report["binary_sha256"] != expected_binary
    ):
        raise ValueError(f"{name} map or binary differs from the frozen drill")
    if (
        Path(report["replay_path"]).resolve() != replay
        or sha256(replay) != report["replay_sha256"]
    ):
        raise ValueError(f"{name} replay differs from its saved report")
    if report.get("seed") != seed:
        raise ValueError(f"{name} seed differs from the requested seed")
    if report.get("guard_expansion", False) is not guard_expansion:
        raise ValueError(f"{name} did not use its assigned expansion guard policy")
    for key in ARM_EXPERIMENTS:
        if report.get(key, False) is not (key in arm_experiments):
            raise ValueError(
                f"{name} did not use its assigned {key.replace('_', ' ')} policy"
            )
    if not duel and report["siege"]["home"] != home:
        raise ValueError(f"{name} siege home differs from the wave anchor")
    frame = next((f for f in report["study"]["frames"] if f["tick"] == tick), {})
    bases = {
        tuple(u[3:5])
        for u in frame.get("units", ())
        if not u[1] and u[2] == NEXUS and u[5] > 0
    }
    if not {tuple(home), tuple(natural)} <= bases:
        raise ValueError(
            f"{name} did not observe both anchored Nexuses at first wave loop {tick}"
        )


def run(
    waves,
    metadata,
    binary,
    arena,
    output,
    *,
    seed=None,
    caps=None,
    difficulty=None,
    limit=None,
    shift_loops=0,
    dx=0.0,
    dy=0.0,
    timeout=180,
    raider=None,
    focus=False,
    early_pair=False,
    boost_pair=False,
    guard_step=False,
    natural_battery=False,
    pylon_control=False,
    escort_battery=False,
    pair_supply=False,
    pair_budget=False,
    split_fire=False,
):
    seed = configured(seed, metadata, "seed")
    caps = configured(caps, metadata, "caps", [540, 260, 900])
    difficulty = configured(difficulty, metadata, "difficulty", 7)
    limit = configured(limit, metadata, "limit", 6800)
    if type(pylon_control) is not bool or (pylon_control and not natural_battery):
        raise ValueError("--pylon-control requires --natural-battery")
    if type(escort_battery) is not bool or (
        escort_battery and (not natural_battery or pylon_control)
    ):
        raise ValueError(
            "--escort-battery requires --natural-battery without --pylon-control"
        )
    if type(pair_supply) is not bool or (
        pair_supply and (not natural_battery or pylon_control)
    ):
        raise ValueError(
            "--pair-supply requires --natural-battery without --pylon-control"
        )
    if type(pair_budget) is not bool or (pair_budget and not pair_supply):
        raise ValueError("--pair-budget requires --pair-supply")
    if type(split_fire) is not bool or (
        split_fire and (not natural_battery or pylon_control)
    ):
        raise ValueError(
            "--split-fire requires --natural-battery without --pylon-control"
        )
    guard_modes = (early_pair, boost_pair, guard_step, natural_battery)
    if (
        any(type(enabled) is not bool for enabled in guard_modes)
        or sum(guard_modes) > 1
    ):
        raise ValueError(
            "choose either --early-pair, --boost-pair, --guard-step or --natural-battery"
        )
    guard_experiment = next(
        (
            key
            for key, enabled in zip(GUARD_EXPERIMENTS, guard_modes, strict=True)
            if enabled
        ),
        None,
    )
    experiment = next(
        (
            key
            for key, enabled in (
                ("split_fire", split_fire),
                ("pair_budget", pair_budget),
                ("pair_supply", pair_supply),
                ("escort_battery", escort_battery),
            )
            if enabled
        ),
        guard_experiment or "guard_expansion",
    )
    if focus and raider is None:
        raise ValueError("--focus requires --raider")
    if type(seed) is not int or seed <= 0:
        raise ValueError("a positive seed is required in the sidecar or --seed")
    if len(caps) != 3 or any(
        type(v) not in (int, float) or not math.isfinite(v) or int(v) != v or v <= 0
        for v in caps
    ):
        raise ValueError("expected three positive integral action caps")
    if raider is None and (type(difficulty) is not int or not 1 <= difficulty <= 10):
        raise ValueError("expected a difficulty between 1 and 10")
    if type(shift_loops) is not int or shift_loops % 4:
        raise ValueError("time shift must be an integer multiple of four loops")
    if not all(math.isfinite(v) for v in (dx, dy)):
        raise ValueError("wave shift must be finite")
    home, natural = metadata["target_home"], metadata["target_natural"]
    if (
        metadata.get("offset_origin") != "target_home"
        or home == natural
        or any(
            len(xy) != 2 or not all(map(math.isfinite, xy)) for xy in (home, natural)
        )
    ):
        raise ValueError(
            "expected distinct finite target anchors and home-relative offsets"
        )
    if type(limit) is not int or limit <= 4 or limit % 4:
        raise ValueError("loop limit must be a multiple of four above the study start")
    if (
        not isinstance(waves, list)
        or not 1 <= len(waves) <= 64
        or any(
            w.get("ally", False) is not False
            or type(w.get("tick")) is not int
            or w["tick"] < 4
            or not 4 <= w["tick"] + shift_loops < limit
            or w["tick"] % 4
            for w in waves
        )
    ):
        raise ValueError(
            "expected 1 to 64 opposing waves on four-loop ticks between study start and limit"
        )
    if (
        any(type(w.get("count")) is not int or not 1 <= w["count"] <= 64 for w in waves)
        or sum(w["count"] for w in waves) > 256
    ):
        raise ValueError("wave counts must be between one and 64 and total at most 256")
    if raider is not None and any(w.get("kind") != REAPER for w in waves):
        raise ValueError("the scripted raider supports only Reaper waves")
    waves = [
        {
            **wave,
            "tick": wave["tick"] + shift_loops,
            "dx": wave["dx"] + dx,
            "dy": wave["dy"] + dy,
            "ally": False,
        }
        for wave in waves
    ]
    if any(not math.isfinite(w[axis]) for w in waves for axis in ("dx", "dy")):
        raise ValueError("shifted wave coordinates must be finite")
    first_tick = min(wave["tick"] for wave in waves)
    map_path = resolve_map(arena, metadata["map"])
    map_hash, binary_hash = sha256(map_path), sha256(binary)
    raider_hash = sha256(raider) if raider is not None else None
    if metadata.get("map_sha256", map_hash) != map_hash:
        raise ValueError("map hash differs from the wave sidecar")
    output = output.resolve()
    if not output.is_relative_to(arena.resolve()):
        raise ValueError("drill output must be under the local arena")
    output.mkdir()
    write_json(output / "waves.json", waves)
    if raider is not None:
        raid_path = output / "raid.json"
        write_json(
            raid_path,
            {"home": home, "natural": natural, "waves": waves, "focus": focus},
        )
        raid_hash = sha256(raid_path)
    write_json(
        output / "spec.json",
        {
            "source": metadata,
            "map_sha256": map_hash,
            "binary_sha256": binary_hash,
            "seed": seed,
            "caps": list(map(int, caps)),
            "difficulty": None if raider else difficulty,
            "limit": limit,
            "study_from": 4,
            "shift": [dx, dy],
            "shift_loops": shift_loops,
            "first_wave_tick": first_tick,
            "experiment": experiment,
            "pylon_control": pylon_control,
            "raider_sha256": raider_hash,
            "raid_sha256": raid_hash if raider is not None else None,
        },
    )
    reports = []
    for name in ("control", "candidate"):
        is_candidate = name == "candidate"
        guard_expansion = guard_experiment is not None or is_candidate
        arm_experiment = (
            guard_experiment
            if is_candidate or escort_battery or pair_supply or split_fire
            else "pylon_only"
            if pylon_control
            else None
        )
        replay = output / f"{name}.SC2Replay"
        common = {
            "timeout": timeout,
            "gas": True,
            "expand": True,
            "study_from": 4,
            "guard_expansion": guard_expansion,
            "replay": replay,
        }
        arm_experiments = {arm_experiment: True} if arm_experiment is not None else {}
        if escort_battery and (is_candidate or pair_supply or split_fire):
            arm_experiments["escort_battery"] = True
        if pair_supply and (is_candidate or pair_budget or split_fire):
            arm_experiments["pair_supply"] = True
        if pair_budget and (is_candidate or split_fire):
            arm_experiments["pair_budget"] = True
        if split_fire and is_candidate:
            arm_experiments["split_fire"] = True
        common.update(arm_experiments)
        if raider is None:
            report = run_match(
                binary,
                map_path,
                "Protoss",
                seed,
                list(map(int, caps)),
                "Terran",
                difficulty,
                limit,
                waves=waves,
                **common,
            )
        else:
            duel_report = run_duel(
                binary,
                map_path,
                host_race="Protoss",
                guest_race="Terran",
                seed=seed,
                caps=list(map(int, caps)),
                loop_limit=limit,
                guest_binary=raider,
                raid=raid_path,
                **common,
            )
            write_json(output / f"{name}.duel.json", duel_report)
            report = duel_report["host"]
            guest = duel_report["guest"]
            if (
                guest["binary_sha256"] != raider_hash
                or guest["map_sha256"] != map_hash
                or any(p.get("raid_sha256") != raid_hash for p in (report, guest))
            ):
                raise ValueError(
                    f"{name} raider, map or raid differs from the frozen drill"
                )
        write_json(output / f"{name}.json", report)
        validate_arm(
            report,
            name,
            tick=first_tick,
            home=home,
            natural=natural,
            seed=seed,
            expected_map=map_hash,
            expected_binary=binary_hash,
            replay=replay,
            duel=raider is not None,
            guard_expansion=guard_expansion,
            arm_experiments=arm_experiments,
        )
        reports.append(report)
    comparison = review(*reports)
    write_json(output / "comparison.json", comparison)
    return comparison


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "waves", type=Path, help="raid_waves JSON array with a .meta.json sidecar"
    )
    parser.add_argument(
        "binary",
        type=Path,
        help="frozen siege executable, or matchplay host with --raider",
    )
    parser.add_argument(
        "output", type=Path, help="new output directory within the arena"
    )
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument("--seed", type=int)
    parser.add_argument("--caps", type=int, nargs=3, metavar=("APM", "EPM", "BURST"))
    parser.add_argument("--difficulty", type=int)
    parser.add_argument("--limit", type=int)
    parser.add_argument(
        "--shift-loops",
        type=int,
        default=0,
        help="Shift all wave times together on the four-loop observation grid",
    )
    parser.add_argument("--dx", type=float, default=0)
    parser.add_argument("--dy", type=float, default=0)
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument(
        "--raider", type=Path, help="use a scripted Terran raider in a native duel"
    )
    parser.add_argument(
        "--focus", action="store_true", help="enable focus fire for the scripted raider"
    )
    pair_experiment = parser.add_mutually_exclusive_group()
    pair_experiment.add_argument(
        "--early-pair",
        action="store_true",
        help="delay the third production site for the opening defenders",
    )
    pair_experiment.add_argument(
        "--boost-pair",
        action="store_true",
        help="keep expansion guarding in both arms and test the boosted pair",
    )
    pair_experiment.add_argument(
        "--guard-step",
        action="store_true",
        help="keep expansion guarding in both arms and test guard movement",
    )
    pair_experiment.add_argument("--natural-battery", action="store_true")
    parser.add_argument(
        "--pylon-control",
        action="store_true",
        help="compare natural battery against a Pylon-only control",
    )
    parser.add_argument(
        "--escort-battery",
        action="store_true",
        help="test escorting the natural battery builder",
    )
    parser.add_argument("--pair-supply", action="store_true")
    parser.add_argument("--pair-budget", action="store_true")
    parser.add_argument("--split-fire", action="store_true")
    args = parser.parse_args()
    try:
        run(
            json.loads(args.waves.read_text()),
            json.loads(args.waves.with_suffix(".meta.json").read_text()),
            args.binary,
            args.arena_dir,
            args.output,
            seed=args.seed,
            caps=args.caps,
            difficulty=args.difficulty,
            limit=args.limit,
            shift_loops=args.shift_loops,
            dx=args.dx,
            dy=args.dy,
            timeout=args.timeout,
            raider=args.raider,
            focus=args.focus,
            early_pair=args.early_pair,
            boost_pair=args.boost_pair,
            guard_step=args.guard_step,
            natural_battery=args.natural_battery,
            pylon_control=args.pylon_control,
            escort_battery=args.escort_battery,
            pair_supply=args.pair_supply,
            pair_budget=args.pair_budget,
            split_fire=args.split_fire,
        )
    except (
        KeyError,
        OSError,
        TypeError,
        ValueError,
        subprocess.SubprocessError,
    ) as error:
        parser.error(str(error))
    print(args.output.resolve() / "comparison.json")


if __name__ == "__main__":
    main()
