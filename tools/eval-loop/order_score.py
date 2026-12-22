"""Score one matched P1 opening intervention against the same dummy.

The caller pairs reports from the same frozen candidate. The pre-action hash
identifies the raw state. The first owner sample can follow the opening order,
so its rounded coordinates are not a substitute for that hash.
"""

import math
import re
from collections import Counter

from tactics import _verdict


def _require(condition, reason):
    if not condition:
        raise ValueError(reason)


def _number(value):
    return type(value) in (float, int) and math.isfinite(value)


def _point(xy):
    return isinstance(xy, list) and len(xy) == 2 and all(map(_number, xy))


def _tags(values):
    _require(
        isinstance(values, list)
        and all(type(x) is int and x > 0 for x in values)
        and len(values) == len(set(values)),
        "invalid or repeated tags",
    )
    return set(values)


def _roster(units):
    _require(isinstance(units, list), "missing roster")
    _tags([u["tag"] for u in units])
    for u in units:
        _require(
            all(_number(u[k]) for k in ("x", "y", "hp", "shield", "value"))
            and u["hp"] > 0
            and u["shield"] >= 0
            and u["value"] > 0,
            "invalid unit state or value",
        )
    return {u["tag"]: u for u in units}


def _side(row, side, start, end):
    upgrades = row[side + "_upgrades"]
    applied = row["applied_" + side + "_upgrade_ids"]
    _require(
        isinstance(upgrades, list)
        and isinstance(applied, list)
        and len(set(upgrades)) == len(upgrades) == len(applied) == len(set(applied))
        and all(isinstance(name, str) and name for name in upgrades)
        and all(type(i) is int and i >= 0 for i in applied),
        "unconfirmed upgrades",
    )
    before, after = _roster(start[side]), _roster(end[side])
    _require(
        before
        and len(before) == row[side + "_start_cnt"]
        and Counter(u["type"] for u in before.values()) == row[side + "_start_types"],
        "incomplete starting roster",
    )
    _require(
        all(
            tag in before
            and u["type"] == before[tag]["type"]
            and u["value"] == before[tag]["value"]
            for tag, u in after.items()
        ),
        "reinforcement, morph or inconsistent unit value",
    )
    dead = before.keys() - after.keys()
    hp_delta = [
        unit["hp"] + unit["shield"] - after[tag]["hp"] - after[tag]["shield"]
        for tag, unit in before.items()
        if tag in after
    ]
    stats = {
        "start_value": sum(u["value"] for u in before.values()),
        "lost_value": sum(before[t]["value"] for t in dead),
        "start_count": len(before),
        "survivors": len(after),
        "start_hp_shield": sum(u["hp"] + u["shield"] for u in before.values()),
        "end_hp_shield": sum(u["hp"] + u["shield"] for u in after.values()),
        "survivor_damage": sum(max(0, diff) for diff in hp_delta),
    }
    return before, after, stats


def _score(row, arm, ability):
    _require(
        row["opponent_mode"] == "dummy"
        and row["scoring_mode"] == "combat"
        and not row.get("allow_macro")
        and not row.get("fault"),
        "not a combat dummy",
    )
    winner, reason = _verdict(row, row)
    _require(winner in ("win", "loss", "draw"), reason)
    trial = row["opening_trial"]
    _require(
        not trial.get("skipped")
        and trial["arm"] == arm
        and trial["ability"] == ability,
        "wrong opening order",
    )
    _require(
        type(row["duel_seed"]) is int
        and 0 < row["duel_seed"] < 2**32
        and _point(row["p1_start_xy"]),
        "invalid seed or spawn",
    )
    for key in (row["scenario_sha256"], trial["start_sha256"]):
        _require(re.fullmatch("[0-9a-f]{64}", key), "invalid digest")
    cohort, active, shifted, queued = delivery(trial)
    _require(
        cohort
        and active <= cohort
        and type(trial["accepted"]) is bool
        and _point(trial["target"])
        and type(trial["offset"]) is int
        and (
            trial["offset"] == 0
            or (
                trial["offset"] == 4
                and trial.get("step") == 4
                and trial.get("decision_loop") == row["start_loop"] + 4
                and trial.get("owner_loop") == trial["decision_loop"]
            )
        )
        and (trial["advance"] is None or _number(trial["advance"])),
        "invalid intervention",
    )

    snap = row["fight_snapshots"]
    # The trial harness excludes debug health/energy setup, unlike ordinary drills.
    _require(
        snap["version"] == 1 and snap["horizon_loops"] == 180 and snap["flags"] == [],
        "invalid snapshots",
    )
    start, end = snap["start"], snap["end"]
    _require(
        start
        and end
        and all(
            s["p2_source"] == "owner"
            and type(s["p2_loop"]) is int
            and type(s["loop"]) is int
            and abs(s["p2_loop"] - s["loop"]) <= 4
            for s in (start, end)
        ),
        "missing or stale owner sample",
    )
    elapsed = end["loop"] - start["loop"]
    origin = row["start_loop"]
    _require(
        type(origin) is int
        and origin >= 0
        and start["loop"] - origin in (0, 4)
        and type(row["end_loop"]) is int
        and end["loop"] <= row["end_loop"]
        and (
            elapsed == 180
            or (
                0 < elapsed < 180
                and row["win_type"] == "ko"
                and end["loop"] == row["end_loop"]
            )
        ),
        "invalid window",
    )
    p1, alive, own = _side(row, "p1", start, end)
    p2, _, enemy = _side(row, "p2", start, end)
    _require(
        not p1.keys() & p2.keys() and cohort <= p1.keys(), "foreign cohort or roster"
    )
    trade = (enemy["lost_value"] - own["lost_value"]) / (
        own["start_value"] + enemy["start_value"]
    )
    # Endpoint evidence cannot distinguish no contact from fully healed damage.
    result = {
        "winner": winner,
        "loops": elapsed,
        "order_offset": trial["offset"],
        "trade": trade,
        "accepted": trial["accepted"],
        "executed": trial["accepted"] and active == cohort,
        "cohort": len(cohort),
        "observed": len(active),
        "translated": len(shifted),
        "queued_only": len(queued),
        "active_group": trial["accepted"] and active | shifted == cohort,
        "cohort_survivors": len(cohort & alive.keys()),
        "advance": trial["advance"],
        "no_contact": not any(
            s["lost_value"] or s["survivor_damage"] for s in (own, enemy)
        ),
        "p1": own,
        "p2": enemy,
    }
    key = (
        trial["start_sha256"],
        cohort,
        start["loop"] - origin,
        start["p2_loop"] - origin,
        end["p2_loop"] - end["loop"],
    )
    return result, key, (p1, p2)


