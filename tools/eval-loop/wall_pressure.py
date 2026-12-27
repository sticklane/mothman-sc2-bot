"""Pair native 12 Pool duels by observed starts and launch receipts."""

import argparse
import json
import math
import subprocess
import sys
from collections import defaultdict
from pathlib import Path
from statistics import mean

import native_duel
from layout_drills import compare_practice, practice_side
from layout_review import OPEN
from native_opening import resolve_map, sha256
from opening_resilience import mining
from wave_review import (
    ARMY,
    ATTACK,
    WORKER,
    own_units,
    pressure_evidence,
    replay_evidence,
)

CAPS = (540, 260, 900)
STUDY_START = 4
HALL = {"Zerg": 86, "Protoss": 59, "Terran": 18}
WALL_GUARD = 22  # matchplay operations/routes.rs
DEPOT_TOGGLE = {556, 558}
LING = 105
MAIN_APPROACH = (14.5, 11.5, 8.0)
MARINE = 48
MARINE_RADIUS_PROXY = 0.375
OPTIONS = {"gas": True, "expand": True, "cohesion": False}


def initial(side):
    zero, start = side["study"]["frames"][:2]
    if (zero["tick"], start["tick"]) != (0, STUDY_START):
        raise ValueError("missing loop-zero or loop-four observation")
    own = [unit for unit in start["units"] if not unit[1]]
    (home,) = [unit[3:5] for unit in own if unit[2] == HALL[side["race"]]]
    return {
        "slot": side["player_id"],
        "home": home,
        "banks": [zero["bank"], start["bank"]],
        "roster": sorted((unit[2], unit[5]) for unit in own),
    }


def launch(host, game, home):
    receipt = host["stats"]["cheese_launch"]
    if host.get("rush_goal"):
        exit_reason = host["rush"]["exit"] or {}
        if not (sent := exit_reason.get("launched")):
            return None, set()
        receipt = {
            "tick": sent["tick"],
            "live_lings": sent["live_units"],
            "ordered_lings": sent["ordered_units"],
        }
    if not receipt:
        return None, set()
    tick = receipt["tick"]
    frame = next((f for f in host["study"]["frames"] if f["tick"] == tick), None)
    if frame is None:
        raise ValueError("missing launch observation")
    living = {u[0] for u in frame["units"] if not u[1] and u[2] == LING}
    ordered = {
        tag
        for c in frame["commands"]
        if c["code"] == 1 and c["ability"] in ATTACK and c.get("point") == home
        for tag in c["tags"]
        if tag in living
    }
    if (
        not ordered
        or len(ordered) != receipt["ordered_lings"]
        or len(living) != receipt["live_lings"]
    ):
        raise ValueError("could not confirm accepted Ling attack on defender start")
    owner = host["player_id"]
    pools = [
        [start, done, x, y]
        for start, slot, name, x, y, done, *_ in game["buildings"]
        if slot == owner
        and name == "SpawningPool"
        and done is not None
        and done <= tick
    ]
    births = sorted(
        loop
        for loop, slot, name, *_ in game["born"]
        if slot == owner and name == "Zergling" and loop <= tick
    )
    if len(pools) != 1 or len(births) < len(ordered):
        raise ValueError(
            "replay did not confirm Pool completion and first-wave Ling births"
        )
    return {**receipt, "pool": pools[0], "ling_births": births, "target": home}, ordered


