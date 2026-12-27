"""Read offline SC2 tactical duel reports and compare observed fixtures."""

import hashlib
import json
import math
from pathlib import Path

WINNERS = {
    "dummy": {"Mothman": "win", "MicroDummy": "loss", "Draw": "draw"},
    "self": {"Mothman-P1": "win", "Mothman-P2": "loss", "Draw": "draw"},
}
POINTS = {"loss": 0.0, "draw": 0.5, "win": 1.0}
RACES = ("Protoss", "Terran", "Zerg")
WIN_TYPES = (
    "ko",
    "points",
    "draw",
    "escape_jump_pass",
    "econ_pass",
    "econ_fail",
    "runby_pass",
    "runby_fail",
    "non_combat_pass",
    "non_combat_fail",
)
REQUIRED_FIXTURE = (
    "race",
    "enemy_race",
    "category",
    "scoring_mode",
    "terrain",
    "p1_spec",
    "p2_spec",
    "p1_start_types",
    "p2_start_types",
)
OPTIONAL_FIXTURE = (
    "p1_start_cnt",
    "p2_start_cnt",
    "p1_upgrades",
    "p2_upgrades",
    "applied_p1_upgrade_ids",
    "applied_p2_upgrade_ids",
    "allow_macro",
    "empty_opposition",
    "duel_seed",
    "p1_start_xy",
    "two_base_setup",
    "turret_cover",
    "turret_xy",
    "p2_feint_loops",
    "feint_setup",
    "focus_check",
    "focus_setup",
    "cloak_setup",
    "arena_cx",
    "arena_cy",
    "p2_bot",
    "p2_worker_micro",
    "p1_minerals_target",
    "p1_vespene_target",
    "p1_starter_buildings_actual",
    "pass_net_econ_min",
    "pass_kite_kills_min",
    "pass_workers_killed_min",
    "expected_abilities",
    "min_expected_casts",
    "requires_5014",
    "non_combat_objective",
    "effective_map",
    "scenario_sha256",
)
METRICS = (
    "trade_ratio",
    "win_margin",
    "p1_lost_val",
    "p2_lost_val",
    "p1_end_types",
    "p2_end_types",
    "p1_survivor_hp_shortfall",
    "p2_survivor_hp_shortfall",
    "net_econ_score",
    "pass_net_econ_min",
    "workers_lost",
    "other_worker_losses",
    "two_base",
    "feint",
    "focus",
    "focus_check",
    "mining_uptime_pct",
    "mining_uptime_basis",
    "minerals_gathered",
    "idle_mineral_carriers_end",
    "max_idle_cargo_loops",
    "runby_score",
    "enemy_workers_killed",
    "pass_workers_killed_min",
    "non_combat_score",
    "p1_blinks",
    "p1_weapon_activity",
    "detector_attack_orders",
    "expected_ability_attempted",
    "expected_ability_accepted",
    "p1_ability_accepted",
    "p1_ability_rejected",
    "p1_ability_unconfirmed",
    "spell_verified",
    "spell_patch_gated",
    "decision_training",
)
INFRA_ENDINGS = {"timeout", "wall_timeout", "sc2_game_ended", "crash", "error"}


def _label(value):
    return isinstance(value, str) and bool(value.strip())


def _read_report(path):
    path = Path(path)
    data = path.read_bytes()
    report = json.loads(data)
    if not isinstance(report, dict) or report.get("mode") != "duel":
        raise ValueError(f"{path}: expected an arena duel report")
    if report.get("opponent_mode") not in ("dummy", "self"):
        raise ValueError(f"{path}: unrecognized opponent mode")
    for key in ("engine", "map"):
        if not _label(report.get(key)):
            raise ValueError(f"{path}: missing {key}")
    rows = report.get("scenarios")
    if not isinstance(rows, list):
        raise TypeError(f"{path}: scenarios must be a list")
    index = {}
    for row in rows:
        if not isinstance(row, dict) or not _label(row.get("id")):
            raise ValueError(f"{path}: scenario entry lacks an ID")
        sid = row["id"]
        if sid in index:
            raise ValueError(f"{path}: duplicate scenario {sid}")
        index[sid] = row
    summary = report.get("summary")
    if (
        isinstance(summary, dict)
        and "total" in summary
        and summary["total"] != len(index)
    ):
        raise ValueError(f"{path}: summary total differs from scenario count")
    provenance = {
        key: report.get(key)
        for key in ("engine", "map", "opponent_mode", "rev_id", "commit_id")
    }
    provenance.update(path=str(path.resolve()), sha256=hashlib.sha256(data).hexdigest())
    return report, index, provenance