def same_fixture(attack, retreat):
    """Require matching planned conditions before examining an outcome."""
    for field in (
        "id",
        "scenario_sha256",
        "race",
        "enemy_race",
        "category",
        "terrain",
        "duel_seed",
        "p1_start_xy",
        "p1_upgrades",
        "p2_upgrades",
        "applied_p1_upgrade_ids",
        "applied_p2_upgrade_ids",
    ):
        _require(attack[field] == retreat[field], "different " + field)
    for field in (
        "effective_map",
        "p1_bot",
        "p2_bot",
        "commit_id",
        "rev_id",
        "engine",
    ):
        _require(attack.get(field) == retreat.get(field), "different " + field)

    _require(
        type(attack["duel_seed"]) is int
        and 0 < attack["duel_seed"] < 2**32
        and _point(attack["p1_start_xy"])
        and re.fullmatch("[0-9a-f]{64}", attack["scenario_sha256"]),
        "invalid scenario, seed or spawn",
    )
    for side in ("p1", "p2"):
        for field in ("_start_cnt", "_start_types"):
            _require(
                attack[side + field] == retreat[side + field],
                "different starting forces",
            )
        upgrades = attack[side + "_upgrades"]
        applied = attack["applied_" + side + "_upgrade_ids"]
        _require(
            len(set(upgrades)) == len(upgrades) == len(applied) == len(set(applied)),
            "unconfirmed upgrades",
        )


def delivery(trial):
    cohort = _tags(trial["cohort"])
    direct = _tags(trial["observed"])
    shifted = _tags(trial.get("translated", []))
    queued = _tags(trial.get("queued", []))
    _require(
        cohort
        and direct | shifted | queued <= cohort
        and len(direct | shifted | queued) == len(direct) + len(shifted) + len(queued),
        "invalid order observations",
    )
    return cohort, direct, shifted, queued


def first_exchange(row, arm):
    """Score each recorded exchange even when the other start differs."""
    return _score(row, arm, {"attack": 23, "retreat": 16}[arm])[0]


def compare(attack, retreat):
    """Return both assigned outcomes even if one order failed to execute."""
    try:
        a, a_key, a_rosters = _score(attack, "attack", 23)
        b, b_key, b_rosters = _score(retreat, "retreat", 16)
        same_fixture(attack, retreat)
        _require(a["order_offset"] == b["order_offset"], "different decision offset")
        _require(a_key == b_key, "different pre-action state, cohort or sampling")
        _require(
            attack["opening_trial"]["target"] != retreat["opening_trial"]["target"],
            "identical targets",
        )
        for field in ("origin", "front", "original_ability"):
            _require(
                attack["opening_trial"].get(field)
                == retreat["opening_trial"].get(field),
                "different opening " + field,
            )
        for lhs, rhs, offset in zip(a_rosters, b_rosters, a_key[2:4], strict=True):
            _require(lhs.keys() == rhs.keys(), "different starting tags")
            fields = ("type", "value", "hp", "shield", "energy", "flying")
            if offset == 0:
                fields += ("x", "y")
            for tag in lhs:
                for field in fields:
                    _require(
                        lhs[tag].get(field) == rhs[tag].get(field),
                        "different starting " + field,
                    )
        return {
            "id": attack["id"],
            "start_sha256": a_key[0],
            "attack": a,
            "retreat": b,
            "trade_delta": a["trade"] - b["trade"],
            "executed_both": a["executed"] and b["executed"],
        }
    except (KeyError, TypeError, AttributeError, OverflowError) as exc:
        raise ValueError(f"malformed opening pair ({exc})") from exc
