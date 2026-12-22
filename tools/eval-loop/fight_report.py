"""Export one row per local fight from an isolated concurrent arena run."""

import argparse
import csv
import json
from collections import Counter
from pathlib import Path

from fight_outcomes import FIELDS as OUTCOME_FIELDS
from fight_outcomes import arena_values, follow

CAST_TIMES = ("first_ability_loops", "first_cast_loop", "first_cast_minus_damage")
WEAPON_FIELDS = (
    "distant_moves",
    "distant_attack_moves",
    "ours_resets",
    "enemy_resets",
    "ours_shooters",
    "enemy_shooters",
    "ours_first_reset",
    "enemy_first_reset",
    "ours_hp_drop",
    "enemy_hp_drop",
    "ours_first_hp_drop",
    "enemy_first_hp_drop",
    "ours_late_hp_drop",
    "enemy_late_hp_drop",
)
RECOVERY_FIELDS = (
    "withdraw_order",
    "clear_loop",
    "paused_at_clear",
    "resumed_end",
    "first_resume",
    "mined_after_clear",
)
RAID_FIELDS = (
    "mining_start",
    "original_workers_end",
    "original_mining_end",
    "first_worker_missing",
    "workers_end",
    "mining_end",
    "mined",
)


def summarize(catalog, games):
    plan = {row["id"]: row for row in catalog}
    if Counter(game["id"] for game in games) != Counter(plan.keys()) or len(
        plan
    ) != len(catalog):
        raise ValueError("missing, duplicate or unplanned exercises")
    for game in games:
        sid = game["id"]
        spec = plan[sid]
        defeat = (
            game["end_reason"] == "sc2_game_defeat"
            and spec["fights"][0]["source"].get("objective") == "protect_workers"
        )
        if not defeat and game["end_reason"] not in {
            "all_fights_resolved",
            "economy_window_complete",
            "max_loops",
            "no_damage_stalemate",
        }:
            raise ValueError(f"{sid} incomplete exercise")
        if (
            game["allow_macro"] != spec["allow_macro"]
            or game["opponent_mode"] != "dummy"
        ):
            raise ValueError(f"{sid} changed macro or opponent settings")
        if spec.get("source") == "mixed-drills":
            for side in ("p1", "p2"):
                planned = sorted(spec[side + "_upgrades"])
                applied = game.get(f"applied_{side}_upgrade_ids", [])
                if sorted(game[side + "_upgrades"]) != planned or len(
                    set(applied)
                ) != len(planned):
                    raise ValueError(f"{sid} changed upgrades")
        report = game["concurrent"]
        fronts = report["fights"]
        if not report["valid"] or len(fronts) != len(spec["fights"]):
            raise ValueError(f"{sid} invalid run {report['errors']}")
        for i, (front, planned) in enumerate(zip(fronts, spec["fights"]), 1):
            src = front["source"]
            if src != planned["source"]:
                raise ValueError(f"{sid} source changed at site {i}")

            def army(key, planned=planned):
                return ", ".join(f"{n} {name}" for name, n, *_ in planned[key])

            raid = src.get("objective") == "protect_workers"
            # Export the shared economy once per mixed game, beside the control site.
            economy = (
                not raid
                and i == 1
                and spec.get("source") == "mixed-drills"
                and spec["allow_macro"]
            )
            macro = report.get("macro", {}) if raid or economy else {}
            duration = (
                game["end_loop"] - game["start_loop"] if raid or economy else None
            )
            workers = src.get("worker_spawn", [None, 8])[1]
            if economy and (
                macro.get("workers_start") != 8
                or duration != spec["max_loops"]
                or game["end_reason"] != "economy_window_complete"
                or any(
                    macro.get(k) is None for k in ("workers_end", "mining_end", "mined")
                )
            ):
                raise ValueError(f"{sid} missing full mining window")
            if raid and (
                macro.get("mining_start") != workers
                or ("worker_spawn" in src and macro.get("workers_start") != workers)
                or not (0 < duration <= spec["max_loops"])
                or (
                    not defeat
                    and (
                        duration != spec["max_loops"]
                        or game["end_reason"] != "economy_window_complete"
                    )
                )
                or any(
                    macro.get(k) is None
                    for k in RAID_FIELDS
                    if k != "first_worker_missing"
                )
            ):
                raise ValueError(f"{sid} missing worker defense measurements")
            if raid and (delay := src.get("withdraw_after")) is not None:
                issued = macro.get("withdraw_order")
                if issued is None:
                    # Elimination can resolve the objective before the move.
                    if not defeat and front.get("end_loop") is None:
                        raise ValueError(f"{sid} missing withdrawal order")
                elif not delay <= issued <= duration:
                    raise ValueError(f"{sid} withdrawal outside the scheduled window")
            expected = src.get("expected_abilities", [])
            casts = front.get("accepted_abilities")
            # Older captures have counts without event times. Never infer a time
            # from the first command of another group in the same lobby.
            times = front.get("first_ability_loops")
            if times is not None and (
                casts is None
                or times.keys() != casts.keys()
                or any(
                    not isinstance(t, int)
                    or t < 0
                    or t > front.get("end_loop", spec["max_loops"])
                    for t in times.values()
                )
            ):
                raise ValueError(f"{sid} invalid ability timing at site {i}")
            first_cast = min(times.values()) if times else None
            damage = front.get("first_damage")
            if expected and casts is None:
                raise ValueError(f"{sid} missing site ability evidence")
            yield {
                **front.get("outcomes", {}),
                "drill_id": src.get("drill_id"),
                "drill_category": src.get("category"),
                "formation": src.get("formation"),
                "advance_after": src.get("advance_after"),
                "advance_order": front.get("advance_order"),
                "conceded_without_observed_damage": (
                    front.get("reason") == "position conceded" and damage is None
                ),
                "first_ability_loops": json.dumps(times, sort_keys=True)
                if times is not None
                else None,
                "first_cast_loop": first_cast,
                "first_cast_minus_damage": first_cast - damage
                if first_cast is not None and damage is not None
                else None,
                "expected_abilities": expected or None,
                "accepted_abilities": json.dumps(casts, sort_keys=True)
                if expected
                else None,
                "met_cast_count": sum(casts.values()) >= src["min_expected_casts"]
                if expected
                else None,
                "our_support": front.get("ours_support"),
                "enemy_support": front.get("enemy_support"),
                "added_our_upgrades": src.get("extra_p1_upgrades"),
                "added_enemy_upgrades": src.get("extra_p2_upgrades"),
                "our_upgrades": game.get("p1_upgrades"),
                "enemy_upgrades": game.get("p2_upgrades"),
                "objective": src.get("objective", "hold"),
                "game_end": game["end_reason"],
                "economy_loops": duration,
                "home_destroyed": macro.get("home_destroyed"),
                "home_loss_observed": macro.get("home_loss_observed"),
                **{k: macro.get(k) for k in (*RAID_FIELDS, *RECOVERY_FIELDS)},
                "exercise": sid,
                "site": i,
                "simultaneous_damage": report["peak_damage_fronts_22_loops"],
                "total_sites": len(fronts),
                # Older runs could record a draw when SC2 had already ended the game.
                "result": "loss" if defeat and raid else front["result"],
                "reason": game["end_reason"]
                if defeat and raid
                else front.get("reason", "unresolved"),
                "ours": ", ".join(
                    filter(
                        None, [f"{workers} workers" if raid else "", army("p1_units")]
                    )
                ),
                "opponent": army("p2_units"),
                "our_start_value": front.get("ours_start"),
                "enemy_start_value": front.get("enemy_start"),
                "our_value_lost": front["ours_lost"],
                "enemy_value_lost": front["enemy_lost"],
                "survivors": front["ours_alive"],
                "enemy_survivors": front["enemy_alive"],
                "first_damage": front["first_damage"],
                "last_damage": front["last_damage"],
                "first_local_order": front["first_local_order"],
                "local_orders": front["local_orders"],
                "shared_orders": front["shared_orders"],
                "orders": front["orders"],
                **{k: front.get(k) for k in WEAPON_FIELDS},
                "end_loop": front.get("end_loop"),
                "source_replay": src.get("key"),
                "pro_side": src.get("side"),
                "players": " vs ".join(src.get("players", [])) or None,
                "year": src.get("year"),
                "patch": src.get("patch"),
                "pro_victim": src.get("victim"),
                "pro_killer": src.get("killer"),
                "planned_withdrawal": src.get("withdraw_after"),
                "pull_wounded": src.get("pull_wounded"),
                "pull_order": front.get("pull_order"),
                "pro_next_loop": src.get("next_loop"),
                "pro_hall_xy": src.get("hall_xy"),
                "pro_map": src.get("map"),
                "sample_loop": src.get("loop"),
                "loss_loop": src.get("loss_loop"),
                "pro_xy": src.get("xy"),
                "arena_xy": front["site"],
                "seed": game.get("duel_seed"),
                "start": game.get("p1_start_xy"),
                "start_loop": game.get("start_loop"),
                "arena_map": game.get("effective_map"),
            }