def _two_base_problem(row):
    sites = ("main", "natural")
    setup, metrics = row.get("two_base_setup"), row.get("two_base")
    errors = row.get("two_base_errors", [])
    if not isinstance(errors, list) or not all(isinstance(e, str) and e for e in errors):
        return "invalid two-base diagnostics"
    if errors:
        return ", ".join(errors)
    if type(row.get("start_loop")) is not int or row["start_loop"] < 0:
        return "invalid two-base start loop"
    if row.get("two_base_valid") is not True or any(
        not isinstance(data, dict) or data.keys() != set(sites)
        for data in (setup, metrics)
    ):
        return "missing or unverified two-base defense"
    total = 0
    shelter = row.get("id", "").startswith("sc2-def-shelter-")
    timed = row.get("id", "").startswith("sc2-def-dual-air-") or any(
        isinstance(site, dict) and "hall_focus_loops" in site for site in setup.values()
    )
    schedule = None
    for site in sites:
        start, end = setup[site], metrics[site]
        if not isinstance(start, dict) or not isinstance(end, dict):
            return f"missing {site} defense data"
        xy = start.get("xy")
        if not (
            isinstance(xy, list)
            and len(xy) == 2
            and all(type(v) is int or (type(v) is float and math.isfinite(v)) for v in xy)
        ):
            return f"invalid {site} coordinates"
        safe = site == "natural" and shelter
        if start.get("shelter", False) is not safe:
            return f"wrong {site} shelter setup"
        for key, minimum in (("workers", 1), ("attackers", int(not safe)), ("defenders", 0)):
            if type(start.get(key)) is not int or start[key] < minimum:
                return f"invalid starting {site} {key}"
        if safe and (start["attackers"] or end.get("attack_orders") != 0):
            return "unexpected attackers at shelter"
        if type(end.get("attack_orders")) is not int or end["attack_orders"] < int(not safe):
            return f"missing {site} attack orders"
        if timed:
            timing = tuple(start.get(k) for k in ("setup_loop", "hall_focus_loops", "fight_loops"))
            ready, focus, limit = timing
            elapsed = row.get("elapsed_frames")
            if (any(type(n) is not int for n in timing)
                    or not 0 <= ready <= row["start_loop"] or not 0 <= focus <= limit or limit <= 0
                    or type(elapsed) is not int or elapsed < limit
                    or (schedule is not None and timing != schedule)):
                return f"invalid {site} attack schedule"
            schedule = timing
            targets = end.get("accepted_targets")
            if (not isinstance(targets, dict)
                    or set(targets) - {"hall", "approach", "worker", "search"}
                    or any(type(n) is not int or n <= 0 for n in targets.values())
                    or sum(targets.values()) != end["attack_orders"]
                    or ("hall" in targets) != (focus > 0)
                    or ("approach" in targets and focus == 0)
                    or ("worker" in targets or "search" in targets) != (focus < limit)):
                return f"invalid {site} attack targets"
        uptime = end.get("mining_uptime_pct")
        if type(uptime) not in (int, float) or not 0 <= uptime <= 100:
            return f"invalid {site} mining uptime"
        lost = end.get("workers_lost")
        if type(lost) is not int or not 0 <= lost <= start["workers"]:
            return f"invalid {site} worker losses"
        total += lost
    if setup["main"]["xy"] == setup["natural"]["xy"]:
        return "both defenses occupied the same site"
    if "scout_depot" in setup["natural"]:
        extra = row.get("other_worker_losses")
        if type(extra) is not int or extra < 0:
            return "invalid worker losses outside the starting cohorts"
        total += extra
    if timed or shelter or "scout_depot" in setup["natural"]:
        for site in sites:
            history = metrics[site].get("hall")
            if (
                not isinstance(history, list)
                or not history
                or any(
                    not isinstance(event, dict)
                    or event.get("state")
                    not in ("grounded", "flying", "missing", "destroyed")
                    for event in history
                )
            ):
                return f"missing {site} hall history"
            if history[-1]["state"] == "missing":
                return f"unknown {site} hall outcome"
    if type(row.get("workers_lost")) is not int or row["workers_lost"] != total:
        return "worker losses disagree with the two bases"
    return None


