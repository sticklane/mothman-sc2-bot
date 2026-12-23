"""Audit a native duel against the ZvP 12 Pool Ling Flood build.

Times are SC2 game loops. A null milestone means the named source did not
establish it. Egg starts can be assigned a product only after its birth.
"""

import argparse
import json
from collections import Counter
from pathlib import Path

from clips import hallucinated
from native_match_review import RACES, RESULTS
from native_opening import sha256
from play_review import FPS, clean, parse

MIN_SECONDS = 95
MIN_LINGS = 10
MIN_TICK = round(MIN_SECONDS * FPS)
LING_FORMS = {"Zergling", "ZerglingBurrowed"}
LARVA_PRODUCTS = {"Drone", "Overlord", "Zergling"}


def verify_duel(duel, game):
    host, guest = duel["host"], duel["guest"]
    if (
        {host["player_id"], guest["player_id"]} != {1, 2}
        or host["binary_sha256"] != duel["binary_sha256"]
        or any(
            actor[key] != duel[key]
            for actor in (host, guest)
            for key in ("replay_path", "replay_sha256", "map_sha256", "map", "seed")
        )
    ):
        raise ValueError("inconsistent native duel identity")
    for mode, actor, other in (("host", host, guest), ("join", guest, host)):
        side, end = actor["player_id"], actor["end_tick"]
        race = RACES[game["bases"][str(side)][0]]
        if (
            type(side) is not int
            or actor["mode"] != mode
            or actor["race"] != race
            or actor["requested"] not in ("Random", race)
            or actor["opponent"] != other["race"]
            or actor["opponent_binary_sha256"] != other["binary_sha256"]
            or end != game["end"]
        ):
            raise ValueError("native duel participant differs from replay")
        outcome = actor["result"]
        if outcome == "Limit":
            if other["result"] != "Limit" or end != actor["loop_limit"]:
                raise ValueError("incomplete native duel")
        elif outcome not in RESULTS or RESULTS[outcome] != [
            game["result"][side - 1],
            game["result"][2 - side],
        ]:
            raise ValueError("native duel result differs from replay")


def tracker_evidence(events, side, end):
    """Bind finished larva products to observed starts using full creator tags."""
    units, eggs, births, gas_samples = {}, {}, [], []
    ling_changes = Counter()
    for event in events:
        tick = event["_gameloop"]
        if tick > end:
            break
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SPlayerStatsEvent" and event["m_playerId"] == side:
            gas_samples.append(
                (tick, event["m_stats"]["m_scoreValueVespeneCollectionRate"])
            )
        if "m_unitTagIndex" not in event:
            continue
        tag = (event["m_unitTagIndex"], event["m_unitTagRecycle"])
        previous = units.get(tag)
        owner, name = previous or (None, None)
        if kind in ("SUnitBornEvent", "SUnitInitEvent"):
            if hallucinated(event):
                continue
            owner, name = event["m_controlPlayerId"], clean(event["m_unitTypeName"])
            if kind == "SUnitBornEvent" and tick and owner == side:
                creator = (
                    event.get("m_creatorUnitTagIndex"),
                    event.get("m_creatorUnitTagRecycle"),
                )
                if name in LARVA_PRODUCTS or name == "Queen":
                    start = eggs.get(creator) if name in LARVA_PRODUCTS else None
                    births.append({"unit": name, "start": start, "born": tick})
        elif kind == "SUnitTypeChangeEvent" and previous:
            name = clean(event["m_unitTypeName"])
            if previous == (side, "Larva") and name == "Egg":
                eggs[tag] = tick
        elif kind == "SUnitOwnerChangeEvent" and previous:
            owner = event["m_controlPlayerId"]
        elif kind == "SUnitDiedEvent" and previous:
            del units[tag]
            owner, name = None, None
        else:
            continue
        if owner is not None:
            units[tag] = owner, name
        was_ling = bool(previous and previous[0] == side and previous[1] in LING_FORMS)
        is_ling = owner == side and name in LING_FORMS
        if is_ling != was_ling:
            ling_changes[tick] += int(is_ling) - int(was_ling)
    return births, ling_changes, gas_samples