def annotate_sources(rows, catalog, folder):
    """Audit sparse pro contacts against nearby base and casualty records."""
    from collections import defaultdict

    from mine_fights import (
        contact_context,
        contact_history,
        nearby_omissions,
        outside_support,
        position_samples,
    )
    from replay_archive import load
    from situations import hall_sites

    groups = defaultdict(list)
    plans = {s["id"]: s["fights"] for s in catalog}
    for row in rows:
        if not row.get("drill_id"):
            groups[row["source_replay"]].append(row)
    for key, group in groups.items():
        game = load(folder, key)
        halls = list(hall_sites(game))
        samples = position_samples(game)
        for row in group:
            site = plans[row["exercise"]][row["site"] - 1]
            if game["patch"] != row["patch"] or game["map"] != row["pro_map"]:
                raise ValueError("pro source changed")
            edge = nearby_omissions(samples, site)
            row["pro_group_clipped"] = None if edge is None else any(edge.values())
            support = outside_support(samples, site)
            for prefix, distance, local, excess in contact_context(game, halls, site):
                side = row["pro_side"] if prefix == "our" else 3 - row["pro_side"]
                history = contact_history(game, samples, site, side)
                for phase in ("before", "after"):
                    row[f"pro_{prefix}_{phase}"] = (
                        json.dumps(history[phase], sort_keys=True)
                        if phase in history
                        else None
                    )
                row[f"pro_{prefix}_outside_support"] = (
                    None
                    if support is None
                    else json.dumps(
                        Counter(n for owner, n, *_ in support if owner == side),
                        sort_keys=True,
                    )
                )
                row[f"pro_{prefix}_omitted_neighbors"] = (
                    None if edge is None else json.dumps(edge[prefix], sort_keys=True)
                )
                row[f"pro_{prefix}_hall_distance"] = (
                    round(distance, 2) if distance is not None else None
                )
                row[f"pro_{prefix}_deaths"] = json.dumps(local, sort_keys=True)
                row[f"pro_{prefix}_excess_deaths"] = json.dumps(excess, sort_keys=True)