def read_attempt(report, replay, inputs, seed, race, cutoff, *, rush_goal=False):
    native_duel.validate(
        "\n".join(json.dumps(report[s]) for s in ("host", "guest")),
        "Zerg",
        race,
        CAPS,
        cutoff,
        OPTIONS,
        study_from=STUDY_START,
        host_twelve_pool=not rush_goal,
        host_rush_goal=rush_goal,
        guest_archive_policy=native_duel.standard_guest_policy(race),
    )
    replay_hash = sha256(replay)
    common = {"seed": seed, "map_sha256": inputs["map"], "replay_sha256": replay_hash}
    for row, binary, opponent in (
        (report, inputs["opponent"], None),
        (report["host"], inputs["opponent"], inputs["defender"]),
        (report["guest"], inputs["defender"], inputs["opponent"]),
    ):
        expected = {**common, "binary_sha256": binary}
        if opponent:
            expected["opponent_binary_sha256"] = opponent
        if any(row.get(k) != v for k, v in expected.items()):
            raise ValueError(
                f"hashes or seed differ from requested inputs for {replay}"
            )

    game = replay_evidence(replay)
    starts = {s: initial(report[s]) for s in ("host", "guest")}
    for side, start in starts.items():
        tracker_base = game["bases"].get(str(start["slot"]))
        if tracker_base != [report[side]["race"][0], *map(math.floor, start["home"])]:
            raise ValueError(
                f"replay and study starting town halls differ for {replay}"
            )
    opening, tags = launch(report["host"], game, starts["guest"]["home"])
    evidence = {
        "replay": str(replay),
        "replay_sha256": replay_hash,
        "defender_sha256": inputs["defender"],
        "attacker_sha256": inputs["opponent"],
        "engine_build": game["build"],
        "starts": starts,
        "launch": opening,
        "native_end_loop": report["host"]["end_tick"],
        "replay_end_loop": game["end"],
    }
    return evidence, report, game, tags


def eligible(attempt, spawn, cutoff):
    evidence, report, _, _ = attempt
    if not evidence["launch"] or evidence["launch"]["tick"] >= cutoff:
        return "no confirmed launch before cutoff"
    if min(evidence["native_end_loop"], evidence["replay_end_loop"]) < cutoff or any(
        report[s]["study"]["frames"][-1]["tick"] != cutoff for s in ("host", "guest")
    ):
        return "missing requested cutoff"
    if evidence["starts"]["guest"]["home"] != spawn:
        return "different defender spawn"
    return None


def match_key(evidence):
    return json.dumps(
        [evidence[key] for key in ("engine_build", "starts", "launch")], sort_keys=True
    )


def first_differences(a, b, through):
    differences = {}
    fields = ("digest", "neutral_tags", "units", "bank", "commands")
    for x, y in zip(a["study"]["frames"], b["study"]["frames"]):
        if x["tick"] != y["tick"]:
            raise ValueError("native study clocks diverged")
        if x["tick"] > through:
            break
        for field in fields:
            if field not in differences and x.get(field) != y.get(field):
                differences[field] = x["tick"]
    return {field: differences.get(field) for field in fields}


def terran_approaches(attempt, cutoff):
    """First sampled CC proximity for each launch tag with same-loop wall evidence."""
    evidence, report, game, tags = attempt
    if not tags:
        return None
    guest = report["guest"]
    if guest["race"] != "Terran":
        return None
    home = evidence["starts"]["guest"]["home"]
    wall = guest["stats"].get("wall") or {}
    sites = [
        (kind, point, forms)
        for field, kind, forms in (
            ("supply", "SupplyDepot", {19: "raised", 47: "lowered"}),
            ("production", "Barracks", {21: "standing"}),
        )
        for point in wall.get(field, [])
    ]
    buildings = defaultdict(list)
    for start, owner, kind, x, y, done, lost, *_ in game["buildings"]:
        if owner == guest["player_id"]:
            buildings[kind, x, y].append((start, done, lost))
    frames = {f["tick"]: f for f in guest["study"]["frames"]}

    def wall_at(tick):
        frame = frames.get(tick, {})
        units = {
            tuple(u[3:5]): u for u in own_units(frame).values() if u[2] in (19, 47, 21)
        }
        pieces = []
        for kind, point, forms in sites:
            unit = units.get(tuple(point))
            site = max(
                (b for b in buildings[kind, *map(math.floor, point)] if b[0] <= tick),
                key=lambda b: b[0],
                default=None,
            )
            state = "unknown"
            if site and site[2] is not None and site[2] <= tick:
                state = "disrupted"
            elif (
                unit
                and unit[2] in forms
                and site
                and site[1] is not None
                and site[1] <= tick
            ):
                state = forms[unit[2]]
            pieces.append({"kind": kind, "point": point, "state": state})
        states = [piece["state"] for piece in pieces]
        if "disrupted" in states:
            status = "disrupted"
        elif (
            states.count("raised") + states.count("lowered") != 2
            or "standing" not in states
            or "unknown" in states
        ):
            status = "unknown"
        else:
            status = "lowered_depot" if "lowered" in states else "raised_depots"
        return {"status": status, "pieces": pieces}

    entries = {radius: {} for radius in MAIN_APPROACH}
    launch_tick = evidence["launch"]["tick"]
    for frame in report["host"]["study"]["frames"]:
        tick = frame["tick"]
        if not launch_tick <= tick <= cutoff:
            continue
        for tag, unit in own_units(frame).items():
            if tag not in tags:
                continue
            point = unit[3:5]
            distance = math.dist(point, home)
            for radius, by_tag in entries.items():
                if distance <= radius and tag not in by_tag:
                    by_tag[tag] = {"loop": tick, "point": point, "distance": distance}
    walls = {
        tick: wall_at(tick)
        for tick in {row["loop"] for band in entries.values() for row in band.values()}
    }
    return {
        f"{radius:g}": {
            tag: {**row, "wall": walls[row["loop"]]} for tag, row in by_tag.items()
        }
        for radius, by_tag in entries.items()
    }


