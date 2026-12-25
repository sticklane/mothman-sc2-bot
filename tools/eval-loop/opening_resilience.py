"""Interrupt a real opening and verify recovery from SC2 tracker events."""

import argparse
import json
from concurrent.futures import ThreadPoolExecutor
from itertools import pairwise
from pathlib import Path

from assault_study import frames, replay, score
from clips import _streams
from defender_timing import compare_timing
from formation_trial import release_caps
from native_match import resolve_map, run_match, validate_loss_trace
from native_opening import sha256
from recovery_composition import compare_composition

RACES = {"T": "Terran", "P": "Protoss", "Z": "Zerg", "X": "Random"}
RUSH_UNITS = {"Terran": 48, "Protoss": 73, "Zerg": 105}
# Unit IDs are from the observation. Tracker events carry names.
UNITS = {
    "Terran": (21, "Barracks", 45, "SCV", {"Marine", "Reaper", "Marauder"}),
    "Protoss": (62, "Gateway", 84, "Probe", {"Zealot", "Stalker", "Adept"}),
    "Zerg": (89, "SpawningPool", 104, "Drone", {"Zergling"}),
}
# Tech buildings enable these units but do not train them directly.
TECH = {
    "Protoss": (72, "CyberneticsCore", {"Stalker", "Adept"}),
    "Zerg": (89, "SpawningPool", {"Zergling", "Queen"}),
}
PROFILES = [code + suffix for suffix in ("", "R") for code in RACES]
MINUTE = 1344
# Synthetic arrivals at the main, around the opening defender's birth.
ATTACKS = {
    "reaper": (2192, 49, 1),
    "two-reapers": (2368, 49, 2),
    "lings": (2184, 105, 4),
    "zealot": (2224, 73, 1),
}


def arrival(attack):
    if not attack:
        return None
    tick, kind, count = ATTACKS[attack]
    return [
        {"tick": tick, "kind": kind, "count": count, "dx": 5, "dy": 2, "ally": False}
    ]


def same_attack(game, waves):
    if not waves:
        return "siege" not in game
    setup = game.get("siege", {})
    return setup.get("waves") == waves and not any(
        setup.get(k)
        for k in (
            "steady",
            "at_opponent",
            "avoid_blocked_sites",
            "reserve",
            "recall",
            "shelter",
        )
    )


def fault(race, case, tick):
    site, _, worker, _, _ = UNITS[race]
    if case == "tech" and race in TECH:
        return {"tick": tick, "kind": TECH[race][0], "count": 1}
    if case == "workers":
        return {"tick": tick, "kind": worker, "count": 3}
    if case == "site" or (case == "builder" and race == "Terran"):
        return {"tick": tick, "kind": site, "count": 1, "builder": case == "builder"}
    raise ValueError(f"unsupported loss {case} for {race}")


def verify_prefix(quiet, disturbed, tick):
    for key in (
        "race",
        "requested",
        "rush_goal",
        "seed",
        "map_sha256",
        "player_id",
        "opponent",
        "difficulty",
        "caps",
        "gas",
        "expand",
        "wait_for_support",
        "loop_limit",
        "siege",
    ):
        if quiet.get(key) != disturbed.get(key):
            raise ValueError(f"different {key}")
    if ("support_tech" in quiet) != ("support_tech" in disturbed):
        raise ValueError("different support policy")
    for record in (quiet, disturbed):
        if record["study"]["start"] != 4 or record["end_tick"] <= tick + 4:
            raise ValueError("missing opening or loss observation")
    for a, b in zip(*(frames(d, allow_terminal=True) for d in (quiet, disturbed))):
        if a["tick"] > tick:
            break
        if any(a.get(k) != b.get(k) for k in ("digest", "units", "commands")):
            raise ValueError(f"divergence before intervention at {a['tick']}")


def tracker(path):
    with _streams(path) as (archive, _, protocol):
        data = archive.read_file("replay.tracker.events")
        for event in protocol.decode_replay_tracker_events(data):
            if "m_unitTagIndex" not in event:
                continue
            tag = protocol.unit_tag(event["m_unitTagIndex"], event["m_unitTagRecycle"])
            yield (
                event["_gameloop"],
                event["_event"].split(".")[-1],
                tag,
                event.get("m_controlPlayerId"),
                event.get("m_unitTypeName", b"").decode(),
                protocol.unit_tag(
                    event["m_creatorUnitTagIndex"], event["m_creatorUnitTagRecycle"]
                )
                if event.get("m_creatorUnitTagIndex") is not None
                else None,
            )


