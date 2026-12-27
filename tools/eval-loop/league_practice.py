"""Credit the union of paired SC2 drill intervals while the scheduler is idle."""

import argparse
import hashlib
import json
import math
from pathlib import Path


def displaced_start(row, plan):
    """Recover remote spawns in archived open fights from the first observation."""
    if row.get("formation_check"):
        return bool(row["formation_check"]["displaced"])
    sample = (row.get("fight_snapshots") or {}).get("start")
    center = row.get("arena_cx"), row.get("arena_cy")
    if (
        not plan
        or not sample
        or None in center
        or plan.get("id") != row.get("id")
        or plan.get("terrain", "open") != "open"
        or plan.get("scoring_mode", "combat") != "combat"
        or any(
            plan.get(key)
            for key in (
                "use_main_base",
                "use_p2_main_base",
                "breach_anchor",
                "allow_macro",
                "p1_loaded_transports",
                "p2_loaded_transports",
                "p1_starter_buildings",
                "p1_natural_units",
                "p2_natural_units",
                "fights",
            )
        )
    ):
        return False
    for side in ("p1", "p2"):
        positions = {}
        for name, _, dx, dy in plan.get(side + "_units", []):
            positions.setdefault(name, []).append((center[0] + dx, center[1] + dy))
        for u in sample.get(side, []):
            targets = positions.get(u["type"])
            if targets and min(math.dist((u["x"], u["y"]), xy) for xy in targets) > 12:
                return True
    return False


def combat_sites(row):
    """Only compare active control when a starting fighter received an order."""
    data = row.get("concurrent") or {}
    return [
        f
        for f in data.get("fights", ())
        if f.get("starting_tags")
        and f["starting_tags"][0]
        and (f.get("source") or {}).get("objective") != "protect_workers"
    ]


def requires_front_qualification(row):
    return bool(
        row.get("scoring_mode") != "non-combat" and row.get("rival_sha256")
        and (row.get("concurrent") or row.get("planned_fronts") or "decision_training" in row)
    )


def front_qualification_problem(row):
    if not requires_front_qualification(row):
        return None
    training = row.get("decision_training")
    if not isinstance(training, dict) or not training:
        return "missing front qualification"
    if training.get("eligible") is not True:
        sites = training.get("fronts_failing_gate") or []
        if sites:
            return "front order gate failed at " + ", ".join(map(str, sites))
        return "excluded front qualification"
    fronts = (row.get("concurrent") or {}).get("fights")
    if (
        training.get("audit_status") != "audited"
        or not row.get("fight_replay_sha256")
        or not row.get("decision_auditor_sha256")
        or training.get("replay_sha256") != row["fight_replay_sha256"]
        or not fronts
        or training.get("qualified_fronts") != len(fronts)
    ):
        return "unverified front qualification"
    return None


def status(row):
    if (
        row["end_reason"] in ("early_match_end", "error")
        or row["win_type"] == "invalid_setup"
        or row.get("two_base_valid") is False
        or (row.get("concurrent") or {}).get("valid") is False
        or (
            row.get("runby_window") is not None
            and not row["runby_window"].get("complete")
        )
        or (row.get("formation_check") or {}).get("displaced")
    ):
        return "incomplete"
    if row["winner"] not in ("Mothman", "MicroDummy", "Mothman-P1", "Mothman-P2", "Draw"):
        return "unscored"
    if not row["allow_macro"] and (
        row["macro_buildings_built"] or row["macro_workers_trained"]
    ):
        return "extra production"
    if not sum((row["p1_ability_accepted"] or {}).values()):
        return "no accepted orders"
    if problem := front_qualification_problem(row):
        return problem
    sites = combat_sites(row)
    if sites and all(f.get("orders") == 0 for f in sites) and not row["allow_macro"]:
        return "no army orders"
    return "played"


def verdict(row):
    # The legacy duel wire format calls player one "Mothman" for all controllers.
    if status(row) in ("incomplete", "unscored") or front_qualification_problem(row):
        return ""
    return {"Mothman": "win", "MicroDummy": "loss", "Mothman-P1": "win", "Mothman-P2": "loss", "Draw": "draw"}[row["winner"]]


def comparable(a, b):
    if a.get("rival_sha256") or b.get("rival_sha256"):
        if a.get("rival_sha256") != b.get("rival_sha256") or a.get("p2_bot") != b.get("p2_bot"):
            return "different live rival"
        if any(
            not r.get("rival_accepted")
            or not sum((r.get("p1_ability_accepted") or {}).values())
            or r["end_reason"] == "no_damage_stalemate"
            for r in (a, b)
        ):
            return "inactive live rival"
    if status(a) != "played":
        return "control " + status(a)
    if status(b) != "played":
        return status(b)
    concurrent = requires_front_qualification(a)
    if concurrent != requires_front_qualification(b):
        return "different front qualification scope"
    if concurrent and a.get("decision_auditor_sha256") != b.get("decision_auditor_sha256"):
        return "different front qualification tools"
    if a.get("runby_window") or b.get("runby_window"):
        if not a.get("runby_window") or not b.get("runby_window"):
            return "different runby windows"
        for row in (a, b):
            window = row["runby_window"]
            if (
                window.get("limit") != a["runby_window"].get("limit")
                or window.get("owner_loop") != row["end_loop"]
                or window.get("limit") != row["end_loop"] - row["start_loop"]
            ):
                return "different runby windows"
    for k in (
        "id",
        "duel_seed",
        "p1_start_xy",
        "arena_cx",
        "arena_cy",
        "p1_start_types",
        "p2_start_types",
        "applied_p1_upgrade_ids",
        "applied_p2_upgrade_ids",
    ):
        if a[k] != b[k] or (
            k in ("duel_seed", "p1_start_xy") and not a[k] and a[k] != 0
        ):
            return "different or unknown " + k
    return "paired"


