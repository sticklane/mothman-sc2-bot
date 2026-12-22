"""Small, isolated opening-order experiment. Never enters the promotion data."""

import json
import secrets
import sqlite3
from collections import Counter
from contextlib import closing
from copy import deepcopy

import drill_worker
import owm_dataset
from freeze import index
from loop import digest, read, require, sha
from order_score import compare, delivery, first_exchange, same_fixture
from tactics import _verdict

# Repeated early-defense and open-field starts. Include successful defenses
# as controls. Selection cannot depend on either arm's result.
PILOT = (
    "sc2-real-p06-early-12pool-zealot-adept-vs-lings",
    "sc2-real-p03-outnumbered-stalkers-vs-lings",
    "sc2-real-t03-outnumbered-bio-vs-lings",
    "sc2-real-t06-early-12pool-marines-reaper-vs-lings",
    "sc2-real-z01-lings-vs-marines-open",
    "sc2-real-z03-hydra-roach-vs-stalker-zealot",
)


# Only plain ground combat at zero research. No activated abilities, transports,
# active modes, burrowed forms, workers, air units or spellcasters.
RACES = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}
UNITS = {
    "P": {"Zealot", "Stalker", "Immortal", "Archon"},
    "T": {"Marine", "Marauder"},
    "Z": {"Zergling", "Roach", "Hydralisk", "Ultralisk"},
}
FIELD = """
select g.source, j.year, j.baseBuild, c.sha, c.side, c.seq, c.tick,
       c.x, c.y, s.matchup, c.context
from games g join game_builds j using(sha) join sides s using(sha)
join cases c using(sha,side)
where g.split='train' and coalesce(g.error,'')='' and c.role='field'
  and ((g.source='pro' and j.year between 2024 and 2026)
       or (g.source='loop' and s.bot=1))
"""


def field_cases(runtime):
    path = runtime / "play/decisions/decisions.sqlite"
    if not path.is_file():
        return
    reviewed = {r["sha"] for r in owm_dataset.examples(runtime) if not r["held_out"]}
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        for row in db.execute(FIELD):
            source, year, build, game, side, seq, tick, x, y, matchup, raw = row
            if source == "loop" and game not in reviewed:
                continue
            races = matchup.split("v")
            if len(races) != 2 or not all(r in UNITS for r in races):
                continue
            ctx = json.loads(raw)
            groups = ctx.get("sample")
            if (
                ctx.get("static") != []
                or not isinstance(groups, list)
                or len(groups) != 2
            ):
                continue
            if not all(
                isinstance(group, dict)
                and (group.keys() | set(types)) <= UNITS[race]
                and all(type(n) is int and n > 0 for n in group.values())
                and 2 <= sum(group.values()) <= 10
                for race, group, types in zip(
                    races, groups, (ctx["ours"], ctx["theirs"])
                )
            ):
                continue
            family = " vs ".join(sorted("+".join(sorted(group)) for group in groups))
            yield {
                "source": source,
                "year": year,
                "baseBuild": build,
                "sha": game,
                "side": side,
                "seq": seq,
                "tick": tick,
                "x": x,
                "y": y,
                "matchup": matchup,
                "sample": groups,
                "family": family,
                "family_fold": int(digest(family), 16) % 5,
                "id": "field-" + digest(groups)[:20],
            }


def rotate(pool, prior, seed):
    """One slot per source and controlled race. Count plans, including skips."""
    exposure = {
        key: Counter(row[key] for row in prior)
        for key in ("sha", "id", "family", "matchup")
    }
    # A single replay can contain several different families. Never allow
    # that replay to supply a training case and a held-out case in one fold.
    folds = {row["sha"]: row["family_fold"] for row in prior}
    chosen = []
    used = {key: set() for key in exposure}

    def priority(row):
        # Prefer fresh starts and families, then underrepresented matchups.
        return (
            row["family"] in used["family"],
            row["matchup"] in used["matchup"],
            *(exposure[k][row[k]] for k in exposure),
            -row["year"],
            digest([seed, row["sha"], row["side"], row["seq"]]),
        )

    slots = [(source, race) for source in ("pro", "loop") for race in RACES]
    for source, race in sorted(slots, key=lambda slot: digest([seed, slot])):
        options = [
            r
            for r in pool
            if r["source"] == source
            and r["matchup"][0] == race
            and folds.get(r["sha"], r["family_fold"]) == r["family_fold"]
            and r["sha"] not in used["sha"]
            and r["id"] not in used["id"]
        ]
        if not options:
            return []
        pick = min(options, key=priority)
        chosen.append(pick)
        for key, values in used.items():
            values.add(pick[key])
    return chosen