def milestones(events, player, race, case, receipt):
    """Count completions and births. A replacement must have a new tag."""
    _, site, _, worker, army = UNITS[race]
    if case == "tech":
        _, site, army = TECH[race]
    rebuild = case in ("site", "tech")
    tick = receipt["tick"]
    # Live tags include a namespace above the tracker index and recycle bits.
    lost = {u["tag"] & 0xFFFFFFFF for u in receipt["targets"]}
    foundation = receipt.get("foundation", {}).get("tag", 0) & 0xFFFFFFFF
    names = {}
    replacements = {}
    complete = {}
    existing = set()
    new_workers = set()
    deaths = set()
    checked = False
    start = ready = born = None
    for loop, event, tag, owner, name, creator in events:
        if loop > tick and not checked:
            checked = True
            if (
                case == "tech"
                and race == "Zerg"
                and not any(names.get(t) == "RoachWarren" for t in existing)
            ):
                raise ValueError("expected a completed Roach Warren before the loss")
            expected = site if rebuild else worker
            if not all(names.get(t) == expected for t in lost) or (
                case == "builder" and names.get(foundation) != site
            ):
                raise ValueError("replay target does not match loss receipt")
        if event in ("SUnitBornEvent", "SUnitInitEvent") and owner == player:
            names[tag] = name
            if event == "SUnitBornEvent" and name == worker and loop > tick:
                new_workers.add(tag)
            if (
                event == "SUnitInitEvent"
                and name == site
                and (
                    (rebuild and loop > tick and tag not in lost)
                    or (case == "builder" and tag == foundation)
                )
            ):
                replacements[tag] = loop
                if start is None:
                    start = loop
            if (
                loop > tick
                and event == "SUnitBornEvent"
                and name in army
                and born is None
                and (
                    case == "workers"
                    or creator in complete
                    or ((race == "Zerg" or case == "tech") and complete)
                )
            ):
                if case != "workers":
                    # A prerequisite enables the birth but need not be its creator.
                    source = (
                        creator
                        if creator in complete
                        else min(complete, key=complete.get)
                    )
                    start, ready = replacements[source], complete[source]
                born = loop
        elif event == "SUnitDiedEvent":
            existing.discard(tag)
            complete.pop(tag, None)
            if tag in lost and tick < loop <= receipt["verified_tick"]:
                deaths.add(tag)
        elif event == "SUnitDoneEvent" and loop <= tick:
            existing.add(tag)
        elif event == "SUnitDoneEvent" and loop > tick and tag in replacements:
            complete[tag] = loop
            if ready is None:
                start = replacements[tag]
                ready = loop
        if (
            case == "workers"
            and deaths == lost
            and ready is None
            and len(new_workers) >= len(lost)
        ):
            ready = loop
    if deaths != lost:
        raise ValueError("tracker did not confirm the injected deaths")
    return start, ready, born


