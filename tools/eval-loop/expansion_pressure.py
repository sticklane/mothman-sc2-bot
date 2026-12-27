"""Compare archived, matched expansion-pressure siege runs."""

import argparse
import json
import math
import sys
from collections import Counter
from pathlib import Path

from assault_study import replay, score
from siege_review import OUTCOMES, SETTINGS, trace

REQUIRED_SETTINGS = set(SETTINGS) - {"source_replay", "neural"}
OPTIONAL_SETTINGS = (
    "source_replay",
    "opponent_requested",
    "auto_opening",
    "batch_waves",
    "twelve_pool",
    "potential_model",
    "reinforce_models",
    "finish_site",
    "guard_expansion",
    "guard_step",
    "pylon_only",
    "natural_battery",
    "escort_battery",
    "pair_supply",
    "pair_budget",
    "early_pair",
    "boost_pair",
    "break_chase",
    "yield_ground",
    "pursue_worker",
    "split_fire",
    "intercept",
)
STRATEGY = ("owm_features", "goal_features", "prediction", "activations", "flow")


def settings(control, treatment):
    shared = {}
    for key in sorted(REQUIRED_SETTINGS):
        if key not in control or key not in treatment or control[key] != treatment[key]:
            raise ValueError(f"missing or unequal setting {key}")
        shared[key] = control[key]
    for key in OPTIONAL_SETTINGS:
        if (key in control) != (key in treatment) or control.get(key) != treatment.get(
            key
        ):
            raise ValueError(f"unequal setting {key}")
    if not all(control.get(key) for key in ("binary_sha256", "map_sha256")):
        raise ValueError("missing binary or map hash")
    if not all(control["model_sha256"].get(key) for key in ("neural", "owm")):
        raise ValueError("missing neural or OWM model hash")
    if bool(control.get("potential_model")) != bool(
        control["model_sha256"].get("potential")
    ):
        raise ValueError("potential model and hash disagree")
    if control["expand"] is not True or treatment.get("neural") is not True:
        raise ValueError("expected expansion with the live model in the treatment")
    if treatment.get("shadow_models") or control.get("reinforce_models"):
        raise ValueError("conflicting model settings")
    if (
        control.get("neural") is False
        and control.get("shadow_models") is True
        and "mineral_support" not in control
        and "mineral_support" not in treatment
    ):
        intervention = "models"
    elif (
        control.get("neural") is True
        and not control.get("shadow_models")
        and "mineral_support" not in control
        and treatment.get("mineral_support") is True
    ):
        intervention = "mineral_support"
    else:
        raise ValueError(
            "expected a shadow-model control or an untreated model control"
        )
    siege = control["siege"]
    if siege != treatment["siege"] or not siege.get("waves"):
        raise ValueError("unequal or missing injected siege waves")
    start = control["study"]["start"]
    first_wave = min(wave["tick"] for wave in siege["waves"])
    if (
        start != treatment["study"]["start"]
        or not start <= first_wave < control["loop_limit"]
    ):
        raise ValueError("unequal study window or invalid first wave")
    return shared, intervention


def strategy_at(match):
    rows = match["strategy"]
    lookup = {row["tick"]: row for row in rows}
    if len(lookup) != len(rows):
        raise ValueError("duplicate strategy tick")
    return lookup


def outgoing(command):
    return {key: value for key, value in command.items() if key != "code"}


def prefix(control, treatment, traces):
    before, after = traces
    samples = zip(before.items(), after.items())
    strategies = [strategy_at(match) for match in (control, treatment)]
    neutral_differences = 0
    for (tick, a), (other_tick, b) in samples:
        if tick != other_tick:
            raise ValueError(
                f"observation clock diverged before a changed command at {tick}"
            )
        if (
            a["digest"] != b["digest"]
            or a.get("units") != b.get("units")
            or a.get("queued") != b.get("queued")
        ):
            raise ValueError(f"observation diverged before a changed command at {tick}")
        neutral_differences += a.get("neutral_tags") != b.get("neutral_tags")
        old, new = a["commands"], b["commands"]
        if tick < min(control["end_tick"], treatment["end_tick"]) or old or new:
            left, right = (rows.get(tick) for rows in strategies)
            if (
                left is None
                or right is None
                or any(key not in left or key not in right for key in STRATEGY)
            ):
                raise ValueError(f"missing shared strategy evidence at {tick}")
            if left != right:
                raise ValueError(f"strategy evidence or prediction diverged at {tick}")
        for index, (ca, cb) in enumerate(zip(old, new)):
            if outgoing(ca) != outgoing(cb):
                break
            if ca["code"] != cb["code"]:
                raise ValueError(
                    f"command result diverged before a changed command at {tick}"
                )
        else:
            index = min(len(old), len(new))
        if index < max(len(old), len(new)):
            return {
                "tick": tick,
                "command_index": index,
                "control": old[index:],
                "treatment": new[index:],
                "neutral_tag_differences": neutral_differences,
            }
    if before.keys() != after.keys() or control["result"] != treatment["result"]:
        raise ValueError("clocks or outcomes diverged without a changed command")
    return {"tick": None, "neutral_tag_differences": neutral_differences}