def source_counts(rows):
    """Separate practice repetitions from coverage of distinct pro contacts."""
    contacts = Counter(
        (r["source_replay"], r["pro_side"], r["sample_loop"], tuple(r["pro_xy"]))
        for r in rows
        if not r.get("drill_id")
    )
    return len(contacts), max(contacts.values(), default=0)


def load_games(paths, *, track=False):
    games = []
    for path in paths:
        doc = json.loads(path.read_text())
        for s in doc["scenarios"]:
            games.append(
                {
                    **s,
                    "engine": doc.get("engine"),
                    "revision": doc.get("rev_id"),
                    "effective_map": s.get("effective_map") or doc.get("map"),
                }
            )
            if track:
                follow(games[-1], path.parent)
    return games


def mismatch(left, right, *, swap=False):
    """Reject the whole exercise if even one group started differently."""
    for field in (
        "engine",
        "effective_map",
        "duel_seed",
        "p1_start_xy",
        "start_loop",
        "race",
        "enemy_race",
        "applied_p1_upgrade_ids",
        "applied_p2_upgrade_ids",
    ):
        if left.get(field) is None or left[field] != right.get(field):
            return field
    if not left["duel_seed"] or not left["p1_start_xy"]:
        return "missing seed or spawn"
    # A final mining trip can overshoot the setup target and make a build
    # affordable on only one side. Legacy runs without a bank omit both keys.
    for resource in ("minerals", "vespene"):
        target = f"p1_{resource}_target"
        actual = f"p1_fight_start_{resource}"
        if any(target in game or actual in game for game in (left, right)):
            for field in (target, actual):
                if left.get(field) is None or left[field] != right.get(field):
                    return field
    for i, (a, b) in enumerate(
        zip(left["concurrent"]["fights"], right["concurrent"]["fights"], strict=True)
    ):
        if swap and i:
            # SC2 can displace spawned units to avoid overlap. Compare the
            # two actual starting rosters and site, not individual offsets.
            if a["site"] != b["site"]:
                return "combat site"

            def rosters(f):
                return [sorted(u[0] for u in team) for team in f.get("positions", [])]

            teams = rosters(a)
            if len(teams) != 2 or not all(teams) or teams != rosters(b)[::-1]:
                return "field rosters"
            continue
        if (
            not a.get("positions")
            or a["positions"] != b.get("positions")
            or a["site"] != b["site"]
        ):
            return "combat positions"
    return ""