def worker_recovery(samples, receipt, third_birth):
    # A Drone disappears from the roster when construction starts, even though
    # its tracker death can be deferred until the structure finishes.
    tick = receipt["tick"]

    def live(frame):
        return {
            u[0]
            for u in frame["units"]
            if not u[1] and u[2] == receipt["kind"] and u[5] > 0
        }

    before = live(samples[tick // 4])
    lost = {u["tag"] for u in receipt["targets"]}
    if not lost <= before or lost & live(samples[receipt["verified_tick"] // 4]):
        raise ValueError("worker loss differs from observed roster")
    if third_birth is None:
        return None
    return next(
        (
            f["tick"]
            for f in samples
            if f["tick"] >= third_birth and len(live(f)) >= len(before)
        ),
        None,
    )


def sites_at(game, tick):
    kind = UNITS[game["race"]][0]
    if tick >= game["end_tick"]:
        raise ValueError("control ended before second intervention")
    frame = game["study"]["frames"][tick // 4]
    return {u[0] for u in frame["units"] if not u[1] and u[2] == kind and u[5] > 0}


def repeat_losses(single, tick):
    # A rush may already have several producers. Remove all observed sites
    # so that a surviving parallel producer cannot mask a failure to rebuild.
    second = tick + MINUTE // 2
    count = len(sites_at(single, second))
    if not count:
        raise ValueError("no production site to interrupt a second time")
    return [
        fault(single["race"], "site", tick),
        {**fault(single["race"], "site", second), "count": count},
    ]


def verify_repeat(single, game, events, tick):
    losses = repeat_losses(single, tick)
    validate_loss_trace(single, losses[:1])
    validate_loss_trace(game, losses)
    first, last = game["losses"]
    verify_prefix(single, game, last["tick"])
    if first != single["losses"][0]:
        raise ValueError("different first intervention")
    # Require the replay to confirm both sets of deaths, including a new
    # foundation started after the first loss and hit by the second.
    race, player = game["race"], game["player_id"]
    milestones(events, player, race, "site", first)
    targets = {t["tag"] for t in last["targets"]}
    if targets != sites_at(single, last["tick"]):
        raise ValueError("second intervention missed a production site")
    tracker_tags = {t & 0xFFFFFFFF for t in targets}
    if not any(
        tick < loop <= last["tick"]
        and event == "SUnitInitEvent"
        and owner == player
        and name == UNITS[race][1]
        and tag in tracker_tags
        for loop, event, tag, owner, name, _ in events
    ):
        raise ValueError("second loss did not include a new foundation")
    return milestones(events, player, race, "site", last)


def mining(games, tick):
    # The SC2 score is cumulative and saved only at the end. A later
    # game's final income cannot stand in for an earlier shared checkpoint.
    def collected(game, resource):
        score = game.get("score")
        if (
            game["end_tick"] == tick
            and score
            and score.get("player_id") == game["player_id"]
        ):
            return score.get(f"collected_{resource}")
        return None

    result = {}
    for resource in ("minerals", "vespene"):
        totals = [collected(g, resource) for g in games]
        result[resource] = {
            "collected": totals,
            "shortfall_vs_previous": [
                before - after if before is not None and after is not None else None
                for before, after in pairwise(totals)
            ],
        }
    return result


def common_checkpoint(games):
    checkpoints = [
        {c["tick"]: c for c in g["checkpoints"] if c["tick"] <= g["end_tick"]}
        for g in games
    ]
    tick = max(set.intersection(*(set(c) for c in checkpoints)))
    return {
        "comparison_tick": tick,
        "supply": [c[tick]["used"] for c in checkpoints],
        "workers": [c[tick]["workers"] for c in checkpoints],
        "hidden_workers": [c[tick].get("hidden_workers") for c in checkpoints],
        "army_units": [c[tick].get("army") for c in checkpoints],
        "army_composition": compare_composition(games, tick),
        "mining": mining(games, tick),
        "end_ticks": [g["end_tick"] for g in games],
        "results": [g["result"] for g in games],
    }


def combat_outcome(game, until):
    # Only deaths attributed to the opponent. Debug removals are separate.
    kills = [k for k in replay(game)["kills"] if k[0] <= until]
    side = game["player_id"]
    return {"ours": score(kills, side), "enemy": score(kills, 3 - side)}


def rush_outcome(game):
    rush = game["rush"]
    outcome = rush["exit"]
    stop = "launched" if outcome and "launched" in outcome else "timed_out"
    tick = outcome[stop]["tick"] if outcome else game["end_tick"]
    kind = RUSH_UNITS[game["race"]]
    goal = rush["goal"]["wave_units"]
    # A timeout takes effect before that loop's orders. Count the final
    # observation at which a launch could still be accepted.
    counts = [
        (
            f["tick"],
            sum(1 for u in f["units"] if not u[1] and u[2] == kind and u[5] > 0),
        )
        for f in game["study"]["frames"]
        if f["tick"]
        and (f["tick"] < tick or (stop == "launched" and f["tick"] == tick))
    ]
    return {
        "exit": outcome,
        "goal": goal,
        "first_full_count_tick": next(
            (t for t, count in counts if count >= goal), None
        ),
        "last_count_tick": counts[-1][0] if counts else None,
        "last_count": counts[-1][1] if counts else None,
    }


def opening_result(games, recovered):
    # The rush controller records a launch only after SC2 accepts a wave
    # order. Replacing the facility can still leave too little time for it.
    result = {"production_recovered": recovered, "passed": recovered}
    if games[-1].get("rush_goal"):
        rush = [rush_outcome(g) for g in games]
        last = rush[-1]["exit"]
        result.update(rush=rush, passed=recovered and bool(last and "launched" in last))
    return result


def evaluate(quiet, game, path, case, tick, timeout, single=None):
    events = list(tracker(path))
    games = [quiet, game]
    if case == "repeat":
        verify_prefix(quiet, single, tick)
        start, ready, born = verify_repeat(single, game, events, tick)
        games.insert(1, single)
    else:
        verify_prefix(quiet, game, tick)
        validate_loss_trace(game, [fault(game["race"], case, tick)])
        start, ready, born = milestones(
            events, game["player_id"], game["race"], case, game["losses"][0]
        )
    receipt = game["losses"][-1]
    tick = receipt["tick"]
    if case in ("site", "repeat") and game["losses"][0]["targets"][0]["progress"] >= 1:
        raise ValueError("expected a loss during construction")
    if case == "tech" and receipt["targets"][0]["progress"] < 1:
        raise ValueError("expected a completed prerequisite")
    births = None
    if case == "workers":
        births = ready
        ready = worker_recovery(game["study"]["frames"], receipt, births)

    def seconds(value):
        return None if value is None else round(value / 22.4, 2)

    def delta(value):
        return None if value is None else seconds(value - tick)

    prior = quiet["stats"]["first_army"]
    checkpoint = common_checkpoint(games)
    return {
        "case": case,
        "race": game["race"],
        "opponent": game["opponent"],
        "map": game["map"],
        "seed": game["seed"],
        "quiet_sha256": quiet["binary_sha256"],
        "siege_sha256": game["binary_sha256"],
        "replay_sha256": game["replay_sha256"],
        "deadline_loops": timeout,
        "tick": tick,
        "intervention_ticks": [loss["tick"] for loss in game["losses"]],
        "waves": game.get("siege", {}).get("waves", []),
        "arms": ["quiet", "site", "repeat"] if case == "repeat" else ["quiet", case],
        **(
            {
                "single_replay_sha256": single["replay_sha256"],
                "first_target_tags": [t["tag"] for t in game["losses"][0]["targets"]],
            }
            if case == "repeat"
            else {}
        ),
        "target_tags": [t["tag"] for t in receipt["targets"]],
        "foundation_start_seconds": seconds(start),
        "recovered_after": delta(ready),
        "third_worker_birth_after": delta(births),
        "combat_birth_after": delta(born),
        "first_army_delay": seconds(game["stats"]["first_army"] - prior)
        if game["stats"]["first_army"] and prior and prior > game["losses"][0]["tick"]
        else None,
        "first_army_seconds": [seconds(m["stats"]["first_army"]) for m in games],
        "recovered_by_deadline": ready is not None and ready <= tick + timeout,
        "follow_on_by_deadline": born is not None and born <= tick + timeout,
        **opening_result(
            games, all(t is not None and t <= tick + timeout for t in (ready, born))
        ),
        "expansion_order_seconds": [
            seconds(m["stats"].get("expansion_order")) for m in games
        ],
        "expansion_complete_seconds": [
            seconds(m["stats"].get("expansion_complete")) for m in games
        ],
        **checkpoint,
        "combat": [combat_outcome(m, checkpoint["comparison_tick"]) for m in games],
        "defender_timing": compare_timing(
            games,
            [list(tracker(Path(m["replay_path"]))) for m in games[:-1]] + [events],
        ),
    }


def applicable_cases(quiet, cases, expected_draw=None):
    race = quiet["race"]
    if quiet["requested"] == "Random" and expected_draw and expected_draw != race:
        raise ValueError(f"Expected Random to draw {expected_draw}, got {race}")
    return [
        case
        for case in cases
        if (case != "builder" or race == "Terran") and (case != "tech" or race in TECH)
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "bin", type=Path, help="same-build directory containing matchplay and siege"
    )
    parser.add_argument("output", type=Path)
    parser.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    parser.add_argument("--profiles", nargs="+", choices=PROFILES, default=PROFILES)
    parser.add_argument(
        "--cases",
        nargs="+",
        choices=("site", "workers", "builder", "tech", "repeat"),
        default=["site", "workers", "builder"],
    )
    parser.add_argument(
        "--expect-draw",
        choices=list(UNITS),
        help="Fail if a Random opening draws another race, before skipping inapplicable losses",
    )
    parser.add_argument("--map", default="LeyLinesAIE_v3.SC2Map")
    parser.add_argument("--opponent", choices=list(UNITS), default="Terran")
    parser.add_argument("--seed", type=int, default=5232806)
    parser.add_argument("--tick", type=int, default=MINUTE)
    parser.add_argument(
        "--attack", choices=ATTACKS, help="Add the same attack at the main to every arm"
    )
    parser.add_argument(
        "--end-tick", type=int, default=6272, help="SC2 loop limit, default 4:40"
    )
    parser.add_argument(
        "--deadline", type=int, default=2 * MINUTE, help="loops after the loss"
    )
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    end = args.end_tick
    waves = arrival(args.attack)
    if end % 4 or (waves and waves[0]["tick"] + 4 >= end):
        parser.error("end tick must align to four loops and follow any attack")
    if args.jobs < 1:
        parser.error("jobs must be positive")
    if (
        args.tick < 4
        or args.tick % 4
        or args.deadline <= 0
        or args.tick + (MINUTE // 2 if "repeat" in args.cases else 0) + args.deadline
        >= end
    ):
        parser.error(
            "loss must follow a study frame and leave the full recovery window"
        )
    if args.expect_draw and not any(p.startswith("X") for p in args.profiles):
        parser.error("--expect-draw requires a Random profile")
    if len(set(args.profiles)) != len(args.profiles) or len(set(args.cases)) != len(
        args.cases
    ):
        parser.error("duplicate profiles or cases")
    level = resolve_map(args.arena, args.map)
    caps = list(map(int, release_caps()))

    def play(profile, case, losses=None):
        directory = args.output / f"{case}.{profile}"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / "game.json"
        binary = args.bin / ("siege" if losses or waves else "matchplay")
        race = RACES[profile[0]]
        rush = profile.endswith("R")
        support = not rush and race != "Zerg"
        if not path.exists():
            row = run_match(
                binary,
                level,
                race,
                args.seed,
                caps,
                args.opponent,
                3,
                end,
                timeout=250,
                gas=True,
                expand=True,
                support_tech=support,
                wait_for_support=not rush,
                rush_goal=rush,
                study_from=4,
                replay=directory / "game.SC2Replay",
                waves=waves,
                losses=losses,
            )
            path.write_text(json.dumps(row))
        row = json.loads(path.read_bytes())
        expected = {
            "requested": race,
            "seed": args.seed,
            "opponent": args.opponent,
            "caps": caps,
            "difficulty": 3,
            "loop_limit": end,
            "binary_sha256": sha256(binary),
            "map_sha256": sha256(level),
            "gas": True,
            "expand": True,
            "wait_for_support": not rush,
            "rush_goal": rush,
        }
        if (
            any(row.get(k, False) != v for k, v in expected.items())
            or ("support_tech" in row) != support
            or not same_attack(row, waves)
            or sha256(directory / "game.SC2Replay") != row["replay_sha256"]
        ):
            raise ValueError(f"stale drill settings or binary at {path}")
        validate_loss_trace(row, losses)
        row["replay_path"] = str(directory / "game.SC2Replay")
        return row, directory / "game.SC2Replay"

    def suite(profile):
        quiet, _ = play(profile, "quiet")
        rows = []
        for case in applicable_cases(quiet, args.cases, args.expect_draw):
            single = None
            if case == "repeat":
                single, _ = play(
                    profile, "site", [fault(quiet["race"], "site", args.tick)]
                )
                verify_prefix(quiet, single, args.tick)
                losses = repeat_losses(single, args.tick)
            else:
                losses = [fault(quiet["race"], case, args.tick)]
            game, path = play(profile, case, losses)
            result = evaluate(quiet, game, path, case, args.tick, args.deadline, single)
            rows.append({"profile": profile, **result})
        return rows

    with ThreadPoolExecutor(args.jobs) as pool:
        rows = [item for batch in pool.map(suite, args.profiles) for item in batch]
    if not rows:
        parser.error("no applicable cases")
    print(json.dumps(rows, indent=2))
    return int(any(not row["passed"] for row in rows))


if __name__ == "__main__":
    raise SystemExit(main())