def launch_review(stats, changes, end):
    launch = stats.get("cheese_launch")
    tick = None
    if launch is not None:
        if not isinstance(launch, dict) or any(
            type(launch.get(key)) is not int
            for key in ("tick", "live_lings", "ordered_lings")
        ):
            raise ValueError("invalid cheese_launch receipt")
        tick = launch["tick"]
        if (
            not 0 <= tick <= end
            or not 0 < launch["ordered_lings"] <= launch["live_lings"]
        ):
            raise ValueError("cheese_launch receipt is out of range")

    eligible = replay_live = None
    live = 0
    for t in sorted(set(changes) | {MIN_TICK, tick if tick is not None else end}):
        if t > end:
            break
        live += changes.get(t, 0)
        if t >= MIN_TICK and live >= MIN_LINGS and eligible is None:
            eligible = t
        if t == tick:
            replay_live = live

    if launch is None:
        status = "not_dispatched" if "cheese_launch" in stats else "unknown"
        checks = None
    else:
        checks = {
            "time_met": tick >= MIN_TICK,
            "live_lings_met": launch["live_lings"] >= MIN_LINGS,
            "replay_agrees": launch["live_lings"] == replay_live,
        }
        status = "pass" if all(checks.values()) else "fail"
    return {
        "status": status,
        "minimum_seconds": MIN_SECONDS,
        "minimum_tick": MIN_TICK,
        "minimum_live_lings": MIN_LINGS,
        "replay_first_eligible_tick": eligible,
        "replay_live_lings_at_launch": replay_live,
        "receipt": launch,
        "checks": checks,
    }


def structure_timeline(game, side, *names):
    return [
        {"start": start, "complete": done, "death": death, "xy": [x, y]}
        for start, owner, name, x, y, done, death, _ in game["buildings"]
        if owner == side and name in names and 0 < start <= game["end"]
    ]