def terran_depot_overlap(attempt, cutoff, first_wave_seen):
    """Count observed Marine/Depot overlaps before first-wave sight."""
    _, report, game, _ = attempt
    guest = report["guest"]
    if guest["race"] != "Terran":
        return None
    sites = (guest["stats"].get("wall") or {}).get("supply", [])
    if not sites:
        return None
    foundations = {
        tuple(point): min(
            (
                start
                for start, owner, kind, x, y, *_ in game["buildings"]
                if owner == guest["player_id"]
                and kind == "SupplyDepot"
                and (x, y) == tuple(map(math.floor, point))
                and start <= cutoff
            ),
            default=None,
        )
        for point in sites
    }
    first_observed = {}
    overlaps = {}
    for frame in guest["study"]["frames"]:
        tick = frame["tick"]
        if tick > cutoff or (first_wave_seen is not None and tick >= first_wave_seen):
            break
        for unit in frame.get("units") or []:
            tag, enemy, kind, x, y, health, *_ = unit
            if enemy or kind != MARINE or health <= 0:
                continue
            born = first_observed.setdefault(tag, tick)
            if born <= STUDY_START:
                continue
            for point, foundation in foundations.items():
                # Raw study frames do not include unit radii. Use the nominal
                # Marine radius and a two-tile square at the planned center.
                dx = max(0, abs(x - point[0]) - 1)
                dy = max(0, abs(y - point[1]) - 1)
                if dx * dx + dy * dy >= MARINE_RADIUS_PROXY**2:
                    continue
                row = overlaps.setdefault(
                    (tag, point),
                    {
                        "tag": tag,
                        "depot": point,
                        "first_observed": born,
                        "first_overlap": tick,
                        "position_at_first_overlap": [x, y],
                        "depot_foundation": foundation,
                        "observed_samples": 0,
                        "pre_foundation_samples": 0,
                    },
                )
                row["observed_samples"] += 1
                row["pre_foundation_samples"] += foundation is None or tick < foundation
    return {
        "marine_radius_proxy": MARINE_RADIUS_PROXY,
        "first_wave_sight": first_wave_seen,
        "through_loop": cutoff,
        "marine_site_overlaps": list(overlaps.values()),
    }


def score_pressure(attempt, cutoff):
    result = pressure_evidence(attempt, cutoff)
    if (approaches := terran_approaches(attempt, cutoff)) is not None:
        result["terran_main_approaches"] = approaches
    overlap = (
        terran_depot_overlap(attempt, cutoff, result.get("first_wave_sight"))
        if attempt[3]
        else None
    )
    if overlap is not None:
        result["terran_precontact_depot_overlap"] = overlap
    return result


