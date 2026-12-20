"""Reproduce first-Zealot decisions on mirrored Acropolis openings."""

import argparse
import json
import math
import subprocess
import sys
from pathlib import Path


def validate_reinforcement(split, reinforce_at):
    if reinforce_at is not None and (
        not split
        or type(reinforce_at) is not int
        or (reinforce_at != 0 and (not 192 <= reinforce_at <= 448 or reinforce_at % 4))
    ):
        raise ValueError(
            "reinforce-at needs --split and a multiple of four from 192 to 448, or zero for no help"
        )


# SC2 spreads newly created Zerglings. Apply the same bound to every pack.
LING_SPREAD = 2.0


def cases(
    angle, post="gap", split=False, reinforce_at=None, follow_up=False, core_gap=2
):
    """Hold the wall constant and vary only the wave size and approach."""
    validate_reinforcement(split, reinforce_at)
    if type(core_gap) is not int or core_gap not in (0, 1, 2):
        raise ValueError("Core gap must be zero, one or two tiles")
    if follow_up and reinforce_at is None:
        raise ValueError(
            "follow-up needs a 30s split drill with --reinforce-at (zero for no help)"
        )
    duration = 448 if split else 352
    if reinforce_at is not None:
        duration = 672
    for side, sign, start in (
        ("south", 1, [142.5, 33.5]),
        ("north", -1, [33.5, 138.5]),
    ):
        wall = [
            ("pylon", 0, 0),
            ("gateway", -0.5, 4.5),
            ("gateway", 5.5, -0.5),
            # The half widths of a Pylon and a Core sum to 2.5 tiles.
            ("cybernetics-core", -2.5 - core_gap, -0.5),
            ("pylon", 4, 4),
            ("zealot", 1, 2) if post == "gap" else ("zealot", 1.5, -1),
        ]
        if not split:
            wall.append(("probe", 8, 4))
        for count in (4, 6):
            yield (
                start,
                {
                    "id": f"pool-{side}-{count}" + ("-split" if split else ""),
                    "our_race": "Protoss",
                    "enemy_race": "Zerg",
                    "category": "early-rush-defense",
                    "tier": "canonical",
                    "description": "Hold the first Pylon against a flank",
                    "max_loops": duration,
                    **(
                        {
                            "p2_raid_pairs": [
                                [40, -10 * sign, -1.5 * sign],
                                [248, -14 * sign, 2 * sign],
                                [488, -14 * sign, 2 * sign],
                            ]
                        }
                        if follow_up
                        else {}
                    ),
                    **({"p1_reinforce_loop": reinforce_at} if reinforce_at else {}),
                    "terrain": "open",
                    "use_main_base": False,
                    "allow_macro": True,
                    "p1_units": [[kind, 1, x * sign, y * sign] for kind, x, y in wall],
                    "p2_units": [
                        [
                            "zergling",
                            count - 2 if split else count,
                            -8 * sign,
                            (-3 if angle == "flank" else 3) * sign,
                        ]
                    ]
                    + ([["zergling", 2, 1.5 * sign, -3 * sign]] if split else []),
                    **(
                        {"p2_raid_secondary": "pylon", "home_workers": True}
                        if split
                        else {}
                    ),
                },
            )


def prepare(
    dest,
    angle,
    post="gap",
    raid_core=False,
    shields=None,
    core_hp=None,
    split=False,
    reinforce_at=None,
    follow_up=False,
    core_gap=2,
):
    starts, rows = {}, []
    for start, case in cases(angle, post, split, reinforce_at, follow_up, core_gap):
        starts[case["id"]] = start
        if shields is not None:
            case["p1_shields"] = {"zealot": shields}
        if core_hp is not None:
            # SC2 4.10 ignored a zero shield override on a completed Core.
            # Use one point and verify it in the first observation.
            case.setdefault("p1_shields", {})["cybernetics-core"] = 1
            case["p1_hp_pct"] = {"cybernetics-core": core_hp / 550}
        if raid_core or split:
            case["p2_raid_target"] = "cybernetics-core"
            case["description"] = "Intercept Zerglings attacking the Cybernetics Core"
        if split:
            case["description"] = "Protect the Core and Pylon while mining at home"
        rows.append(case)
    dest.mkdir(parents=True, exist_ok=True)
    (dest / "starts.json").write_text(json.dumps(starts))
    (dest / "cases.json").write_text(
        json.dumps({"schema_version": 3, "scenarios": rows})
    )