def swap_pairs(catalog, games, swapped):
    """Same bot and home raid. Only the distant rosters change sides."""
    from mine_fights import swap_field

    revisions = {g.get("revision") for g in [*games, *swapped]}
    if len(revisions) != 1 or not all(revisions):
        raise ValueError("field swaps require one bot revision")
    plan = [swap_field(s) for s in catalog]
    names = {s["id"]: p["id"] for s, p in zip(catalog, plan, strict=True)}
    reverse = {(r["exercise"], r["site"]): r for r in summarize(plan, swapped)}
    trials = {s["id"]: s for s in swapped}
    rows = list(summarize(catalog, games))
    excluded = {s["id"]: mismatch(s, trials[names[s["id"]]], swap=True) for s in games}
    for row in rows:
        key = row["exercise"]
        other = reverse[names[key], row["site"]]
        yield {
            **row,
            "excluded": excluded[key],
            "swap_exercise": names[key],
            **{
                "swap_" + k: other[k]
                for k in (
                    "result",
                    "reason",
                    "ours",
                    "opponent",
                    "our_value_lost",
                    "enemy_value_lost",
                    "local_orders",
                    "shared_orders",
                    "game_end",
                    "home_destroyed",
                    *(k for k in OUTCOME_FIELDS if k in other),
                    *RAID_FIELDS,
                    *CAST_TIMES,
                    *WEAPON_FIELDS,
                )
            },
        }


def compare(catalog, baseline, candidate, *, alone=False, alone_site=1):
    for arm in (baseline, candidate):
        revisions = {s.get("revision") for s in arm}
        if len(revisions) != 1 or not all(revisions):
            raise ValueError("each arm requires one identified revision")
    if alone:
        from mine_fights import isolated_raid
        from mix_drills import isolated_drill

        if baseline[0]["revision"] != candidate[0]["revision"]:
            raise ValueError("isolated controls require the same bot revision")
        if alone_site != 1 and any(s.get("source") != "mixed-drills" for s in catalog):
            raise ValueError("later site controls require mixed drills")
        plan = [
            isolated_drill(s, alone_site)
            if s.get("source") == "mixed-drills"
            else isolated_raid(s)
            for s in catalog
        ]
        names = {single["id"]: full["id"] for single, full in zip(plan, catalog)}
    else:
        plan = catalog
        names = {s["id"]: s["id"] for s in catalog}
    old = {(names[r["exercise"]], r["site"]): r for r in summarize(plan, baseline)}
    rows = list(summarize(catalog, candidate))
    controls = {names[g["id"]]: g for g in baseline}
    trials = {g["id"]: g for g in candidate}
    rejected = {}
    for sid, game in trials.items():
        if alone:
            # The solo result has one group at the selected full lobby site.
            report = game["concurrent"]
            game = {
                **game,
                "concurrent": {**report, "fights": [report["fights"][alone_site - 1]]},
            }
        rejected[sid] = mismatch(controls[sid], game)
    for row in rows:
        sid = row["exercise"]
        if alone and row["site"] != alone_site:
            continue
        prior = old[sid, 1 if alone else row["site"]]
        yield {
            **row,
            "comparison": "alone vs concurrent" if alone else "baseline vs candidate",
            "baseline": controls[sid]["revision"],
            "baseline_pull_order": prior["pull_order"],
            "candidate": trials[sid]["revision"],
            "excluded": rejected[sid],
            **{f"prior_{k}": prior[k] for k in (*RAID_FIELDS, *RECOVERY_FIELDS)},
            **{f"prior_{k}": prior[k] for k in WEAPON_FIELDS},
            "prior_game_end": prior["game_end"],
            "prior_home_destroyed": prior["home_destroyed"],
            "prior_home_loss_observed": prior["home_loss_observed"],
            "prior_economy_loops": prior["economy_loops"],
            **{f"prior_{k}": prior[k] for k in CAST_TIMES},
            "prior_accepted_abilities": prior["accepted_abilities"],
            "prior_met_cast_count": prior["met_cast_count"],
            **{f"prior_{k}": prior[k] for k in OUTCOME_FIELDS if k in prior},
            "prior_result": prior["result"],
            "prior_reason": prior["reason"],
            "prior_our_value_lost": prior["our_value_lost"],
            "prior_enemy_value_lost": prior["enemy_value_lost"],
            "prior_shared_orders": prior["shared_orders"],
            "prior_local_orders": prior["local_orders"],
            "win_delta": None
            if rejected[sid]
            else int(row["result"] == "win") - int(prior["result"] == "win"),
        }