def end_metrics(match, frames, game):
    tick = match["end_tick"]
    cp = max(
        (point for point in match["checkpoints"] if point["tick"] <= tick),
        key=lambda p: p["tick"],
    )
    bases = cp["bases"]
    side = match["player_id"]
    stats = match["stats"]
    return {
        "replay_path": match["replay_path"],
        "replay_sha256": match["replay_sha256"],
        "terminal": {"tick": tick, "result": match["result"]},
        "economy": {
            "tick": cp["tick"],
            "halls": cp["halls"],
            "mining_halls": sum(
                base["assigned"] > base["in_transit"] for base in bases
            ),
            "mineral_workers": sum(
                base["assigned"] - base["in_transit"] for base in bases
            ),
            "gas_workers": cp["gas_workers"],
            "workers": cp["workers"] + cp["hidden_workers"],
            "mineral_bank": cp["minerals"],
            "gas_bank": cp["gas"],
            "bases": bases,
            "collected_minerals": (match.get("score") or {}).get("collected_minerals"),
            "collected_vespene": (match.get("score") or {}).get("collected_vespene"),
        },
        "expansion_order": stats["expansion_order"],
        "expansion_complete": stats["expansion_complete"],
        "expansion_base": match["expansion_base"],
        "losses": score(game["kills"], side),
        "opponent_losses": score(game["kills"], 3 - side),
        "rejected": stats["rejected"],
        "delayed_errors": stats["delayed_errors"],
        "rejected_commands": [
            {"tick": loop, **command}
            for loop, frame in frames.items()
            for command in frame["commands"]
            if command["code"] != 1
        ],
    }