def split_metrics(row, case, packs, core, post, zealot, after, check):
    """Attribute each attack to its original pack, even if the groups merge."""
    raid = row["raid_orders"]
    second = raid.get("secondary", {})
    check(second.get("target") == "pylon", "missing Pylon raid")
    for pack, log, building in zip(packs, (raid, second), (core, post), strict=True):
        check(
            set(log.get("tags", [])) == pack
            and log.get("target_tag") == building["tag"]
            and isinstance(log.get("group_attack_loop"), int)
            and abs(log["group_attack_loop"] - row["start_loop"]) <= 4,
            "wrong pack, target or opening orders",
        )
        check(
            isinstance(log.get("final_hp_shield"), (int, float))
            and 0
            <= log["final_hp_shield"]
            <= building["hp_max"] + building["shield_max"],
            "missing or invalid final building health",
        )
    econ = raid.get("economy", {})
    check(
        econ.get("workers_start") == 8
        and econ.get("elapsed") == case["max_loops"]
        and row["end_loop"] - row["start_loop"] == case["max_loops"]
        and 0 <= econ["mined_at_8s"] <= econ["mined"]
        and 0 <= econ["mining_end"] <= econ["workers_end"],
        "wrong starting economy, income or trial duration",
    )
    remaining = {u["tag"] for u in after["p2"]}
    arrivals = case.get("p2_raid_pairs", [])
    pairs = raid.get("pairs", [])
    check(len(pairs) == len(arrivals), "wrong number of follow-up pairs")
    known = packs[0] | packs[1]
    at_checkpoint = set()
    for (elapsed, dx, dy), pair in zip(arrivals, pairs, strict=True):
        tags = set(pair["tags"])
        check(
            elapsed == pair["requested"] == pair["arrived"]
            and len(tags) == len(pair["tags"]) == len(pair["xy"]) == 2
            and not (tags & known)
            and all(
                math.hypot(x - row["arena_cx"] - dx, y - row["arena_cy"] - dy)
                <= LING_SPREAD
                for x, y in pair["xy"]
            ),
            "wrong follow-up timing, tags or placement",
        )
        known.update(tags)
        if elapsed <= after["loop"] - row["start_loop"]:
            at_checkpoint.update(tags)
    check(
        remaining <= packs[0] | packs[1] | at_checkpoint,
        "unknown attacker at checkpoint",
    )
    extra = {
        "core_attackers_at_8s": len(packs[0] & remaining),
        "pylon_attackers_at_8s": len(packs[1] & remaining),
        "pylon_intercept_loop": second["contact_loop"] - row["start_loop"]
        if "contact_loop" in second
        else None,
        "final_core_hp_shield": raid["final_hp_shield"],
        "core_lost_loop": raid.get("lost_at"),
        "first_pylon_lost_loop": second.get("lost_at"),
        "final_first_pylon_hp_shield": second["final_hp_shield"],
        "mined_at_8s": econ["mined_at_8s"],
        "mined_at_20s": econ["mined"],
        "mining_end": econ["mining_end"],
    }
    if arrivals:
        check(
            all("objective_xy" in log for log in (raid, second)),
            "missing search objectives",
        )
        extra.update(
            return_loop=raid["return_loop"] - row["start_loop"]
            if "return_loop" in raid
            else None,
            follow_up_at_8s=len(remaining & at_checkpoint),
            follow_up_total=2 * len(arrivals),
        )
    relief = raid.get("relief")
    arrival = case.get("p1_reinforce_loop")
    check(bool(relief) == bool(arrival), "wrong reinforcement setting")
    if case["max_loops"] == 672:
        check(
            0 <= econ["mined_at_8s"] <= econ["mined_at_20s"] <= econ["mined"],
            "inconsistent mining checkpoints",
        )
        extra.update(mined_at_20s=econ["mined_at_20s"], mined_at_30s=econ["mined"])
    if arrival:
        location = raid["spawn"][str(zealot["tag"])]
        check(
            relief["requested"] == relief["arrived"] == arrival
            and relief["tag"] != zealot["tag"]
            and relief["tag"] not in relief["prior"]
            and relief["initial_hp_shield"] == 150
            and math.hypot(relief["x"] - location["x"], relief["y"] - location["y"])
            <= 1.5,
            "wrong reinforcement timing, tag, health or placement",
        )
        extra.update(
            arrival_loop=arrival,
            core_at_arrival=relief["core_at_arrival"],
            guard_at_arrival=relief["guard_at_arrival"],
            original_alive=relief["original_alive"],
            reinforcement_alive=relief["reinforcement_alive"],
        )
        if "cycles" in relief:
            cycles = relief["cycles"]
            shared_end = case["max_loops"] + 4
            for role, alive in (
                ("first", "original_alive"),
                ("second", "reinforcement_alive"),
            ):
                entry = cycles[role]
                starts = entry["starts"]
                end = entry.get("absent", case["max_loops"] + 4)
                check(
                    ("absent" not in entry) == relief[alive]
                    and arrival <= end <= case["max_loops"] + 4
                    and (end > case["max_loops"]) == relief[alive]
                    and end % 4 == 0
                    and type(end) is int
                    and all(type(tick) is int for tick in starts)
                    and starts == sorted(set(starts))
                    and all(arrival < tick < end and tick % 4 == 0 for tick in starts),
                    "invalid defender cycle evidence",
                )
                shared_end = min(shared_end, end)
                extra[role + "_cycles_after_arrival"] = len(starts)
            extra["both_attacked_before_first_loss"] = all(
                any(tick < shared_end for tick in cycles[role]["starts"])
                for role in ("first", "second")
            )
            check(
                ("absent" not in cycles["first"] or cycles["first"]["absent"] > arrival)
                == relief["guard_at_arrival"]
                and cycles["second"].get("absent", arrival + 4) > arrival,
                "wrong guard presence at arrival",
            )
    changes = raid.get("defender_orders", {}).get(str(zealot["tag"]), [])
    if changes:
        attacks = [
            c
            for c in changes
            if c["command"][0] in (23, 3674) and c["command"][1] in known
        ]
        attack = attacks[0] if attacks else None
        if arrivals:
            extra["first_follow_up_target_loop"] = next(
                (
                    c["elapsed"]
                    for c in attacks
                    if c["command"][1] not in packs[0] | packs[1]
                ),
                None,
            )
        for kind, pack in zip(("core", "pylon"), packs, strict=True):
            extra[f"first_{kind}_attacker_target_loop"] = next(
                (c["elapsed"] for c in attacks if c["command"][1] in pack), None
            )
        move = next(
            (
                c
                for c in changes
                if attack and c["elapsed"] > attack["elapsed"] and c["command"][0] == 16
            ),
            None,
        )
        extra["first_attack_loop"] = attack["elapsed"] if attack else None
        extra["move_after_attack_loop"] = move["elapsed"] if move else None
        extra["move_after_attack_hp_shield"] = move["hp_shield"] if move else None
    return extra


