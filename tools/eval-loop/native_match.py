"""Run a frozen native match against the local SC2 computer."""

import argparse
import json
import os
import subprocess
import uuid
from contextlib import contextmanager
from pathlib import Path
from tempfile import TemporaryDirectory

from native_opening import (
    IMAGE,
    MAP,
    PORT,
    RUN_OPENING,
    SC2,
    SC2_HOME,
    resolve_map,
    sha256,
    verify_models,
    verify_shadow_prices,
)

RACES = ("Terran", "Zerg", "Protoss", "Random")
RESULTS = ("Victory", "Defeat", "Tie", "Undecided", "Limit")
BINARY = "/matchplay"
RUN_MATCH = RUN_OPENING.replace("/opening", BINARY)


@contextmanager
def replay_capture(command, replay, arena):
    """Give only a private temporary directory to the engine."""
    if replay is None:
        yield None
        return
    replay = Path(replay)
    parent = replay.parent.resolve()
    if not parent.is_relative_to(arena) or ":" in str(parent):
        raise ValueError(
            "replay output parent must be under the arena and contain no colon"
        )
    replay = parent / replay.name
    if os.path.lexists(replay):
        raise FileExistsError(f"replay already exists: {replay}")
    with TemporaryDirectory(prefix=".match-capture-", dir=parent) as captures:
        command[command.index(IMAGE) : command.index(IMAGE)] = [
            "-v",
            f"{captures}:/captures:rw",
            "--env",
            "MOTHMAN_REPLAY=/captures/match.SC2Replay",
        ]
        yield Path(captures) / "match.SC2Replay", replay


def publish_replay(capture, replay):
    if capture.is_symlink() or not capture.is_file():
        raise ValueError("native match did not produce a regular replay")
    with capture.open("rb") as stream:
        if stream.read(3) != b"MPQ":
            raise ValueError("native match replay is missing the MPQ header")
    replay_digest = sha256(capture)
    os.link(capture, replay)
    return {"replay_path": str(replay), "replay_sha256": replay_digest}


def validate_loss_trace(report, requested):
    if requested is None:
        if "losses" in report:
            raise ValueError("unexpected siege losses")
        return
    rows = report.get("losses")
    if not isinstance(rows, list) or len(rows) != len(requested):
        raise ValueError("missing siege loss receipts")
    for row, loss in zip(rows, sorted(requested, key=lambda loss: loss["tick"])):
        if (
            not isinstance(row, dict)
            or any(row.get(key) != loss[key] for key in ("tick", "kind", "count"))
            or row.get("builder") is not loss.get("builder", False)
            or row.get("observed_tick") != loss["tick"]
            or row.get("verified_tick") != loss["tick"] + 4
        ):
            raise ValueError("siege loss receipt differs from request")
        targets = row.get("targets")
        builder = loss.get("builder", False)
        if (
            not isinstance(targets, list)
            or len(targets) != loss["count"]
            or any(
                not isinstance(target, dict)
                or type(target.get("tag")) is not int
                or target["tag"] <= 0
                or target.get("kind") != (45 if builder else loss["kind"])
                or type(target.get("progress")) not in (int, float)
                or not 0 <= target["progress"] <= 1
                for target in targets
            )
            or len({target["tag"] for target in targets}) != len(targets)
        ):
            raise ValueError("invalid siege loss targets")
        site = row.get("foundation")
        if builder and (
            not isinstance(site, dict)
            or site.get("kind") != loss["kind"]
            or type(site.get("tag")) is not int
            or site["tag"] <= 0
            or site["tag"] == targets[0]["tag"]
            or type(site.get("progress")) not in (int, float)
            or not 0 < site["progress"] < 1
        ):
            raise ValueError("expected the unfinished site of the lost builder")


