"""Small, isolated opening-order experiment. Never enters the promotion data."""

from copy import deepcopy

import drill_worker
from freeze import index
from loop import digest, read, require, sha
from order_score import compare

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
    for field in ("cohort", "observed"):
        trial[field] = [slots[t] for t in trial[field]]
    for phase in ("start", "end"):
        for side in ("p1", "p2"):
            for unit in row["fight_snapshots"][phase][side]:
                slot = slots[unit["tag"]]
                require((slot <= row["p1_start_cnt"]) == (side == "p1"), "foreign unit")
                unit["tag"] = slot
    return row


def analyze(reports, ids):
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
    if number % 2:
        arms.reverse()
    drill_worker.write_json(plan, {"seed": seed, "arms": arms, "scenario_ids": PILOT})
    manifest, selected, data = drill_worker.prepare(
        snapshot,
        arena,
        None,
        snapshot / "tools/arena-scenarios.json",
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
    result = analyze(reports, PILOT)
    result.update(candidate=snapshot.name, seed=seed, order=arms)
    drill_worker.write_json(folder / "comparison.json", result)
    return result