def measure(row, start, case, shields=None, core_hp=None):
    def check(ok, reason):
        if not ok:
            raise ValueError(f"{case['id']}: {reason}")

    check(
        row["p1_start_xy"] == start
        and row["allow_macro"]
        and row["race"] == "Protoss"
        and row["enemy_race"] == "Zerg"
        and row["opponent_mode"] == "dummy",
        "wrong start, races or mode",
    )
    raid = row.get("raid_orders", {})
    if raid:
        check(
            raid.get("target") == "cybernetics-core"
            and isinstance(raid.get("attack_loop"), int)
            and abs(raid["attack_loop"] - row["start_loop"]) <= 4,
            "no observed opening attack on the Core",
        )
    shots = row["fight_snapshots"]
    before, after = shots["start"], shots["end"]
    # A fully visible wave can verify the start. Always require the owner's
    # observation for casualties, since missing enemies can just be in fog.
    flags = set(shots["flags"])
    overridden = shields is not None or core_hp is not None
    if overridden:
        check("health_override" in flags, "no starting shield override")
        flags.remove("health_override")
    visible = before["p2_source"] == "visible" and flags == {"p2_missing"}
    check(
        (not flags or visible)
        and after["loop"] - before["loop"] == 180
        and 0 <= before["loop"] - row["start_loop"] <= (8 if overridden else 4)
        and all(
            s["p2_source"] == "owner" and abs(s["p2_loop"] - s["loop"]) <= 4
            for s in ([after] if visible else [before, after])
        ),
        "incomplete or misaligned snapshots",
    )
    center = row["arena_cx"], row["arena_cy"]

    def distance(unit, x=0, y=0):
        return math.hypot(unit["x"] - center[0] - x, unit["y"] - center[1] - y)

    # SC2 spreads a pack around its spawn. Buildings must be on the exact tiles.
    packs = []
    for team in ("p1", "p2"):
        units = list(before[team])
        for kind, count, x, y in case[team + "_units"]:
            tolerance = {"zealot": 0.5, "probe": 0.5, "zergling": LING_SPREAD}.get(
                kind, 0
            )
            group = []
            for u in units:
                if u["type"] != kind:
                    continue
                position = u
                if kind == "zealot" and case.get("p2_raid_secondary"):
                    # Debug health changes take effect after movement starts.
                    position = raid.get("spawn", {}).get(str(u["tag"]))
                    check(position is not None, "missing original defender spawn")
                if distance(position, x, y) <= tolerance:
                    group.append(u)
            check(len(group) == count, f"wrong {kind} count or placement")
            if team == "p2":
                packs.append({u["tag"] for u in group})
            for u in group:
                expected_hp = u["hp_max"]
                expected_shields = {u["shield_max"]}
                override = shields if kind == "zealot" else None
                if kind == "cybernetics-core" and core_hp is not None:
                    expected_hp = core_hp
                    override = 1
                if override is not None:
                    check(u["tag"] in row["p1_hp_override_tags"], "wrong override tag")
                    # Debug setup can allow 0.25 shield regeneration per four loops.
                    elapsed = before["loop"] - row["start_loop"]
                    expected_shields = {
                        override,
                        min(u["shield_max"], override + elapsed / 16),
                    }
                check(
                    u["hp"] == expected_hp and u["shield"] in expected_shields,
                    f"wrong {kind} health or shields at start",
                )
                units.remove(u)
        check(not units, f"unexpected {team} units")

    def vitality(unit):
        return unit["hp"] + unit["shield"]

    post = next(u for u in before["p1"] if u["type"] == "pylon" and distance(u) == 0)
    zealot = next(u for u in before["p1"] if u["type"] == "zealot")
    allies = {u["tag"]: u for u in after["p1"]}
    defender = allies.get(zealot["tag"])
    buildings = [u for u in before["p1"] if u["type"] not in ("zealot", "probe")]
    damage = {
        u["tag"]: vitality(u)
        - (vitality(allies[u["tag"]]) if u["tag"] in allies else 0)
        for u in buildings
    }
    core = next(u for u in buildings if u["type"] == "cybernetics-core")
    extra = {}
    final_probes = row["p1_end_types"].get("probe", 0)
    if case.get("p2_raid_secondary"):
        extra = split_metrics(row, case, packs, core, post, zealot, after, check)
        final_probes = raid["economy"]["workers_end"]
    orders = [
        s
        for s in row["p1_order_samples"]
        if s["first_tag"] == zealot["tag"] and s["result"] == 1
    ]
    first = min(orders, key=lambda s: s["loop"], default={}).get("ability")
    retreat = next(
        (
            e["frame"] - row["start_loop"]
            for e in row["p1_squad_events"]
            if e.get("state") == "retreat"
            and any(a["tag"] == zealot["tag"] for a in e["ally"])
        ),
        None,
    )
    return {
        **extra,
        "initial_core_hp_shield": vitality(core),
        "core_hp_shield": vitality(core) - damage[core["tag"]],
        "initial_zealot_shields": zealot["shield"],
        "wave_source": before["p2_source"],
        "first_sampled_ability": first,
        "retreat_loop": retreat,
        "zealot_hp_shield": vitality(defender) if defender else 0,
        "tiles_from_pylon": round(distance(defender), 1) if defender else None,
        "raid_target": raid.get("target"),
        "intercept_loop": raid["contact_loop"] - row["start_loop"]
        if "contact_loop" in raid
        else None,
        "core_damage": damage[core["tag"]],
        "first_pylon_damage": damage[post["tag"]],
        "building_damage": sum(damage.values()),
        "zerglings_alive": len(after["p2"]),
        "zergling_hp": round(sum(map(vitality, after["p2"])), 1),
        "final_core": row["p1_end_types"].get("cybernetics-core", 0),
        "final_probes": final_probes,
        "final_zealot": row["p1_end_types"].get("zealot", 0),
        "final_lings": row["p2_end_types"].get("zergling", 0),
        "winner": row["winner"],
    }