def synthetic(case):
    def units(group, sign):
        return [
            [
                name.lower(),
                count,
                sign * (3.5 if name in {"Zealot", "Zergling", "Ultralisk"} else 4.5),
                2 * i - (len(group) - 1),
            ]
            for i, (name, count) in enumerate(sorted(group.items()))
        ]

    ours, theirs = case["sample"]
    return {
        "id": case["id"],
        "our_race": RACES[case["matchup"][0]],
        "enemy_race": RACES[case["matchup"][-1]],
        "description": case["family"],
        "terrain": "open",
        "category": "kiting-concave",
        "scoring_mode": "combat",
        "max_loops": 960,
        "p1_upgrades": [],
        "p2_upgrades": [],
        "p1_units": units(ours, -1),
        "p2_units": units(theirs, 1),
    }


def plan_batch(snapshot, folder, seed, arms):
    # Replay the original controls once with the wider terrain search.
    history = [read(path) for path in sorted(folder.parent.glob("*/plan.json"))]
    cases = []
    mode = "controls"
    catalog = snapshot / "tools/arena-scenarios.json"
    if any("rotation" in plan for plan in history):
        prior = [row for plan in history for row in plan.get("cases", [])]
        cases = rotate(list(field_cases(folder.parent.parent)), prior, seed)
        mode = "sampled" if cases else "insufficient samples"
    if cases:
        catalog = folder / "catalog.json"
        drill_worker.write_json(
            catalog, {"schema_version": 3, "scenarios": [synthetic(c) for c in cases]}
        )
    ids = [c["id"] for c in cases] or list(PILOT)
    drill_worker.write_json(
        folder / "plan.json",
        {
            "seed": seed,
            "arms": arms,
            "scenario_ids": ids,
            "rotation": mode,
            "cases": cases,
        },
    )
    return catalog, ids


def canonical(row):
    """Resolve process-local tags using the pre-order roster, never survivors."""
    row = deepcopy(row)
    trial = row.get("opening_trial")
    require(trial is not None, "no eligible combat opening")
    require("skipped" not in trial, trial.get("skipped"))
    tags = trial["slots"]
    require(
        isinstance(tags, list)
        and all(type(t) is int and t > 0 for t in tags)
        and len(tags) == len(set(tags)) == row["p1_start_cnt"] + row["p2_start_cnt"],
        "invalid initial identities",
    )
    slots = {tag: pos for pos, tag in enumerate(tags, start=1)}
    for field in ("cohort", "observed", "translated", "queued"):
        if field in trial:
            trial[field] = [slots[t] for t in trial[field]]
    for phase in ("start", "end"):
        for side in ("p1", "p2"):
            for unit in row["fight_snapshots"][phase][side]:
                slot = slots[unit["tag"]]
                require((slot <= row["p1_start_cnt"]) == (side == "p1"), "foreign unit")
                unit["tag"] = slot
    return row


def assigned_outcomes(rows, ids):
    """Report the assigned policies, including noncompliance, apart from exact pairs."""
    results, missing = [], {}
    points = {"win": 1, "draw": 0.5, "loss": 0}
    for sid in ids:
        try:
            a, b = (rows[arm][sid] for arm in ("attack", "retreat"))
            same_fixture(a, b)
            result = {"id": sid}
            for arm, row in (("attack", a), ("retreat", b)):
                require(
                    row["scoring_mode"] == "combat"
                    and not row.get("allow_macro")
                    and row["opponent_mode"] == "dummy"
                    and not row.get("fault"),
                    "invalid trial",
                )
                verdict, reason = _verdict(row, row)
                require(verdict in points, reason)
                t = row["opening_trial"]
                require(t["arm"] == arm, "wrong arm")
                skipped = t.get("skipped")
                exposure = {
                    "winner": verdict,
                    "skipped": skipped,
                    "offset": t.get("offset"),
                }
                if not skipped:
                    require(
                        t["ability"] == (23 if arm == "attack" else 16)
                        and type(t["accepted"]) is bool,
                        "invalid substitution",
                    )
                    cohort, direct, shifted, queued = delivery(t)
                    exposure.update(
                        accepted=t["accepted"],
                        actors=len(cohort),
                        direct=len(direct),
                        translated=len(shifted),
                        queued_only=len(queued),
                        active_group=t["accepted"] and direct | shifted == cohort,
                    )
                    try:
                        exposure["exchange"] = first_exchange(canonical(row), arm)
                    except (ValueError, KeyError, TypeError, AttributeError) as exc:
                        # An incomplete health sample cannot erase the assigned verdict.
                        exposure["exchange_missing"] = str(exc)
                result[arm] = exposure
            left, right = a["opening_trial"], b["opening_trial"]
            for key in (
                "release_layout",
                "release_facing",
                "decision_loop",
                "start_sha256",
            ):
                if key in left and key in right:
                    result["same_" + key] = left[key] == right[key]
            result["delta"] = (
                points[result["attack"]["winner"]] - points[result["retreat"]["winner"]]
            )
            results.append(result)
        except (ValueError, KeyError, TypeError, AttributeError) as exc:
            missing[sid] = str(exc)
    return {
        "rows": results,
        "planned": len(ids),
        "both_active": sum(
            all(r[arm].get("active_group", False) for arm in ("attack", "retreat"))
            for r in results
        ),
        "missing": missing,
        "mean_delta": sum(r["delta"] for r in results) / len(ids)
        if ids and not missing
        else None,
    }