def review(duel, *, player="host"):
    actor = duel[player]
    if actor["race"] != "Zerg":
        raise ValueError(f"expected Zerg in the {player} slot")
    path = Path(duel["replay_path"])
    if sha256(path) != duel["replay_sha256"]:
        raise ValueError("replay hash differs from the native duel")
    events = []
    game = parse(path, on_tracker_event=events.append)
    verify_duel(duel, game)
    side, end = actor["player_id"], game["end"]
    stats = actor["stats"]
    births, ling_changes, gas_samples = tracker_evidence(events, side, end)
    pools = structure_timeline(game, side, "SpawningPool")
    pool_order = stats.get("pool_order")
    pool_checks = None
    if pool_order is not None:
        if (
            not isinstance(pool_order, dict)
            or any(
                type(pool_order.get(key)) is not int or pool_order[key] < 0
                for key in ("tick", "food_used", "live_drones")
            )
            or pool_order["tick"] > end
        ):
            raise ValueError("invalid pool_order receipt")
        pool_checks = {
            "at_12_supply": pool_order["food_used"] == 12,
            "replay_started_after_order": bool(
                pools and pools[0]["start"] >= pool_order["tick"]
            ),
        }

    # Report inferred starts only for eggs whose product was seen in the replay.
    drones_and_overlords = sorted(
        (row for row in births if row["unit"] in ("Drone", "Overlord")),
        key=lambda row: (row["start"] is None, row["start"] or row["born"]),
    )
    ling_births = [row for row in births if row["unit"] == "Zergling"]
    speed_complete = next(
        (
            t
            for t, p, name in game["upgrades"]
            if p == side and 0 < t <= end and name.casefold() == "zerglingmovementspeed"
        ),
        None,
    )
    deaths = {
        label: [
            {
                "tick": tick,
                "unit": unit,
                "attacker": attacker or None,
                "structure": building,
            }
            for tick, owner, unit, _, _, attacker, building in game["kills"]
            if owner == victim and tick <= end
        ]
        for label, victim in (("zerg", side), ("opponent", 3 - side))
    }
    return {
        "build": "zvp-12pool-ling-flood" if actor.get("twelve_pool") is True else None,
        "opening_exit": actor.get("opening_exit"),
        "cap_released": actor.get("worker_cap_release"),
        "rejected": stats.get("rejected"),
        "delayed_errors": stats.get("delayed_errors"),
        "start": game["bases"][str(side)],
        "player": player,
        "player_id": side,
        "opponent": actor["opponent"],
        "result": actor["result"],
        "binary_sha256": actor["binary_sha256"],
        "replay_sha256": duel["replay_sha256"],
        "replay_map": game["map"],
        "patch": game["patch"],
        "seed": duel["seed"],
        "ticks_per_second": FPS,
        "through_tick": end,
        "pool": {"structures": pools, "receipt": pool_order, "checks": pool_checks},
        "drone_overlord_production": drones_and_overlords,
        "hatchery_expansions": structure_timeline(game, side, "Hatchery"),
        "first_ten_lings": ling_births[:MIN_LINGS],
        "lings_born_through_cutoff": len(ling_births),
        "gas": {
            "extractors": structure_timeline(game, side, "Extractor", "ExtractorRich"),
            "first_positive_tracker_sample": next(
                (t for t, rate in gas_samples if rate > 0), None
            ),
            "tracker_samples": len(gas_samples),
            "first_vespene_observed_by_bot": stats.get("first_gas_income"),
        },
        "queens": [row for row in births if row["unit"] == "Queen"],
        "metabolic_boost": {
            "order_tick": stats.get("speed_order"),
            "bot_completion_tick": stats.get("speed_complete"),
            "replay_completion_tick": speed_complete,
        },
        "launch": launch_review(stats, ling_changes, end),
        "enemy_credited_deaths": deaths,
    }


def require_launch(report):
    """Strict gate for ordinary attack runs. Pressure drills check exits separately."""
    pool = report["pool"]
    checks = pool["checks"]
    if (
        report["build"] != "zvp-12pool-ling-flood"
        or report["opponent"] != "Protoss"
        or report["rejected"] != {}
        or report["delayed_errors"] != {}
        or not checks
        or not all(checks.values())
        or pool["receipt"]["live_drones"] != 12
        or report["launch"]["status"] != "pass"
    ):
        raise ValueError("expected a clean ZvP launch from a verified 12-supply pool")
    # A completed egg is evidence of when the corresponding unit was paid for.
    # It cannot exclude all possible cancelled production.
    first = pool["structures"][0]
    if any(
        row["start"] is None or row["start"] < first["start"]
        for row in report["drone_overlord_production"]
        if row["born"] <= report["launch"]["receipt"]["tick"]
    ):
        raise ValueError("unverified pool-first production order")
    if (
        first["complete"] is None
        or any(
            row["start"] is None or row["start"] < first["complete"]
            for row in report["first_ten_lings"]
        )
        or len(report["first_ten_lings"]) != MIN_LINGS
    ):
        raise ValueError(
            "cannot trace the first ten Zerglings to eggs after pool completion"
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path, help="JSON output from native_duel.py")
    parser.add_argument("--player", choices=("host", "guest"), default="host")
    parser.add_argument(
        "--require-launch",
        action="store_true",
        help="fail if the replay and bot do not establish an opening and launch",
    )
    args = parser.parse_args()
    try:
        report = review(json.loads(args.report.read_text()), player=args.player)
        print(json.dumps(report, indent=2))
        if args.require_launch:
            require_launch(report)
    except (KeyError, TypeError, ValueError, OSError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