def outcome(attempt, cutoff):
    evidence, report, game, tags = attempt
    guest = report["guest"]
    frames = guest["study"]["frames"]
    orders = [
        {"tick": f["tick"], **c}
        for f in frames
        if f["tick"] < cutoff
        for c in f["commands"]
        if c["source"] == WALL_GUARD
    ]
    casualties = {}
    for name in ("host", "guest"):
        side = report[name]
        killed = [
            {
                "loop": tick,
                "kind": kind,
                "point": [x, y],
                "killer": killer,
                "structure": structure,
            }
            for tick, slot, kind, x, y, killer, structure in game["kills"]
            if slot == side["player_id"] and tick <= cutoff
        ]
        casualties[name] = {
            "enemy_credited_worker_deaths": sum(
                k["kind"] == WORKER[side["race"]] for k in killed
            ),
            "enemy_credited_deaths": killed,
        }
    pressure = score_pressure(attempt, cutoff)
    return {
        **evidence,
        "pressure": pressure,
        "wall": guest["stats"].get("wall"),
        "accepted_guard_orders": [c for c in orders if c["code"] == 1],
        "rejected_guard_orders": [c for c in orders if c["code"] != 1],
        "depot_orders": [
            {"tick": f["tick"], **c}
            for f in frames
            if f["tick"] < cutoff
            for c in f["commands"]
            if c["ability"] in DEPOT_TOGGLE
        ],
        "first_attack_on_host_start": next(
            (
                {"tick": f["tick"], **c}
                for f in frames
                if f["tick"] < cutoff
                for c in f["commands"]
                if c["code"] == 1
                and c["source"] == ARMY
                and c["ability"] in ATTACK
                and c.get("point") == evidence["starts"]["host"]["home"]
            ),
            None,
        ),
        "first_wave_seen": pressure["first_wave_sight"],
        "first_wave_alive": next(
            (
                sum(tag in tags for tag in own_units(frame))
                for frame in reversed(report["host"]["study"]["frames"])
                if frame["tick"] == cutoff and frame.get("units") is not None
            ),
            None,
        ),
        "casualties": casualties,
    }


def comparison(baseline, candidate, cutoff):
    return {
        "through_loop": cutoff,
        "mining": {
            side: mining([baseline[1][side], candidate[1][side]], cutoff)
            for side in ("host", "guest")
        },
        "first_differences_through_launch": {
            side: first_differences(
                baseline[1][side],
                candidate[1][side],
                baseline[0]["launch"]["tick"],
            )
            for side in ("host", "guest")
        },
        "baseline": outcome(baseline, cutoff),
        "candidate": outcome(candidate, cutoff),
    }