def review(
    runs,
    angle,
    post="gap",
    raid_core=False,
    shields=None,
    core_hp=None,
    split=False,
    reinforce_at=None,
    follow_up=False,
    core_gap=2,
):
    results = {}
    gaps = core_gap if isinstance(core_gap, list) else [core_gap] * len(runs)
    if len(gaps) != len(runs):
        raise ValueError("give one Core gap for each result")
    if len(set(gaps)) > 1:
        builds = {(r["rev_id"], r.get("commit_id")) for r in runs.values()}
        if len(builds) != 1 or not all(r["rev_id"] for r in runs.values()):
            raise ValueError("use the same build when comparing Core gaps")
    reference = {}
    pair_centers = {}
    for (label, run), gap in zip(runs.items(), gaps, strict=True):
        expected = list(cases(angle, post, split, reinforce_at, follow_up, gap))
        if (run["map"], run["mode"], run["opponent_mode"]) != (
            "AcropolisAIE.SC2Map",
            "duel",
            "dummy",
        ):
            raise ValueError(f"{label}: unexpected map or mode")
        rows = {row["id"]: row for row in run["scenarios"]}
        if len(run["scenarios"]) != len(expected) or set(rows) != {
            c["id"] for _, c in expected
        }:
            raise ValueError(f"{label}: missing, duplicate or extra cases")
        for start, case in expected:
            key = case["id"]
            row = rows[key]
            if bool(row.get("raid_orders")) != (raid_core or split):
                raise ValueError(f"{label}: {key} wrong attack objective")
            metrics = measure(row, start, case, shields, core_hp)
            if split or gap != 2 or isinstance(core_gap, list):
                metrics["core_gap"] = gap
            if follow_up:
                centers = [
                    tuple((a + b) / 2 for a, b in zip(*pair["xy"], strict=True))
                    for pair in row["raid_orders"]["pairs"]
                ]
                if any(
                    math.dist(a, b) > 0.5
                    for a, b in zip(
                        centers, pair_centers.setdefault(key, centers), strict=True
                    )
                ):
                    raise ValueError(f"{label}: {key} changed follow-up positions")
            setup = (
                metrics["initial_zealot_shields"],
                metrics["initial_core_hp_shield"],
                run["engine"],
                row["duel_seed"],
                row["arena_cx"],
                row["arena_cy"],
                row["p1_bot"],
                row["p2_bot"],
                row["applied_p1_upgrade_ids"],
                row["applied_p2_upgrade_ids"],
            )
            if setup != reference.setdefault(key, setup):
                raise ValueError(f"{label}: {key} changed setup")
            results.setdefault(key, {})[label] = dict(build=run["rev_id"], **metrics)
    return results