def _verdict(report, row):
    if row is None:
        return "missing", "scenario absent"
    if report.get("debug_errors") or report.get("error"):
        return "fault", "arena report contains runner errors"
    if row.get("opponent_mode", report["opponent_mode"]) != report["opponent_mode"]:
        return "fault", "scenario opponent mode disagrees with report"
    for key in ("race", "enemy_race"):
        if row.get(key) not in RACES:
            return "fault", f"unknown {key.replace('_', ' ')}"
    ending = row.get("end_reason")
    win_type = row.get("win_type")
    if (
        row.get("error")
        or row.get("timed_out")
        or (isinstance(ending, str) and ending in INFRA_ENDINGS)
        or win_type in ("timeout", "error")
    ):
        return "fault", "arena scenario ended with a runner fault"
    if row.get("rival_sha256") and row.get("scoring_mode") != "non-combat":
        if not row.get("rival_accepted") or not sum((row.get("p1_ability_accepted") or {}).values()):
            return "excluded", "both live controllers must issue accepted commands"
        if ending == "no_damage_stalemate":
            return "excluded", "live duel ended after a period without damage"
        if row.get("concurrent") or "decision_training" in row:
            qualification = row.get("decision_training") or {}
            if not qualification:
                return "excluded", "live concurrent duel requires a replay qualification"
            if qualification.get("eligible") is not True:
                fronts = qualification.get("fronts_failing_gate") or []
                if fronts:
                    return "excluded", "front order gate failed at " + ", ".join(map(str, fronts))
                reasons = qualification.get("reasons") or ["unverified qualification"]
                return "excluded", "replay qualification " + ", ".join(reasons)
            if (
                qualification.get("audit_status") != "audited"
                or not row.get("fight_replay_sha256")
                or qualification.get("replay_sha256") != row["fight_replay_sha256"]
                or not (row.get("concurrent") or {}).get("fights")
                or qualification.get("qualified_fronts") != len(row["concurrent"]["fights"])
            ):
                return "excluded", "qualification does not bind the arena replay"
    winner = row.get("winner")
    result = (
        WINNERS[report["opponent_mode"]].get(winner)
        if isinstance(winner, str)
        else None
    )
    concurrent_verdict = (
        win_type == "all_fronts"
        and row.get("rival_sha256")
        and (row.get("concurrent") or {}).get("valid") is True
    )
    if not result or not (win_type in WIN_TYPES or concurrent_verdict) or not _label(ending):
        return "fault", "missing or unrecognized arena verdict"
    if (
        (win_type == "draw" and result != "draw")
        or (result == "draw" and win_type not in ("draw", "all_fronts"))
        or (win_type.endswith("_pass") and result != "win")
        or (win_type.endswith("_fail") and result != "loss")
    ):
        return "fault", "contradictory arena verdict"
    dual = row["id"].startswith(("sc2-def-dual-", "sc2-def-shelter-")) or any(
        key in row for key in ("two_base_setup", "two_base", "two_base_valid", "two_base_errors")
    )
    if dual:
        problem = _two_base_problem(row)
        if problem:
            return "excluded", problem
    if "cloak_setup" in row:
        setup = row["cloak_setup"] or {}
        if (setup.get("roster_ok") is not True or not setup.get("expected")
                or setup.get("observed") != setup["expected"]):
            return "excluded", "starting cloak did not cover the requested units"
    if "focus_check" in row and (
        row.get("focus_valid") is not True or not row.get("focus_setup")
        or not row.get("focus_check") or not row.get("focus")
    ):
        return "excluded", "could not verify target visibility, starting ranges or final enemy roster"
    if row.get("turret_cover") and (
        row.get("turret_cover_valid") is not True or not row.get("turret_xy")
    ):
        # Keep the rest of the shard usable when no suitable site existed.
        return "excluded", "observed turret coverage did not match the requested setup"
    if "p2_feint_loops" in row and (
        row.get("feint_valid") is not True or not row.get("feint_setup")
        or not row.get("feint")
        or (row["p2_feint_loops"] and not row["feint"].get("withdraw_orders"))
    ):
        return "excluded", "missing powered Cannon, starting forces, upgrades or retreat orders"
    details = f"{result} by {win_type.replace('_', ' ')} ({ending.replace('_', ' ')})"
    score, minimum = row.get("net_econ_score"), row.get("pass_net_econ_min")
    if isinstance(score, (int, float)) and isinstance(minimum, (int, float)):
        details += f", net economy {score:g}/{minimum:g}"
        if isinstance(row.get("workers_lost"), int):
            details += f", workers lost {row['workers_lost']}"
    elif isinstance(row.get("trade_ratio"), (int, float)):
        details += f", trade {row['trade_ratio']:g}x"
    if dual:
        for site in ("main", "natural"):
            stats = row["two_base"][site]
            details += (
                f", {site} lost {stats['workers_lost']}/{row['two_base_setup'][site]['workers']} workers"
                f" with {stats['mining_uptime_pct']:g}% mining uptime"
            )
            if "accepted_targets" in stats:
                targets = stats["accepted_targets"]
                details += (
                    f", {targets.get('hall', 0)} orders targeting the hall"
                    f", {targets.get('worker', 0)} targeting workers"
                    f", {targets.get('search', 0)} searching for workers"
                )
            if "scout_depot" in row["two_base_setup"]["natural"]:
                states = [e["state"] for e in stats["hall"]]
                outcome = (
                    "landed"
                    if states[-1] == "grounded" and "flying" in states
                    else states[-1]
                )
                details += f", original hall {outcome}"
        if row.get("other_worker_losses"):
            details += f", lost {row['other_worker_losses']} additional workers"
    if "cloak_setup" in row:
        details += f", {row['cloak_setup']['observed']} started cloaked"
        if "detector_attack_orders" in row:
            orders = row["detector_attack_orders"]
            details += f", {sum(orders.values())} direct attack orders on detectors"
            if orders.get("35"):
                details += f" ({orders['35']} from Viking fighters)"
    if "focus_check" in row:
        check, stats = row["focus_check"], row["focus"]
        details += f", first observed target {stats['first_target'] or 'unknown'}"
        details += f", {stats['survivors']} surviving {check['shooter']} units"
        details += f", {stats['cooldown_rises']} weapon cooldown rises"
        if stats["first_loss_loop"] is not None:
            details += f" ({stats['before_loss']} before first loss at loop {stats['first_loss_loop']})"
        details += f", {stats['guards_lost']} {check['guard']} units lost"
        details += f", {check['target']} {'cleared' if stats['cleared'] else 'alive'}"
    if "p2_feint_loops" in row:
        stats = row["feint"]

        def distance(key):
            value = stats.get(key)
            return "unseen" if value is None else f"{value:.1f}"

        duration = row["p2_feint_loops"] or 48
        details += f", farthest Zealot {distance('zealot_peak')} tiles from Cannon in first {duration} loops"
        details += f", closest Zergling started {distance('ling_start')} tiles from Nexus"
        if row["p2_feint_loops"]:
            details += f", retreat peak {distance('ling_peak')}"
            peak, start, end = (stats.get(k) for k in ("ling_peak", "ling_start", "ling_return"))
            if peak is None or start is None or peak <= start:
                details += " (no retreat observed)"
            elif end is None or end >= peak:
                details += " (no return observed)"
        details += f", closest approach {distance('ling_return')}"
    return result, details