def attempt_totals(row):
    losses = row["casualties"]["guest"]
    mobile = sum(not k["structure"] for k in losses["enemy_credited_deaths"])
    workers = losses["enemy_credited_worker_deaths"]
    study = row["pressure"]
    routes = study["routes_before_wave_sight"]
    lines = study["mineral_lines_at_wave_sight"]
    totals = {
        "worker_losses": workers,
        "mobile_nonworker_losses": mobile - workers,
        "structure_losses": len(losses["enemy_credited_deaths"]) - mobile,
        "guard_orders": len(row["accepted_guard_orders"]),
        "first_wave_seen": study["first_wave_sight"],
        "pre_wave_first_departure": routes[0]["loop"] if routes else None,
        "pre_wave_initial_sent": (
            sum(r["loop"] == routes[0]["loop"] for r in routes) if routes else 0
        ),
        "pre_wave_sent": len(routes),
        "before_any_enemy_sight_sent": sum(
            r["before_first_enemy_sight"] for r in routes
        ),
        "mineral_lines_at_wave_sight": len(lines) if lines is not None else None,
    }
    exchange = study.get("first_wave_exchange")
    for radius, entries in study.get("terran_main_approaches", {}).items():
        totals[f"first_wave_within_{radius}_of_main"] = len(entries)
    if overlap := study.get("terran_precontact_depot_overlap"):
        rows = overlap["marine_site_overlaps"]
        observed = overlap["first_wave_sight"] is not None
        totals["marines_first_seen_overlapping_depot_before_wave_sight"] = (
            len({r["tag"] for r in rows if r["first_observed"] == r["first_overlap"]})
            if observed
            else None
        )
        totals["marine_depot_overlap_samples_before_wave_sight"] = (
            sum(r["observed_samples"] for r in rows) if observed else None
        )
    if exchange is not None:
        totals["first_wave_kills"] = sum(exchange["killed_by_type"].values())
        totals["first_wave_losses"] = sum(exchange["lost_to_type"].values())
    wave = study["first_wave_routes"]
    if wave is not None:
        returns = wave["return_orders"]
        first_return = returns[0]["loop"] if returns else None
        totals.update(
            first_wave_first_return=first_return,
            first_wave_return_ordered=len(wave["return_ordered_tags"]),
            first_wave_observed_back=len(wave["observed_back_at_host_start"]),
            first_wave_first_arrival=wave["first_arrival_loop"],
            first_wave_arrived=len(wave["arrivals"]),
            first_wave_arrived_before_return=sum(
                first_return is None or r["loop"] <= first_return
                for r in wave["arrivals"].values()
            ),
            **{
                f"first_wave_return_{scope}": int(wave["return_scope"] == scope)
                for scope in ("none", "partial", "whole")
            },
        )
    for site in ("main", "expansion"):
        local = [
            line["local_defenders"] for line in lines or [] if line["site"] == site
        ]
        totals[f"{site}_defenders_at_wave_sight"] = (
            len(
                {
                    u["tag"]
                    for group in local
                    for u in group
                    if not u["ordered_toward_enemy_start"]
                }
            )
            if local
            else None
        )
    for arm, side in (("attacker", "host"), ("defender", "guest")):
        economy = study["economy"][side]
        for metric in (
            "workers_at_wave_sight",
            "workers_at_cutoff",
            "worker_deaths_since_wave_sight",
        ):
            entries = economy[metric]
            totals[f"{arm}_{metric}"] = len(entries) if entries is not None else None
        for metric in ("collected_minerals", "collected_vespene"):
            totals[f"{arm}_{metric}"] = economy[metric]
        halls = economy["town_halls"]
        totals[f"{arm}_completed_halls_at_cutoff"] = sum(
            h["finished"] is not None and h["removed"] is None for h in halls
        )
        totals[f"{arm}_completed_halls_lost"] = sum(
            h["finished"] is not None and h["removed"] is not None for h in halls
        )
        totals[f"{arm}_unfinished_halls_removed"] = sum(
            h["finished"] is None and h["removed"] is not None for h in halls
        )
    deaths = study["economy"]["guest"]["worker_deaths_since_wave_sight"]
    totals["defender_worker_deaths_credited_to_wave"] = (
        sum(d["killed_by_first_wave"] for d in deaths)
        if deaths is not None
        and all(d["killed_by_first_wave"] is not None for d in deaths)
        else None
    )
    return totals


def defender_totals(attempt, cutoff):
    return attempt_totals(outcome(attempt, cutoff))


def matched_results(attempts):
    """Give each shared start or wave equal weight, including opposite spawns."""
    unique = {}
    for row in attempts:
        if "totals" in row:
            unique.setdefault((row["arm"], row["replay_sha256"]), row)
    result = {}
    for label in ("spawn", "launch", "complete"):
        groups = defaultdict(lambda: {"baseline": [], "candidate": []})
        for row in unique.values():
            wave = row["launch"]
            if label == "spawn":
                wave = None
            elif label == "launch":
                wave = [wave[k] for k in ("tick", "live_lings", "ordered_lings")]
            key = match_key({**row, "launch": wave})
            groups[key][row["arm"]].append(row)
        shared = [g for g in groups.values() if g["baseline"] and g["candidate"]]
        summary = {"matched_groups": len(shared), "all_groups": len(groups)}
        arms = ("baseline", "candidate")
        metrics = dict.fromkeys(
            metric
            for g in shared
            for arm in arms
            for r in g[arm]
            for metric in r["totals"]
        )
        summary.update(
            {arm: {"games": sum(len(g[arm]) for g in shared)} for arm in arms}
        )
        for metric in metrics:
            values = [
                [
                    [
                        r["totals"][metric]
                        for r in g[arm]
                        if r["totals"].get(metric) is not None
                    ]
                    for arm in arms
                ]
                for g in shared
            ]
            available = [pair for pair in values if all(pair)]
            summary.setdefault("metric_coverage", {})[metric] = {
                "groups": len(available),
                **{
                    arm: sum(len(pair[i]) for pair in available)
                    for i, arm in enumerate(arms)
                },
            }
            for i, arm in enumerate(arms):
                summary[arm][metric] = (
                    mean(mean(pair[i]) for pair in available) if available else None
                )
        result[label] = summary
    return result