def launch_duels(args, map_file="AcropolisAIE.SC2Map"):
    """Run prepared drills on the same map, step, starts and seed."""
    dest = args.directory.resolve()
    arena = args.arena.resolve()
    runner = Path(__file__).resolve().parents[1] / "sc2-tactics-arena.py"
    output = dest / "result.json"
    command = [
        sys.executable,
        "-B",
        runner,
        "--repo-dir",
        args.snapshot.resolve(),
        "--arena-dir",
        arena,
        "--maps-dir",
        arena / "maps",
        "--mode",
        "duel",
        "--opponent",
        "dummy",
        "--suite",
        "all",
        "--race",
        "all",
        "--map",
        map_file,
        "--step-size",
        "4",
        "--duel-seed",
        "1953",
        "--workers",
        "2",
        "--scenarios",
        dest / "cases.json",
        "--start-file",
        dest / "starts.json",
        "--out",
        output,
        "--stream-jsonl",
        dest / "results.jsonl",
        "--save-replays-dir",
        dest / "replays",
    ]
    log = dest / "runner.log"
    with log.open("w") as stream:
        result = subprocess.run(
            command, check=False, stdout=stream, stderr=subprocess.STDOUT
        )
    if result.returncode:
        raise ValueError(f"arena failed, see {log}")
    return output