def validate_book_trace(report, requested):
    if requested is None:
        if "book_trace" in report:
            raise ValueError("unexpected shadow book")
        return
    rows = report.get("book_trace")
    frames = report["study"].get("frames")
    if not isinstance(rows, list) or not rows or not isinstance(frames, list):
        raise ValueError("missing book study")
    active = requested
    handoff = False
    for i, row in enumerate(rows):
        tick = i * 4
        if (
            handoff
            or tick > report["end_tick"]
            or (tick == report["end_tick"] and report["result"] == "Limit")
            or not isinstance(row, dict)
            or not isinstance(row.get("id"), str)
            or row["id"].lower() != active.lower()
            or row.get("world", {}).get("frame") != tick
            or i >= len(frames)
            or frames[i].get("tick") != tick
        ):
            raise ValueError("invalid book history")
        front = row["front"]
        active = front["active_id"]
        handoff = front["handoff"]
        if not isinstance(active, str) or not active or type(handoff) is not bool:
            raise ValueError("invalid book transition")
        keys = ("ability", "code", "tags", "queue")
        issued = [
            {k: c[k] for k in keys}
            for c in frames[i]["commands"]
            if c.get("source") == 1
        ]
        if issued != [{k: c[k] for k in keys} for c in row["orders"]]:
            raise ValueError("book production differs from study")
    if not handoff and len(rows) * 4 < report["end_tick"]:
        raise ValueError("truncated book history")