def _difference(report, row, base_report, base_row):
    for key in (
        "engine",
        "map",
        "opponent_mode",
        "map_sha256",
        "catalog_sha256",
        "runner_sha256",
    ):
        if report.get(key) != base_report.get(key):
            return f"report {key} differs"
    if row.get("concurrent") and (
        report.get("decision_auditor_sha256") != base_report.get("decision_auditor_sha256")
    ):
        return "front qualification tool differs"
    for arm, doc in (("candidate", report), ("baseline", base_report)):
        if not any(_label(doc.get(key)) for key in ("commit_id", "rev_id")):
            return f"{arm} revision provenance missing"
    if row.get("rival_sha256") or base_row.get("rival_sha256"):
        rival = row.get("rival_sha256")
        if (not isinstance(rival, str) or len(rival) != 64 or rival != base_row.get("rival_sha256")
                or not row.get("p2_bot") or row["p2_bot"] != base_row.get("p2_bot")
                or report["opponent_mode"] != "self"):
            return "live opponent differs"
    elif report["opponent_mode"] == "self" and (
        report.get("commit_id") or report.get("rev_id")
    ) != (base_report.get("commit_id") or base_report.get("rev_id")):
        return "self-play opponent changes with revision"
    empty = all(
        r.get("empty_opposition") is True
        and r.get("scoring_mode") == "non-combat"
        and _label(r.get("scenario_sha256"))
        and r.get("p2_spec") == ""
        and r.get("p2_start_cnt") == 0
        and r.get("p2_start_types") == {}
        for r in (row, base_row)
    )
    for key in REQUIRED_FIXTURE:
        if empty and key in ("p2_spec", "p2_start_types"):
            continue
        if not row.get(key) or not base_row.get(key):
            return f"scenario {key} missing"
    # These drills run in isolated lobbies. A different setup tick can
    # change the opening worker orders even with the same attack offset.
    if "two_base_setup" in row and row.get("start_loop") != base_row.get("start_loop"):
        return "scenario start_loop differs"
    for key in REQUIRED_FIXTURE + OPTIONAL_FIXTURE:
        if row.get(key) != base_row.get(key):
            return f"scenario {key} differs"
    return None