def with_repeat(catalog, baseline, candidate, repeat):
    """Use the same exercises for baseline variation and the proposed change."""
    controls = {
        (r["exercise"], r["site"]): r for r in compare(catalog, baseline, repeat)
    }
    if baseline[0]["revision"] != repeat[0]["revision"]:
        raise ValueError("repeat must run the baseline revision")
    for row in compare(catalog, baseline, candidate):
        again = controls[row["exercise"], row["site"]]
        if again["excluded"]:
            row["excluded"] = row["excluded"] or "repeat " + again["excluded"]
            row["win_delta"] = None
        yield {
            **row,
            **{
                "repeat_" + k: again[k]
                for k in (
                    *(k for k in OUTCOME_FIELDS if k in again),
                    *RAID_FIELDS,
                    *RECOVERY_FIELDS,
                    *CAST_TIMES,
                    *WEAPON_FIELDS,
                    "pull_order",
                    "accepted_abilities",
                    "met_cast_count",
                    "game_end",
                    "economy_loops",
                    "result",
                    "reason",
                    "home_destroyed",
                    "home_loss_observed",
                )
            },
            "repeat_win_delta": None if row["excluded"] else again["win_delta"],
        }


def comparable_trade(row, prefixes):
    return (
        not row.get("excluded")
        and row.get("matched_tracking", len(prefixes) == 1)
        and all(row.get(p + "tracked_trade") is not None for p in prefixes)
    )


def trade_at_loops(row, prefixes, loops):
    """Read several checkpoints from the same fight, including deaths on the boundary."""
    if not loops or not comparable_trade(row, prefixes):
        return
    prices = arena_values()
    for p in prefixes:
        events = json.loads(row[p + "death_events"])
        for tick in loops:
            if tick <= row[p + "tracking_loops"]:
                row[f"{p}trade_at_{tick}"] = sum(
                    prices[e["starting_unit"]] * (1 if e["side"] == "enemy" else -1)
                    for e in events
                    if e["loop"] <= tick
                )