def compare(control, treatment):
    shared, intervention = settings(control, treatment)
    runs = (control, treatment)
    frames = [trace(match) for match in runs]
    change = prefix(control, treatment, frames)
    games = [replay(match) for match in runs]
    for key in ("patch", "build", "map", "speed", "bases"):
        if games[0][key] != games[1][key]:
            raise ValueError(f"replay setting differs on {key}")
    side = control["player_id"]
    if [math.floor(point) for point in control["siege"]["home"]] != games[0]["bases"][
        str(side)
    ][1:3]:
        raise ValueError("siege home differs from replay start")
    for match, game in zip(runs, games, strict=True):
        if game["result"][side - 1] != OUTCOMES.get(match["result"], 0):
            raise ValueError("terminal result differs from replay")
    until = max(frames[0]) if change["tick"] is None else change["tick"]
    prior_kills = [[row for row in game["kills"] if row[0] <= until] for game in games]
    if prior_kills[0] != prior_kills[1]:
        raise ValueError("replay losses diverged before a changed command")
    shared_end = min(match["end_tick"] for match in runs)
    same_clock = {}
    for label, game in zip(("control", "treatment"), games, strict=True):
        kills = [row for row in game["kills"] if row[0] <= shared_end]
        same_clock[label] = {
            "losses": score(kills, side),
            "opponent_losses": score(kills, 3 - side),
        }
    return {
        "matched_losses": {"tick": shared_end, **same_clock},
        "equal_end_tick": control["end_tick"] == treatment["end_tick"],
        "intervention": intervention,
        "settings": shared,
        "siege": control["siege"],
        "first_command_change": change,
        **{
            label: end_metrics(match, sample, game)
            for label, match, sample, game in zip(
                ("control", "treatment"), runs, frames, games, strict=True
            )
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "control", type=Path, help="shadow-model or untreated model report"
    )
    parser.add_argument(
        "treatment", type=Path, help="live model or mineral-support report"
    )
    args = parser.parse_args()
    try:
        result = compare(
            json.loads(args.control.read_text()), json.loads(args.treatment.read_text())
        )
    except (OSError, KeyError, TypeError, ValueError) as error:
        parser.exit(1, f"invalid expansion-pressure pair: {error}\n")
    print(json.dumps(result, indent=2, sort_keys=True))


# Keep the start identical across branches. Both halls have 45 seconds to
# establish return trips before the first wave, followed by 90 seconds of play.
WAVE_START = 1008
WAVE_END = WAVE_START + 2016
RETURN_WINDOW = 224
FRONT_RADIUS = 12
NATIVE_BRANCHES = ("quiet", "main", "natural", "split", "held-out")
NATIVE_CUTS = (336, 1008, 2016)
WORKERS_AND_HALLS = {
    "Terran": (45, (18, 130, 132)),
    "Protoss": (84, (59,)),
    "Zerg": (104, (86, 100, 101)),
}


def native_scenario(branch, race):
    from parallel_mining import LAYOUTS

    if branch not in NATIVE_BRANCHES:
        raise ValueError("unknown pressure branch")
    _, home, sites = LAYOUTS["main"]
    worker, (hall, *_) = WORKERS_AND_HALLS[race]
    waves = []
    origins = []
    targets = []

    def add(tick, kind, count, xy, ally):
        waves.append(
            {
                "tick": tick,
                "ally": ally,
                "kind": kind,
                "count": count,
                "dx": xy[0] - home[0],
                "dy": xy[1] - home[1],
            }
        )

    add(8, hall, 1, sites[1], True)
    add(12, worker, 9, (sites[1][0] - 3, sites[1][1] - 3), True)
    for (x, y), (dx, dy) in zip(sites, ((-8, 1), (-2, 8)), strict=True):
        origins.append((x + dx, y + dy))
        targets.append([x - dx / 2, y - dy / 2])
    if branch in ("main", "split", "held-out"):
        add(WAVE_START, 105, 4, origins[0], False)
    if branch in ("natural", "split"):
        add(WAVE_START, 105, 4, origins[1], False)
    if branch == "held-out":
        x, y = origins[1]
        add(WAVE_START + 32, 110, 4, (x - 3, y + 1), False)
    return {
        "home": list(home),
        "natural": targets[0],
        "waves": [],
        "front": waves,
        "advance_points": targets[1:] if branch != "quiet" else [],
        "focus": False,
        "advance": branch != "quiet",
    }


def native_wave_evidence(spec, evidence):
    """Check one accepted order per injected actor at its planned destination."""
    home = spec["home"]
    destinations = [spec["natural"], *spec["advance_points"]]
    expected = Counter()
    for wave in spec["front"]:
        if wave["ally"]:
            continue
        spawn = (home[0] + wave["dx"], home[1] + wave["dy"])
        target = min(destinations, key=lambda point: math.dist(spawn, point))
        expected[wave["tick"] + 4, tuple(target)] += wave["count"]
    orders = evidence.get("advance_targets", [])
    seen = Counter((tick, tuple(point)) for tick, _, point in orders)
    tags = {tag for _, tag, _ in orders}
    if len(tags) != len(orders) or seen != expected or any(tag <= 0 for tag in tags):
        raise ValueError("missing, duplicate or misdirected wave orders")
    return [
        {"tick": tick, "destination": list(point), "count": count}
        for (tick, point), count in sorted(expected.items())
    ]


def native_front(samples, game, side, center, other, race):
    from expansion_advisor import visible

    worker, hall_types = WORKERS_AND_HALLS[race]

    def local(point):
        distance = math.dist(center, point)
        return distance <= FRONT_RADIUS and distance < math.dist(other, point)

    def friendly(frame, kinds):
        return {
            u[0]
            for u in frame["units"]
            if not u[1] and u[2] in kinds and u[5] > 0 and local(u[3:5])
        }

    def returns(frame, halls):
        return {
            u[0]
            for u in frame["units"]
            if not u[1] and u[2] == worker and u[7] in halls and local(u[3:5])
        }

    def history(cut):
        return samples[(cut - RETURN_WINDOW) // 4 : cut // 4 + 1]

    initial = samples[WAVE_START // 4]
    halls = friendly(initial, hall_types)
    workers = friendly(initial, (worker,))
    if len(halls) != 1 or len(workers) < 5:
        raise ValueError(f"expected an established town hall and workers at {center}")
    returned = set().union(*(returns(frame, halls) for frame in history(WAVE_START)))
    if len(returned & workers) < 3:
        raise ValueError(f"initial mineral returns unproven at {center}")
    contact = []
    response = None
    for frame in samples[WAVE_START // 4 + 1 :]:
        enemies = [
            u for u in visible(frame).values() if u[2] in (105, 110) and local(u[3:5])
        ]
        if enemies:
            contact.append((frame["tick"], len(enemies)))
            targets = {enemy[0] for enemy in enemies}
            if response is None:
                response = next(
                    (
                        frame["tick"]
                        for cmd in frame["commands"]
                        if cmd["code"] == 1
                        and cmd["ability"] in (23, 3674)
                        and cmd.get("target") in targets
                    ),
                    None,
                )
    cuts = []
    for delta in NATIVE_CUTS:
        tick = WAVE_START + delta
        frame = samples[tick // 4]
        alive = {u[0] for u in frame["units"] if not u[1] and u[5] > 0}
        active_halls = friendly(frame, hall_types)
        working = (
            set().union(*(returns(f, active_halls) for f in history(tick))) & alive
        )
        kills = [
            k for k in game["kills"] if WAVE_START < k[0] <= tick and local(k[3:5])
        ]
        cuts.append(
            {
                "tick": tick,
                "hall_survived": bool(halls & active_halls),
                "live_local_halls": len(active_halls),
                "local_workers": len(friendly(frame, (worker,))),
                "original_workers_alive": len(workers & alive),
                "workers_targeting_local_hall": len(working),
                "own_losses_near_line": score(kills, side),
                "enemy_losses_near_line": score(kills, 3 - side),
            }
        )
    return {
        "center": center,
        "pre_wave_workers": len(workers),
        "pre_wave_workers_targeting_hall": len(returned & workers),
        "first_visible_threat": contact[0][0] if contact else None,
        "last_visible_threat": contact[-1][0] if contact else None,
        "peak_visible_threats": max((count for _, count in contact), default=0),
        "first_accepted_attack_on_visible_raider": response,
        "visible_threat_ticks": [tick for tick, _ in contact],
        "checkpoints": cuts,
    }


def native_opening(samples):
    prefix = samples[: WAVE_START // 4 + 1]
    if any(unit[1] for frame in prefix for unit in frame.get("units") or ()):
        raise ValueError(
            "the guest appeared in the defender's observation before the wave"
        )
    roster = Counter(
        unit[2] for unit in prefix[-1]["units"] if not unit[1] and unit[5] > 0
    )
    orders = Counter(
        command["ability"]
        for frame in prefix
        for command in frame["commands"]
        if command["source"] == 1 and command["code"] == 1
    )
    return {
        "roster_at_wave": dict(roster),
        "accepted_macro_orders_before_wave": dict(orders),
    }


def native_review(path, hashes, branch, race):
    from front_drill import checked_front
    from parallel_mining import LAYOUTS, SEED

    arena, _, (main, natural) = LAYOUTS["main"]
    spec = native_scenario(branch, race)
    host, game, samples, evidence = checked_front(
        path,
        WAVE_END,
        hashes,
        spec,
        arena=arena,
        seed=SEED,
        race=race,
    )
    routes = native_wave_evidence(spec, evidence)
    side = host["player_id"]
    fronts = {
        name: native_front(samples, game, side, center, other, race)
        for name, center, other in (("main", main, natural), ("natural", natural, main))
    }
    expected_contact = {
        "quiet": (),
        "main": ("main",),
        "natural": ("natural",),
        "split": ("main", "natural"),
        "held-out": ("main", "natural"),
    }
    if any(
        fronts[name]["first_visible_threat"] is None
        for name in expected_contact[branch]
    ):
        raise ValueError("expected contact never appeared in the defender's vision")
    both_visible = sorted(
        set(fronts["main"].pop("visible_threat_ticks"))
        & set(fronts["natural"].pop("visible_threat_ticks"))
    )
    if branch == "split" and not both_visible:
        raise ValueError("split waves never overlapped in the defender's vision")
    counters = host["score"]
    purchases = [
        cmd
        for frame in samples[WAVE_START // 4 :]
        for cmd in frame["commands"]
        if cmd["code"] == 1 and cmd["source"] == 1
    ]
    return {
        "branch": branch,
        "map": arena,
        "race": race,
        "replay_sha256": host["replay_sha256"],
        "shared_prefix": [frame["digest"] for frame in samples[: WAVE_START // 4 + 1]],
        "accepted_waves": routes,
        "opening": native_opening(samples),
        "fronts": fronts,
        "first_simultaneous_sighting": both_visible[0] if both_visible else None,
        "simultaneous_contact_samples": len(both_visible),
        "economy": {
            "accepted_macro_commands": len(purchases),
            "collected_minerals": counters["collected_minerals"],
            "collected_vespene": counters["collected_vespene"],
            "workers_alive": sum(
                1
                for u in samples[-1]["units"]
                if not u[1] and u[2] == WORKERS_AND_HALLS[race][0] and u[5] > 0
            ),
        },
    }


def native_compare(rows):
    if not rows:
        return []
    prefix = rows[0]["shared_prefix"]
    opening = rows[0]["opening"]
    if any(row["opening"] != opening for row in rows):
        raise ValueError("branches differ in pre-wave roster or macro orders")
    for row in rows:
        row["first_observation_difference_from_reference"] = next(
            (
                index * 4
                for index, (a, b) in enumerate(
                    zip(prefix, row["shared_prefix"], strict=True)
                )
                if a != b
            ),
            None,
        )
        row["observation_reference"] = rows[0]["branch"]
    results = {row["branch"]: row for row in rows}
    for branch, row in results.items():
        if branch != "quiet" and "quiet" in results:
            row["economy_vs_quiet"] = {
                key: row["economy"][key] - value
                for key, value in results["quiet"]["economy"].items()
            }
        for front, line in row["fronts"].items():
            for control in ("quiet", front):
                if control == branch or control not in results:
                    continue
                earlier = results[control]["fronts"][front]["checkpoints"]
                line[f"checkpoints_vs_{control}"] = [
                    {
                        "tick": end["tick"],
                        "original_workers_alive": end["original_workers_alive"]
                        - start["original_workers_alive"],
                        "workers_targeting_local_hall": end[
                            "workers_targeting_local_hall"
                        ]
                        - start["workers_targeting_local_hall"],
                        "live_local_halls": end["live_local_halls"]
                        - start["live_local_halls"],
                    }
                    for end, start in zip(line["checkpoints"], earlier, strict=True)
                ]
        del row["shared_prefix"]
    return rows


def native_main(argv):
    from native_duel import run_duel
    from native_opening import resolve_map, sha256
    from parallel_mining import LAYOUTS, SEED

    parser = argparse.ArgumentParser(description="Run live two-base expansion pressure")
    for name in ("binary", "raider", "out"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--arena-dir", type=Path, required=True)
    parser.add_argument("--race", choices=WORKERS_AND_HALLS, default="Terran")
    parser.add_argument(
        "--branches", choices=NATIVE_BRANCHES, nargs="+", default=NATIVE_BRANCHES
    )
    parser.add_argument("--review", action="store_true")
    args = parser.parse_args(argv)
    if len(args.branches) != len(set(args.branches)):
        parser.error("branches must be distinct")
    arena = resolve_map(args.arena_dir, LAYOUTS["main"][0])
    hashes = {
        "host": sha256(args.binary),
        "guest": sha256(args.raider),
        "map": sha256(arena),
        "shadow": None,
    }
    rows = []
    args.out.mkdir(parents=True, exist_ok=True)
    for branch in args.branches:
        path = args.out / f"{branch}.json"
        if not args.review:
            raid = path.with_suffix(".raid")
            with raid.open("x") as stream:
                json.dump(native_scenario(branch, args.race), stream)
            result = run_duel(
                args.binary,
                arena,
                host_race=args.race,
                guest_race="Zerg",
                seed=SEED,
                gas=True,
                expand=True,
                study_from=4,
                loop_limit=WAVE_END,
                raid=raid,
                guest_binary=args.raider,
                replay=path.with_suffix(".SC2Replay"),
            )
            with path.open("x") as stream:
                json.dump(result, stream)
        rows.append(native_review(path, hashes, branch, args.race))
    for row in native_compare(rows):
        print(json.dumps(row), flush=True)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "native":
        native_main(sys.argv[2:])
    else:
        main()