def cooldown_rejections(row):
    """Follow a rejected order only through the same actor and ability ID."""
    commands = row.get("p1_command_log")
    if commands is None:
        # Older reports sample one request per ability and result. They
        # establish presence, never the total count or retry history.
        return [
            {"ability": x["ability"], "loop": x["loop"], "sampled": True}
            for x in row.get("p1_order_samples", [])
            if x.get("result") == 6
        ]
    previous = {}
    pending = {}
    errors = []
    for tick, ability, result, actors, *_ in commands:
        for tag in actors:
            key = (tag, ability)
            if key in pending:
                pending.pop(key).update(
                    retry=tick, retry_result=result, retry_group_size=len(actors)
                )
            # A group receipt cannot establish the success of one caster.
            if result == 1 and len(actors) == 1:
                previous[key] = tick
        if result != 6:  # SC2 ActionResult.Cooldown
            continue
        error = {"ability": ability, "loop": tick, "sampled": False, "actors": actors}
        errors.append(error)
        if len(actors) == 1:
            actor_key = (actors[0], ability)
            error.update(previous_accepted=previous.get(actor_key), retry=None)
            pending[actor_key] = error
    for error in errors:
        if len(error["actors"]) != 1:
            continue
        tag = error["actors"][0]
        # Queries run before commands. The retry tick can show an offer.
        error["offered_again"] = next(
            (
                w["loop"]
                for w in row.get("p1_ability_windows", [])
                if w["loop"] > error["loop"]
                and (error["retry"] is None or w["loop"] <= error["retry"])
                for g in w["groups"]
                if error["ability"] in (g["available"] or [])
                and any(a[0] == tag for a in g["actors"])
            ),
            None,
        )
    return errors


def _metrics(row):
    if row is None:
        return {}
    result = {key: row[key] for key in METRICS if key in row}
    if "p1_command_log" in row or "p1_order_samples" in row:
        result["cooldown_rejections"] = cooldown_rejections(row)
    return result


def summarize(path, baseline=None):
    """Return per-scenario diagnostics and P1 points deltas (win 1, draw .5, loss 0).

    A baseline enables comparisons on the union of IDs. Missing or faulty arms
    have no delta. Legacy reports permit observed fixture matching, which cannot
    attest catalog or map bytes unless the producer provides their hashes.
    """
    report, rows, provenance = _read_report(path)
    base_report, base_rows, base_provenance = (
        _read_report(baseline) if baseline is not None else (None, {}, None)
    )
    summaries = []
    for sid in rows.keys() | base_rows.keys():
        row, base_row = rows.get(sid), base_rows.get(sid)
        metadata = row if row is not None else base_row
        result, diagnostic = _verdict(report, row)
        metrics = _metrics(row)
        if metrics.get("cooldown_rejections"):
            abilities = sorted({x["ability"] for x in metrics["cooldown_rejections"]})
            diagnostic += " | cooldown rejection for " + ", ".join(map(str, abilities))
        base_result = None
        delta = None
        comparison = "no baseline"
        if base_report is not None:
            base_result, base_diagnostic = _verdict(base_report, base_row)
            if result not in POINTS:
                comparison = f"candidate {result}"
            elif base_result not in POINTS:
                comparison = f"baseline {base_result}: {base_diagnostic}"
            else:
                difference = _difference(report, row, base_report, base_row)
                if difference:
                    comparison = difference
                else:
                    comparison = "comparable observed fixture"
                    delta = POINTS[result] - POINTS[base_result]
                    if "two_base_setup" in row:
                        changed = [
                            site for site in ("main", "natural")
                            if row["two_base"][site].get("release_facing")
                            != base_row["two_base"][site].get("release_facing")
                        ]
                        if changed:
                            diagnostic += " | starting angles differ or missing at " + " and ".join(changed)
            diagnostic += f" | {comparison}"
        summaries.append(
            {
                "id": sid,
                "race": metadata.get("race"),
                "enemy_race": metadata.get("enemy_race"),
                "category": metadata.get("category"),
                "source": metadata.get("source"),
                "origin_match_id": metadata.get("origin_match_id"),
                "patterns": metadata.get("patterns", []),
                "scoring_mode": metadata.get("scoring_mode"),
                "result": result,
                "baseline_result": base_result,
                "delta": delta,
                "diagnostic": diagnostic,
                "comparison": comparison,
                "metrics": metrics,
                "baseline_metrics": _metrics(base_row),
                "provenance": provenance,
                "baseline_provenance": base_provenance,
            }
        )
    return sorted(summaries, key=lambda item: item["id"])