def load(path):
    if path.is_symlink():
        raise ValueError(f"Redirected file: {path.name}")
    return json.loads(path.read_bytes())


def entry(root, fixture, bot, now):
    """Use only a completed single duel and the interval known to be inside it."""
    directory = root / bot
    if not bot or bot in (".", "..") or Path(bot).name != bot or directory.is_symlink():
        return None
    path = directory / "status.json"
    if not path.is_file():
        return None
    meta = load(path)
    if meta["state"] != "played" or meta["exit"] != 0:
        return None
    report = load(directory / "arena.json")
    [row] = report["scenarios"]
    start, end = meta["started"], meta["finished"]
    duration = report["sc2_duel_wall_ms"] / 1000
    if not (
        meta["id"] == row["id"] == fixture["id"]
        and meta["bot"] == row.get("challenger", "Mothman") == bot
        and report["mode"] == "duel"
        and report["opponent_mode"] in ("self", "dummy")
        and report["engine"].startswith("SC2_x64_")
        and report["map"] == fixture["map"]
        and row["duel_seed"] == fixture["seed"]
        and (not row.get("concurrent") or row["concurrent"].get("valid") is True)
        and meta["reason"] == row["end_reason"]
        and meta["winner"] == row["winner"]
        and 0 < start < end <= now
        and 0 < duration <= end - start + 0.001
    ):
        return None
    case = root / "case.json"
    plan = None
    if case.is_file():
        [plan] = load(case)["scenarios"]
        row["planned_fronts"] = len(plan.get("fights") or [])
    if (
        row.get("fight_snapshots") and not row.get("formation_check")
        and (plan is None or displaced_start(row, plan))
    ):
        return None
    row["decision_auditor_sha256"] = report.get("decision_auditor_sha256")
    # The arena timer excludes worker startup and teardown. Conservatively
    # allow for the entire overhead at either end when merging workers.
    return row, (max(start, end - duration), min(end, start + duration))


def paired_spans(folder, plan, since, now):
    for fixture in plan["fixtures"]:
        case = hashlib.sha256(fixture["id"].encode()).hexdigest()[:16]
        root = folder / case
        if fixture["case"] != case or root.is_symlink():
            continue
        control = None
        for bot in fixture["bots"]:
            if bot == "Mothman":
                continue
            path = root / bot / "status.json"
            if (
                Path(bot).name != bot
                or bot == ".."
                or not path.is_file()
                or path.stat().st_mtime <= since
            ):
                continue
            if control is None:
                control = entry(root, fixture, "Mothman", now)
                if control is None or status(control[0]) != "played":
                    break
            other = entry(root, fixture, bot, now)
            if other and comparable(control[0], other[0]) == "paired":
                yield control[1]
                yield other[1]


def credit_league(runtime, state, lanes, now):
    """Run only between scheduler SC2 jobs. Persist the cursor with the budget."""
    config = runtime / "league-practice.json"
    if not config.exists() or "sc2" in state.get("active", {}):
        return
    try:
        pin = load(config)
        folder = (runtime / pin["folder"]).resolve()
        if not folder.is_relative_to((runtime / "checks").resolve()):
            raise ValueError("League must be under runtime/checks")
        manifest = folder / "plan.json"
        data = manifest.read_bytes()
        if manifest.is_symlink() or hashlib.sha256(data).hexdigest() != pin["sha256"]:
            raise ValueError("League manifest changed")
        # Discard gaps older than the last scheduled SC2 job, including a
        # failed match. Never reuse an interval on restart or re-registration.
        prior = state.get("league_practice", {})
        last = max(
            (state["jobs"].get(lane, {}).get("finished", 0) for lane in lanes),
            default=0,
        )
        cursor = max(prior.get("through", 0), last)
        spans = paired_spans(folder, json.loads(data), cursor, now)
        added = 0.0
        for start, end in sorted(spans):
            if end > max(cursor, start):
                added += end - max(cursor, start)
                cursor = end
        if not math.isfinite(added):
            raise ValueError("Invalid elapsed time")
        state["league_practice"] = {
            "through": cursor,
            "seconds": prior.get("seconds", 0) + added,
            "added": added,
            "checked": now,
            "folder": pin["folder"],
        }
        state["practice_seconds"] = state.get("practice_seconds", 0) + added
        state.pop("league_error", None)
    except (
        OSError,
        ValueError,
        TypeError,
        KeyError,
        AttributeError,
        OverflowError,
    ) as exc:
        state["league_error"] = str(exc)


def register(runtime, folder):
    folder = folder.resolve()
    folder.relative_to((runtime / "checks").resolve())
    path = folder / "plan.json"
    if not load(path)["fixtures"]:
        raise ValueError("Empty league")
    pin = {
        "folder": str(folder.relative_to(runtime)),
        "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
    }
    config = runtime / "league-practice.json"
    temp = config.with_suffix(".tmp")
    temp.write_text(json.dumps(pin) + "\n")
    temp.replace(config)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    register(Path(__file__).resolve().parent / "runtime", parser.parse_args().folder)