def review_layouts(attempts, matchup, reference, through, *, participant="guest"):
    """Grade each capture, even when launch drift prevents a pair."""
    games = []
    for receipt in attempts:
        if "replay" not in receipt:
            continue
        path = Path(receipt["replay"]).with_suffix(".json")
        game = practice_side(
            path, receipt["replay_sha256"], matchup, participant=participant
        )
        games.append(
            dict(game, arm=receipt["arm"], attempt=receipt["attempt"], profile=matchup)
        )
    if not games:
        return None
    return compare_practice(games, reference, until=min(OPEN, through))


def participants(candidate, opponent, vary_attacker):
    """Return the attacking host and defending guest in engine order."""
    return (candidate, opponent) if vary_attacker else (opponent, candidate)


def compare(args, level):
    pinned = {
        name: sha256(path)
        for name, path in (
            ("opponent", args.opponent),
            ("baseline", args.baseline),
            ("candidate", args.candidate),
            ("map", level),
        )
    }
    seen = {"baseline": {}, "candidate": {}}
    log = []

    def load(arm, receipt, report):
        host, guest = participants(pinned[arm], pinned["opponent"], args.vary_attacker)
        return read_attempt(
            report,
            receipt.with_suffix(".SC2Replay"),
            {**pinned, "opponent": host, "defender": guest},
            args.seed,
            args.race,
            args.until,
            rush_goal=args.rush_goal,
        )

    selected = None
    for index in range(1, args.attempts + 1):
        for arm, other in (("baseline", "candidate"), ("candidate", "baseline")):
            receipt = args.out / arm / f"attempt-{index:02}.json"
            replay = receipt.with_suffix(".SC2Replay")
            if receipt.exists():
                report = json.loads(receipt.read_text())
            elif args.saved_only or replay.exists():
                continue
            else:
                if receipt.parent.is_symlink():
                    raise ValueError(
                        f"use --saved-only with linked receipts at {receipt.parent}"
                    )
                receipt.parent.mkdir(parents=True, exist_ok=True)
                host, guest = participants(
                    getattr(args, arm), args.opponent, args.vary_attacker
                )
                try:
                    report = native_duel.run_duel(
                        host,
                        level,
                        guest_binary=guest,
                        replay=replay,
                        host_race="Zerg",
                        guest_race=args.race,
                        seed=args.seed,
                        caps=CAPS,
                        loop_limit=args.until,
                        timeout=args.timeout,
                        study_from=STUDY_START,
                        host_twelve_pool=not args.rush_goal,
                        host_rush_goal=args.rush_goal,
                        guest_standard_opening=True,
                        **OPTIONS,
                    )
                except (
                    subprocess.TimeoutExpired,
                    subprocess.CalledProcessError,
                ) as exc:
                    log.append(
                        {"arm": arm, "attempt": index, "excluded": type(exc).__name__}
                    )
                    continue
                with receipt.open("x") as file:
                    json.dump(report, file)
            attempt = load(arm, receipt, report)
            reason = eligible(attempt, args.spawn, args.until)
            log.append({"arm": arm, "attempt": index, "excluded": reason, **attempt[0]})
            if reason in (None, "different defender spawn"):
                row = outcome(attempt, args.until)
                log[-1].update(pressure=row["pressure"], totals=attempt_totals(row))
            else:
                through = min(
                    args.until,
                    attempt[0]["native_end_loop"],
                    attempt[0]["replay_end_loop"],
                )
                log[-1]["pressure"] = score_pressure(attempt, through)
            if reason or selected is not None:
                continue
            key = match_key(attempt[0])
            if key in seen[other]:
                previous = seen[other][key]
                counterpart = load(other, previous, json.loads(previous.read_text()))
                if match_key(counterpart[0]) != key:
                    raise ValueError(f"saved match changed while pairing at {previous}")
                pair = {arm: attempt, other: counterpart}
                selected = comparison(pair["baseline"], pair["candidate"], args.until)
                if not args.saved_only:
                    return pinned, log, selected
            seen[arm].setdefault(key, receipt)
    return pinned, log, selected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "opponent", "out"):
        parser.add_argument(f"--{name}", type=Path, required=True)
    parser.add_argument("--map", required=True, help="SC2Map basename under arena/maps")
    parser.add_argument(
        "--rush-goal",
        action="store_true",
        help="Use the Zerg ladder rush goal on both attacking arms in place of the scripted 12 Pool.",
    )
    parser.add_argument(
        "--vary-attacker",
        action="store_true",
        help="Compare two 12 Pool attackers against a fixed defender. Race and spawn always describe the defender.",
    )
    parser.add_argument(
        "--reference", type=Path, help="Override the local pro layout index"
    )
    parser.add_argument(
        "--race", choices=("Protoss", "Terran", "Zerg"), default="Protoss"
    )
    parser.add_argument(
        "--spawn", nargs=2, type=float, required=True, metavar=("X", "Y")
    )
    parser.add_argument("--seed", type=int, default=5233450)
    parser.add_argument("--until", type=int, default=5104)
    parser.add_argument("--attempts", type=int, default=8)
    parser.add_argument("--timeout", type=int, default=150)
    parser.add_argument(
        "--saved-only", action="store_true", help="only read existing receipts"
    )
    args = parser.parse_args()
    if (
        args.attempts < 1
        or args.timeout < 1
        or not 0 < args.seed < 2**32
        or not STUDY_START < args.until < 2**32
        or args.until % STUDY_START
        or not all(map(math.isfinite, args.spawn))
    ):
        parser.error("invalid spawn, duel timing, attempt limit or seed")
    arena = Path(__file__).resolve().parents[3]
    args.out = args.out.resolve()
    if not args.out.is_relative_to(arena / "eval-loop/runtime/checks"):
        parser.error("the output folder must be under arena/eval-loop/runtime/checks")
    pinned, attempts, pair = compare(args, resolve_map(arena, args.map))
    matchup = args.race[0] + "vZ"
    reference = (
        args.reference or arena / "replay-review-867078a6/situations/layouts.json"
    )

    def grade(participant, played):
        try:
            return review_layouts(
                attempts, played, reference, args.until, participant=participant
            )
        except (OSError, KeyError, TypeError, ValueError) as exc:
            # Keep the duel and allow independent offline regrading of either side.
            print(
                "Pressure layout grading unavailable", participant, exc, file=sys.stderr
            )
            return {"error": str(exc), "reference": str(reference)}

    layouts = grade("guest", matchup)
    attacker_layouts = grade("host", "Zv" + args.race[0])
    print(
        json.dumps(
            {
                "map": args.map,
                "seed": args.seed,
                "race": args.race,
                "matchup": matchup,
                "varied_side": "attacker" if args.vary_attacker else "defender",
                "attacker_policy": "rush_goal" if args.rush_goal else "twelve_pool",
                "attacker_layouts": attacker_layouts,
                "defender_spawn": args.spawn,
                "caps": CAPS,
                "requested_cutoff": args.until,
                "input_sha256": pinned,
                "attempts": attempts,
                "matched_results": matched_results(attempts),
                "layouts": layouts,
                "pair": pair,
            },
            indent=2,
        )
    )
    if pair is None:
        print(
            "No pair matched both starts and the confirmed opening attack.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