def exchange_summary(sites, prefixes, loops=()):
    """Compare only fully priced groups observed for the same duration."""
    priced = [r for r in sites if comparable_trade(r, prefixes)]
    for p in prefixes:
        if not priced:
            yield {"group": p.rstrip("_") or "current", "sites": 0}
            continue
        yield {
            "group": p.rstrip("_") or "current",
            "sites": len(priced),
            **{
                f"trade_at_{tick}": sum(r[f"{p}trade_at_{tick}"] for r in priced)
                for tick in loops
                if all(f"{p}trade_at_{tick}" in r for r in priced)
            },
            "net_trade": sum(r[p + "tracked_trade"] for r in priced),
            "after_result": sum(r[p + "late_trade"] for r in priced),
            "wins_at_a_loss": sum(
                r[p + "result"] == "win" and r[p + "tracked_trade"] < 0 for r in priced
            ),
            "profitable_concessions": sum(
                r[p + "reason"] == "position conceded" and r[p + "tracked_trade"] > 0
                for r in priced
            ),
        }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("reports", nargs="+", type=Path)
    choice = parser.add_mutually_exclusive_group()
    choice.add_argument(
        "--alone",
        nargs="+",
        type=Path,
        help="isolated drill or worker raid reports for the same revision",
    )
    parser.add_argument(
        "--alone-site",
        type=int,
        choices=range(1, 6),
        default=1,
        help="site in the concurrent lobby played by the isolated bot",
    )
    choice.add_argument(
        "--baseline",
        nargs="+",
        type=Path,
        help="paired control files, after the candidate reports",
    )
    choice.add_argument(
        "--swapped", nargs="+", type=Path, help="same bot with distant armies exchanged"
    )
    parser.add_argument(
        "--repeat", nargs="+", type=Path, help="second run of the unchanged baseline"
    )
    parser.add_argument(
        "--play",
        type=Path,
        help="audit pro base distances and nearby deaths in the tracker archive",
    )
    parser.add_argument(
        "--follow",
        action="store_true",
        help="count starting units lost and credited kills through the end of each saved replay",
    )
    parser.add_argument(
        "--at-loop",
        action="append",
        type=int,
        default=[],
        help="with --follow, also score trades this many loops after release (repeatable)",
    )
    args = parser.parse_args()
    if args.at_loop and (not args.follow or min(args.at_loop) < 0):
        parser.error("--at-loop requires --follow and nonnegative loop numbers")
    checkpoints = sorted(set(args.at_loop))
    if args.alone_site != 1 and not args.alone:
        parser.error("--alone-site requires --alone")
    if args.repeat and not args.baseline:
        parser.error("--repeat requires --baseline")
    if args.repeat and {p.resolve() for p in args.repeat} & {
        p.resolve() for p in args.baseline + args.reports
    }:
        parser.error("repeat needs its own run")
    games = load_games(args.reports, track=args.follow)
    prefixes = ("",)
    catalog = json.loads(args.catalog.read_text())["scenarios"]
    if not catalog:
        parser.error("no exercises in catalog")
    if args.swapped:
        prefixes = ("", "swap_")
        rows = list(
            swap_pairs(catalog, games, load_games(args.swapped, track=args.follow))
        )
        print(
            "Excluded swaps",
            dict(
                Counter(r["excluded"] for r in rows if r["site"] == 1 and r["excluded"])
            ),
        )
        print(
            "Original and swapped field results",
            dict(
                Counter(
                    (r["result"], r["swap_result"])
                    for r in rows
                    if not r["excluded"] and r["site"] > 1
                )
            ),
        )
    elif args.baseline or args.alone:
        baseline = load_games(args.baseline or args.alone, track=args.follow)
        prefixes = ("prior_", "")
        if args.repeat:
            rows = list(
                with_repeat(
                    catalog, baseline, games, load_games(args.repeat, track=args.follow)
                )
            )
            prefixes = ("prior_", "repeat_", "")
            print(
                "Unchanged baseline site win changes",
                dict(Counter(r["repeat_win_delta"] for r in rows if not r["excluded"])),
            )
        else:
            rows = list(
                compare(
                    catalog,
                    baseline,
                    games,
                    alone=bool(args.alone),
                    alone_site=args.alone_site,
                )
            )
        print(
            "Matched site win changes",
            dict(Counter(r["win_delta"] for r in rows if not r["excluded"])),
        )
        print(
            "Excluded exercises",
            dict(
                Counter(
                    r["excluded"]
                    for r in rows
                    if r["site"] == args.alone_site and r["excluded"]
                )
            ),
        )
        abilities = [r for r in rows if not r["excluded"] and r["expected_abilities"]]
        if abilities:
            print("Expected ability counts, matched drills", len(abilities), "checked")
            for r in abilities:
                if r["prior_met_cast_count"] != r["met_cast_count"]:
                    print(
                        r["drill_id"],
                        r["exercise"],
                        r["prior_accepted_abilities"],
                        "to",
                        r["accepted_abilities"],
                    )
        raids = [
            r for r in rows if r["objective"] == "protect_workers" and not r["excluded"]
        ]
        if raids:
            print("Columns", *[p.rstrip("_") or "current" for p in prefixes])
            print(
                len(raids),
                "matched raids, SC2 defeats",
                *(
                    sum(r[p + "game_end"] == "sc2_game_defeat" for r in raids)
                    for p in prefixes
                ),
            )
            print(
                "Observed town hall deaths / raids with tracking",
                *(
                    f"{sum(r[p + 'home_destroyed'] is True for r in raids)}/{sum(r[p + 'home_destroyed'] is not None for r in raids)}"
                    for p in prefixes
                ),
            )
            complete = [
                r
                for r in raids
                if all(r[p + "game_end"] == "economy_window_complete" for p in prefixes)
            ]
            print(len(complete), "matched raids with full mining windows in every run")
            for key in ("original_workers_end", "original_mining_end", "mined"):
                print(key, *(sum(r[p + key] for r in complete) for p in prefixes))
            if any(r["planned_withdrawal"] is not None for r in raids):
                clear = [
                    r
                    for r in complete
                    if r["planned_withdrawal"] is not None
                    and all(r[p + "clear_loop"] is not None for p in prefixes)
                ]
                print(
                    len(clear), "matched recoveries with a clear interval in every run"
                )
                for key in ("paused_at_clear", "resumed_end", "mined_after_clear"):
                    print(key, *(sum(r[p + key] for r in clear) for p in prefixes))
        print("All candidate exercises including unmatched starts")
    else:
        rows = list(summarize(catalog, games))
    if args.play:
        annotate_sources(rows, catalog, args.play)
        checked = [r for r in rows if r.get("pro_group_clipped") is not None]
        if checked:
            print(
                sum(r["pro_group_clipped"] for r in checked),
                "of",
                len(checked),
                "pro fight attempts omitted adjacent fighters at the sample boundary",
            )
    if args.follow:
        for row in rows:
            # A pair can support an opening comparison even when the games ran
            # for different durations. Never compare totals over unequal windows.
            other_windows = [
                row[p + "tracking_loops"]
                for p in ("prior_", "repeat_", "swap_")
                if p + "tracking_loops" in row
            ]
            if other_windows:
                row["matched_tracking"] = not row.get("excluded") and all(
                    w == row["tracking_loops"] for w in other_windows
                )
            trade_at_loops(row, prefixes, checkpoints)
    with args.output.open("w", newline="") as dst:
        writer = csv.DictWriter(
            dst, fieldnames=list(dict.fromkeys(k for row in rows for k in row))
        )
        writer.writeheader()
        writer.writerows(rows)
    if args.follow:
        tracked = [r for r in rows if not r.get("excluded")]
        for window in sorted({r["tracking_loops"] for r in tracked}):
            sites = [r for r in tracked if r["tracking_loops"] == window]
            print(
                window,
                "loops,",
                len(sites),
                "sites, deaths after local resolution / all deaths",
                sum(r["our_late_deaths"] for r in sites),
                "/",
                sum(r["our_deaths"] for r in sites),
                "losses to other groups",
                sum(r["our_losses_to_other_sites"] for r in sites),
                "friendly fire deaths",
                sum(r["our_friendly_fire_deaths"] for r in sites),
            )
            for stats in exchange_summary(sites, prefixes, checkpoints):
                print("Starting groups at exercise end", stats)
            defenses = [r for r in sites if r["objective"] == "protect_workers"]
            if defenses:
                wins = [r for r in defenses if r["result"] == "win"]
                print(
                    window,
                    "loops, original worker deaths",
                    sum(r["original_worker_deaths"] for r in defenses),
                    "in",
                    len(defenses),
                    "defenses, including",
                    sum(r["original_worker_deaths"] for r in wins),
                    "in",
                    len(wins),
                    "wins",
                )
    if args.alone:
        rows = list(summarize(catalog, games))
    for n in sorted({r["total_sites"] for r in rows}):
        local = [r for r in rows if r["total_sites"] == n]
        for objective in ("protect_workers", "hold"):
            group = [r for r in local if r["objective"] == objective]
            if group:
                scored = [
                    r
                    for r in group
                    if r["ours_resets"] is not None and not r["local_orders"]
                ]
                if scored:
                    print(
                        n,
                        "sites,",
                        objective,
                        sum(r["ours_resets"] > 0 for r in scored),
                        "of",
                        len(scored),
                        "groups without a local order showed weapon activity",
                    )
                legacy = [r for r in group if r["drill_id"]]
                if legacy:
                    print(
                        n,
                        "sites,",
                        len(legacy),
                        "existing drill attempts,",
                        len({r["drill_id"] for r in legacy}),
                        "distinct drills",
                    )
                unique, peak_uses = source_counts(group)
                print(
                    n,
                    "sites,",
                    objective,
                    len(group) - len(legacy),
                    "attempts from",
                    unique,
                    "distinct pro contacts, most uses of one contact",
                    peak_uses,
                )
        peak = sum(r["site"] == 1 and r["simultaneous_damage"] == n for r in local)
        print(
            n,
            "sites,",
            peak,
            "of",
            len(local) // n,
            "with damage at every site within 22 loops,",
            dict(
                Counter(
                    r["result"] if r["result"] != "loss" else r["reason"] for r in local
                )
            ),
        )
    for game in games:
        if game["concurrent"]["macro"]:
            print(game["id"], game["p1_start_xy"], game["concurrent"]["macro"])
