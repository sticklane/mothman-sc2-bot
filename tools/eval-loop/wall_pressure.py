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
from play_review import parse

CAPS = (540, 260, 900)
STUDY_START = 4
HALL = {"Zerg": 86, "Protoss": 59, "Terran": 18}
WORKER = {"Zerg": "Drone", "Protoss": "Probe", "Terran": "SCV"}
WALL_GUARD = 22  # matchplay operations/routes.rs
DEPOT_TOGGLE = {556, 558}
ARMY = 2
LING = 105
ATTACK = {23, 3674}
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


def read_attempt(report, replay, inputs, seed, race, cutoff):
    native_duel.validate(
        "\n".join(json.dumps(report[s]) for s in ("host", "guest")),
        "Zerg",
        race,
        CAPS,
        cutoff,
        OPTIONS,
        study_from=STUDY_START,
        host_twelve_pool=True,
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

    game = parse(replay)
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
    return {
        **evidence,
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
        "first_wave_seen": next(
            (
                f["tick"]
                for f in frames
                if f["tick"] <= cutoff
                and any(
                    tag in tags and status == 2
                    for tag, status in f.get("enemy_cells", [])
                )
            ),
            None,
        ),
        "first_wave_alive": sum(
            u[0] in tags and not u[1]
            for u in report["host"]["study"]["frames"][-1]["units"]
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


def defender_totals(attempt, cutoff):
    row = outcome(attempt, cutoff)
    losses = row["casualties"]["guest"]
    mobile = sum(not k["structure"] for k in losses["enemy_credited_deaths"])
    workers = losses["enemy_credited_worker_deaths"]
    return {
        "worker_losses": workers,
        "mobile_nonworker_losses": mobile - workers,
        "structure_losses": len(losses["enemy_credited_deaths"]) - mobile,
        "guard_orders": len(row["accepted_guard_orders"]),
    }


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
        for arm in ("baseline", "candidate"):
            summary[arm] = {"games": sum(len(g[arm]) for g in shared)}
            if shared:
                for metric in shared[0][arm][0]["totals"]:
                    summary[arm][metric] = mean(
                        mean(r["totals"][metric] for r in g[arm]) for g in shared
                    )
        result[label] = summary
    return result


def review_layouts(attempts, matchup, reference, through):
    """Grade every captured defender, even when launch drift prevents a pair."""
    games = []
    for receipt in attempts:
        if "replay" not in receipt:
            continue
        path = Path(receipt["replay"]).with_suffix(".json")
        game = practice_side(
            path, receipt["replay_sha256"], matchup, participant="guest"
        )
        games.append(
            dict(game, arm=receipt["arm"], attempt=receipt["attempt"], profile=matchup)
        )
    if not games:
        return None
    return compare_practice(games, reference, until=min(OPEN, through))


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
        return read_attempt(
            report,
            receipt.with_suffix(".SC2Replay"),
            {**pinned, "defender": pinned[arm]},
            args.seed,
            args.race,
            args.until,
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
                try:
                    report = native_duel.run_duel(
                        args.opponent,
                        level,
                        guest_binary=getattr(args, arm),
                        replay=replay,
                        host_race="Zerg",
                        guest_race=args.race,
                        seed=args.seed,
                        caps=CAPS,
                        loop_limit=args.until,
                        timeout=args.timeout,
                        study_from=STUDY_START,
                        host_twelve_pool=True,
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
                log[-1]["totals"] = defender_totals(attempt, args.until)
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
    try:
        layouts = review_layouts(attempts, matchup, reference, args.until)
    except (OSError, KeyError, TypeError, ValueError) as exc:
        # Keep the duel and allow offline regrading after repairing the index.
        layouts = {"error": str(exc), "reference": str(reference)}
        print("Pressure layout grading unavailable", exc, file=sys.stderr)
    print(
        json.dumps(
            {
                "map": args.map,
                "seed": args.seed,
                "race": args.race,
                "matchup": matchup,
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
            "No pair matched both starts and the confirmed 12 Pool launch.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