def analyze(reports, ids):
    require(ids and len(set(ids)) == len(ids), "empty or repeated scenario ids")
    for key in ("rev_id", "commit_id", "engine", "map", "map_sha256", "catalog_sha256"):
        require(
            reports["attack"].get(key) == reports["retreat"].get(key),
            "different report " + key,
        )
    rows = {}
    for arm in ("attack", "retreat"):
        doc = reports[arm]
        require(
            not doc.get("error")
            and not doc.get("debug_errors")
            and doc["opponent_mode"] == "dummy",
            "faulty arena",
        )
        rows[arm] = {row["id"]: row for row in doc["scenarios"]}
        require(
            len(rows[arm]) == len(doc["scenarios"]) and rows[arm].keys() <= set(ids),
            "unexpected or repeated drill",
        )
    results, excluded = [], {}
    for sid in ids:
        try:
            a, b = (canonical(rows[arm][sid]) for arm in ("attack", "retreat"))
            result = compare(a, b)
            inputs = a["opening_trial"]["inputs"]
            require(
                inputs == b["opening_trial"]["inputs"]
                and set(inputs) == {"own", "visible", "selection"},
                "different decision inputs",
            )
            result.update(
                inputs=inputs, matchup=a["race"][0] + "v" + a["enemy_race"][0]
            )
            results.append(result)
        except (KeyError, TypeError, ValueError) as exc:
            excluded[sid] = str(exc)
    return {
        "scope": "dummy opening order only",
        "assigned": assigned_outcomes(rows, ids),
        "planned": len(ids),
        "pairs": results,
        "excluded": excluded,
        "executed_both": sum(p["executed_both"] for p in results),
    }


def run(snapshot, arena, folder, number, workers, *, lane="drill"):
    """Use one copy of the same frozen bot, runner, map, seed and spawn."""
    if not (snapshot / "tools/opening_trial.py").is_file():
        return  # A rotation already underway can still use an older candidate.
    identity = read(snapshot / "identity.json")
    require(
        snapshot.name == "candidate-" + digest(identity)[:20]
        and index(snapshot) == identity,
        "snapshot changed",
    )
    folder.mkdir(parents=True, exist_ok=False)
    plan = folder / "plan.json"
    seed = int(digest(["opening", lane, number])[:8], 16) or 1
    arms = ["attack", "retreat"]
    # Randomize before launch, once per batch. A whole batch shares a
    # first arm, so its six fixtures are not six independent assignments.
    if secrets.randbelow(2):
        arms.reverse()
    catalog, ids = plan_batch(snapshot, folder, seed, arms)
    manifest, selected, data = drill_worker.prepare(
        snapshot,
        arena,
        None,
        catalog,
        0,
        drill_worker.DEFAULT_IMAGE,
        plan,
    )
    manifest.update(
        duel_seed=seed,
        workers=min(len(selected), workers),
        opening_code_sha256=identity["tools/opening_trial.py"],
    )
    reference = None
    reports = {}
    for arm in arms:
        output = folder / arm
        current = dict(manifest, opening_trial=arm)
        rc = drill_worker.run(
            snapshot, output, arena, current, selected, data, reference
        )
        require(rc in (0, 2), f"{arm} trial failed")
        reference = output / "arena.json"
        require(
            sha(reference) == current["report_sha256"] and index(snapshot) == identity,
            "changed report or snapshot",
        )
        reports[arm] = read(reference)
    result = analyze(reports, ids)
    result.update(
        candidate=snapshot.name, seed=seed, order=arms, randomized_first_arm=arms[0]
    )
    drill_worker.write_json(folder / "comparison.json", result)
    return result