def run_batch(args):
    dest = args.directory.resolve()
    dest.mkdir(parents=True, exist_ok=False)
    prepare(
        dest,
        args.angle,
        args.post,
        args.raid_core,
        args.shields,
        args.core_hp,
        args.split,
        args.reinforce_at,
        args.follow_up,
        args.core_gap,
    )
    output = launch_duels(args)
    data = review(
        {str(output): json.loads(output.read_text())},
        args.angle,
        args.post,
        args.raid_core,
        args.shields,
        args.core_hp,
        args.split,
        args.reinforce_at,
        args.follow_up,
        args.core_gap,
    )
    (dest / "review.json").write_text(json.dumps(data, indent=2))
    for key, row in data.items():
        r = row[str(output)]
        if args.split:
            print(
                key,
                "Pylon attackers at 8s",
                r["pylon_attackers_at_8s"],
                "Core attackers at 8s",
                r["core_attackers_at_8s"],
                "Pylon contact loop",
                r["pylon_intercept_loop"],
                "final Core",
                r["final_core_hp_shield"],
                "final Pylon",
                r["final_first_pylon_hp_shield"],
                "mined by 20s",
                r["mined_at_20s"],
                "workers mining at end",
                r["mining_end"],
            )
            if "follow_up_total" in r:
                print(
                    key,
                    "additional Zerglings",
                    r["follow_up_total"],
                    "all Zerglings left",
                    r["final_lings"],
                )
            if "mined_at_30s" in r:
                print(key, "mined by 30s", r["mined_at_30s"])
            if "first_cycles_after_arrival" in r:
                print(
                    key,
                    "weapon cycles after arrival",
                    r["first_cycles_after_arrival"],
                    r["second_cycles_after_arrival"],
                )
            if "arrival_loop" in r:
                print(
                    key,
                    "Core health + shields at relief",
                    r["core_at_arrival"],
                    "first Zealot survived",
                    r["original_alive"],
                    "second Zealot survived",
                    r["reinforcement_alive"],
                )
        print(
            key,
            "retreat loop",
            r["retreat_loop"],
            "intercept loop",
            r["intercept_loop"],
            "Core survived",
            bool(r["final_core"]),
            "Core damage at 8s",
            r["core_damage"],
            "building damage at 8s",
            r["building_damage"],
            "Zealots left",
            r["final_zealot"],
            "Zealot HP + shields at 8s",
            r["zealot_hp_shield"],
            "lings alive at 8s",
            r["zerglings_alive"],
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--angle", choices=("front", "flank"), default="flank")
    parser.add_argument(
        "--core-gap",
        type=int,
        choices=(0, 1, 2),
        default=2,
        help="empty tiles between the first Pylon and the Core",
    )
    parser.add_argument("--post", choices=("gap", "corner"), default="gap")
    parser.add_argument(
        "--raid-core", action="store_true", help="attack the Core until intercepted"
    )
    parser.add_argument(
        "--split",
        action="store_true",
        help="split the wave between the Core and Pylon with miners at home",
    )
    parser.add_argument(
        "--follow-up",
        action="store_true",
        help="add three pairs of Zerglings on the replay schedule",
    )
    parser.add_argument(
        "--reinforce-at",
        type=int,
        help="extend split drill to 30s and add a second Zealot at this loop (0 for no help)",
    )
    parser.add_argument("--shields", type=int, help="starting Zealot shield points")
    parser.add_argument(
        "--core-hp", type=int, help="Core hull points with one shield point"
    )
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("prepare").add_argument("directory", type=Path)
    compare = commands.add_parser("review")
    compare.add_argument("outputs", nargs="+", type=Path)
    compare.add_argument(
        "--gaps",
        type=int,
        choices=(0, 1, 2),
        nargs="+",
        help="expected gap for each input in a same-build spacing comparison",
    )
    run = commands.add_parser("run")
    run.add_argument("snapshot", type=Path)
    run.add_argument("directory", type=Path)
    run.add_argument("--arena", type=Path, default=Path.home() / "sc2-local-arena")
    args = parser.parse_args()
    if args.shields is not None and not 1 <= args.shields <= 50:
        parser.error("Zealot shields must be between 1 and 50")
    if args.core_hp is not None and not 28 <= args.core_hp <= 550:
        parser.error("Core hull must be 28 to 550 (arena requires more than 5% life)")
    if args.follow_up and args.reinforce_at is None:
        parser.error("follow-up needs --reinforce-at (zero for no help)")
    if args.reinforce_at is not None:
        try:
            validate_reinforcement(args.split, args.reinforce_at)
        except ValueError as error:
            parser.error(str(error))
    if args.command == "prepare":
        prepare(
            args.directory,
            args.angle,
            args.post,
            args.raid_core,
            args.shields,
            args.core_hp,
            args.split,
            args.reinforce_at,
            args.follow_up,
            args.core_gap,
        )
        return
    try:
        if args.command == "run":
            run_batch(args)
            return
        runs = {str(p): json.loads(p.read_text()) for p in args.outputs}
        if len(runs) != len(args.outputs):
            raise ValueError("duplicate input")
        print(
            json.dumps(
                review(
                    runs,
                    args.angle,
                    args.post,
                    args.raid_core,
                    args.shields,
                    args.core_hp,
                    args.split,
                    args.reinforce_at,
                    args.follow_up,
                    args.gaps or args.core_gap,
                ),
                indent=2,
            )
        )
    except (KeyError, ValueError, OSError, TypeError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