def run_match(
    binary,
    map_path,
    race,
    seed,
    caps,
    opponent,
    difficulty,
    loop_limit,
    timeout=180,
    *,
    replay=None,
    gas=False,
    expand=False,
    models=None,
    shadow_models=None,
    reinforce_models=None,
    cohesion=False,
    counterattack=False,
    detachment=False,
    intercept=False,
    study_from=None,
    waves=None,
    losses=None,
    shelter=False,
    recall=False,
    reserve=False,
    steady=False,
    twelve_pool=False,
    auto_opening=False,
    rush_goal=False,
    macro_greed=False,
    timing_attack=False,
    batch_waves=False,
    pursue_worker=False,
    yield_ground=False,
    break_chase=False,
    route_recovery=False,
    ranged_volley=False,
    finish_site=False,
    guard_expansion=False,
    at_opponent=False,
    avoid_blocked_sites=False,
    early_pair=False,
    boost_pair=False,
    guard_step=False,
    natural_battery=False,
    pylon_only=False,
    escort_battery=False,
    pair_supply=False,
    pair_budget=False,
    split_fire=False,
    mineral_support=False,
    shadow_book=None,
    book_gas=None,
    support_tech=False,
    research_stim=False,
    research_glial=False,
    wait_for_support=False,
):
    if book_gas is not None and (shadow_book is not None or not gas):
        raise ValueError("book gas requires gas and excludes shadow mode")
    book_id = shadow_book if book_gas is None else book_gas
    if book_id is not None and (
        not isinstance(book_id, str)
        or not book_id.strip()
        or study_from is None
        or race == "Random"
        or opponent == "Random"
    ):
        raise ValueError("shadow book requires declared races and a study")
    if type(mineral_support) is not bool:
        raise TypeError("mineral_support must be a boolean")
    if type(support_tech) is not bool:
        raise TypeError("support_tech must be a boolean")
    if type(research_glial) is not bool:
        raise TypeError("research_glial must be a boolean")
    if research_glial and (
        not gas or twelve_pool or rush_goal or race not in ("Zerg", "Random")
    ):
        raise ValueError("Glial requires standard Zerg or Random with --gas")
    if type(research_stim) is not bool:
        raise TypeError("research_stim must be a boolean")
    if research_stim and (not support_tech or race not in ("Terran", "Random")):
        raise ValueError("Stim requires Terran or Random with --support-tech")
    if support_tech and not gas:
        raise ValueError("--support-tech requires --gas")
    model_modes = {
        "--models": models,
        "--shadow-models": shadow_models,
        "--reinforce-models": reinforce_models,
    }
    selected = [(flag, path) for flag, path in model_modes.items() if path is not None]
    if len(selected) > 1:
        raise ValueError(
            "choose either --models, --shadow-models or --reinforce-models"
        )
    model_flag, model_dir = selected[0] if selected else (None, None)
    if reinforce_models is not None and not twelve_pool:
        raise ValueError("--reinforce-models requires --twelve-pool")
    if type(early_pair) is not bool or (
        early_pair and (not guard_expansion or not gas)
    ):
        raise ValueError("early pair requires expansion guards and gas")
    if type(boost_pair) is not bool or (
        boost_pair
        and (
            race != "Protoss" or not (gas and guard_expansion and expand) or early_pair
        )
    ):
        raise ValueError(
            "boost pair requires Protoss, gas, expansion and expansion guards without early pair"
        )
    if type(guard_expansion) is not bool or (
        guard_expansion and (not expand or twelve_pool or reserve)
    ):
        raise ValueError(
            "expansion guards require expansion without 12 Pool or another reserve"
        )
    if type(finish_site) is not bool:
        raise ValueError("finish_site requires a boolean")
    if type(route_recovery) is not bool:
        raise ValueError("route recovery must be a boolean")
    policies = (
        counterattack,
        detachment,
        intercept,
        steady,
        pursue_worker,
        yield_ground,
        break_chase,
        ranged_volley,
    )
    if any(type(policy) is not bool for policy in policies) or sum(policies) > 1:
        raise ValueError("choose at most one assault policy")
    if type(guard_step) is not bool or (
        guard_step
        and (
            not guard_expansion
            or early_pair
            or boost_pair
            or finish_site
            or any(policies)
        )
    ):
        raise ValueError(
            "guard step requires expansion guards without another combat directive"
        )
    if type(escort_battery) is not bool or (escort_battery and not natural_battery):
        raise ValueError("escort battery requires natural battery")
    if type(pair_supply) is not bool or (pair_supply and not natural_battery):
        raise ValueError("pair supply requires natural battery")
    if type(pair_budget) is not bool or (pair_budget and not pair_supply):
        raise ValueError("pair budget requires pair supply")
    if type(split_fire) is not bool or (split_fire and not natural_battery):
        raise ValueError("split fire requires natural battery")
    for policy, enabled, alternate in (
        ("natural battery", natural_battery, pylon_only),
        ("pylon only", pylon_only, natural_battery),
    ):
        if type(enabled) is not bool or (
            enabled
            and (
                race != "Protoss"
                or not (gas and expand and guard_expansion)
                or any(
                    (
                        alternate,
                        early_pair,
                        boost_pair,
                        guard_step,
                        finish_site,
                        *policies,
                    )
                )
            )
        ):
            raise ValueError(
                f"{policy} requires Protoss, gas and expansion guards without another combat directive"
            )
    if any(
        type(flag) is not bool
        for flag in (auto_opening, macro_greed, timing_attack)
    ):
        raise ValueError("playstyle profile flags must be booleans")
    if sum((rush_goal, macro_greed, timing_attack)) > 1:
        raise ValueError("choose at most one playstyle profile")
    if (macro_greed or timing_attack) and (twelve_pool or auto_opening):
        raise ValueError("macro_greed and timing_attack exclude 12 Pool and auto opening")
    if rush_goal and (twelve_pool or auto_opening or guard_expansion):
        raise ValueError("rush goal requires sole opening control")
    if type(rush_goal) is not bool:
        raise ValueError("rush goal requires sole opening control")
    if auto_opening and (
        race != "Random"
        or not gas
        or not expand
        or cohesion
        or twelve_pool
        or wait_for_support
    ):
        raise ValueError(
            "auto_opening requires Random with gas and expansion and no conflicting opening flag"
        )
    if type(batch_waves) is not bool or (batch_waves and not twelve_pool):
        raise ValueError("batching requires a 12 Pool opening")
    if type(twelve_pool) is not bool or (
        twelve_pool
        and (
            race != "Zerg"
            or opponent != "Protoss"
            or not gas
            or not expand
            or cohesion
            or models is not None
        )
    ):
        raise ValueError(
            "12 Pool requires ZvP with gas and expansion and no cohesion or expansion timing override"
        )
    if type(wait_for_support) is not bool or (
        wait_for_support and (not gas or twelve_pool)
    ):
        raise ValueError("wait_for_support requires a standard gas opening")
    if type(avoid_blocked_sites) is not bool or (
        avoid_blocked_sites and (waves is None or not expand)
    ):
        raise ValueError("site avoidance requires expansion and siege waves")
    if type(at_opponent) is not bool or (at_opponent and waves is None):
        raise ValueError("at_opponent requires siege waves")
    if steady and waves is None:
        raise ValueError("steady requires siege waves")
    if type(reserve) is not bool or (reserve and waves is None):
        raise ValueError("reserve requires siege waves")
    if type(recall) is not bool or (recall and waves is None):
        raise ValueError("recall requires siege waves")
    if type(shelter) is not bool or (shelter and waves is None):
        raise ValueError("shelter requires siege waves")
    if waves is not None and (
        study_from is None or not isinstance(waves, list) or not waves
    ):
        raise ValueError("siege requires waves and --study-from")
    if type(expand) is not bool or type(cohesion) is not bool:
        raise ValueError("invalid expansion or cohesion setting")
    if models is not None and not expand:
        raise ValueError("models require --expand")
    if type(gas) is not bool:
        raise ValueError("invalid gas setting")
    if race not in RACES or opponent not in RACES:
        raise ValueError("invalid match race")
    if (
        type(seed) is not int
        or not 0 < seed < 2**32
        or len(caps) != 3
        or any(type(cap) is not int or not 0 < cap < 2**32 for cap in caps)
        or type(difficulty) is not int
        or not 1 <= difficulty <= 10
        or type(loop_limit) is not int
        or not 0 < loop_limit < 2**32
        or loop_limit % 4
        or type(timeout) is not int
        or timeout <= 0
    ):
        raise ValueError("invalid match seed, caps, difficulty, loop limit or timeout")

    if study_from is not None and (
        type(study_from) is not int or not 0 < study_from < loop_limit or study_from % 4
    ):
        raise ValueError("invalid study start")
    if losses is not None and (
        study_from is None
        or not isinstance(losses, list)
        or not 1 <= len(losses) <= 64
        or any(
            not isinstance(loss, dict)
            or set(loss) - {"tick", "kind", "count", "builder"}
            or type(loss.get("tick")) is not int
            or not study_from <= loss["tick"] < loop_limit - 4
            or loss["tick"] % 4
            or type(loss.get("kind")) is not int
            or not 0 < loss["kind"] < 2**32
            or type(loss.get("count")) is not int
            or not 1 <= loss["count"] <= 64
            or type(loss.get("builder", False)) is not bool
            or (loss.get("builder", False) and loss["count"] != 1)
            for loss in losses
        )
        or sum(loss["count"] for loss in losses) > 256
    ):
        raise ValueError("invalid siege losses or study window")
    map_path = Path(map_path)
    arena = map_path.parent.parent.resolve()
    binary, map_path = Path(binary).resolve(), map_path.resolve()
    if any(":" in str(path) for path in (binary, map_path)):
        raise ValueError("mount source paths cannot contain colons")
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError(f"expected an executable frozen binary at {binary}")
    if not map_path.is_file():
        raise ValueError(f"missing SC2 map {map_path}")
    mounts = []
    digests = None
    if model_dir is not None:
        model_dir = Path(model_dir).resolve()
        if ":" in str(model_dir):
            raise ValueError("invalid model path")
        digests = verify_models(model_dir)
        for model in sorted(digests):
            name = f"{model}.bin"
            mounts.extend(["-v", f"{model_dir / name}:/{name}:ro"])
    binary_digest, map_digest = sha256(binary), sha256(map_path)
    name = f"mothman-match-{uuid.uuid4().hex}"
    command = [
        "podman",
        "run",
        "--rm",
        "--name",
        name,
        "--network",
        "none",
        "--pull=never",
        "--workdir",
        SC2_HOME,
        "--entrypoint",
        "/bin/sh",
        "-v",
        f"{binary}:{BINARY}:ro",
        "-v",
        f"{map_path}:{SC2_HOME}/Maps/{map_path.name}:ro",
        *mounts,
        IMAGE,
        "-c",
        RUN_MATCH,
        "native-match",
        SC2,
        PORT,
        map_path.name,
        race,
        str(seed),
        *map(str, caps),
        opponent,
        str(difficulty),
        str(loop_limit),
        *(["--gas"] if gas else []),
        *(["--expand"] if expand else []),
        *([model_flag] if model_flag is not None else []),
        *(["--cohesion"] if cohesion else []),
        *(["--twelve-pool"] if twelve_pool else []),
        *(["--auto-opening"] if auto_opening else []),
        *(["--rush-goal"] if rush_goal else []),
        *(["--macro-greed"] if macro_greed else []),
        *(["--timing-attack"] if timing_attack else []),
        *(["--batch-waves"] if batch_waves else []),
        *(["--finish-site"] if finish_site else []),
        *(["--guard-expansion"] if guard_expansion else []),
        *(["--early-pair"] if early_pair else []),
        *(["--boost-pair"] if boost_pair else []),
        *(["--guard-step"] if guard_step else []),
        *(["--natural-battery"] if natural_battery else []),
        *(["--escort-battery"] if escort_battery else []),
        *(["--pair-supply"] if pair_supply else []),
        *(["--pair-budget"] if pair_budget else []),
        *(["--split-fire"] if split_fire else []),
        *(["--pylon-only"] if pylon_only else []),
        *(["--mineral-support"] if mineral_support else []),
        *(["--support-tech"] if support_tech else []),
        *(["--research-stim"] if research_stim else []),
        *(["--research-glial"] if research_glial else []),
        *(["--wait-for-support"] if wait_for_support else []),
        *(["--route-recovery"] if route_recovery else []),
        *(["--shadow-book", shadow_book] if shadow_book is not None else []),
        *(["--book-gas", book_gas] if book_gas is not None else []),
        *(["--study-from", str(study_from)] if study_from is not None else []),
        *(["--detachment"] if detachment else []),
        *(["--counterattack"] if counterattack else []),
        *(["--intercept"] if intercept else []),
        *(["--pursue-worker"] if pursue_worker else []),
        *(["--yield-ground"] if yield_ground else []),
        *(["--break-chase"] if break_chase else []),
        *(["--ranged-volley"] if ranged_volley else []),
        *(["--waves", json.dumps(waves, allow_nan=False)] if waves is not None else []),
        *(["--losses", json.dumps(losses)] if losses is not None else []),
        *(["--shelter"] if shelter else []),
        *(["--recall"] if recall else []),
        *(["--reserve"] if reserve else []),
        *(["--steady"] if steady else []),
        *(["--at-opponent"] if at_opponent else []),
        *(["--avoid-blocked-sites"] if avoid_blocked_sites else []),
    ]
    with replay_capture(command, replay, arena) as capture:
        try:
            result = subprocess.run(
                command,
                check=True,
                timeout=timeout,
                stdout=subprocess.PIPE,
                text=True,
            )
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            try:
                subprocess.run(
                    ["podman", "rm", "--force", name],
                    timeout=15,
                    check=False,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            except (OSError, subprocess.TimeoutExpired):
                pass
            raise

        report = json.loads(result.stdout)
        if not isinstance(report, dict):
            raise TypeError("native match must report a JSON object")
        if waves is not None:
            setup = report.get("siege", {})
            if (
                setup.get("steady", False) is not steady
                or setup.get("at_opponent", False) is not at_opponent
                or setup.get("avoid_blocked_sites", False) is not avoid_blocked_sites
                or setup.get("reserve", False) is not reserve
                or setup.get("recall", False) is not recall
                or setup.get("shelter") is not shelter
                or setup.get("waves") != waves
            ):
                raise ValueError("siege configuration differs from request")
        elif "siege" in report:
            raise ValueError("unexpected siege setup")
        validate_loss_trace(report, losses)
        expected = {
            "requested": race,
            "seed": seed,
            "opponent": opponent,
            "difficulty": difficulty,
            "loop_limit": loop_limit,
            "counterattack": counterattack,
        }
        for key, value in (
            ("gas", gas),
            ("expand", expand),
            ("neural", models is not None),
            ("shadow_models", shadow_models is not None),
            ("reinforce_models", reinforce_models is not None),
            ("cohesion", cohesion),
            *([] if auto_opening else [("twelve_pool", twelve_pool)]),
            ("auto_opening", auto_opening),
            ("rush_goal", rush_goal),
            ("macro_greed", macro_greed),
            ("timing_attack", timing_attack),
            ("batch_waves", batch_waves),
            ("intercept", intercept),
            ("pursue_worker", pursue_worker),
            ("yield_ground", yield_ground),
            ("break_chase", break_chase),
            ("route_recovery", route_recovery),
            ("ranged_volley", ranged_volley),
            ("finish_site", finish_site),
            ("guard_expansion", guard_expansion),
            ("early_pair", early_pair),
            ("boost_pair", boost_pair),
            ("guard_step", guard_step),
            ("natural_battery", natural_battery),
            ("pylon_only", pylon_only),
            ("escort_battery", escort_battery),
            ("pair_supply", pair_supply),
            ("pair_budget", pair_budget),
            ("split_fire", split_fire),
        ):
            if value or key in report:
                expected[key] = value
        if research_glial:
            expected["research_glial"] = True
        elif "research_glial" in report:
            raise ValueError("unexpected research_glial report")
        if research_stim:
            expected["research_stim"] = True
        elif "research_stim" in report:
            raise ValueError("unexpected research_stim report")
        if wait_for_support:
            expected["wait_for_support"] = True
        elif "wait_for_support" in report:
            raise ValueError("unexpected wait_for_support report")
        if mineral_support:
            expected["mineral_support"] = True
        elif "mineral_support" in report:
            raise ValueError("unexpected mineral_support report")
        if support_tech:
            if not isinstance(report.get("support_tech"), dict):
                raise ValueError("expected a support_tech report object")
        elif "support_tech" in report:
            raise ValueError("unexpected support_tech report")
        if shadow_models is not None or reinforce_models is not None:
            expected["neural"] = False
        if reinforce_models is not None and "shadow_models" in report:
            raise ValueError("reinforcement report includes a shadow model flag")
        has_potential = digests is not None and "potential" in digests
        if (
            has_potential
            and report.get("potential_model") is not True
            or not has_potential
            and "potential_model" in report
        ):
            raise ValueError(
                "native match potential model differs from verified bundle"
            )
        if model_dir is not None:
            if verify_models(model_dir) != digests:
                raise ValueError("model changed during match")
            report["model_sha256"] = digests
        if detachment or "detachment" in report:
            expected["detachment"] = detachment
        study = report.get("study", {})
        if (
            not isinstance(study, dict)
            or type(study.get("start")) is not type(study_from)
            or study.get("start") != study_from
        ):
            raise ValueError("native match study start differs from request")
        if any(
            type(report.get(key)) is not type(value) or report[key] != value
            for key, value in expected.items()
        ):
            raise ValueError("native match report does not match requested settings")
        actual_race, result, end = (
            report.get("race"),
            report.get("result"),
            report.get("end_tick"),
        )
        if (
            actual_race not in RACES[:-1]
            or (race != "Random" and actual_race != race)
            or result not in RESULTS
            or type(end) is not int
            or not 0 <= end <= loop_limit
            or (result == "Limit" and end != loop_limit)
        ):
            raise ValueError("invalid native match race, end tick or result")
        validate_book_trace(report, book_id)
        if (book_gas is not None and report.get("book_gas") is not True) or (
            book_gas is None and "book_gas" in report
        ):
            raise ValueError("book gas setting differs")
        if (
            shadow_models is not None
            or reinforce_models is not None
            or (models is not None and study_from is not None)
        ):
            rows = report.get("strategy")
            # A terminal response can arrive on the same loop as the last
            # decision. At a fixed cutoff there is no decision on that loop.
            if (
                not isinstance(rows, list)
                or not rows
                or any(
                    not isinstance(row, dict)
                    or type(row.get("tick")) is not int
                    or row["tick"] != i * 4
                    for i, row in enumerate(rows)
                )
                or not end <= 4 * len(rows) <= end + (0 if result == "Limit" else 4)
            ):
                raise ValueError("incomplete strategy trace")
            verify_shadow_prices(rows, has_potential=has_potential, trace="strategy")
        elif "strategy" in report:
            raise ValueError("unexpected strategy trace")
        if sha256(binary) != binary_digest or sha256(map_path) != map_digest:
            raise ValueError("frozen binary or SC2 map changed while the match ran")
        if capture:
            report.update(publish_replay(*capture))
        return {
            **report,
            "binary_sha256": binary_digest,
            "map": map_path.name,
            "map_sha256": map_digest,
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument("--map", default=MAP, help="SC2Map basename within arena/maps")
    parser.add_argument("--race", choices=RACES, required=True)
    parser.add_argument("--opponent", choices=RACES, required=True)
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument(
        "--caps", nargs=3, type=int, required=True, metavar=("APM", "EPM", "BURST_APM")
    )
    parser.add_argument("--difficulty", type=int, choices=range(1, 11), required=True)
    parser.add_argument("--loop-limit", type=int, required=True)
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument(
        "--replay", type=Path, help="Publish an SC2 replay under the arena"
    )
    parser.add_argument(
        "--study-from",
        type=int,
        help="Trace both arms and enable the chosen policy from this loop",
    )
    parser.add_argument(
        "--gas",
        action="store_true",
        help="Mine gas and train Reapers, Stalkers or Roaches",
    )
    parser.add_argument(
        "--expand", action="store_true", help="Allow a second mining base"
    )
    model_mode = parser.add_mutually_exclusive_group()
    model_mode.add_argument(
        "--models",
        type=Path,
        help="Use frozen OWM and Goal Cortex weights for expansion timing",
    )
    model_mode.add_argument(
        "--shadow-models",
        type=Path,
        help="Record predictions from frozen OWM and Goal Cortex weights",
    )
    model_mode.add_argument(
        "--reinforce-models",
        type=Path,
        help="Use frozen models for experimental 12 Pool reinforcement spending",
    )
    parser.add_argument(
        "--cohesion",
        action="store_true",
        help="Keep faster units near their advancing group",
    )
    policy = parser.add_mutually_exclusive_group()
    policy.add_argument(
        "--detachment",
        action="store_true",
        help="Limit the attackers diverted to a defender",
    )
    policy.add_argument(
        "--counterattack",
        action="store_true",
        help="Let assault groups close on ranged defenders near unarmed buildings",
    )
    parser.add_argument(
        "--guard-expansion",
        action="store_true",
        help="Stage a reserve at the expansion",
    )
    pair_experiment = parser.add_mutually_exclusive_group()
    pair_experiment.add_argument(
        "--early-pair",
        action="store_true",
        help="Delay a third production site for the opening defenders",
    )
    pair_experiment.add_argument(
        "--boost-pair",
        action="store_true",
        help="Boost production of the first advanced defenders",
    )
    pair_experiment.add_argument("--guard-step", action="store_true")
    pair_experiment.add_argument("--natural-battery", action="store_true")
    pair_experiment.add_argument("--pylon-only", action="store_true")
    parser.add_argument("--escort-battery", action="store_true")
    parser.add_argument("--pair-supply", action="store_true")
    parser.add_argument("--pair-budget", action="store_true")
    parser.add_argument("--split-fire", action="store_true")
    parser.add_argument(
        "--research-glial",
        action="store_true",
        help="Try Lair and Roach speed with --gas",
    )
    parser.add_argument(
        "--research-stim",
        action="store_true",
        help="Try a Barracks Tech Lab and Stim with --support-tech",
    )
    parser.add_argument("--mineral-support", action="store_true")
    parser.add_argument(
        "--support-tech", action="store_true", help="Build support tech with --gas"
    )
    parser.add_argument(
        "--shadow-book", help="Trace one matching playbook without changing decisions"
    )
    parser.add_argument(
        "--book-gas", help="Try an eligible gas step while supply production is blocked"
    )
    parser.add_argument(
        "--finish-site",
        action="store_true",
        help="Keep supported attacks on an exposed town hall during worker contact",
    )
    parser.add_argument(
        "--route-recovery",
        action="store_true",
        help="Test retries and production exits for stalled ground armies",
    )
    policy.add_argument(
        "--ranged-volley",
        action="store_true",
        help="Limit immediate ranged volleys for the main army in a local study",
    )
    policy.add_argument(
        "--break-chase",
        action="store_true",
        help="Only yield on cooldown during an unshared attack on a mobile target",
    )
    policy.add_argument(
        "--yield-ground",
        action="store_true",
        help="Try to step away during a losing exchange on cooldown",
    )
    policy.add_argument(
        "--pursue-worker",
        action="store_true",
        help="Keep a nearby worker target when a structure can wait",
    )
    policy.add_argument(
        "--intercept",
        action="store_true",
        help="Let assault groups intercept nearby defenders while attacking unarmed buildings",
    )
    parser.add_argument("--twelve-pool", action="store_true")
    parser.add_argument("--auto-opening", action="store_true")
    parser.add_argument("--rush-goal", action="store_true")
    parser.add_argument("--macro-greed", action="store_true")
    parser.add_argument("--timing-attack", action="store_true")
    parser.add_argument("--batch-waves", action="store_true")
    parser.add_argument(
        "--recall",
        action="store_true",
        help="Allow home defense recall in siege drills",
    )
    parser.add_argument(
        "--reserve", action="store_true", help="Keep defenders home in siege drills"
    )
    parser.add_argument(
        "--avoid-blocked-sites",
        action="store_true",
        help="Test alternate expansion sites after delayed placement failures in siege drills",
    )
    parser.add_argument(
        "--at-opponent",
        action="store_true",
        help="Place drill waves relative to the opposing start",
    )
    parser.add_argument(
        "--wait-for-support",
        action="store_true",
        help="Test a coordinated first departure",
    )
    parser.add_argument(
        "--siege-waves",
        type=Path,
        help="File containing the JSON array of relative waves for the local siege binary",
    )
    parser.add_argument(
        "--losses",
        type=Path,
        help="JSON array of allied losses for the local siege binary",
    )
    args = parser.parse_args()
    try:
        waves = None
        if args.siege_waves is not None:
            waves = json.loads(args.siege_waves.read_text())
            if not isinstance(waves, list) or not waves:
                raise ValueError("expected a nonempty siege wave array")
        report = run_match(
            args.binary,
            resolve_map(args.arena_dir, args.map),
            args.race,
            args.seed,
            args.caps,
            args.opponent,
            args.difficulty,
            args.loop_limit,
            args.timeout,
            replay=args.replay,
            counterattack=args.counterattack,
            gas=args.gas,
            expand=args.expand,
            models=args.models,
            shadow_models=args.shadow_models,
            reinforce_models=args.reinforce_models,
            cohesion=args.cohesion,
            twelve_pool=args.twelve_pool,
            auto_opening=args.auto_opening,
            rush_goal=args.rush_goal,
            macro_greed=args.macro_greed,
            timing_attack=args.timing_attack,
            batch_waves=args.batch_waves,
            detachment=args.detachment,
            intercept=args.intercept,
            pursue_worker=args.pursue_worker,
            yield_ground=args.yield_ground,
            break_chase=args.break_chase,
            route_recovery=args.route_recovery,
            ranged_volley=args.ranged_volley,
            finish_site=args.finish_site,
            guard_expansion=args.guard_expansion,
            early_pair=args.early_pair,
            boost_pair=args.boost_pair,
            guard_step=args.guard_step,
            natural_battery=args.natural_battery,
            pylon_only=args.pylon_only,
            escort_battery=args.escort_battery,
            pair_supply=args.pair_supply,
            pair_budget=args.pair_budget,
            split_fire=args.split_fire,
            waves=waves,
            losses=json.loads(args.losses.read_text())
            if args.losses is not None
            else None,
            at_opponent=args.at_opponent,
            avoid_blocked_sites=args.avoid_blocked_sites,
            wait_for_support=args.wait_for_support,
            recall=args.recall,
            reserve=args.reserve,
            mineral_support=args.mineral_support,
            shadow_book=args.shadow_book,
            book_gas=args.book_gas,
            study_from=args.study_from,
            support_tech=args.support_tech,
            research_stim=args.research_stim,
            research_glial=args.research_glial,
        )
    except (OSError, TypeError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"native match: {error}\n")
    print(json.dumps(report))


if __name__ == "__main__":
    main()
