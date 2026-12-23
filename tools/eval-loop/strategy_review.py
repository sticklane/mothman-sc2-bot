"""Score native strategy predictions offline against their linked SC2 replay."""

import argparse
import json
import math
from pathlib import Path

from clips import WORKERS, hallucinated
from native_match_review import RACES, RESULTS
from native_opening import sha256, verify_shadow_prices
from play_review import HALLS, clean, parse


def tracker_labels(events, side, ticks):
    """Yield labels after applying tracker events through each decision loop."""
    units = {}
    index = 0
    for tick in ticks:
        army_proxy = None
        while index < len(events) and events[index]["_gameloop"] <= tick:
            event = events[index]
            index += 1
            kind = event["_event"].rsplit(".", 1)[-1]
            if (
                kind == "SPlayerStatsEvent"
                and event["m_playerId"] == side
                and event["_gameloop"] == tick
            ):
                stats = event["m_stats"]
                minerals = stats.get("m_scoreValueMineralsUsedActiveForces")
                gas = stats.get("m_scoreValueVespeneUsedActiveForces")
                if all(type(value) is int and value >= 0 for value in (minerals, gas)):
                    army_proxy = minerals, gas
            if "m_unitTagIndex" not in event:
                continue
            tag = event["m_unitTagIndex"], event["m_unitTagRecycle"]
            if kind in ("SUnitBornEvent", "SUnitInitEvent"):
                if not hallucinated(event):
                    units[tag] = (
                        event["m_controlPlayerId"],
                        clean(event["m_unitTypeName"]),
                        kind == "SUnitBornEvent",
                    )
            elif tag in units:
                owner, name, ready = units[tag]
                if kind == "SUnitDiedEvent":
                    del units[tag]
                elif kind == "SUnitDoneEvent":
                    units[tag] = owner, name, True
                elif kind == "SUnitOwnerChangeEvent":
                    units[tag] = event["m_controlPlayerId"], name, ready
                elif kind == "SUnitTypeChangeEvent":
                    units[tag] = owner, clean(event["m_unitTypeName"]), ready
        owned = [
            (name, ready) for owner, name, ready in units.values() if owner == side
        ]
        yield {
            "workers": sum(ready and name in WORKERS for name, ready in owned),
            "town_halls": sum(name in HALLS for name, _ in owned),
            "completed_town_halls": sum(
                ready and name in HALLS for name, ready in owned
            ),
            "army_proxy": army_proxy,
        }


def trace_rows(match):
    rows = match.get("strategy")
    end, limit = match.get("end_tick"), match.get("loop_limit")
    result = match.get("result")
    shadow = match.get("shadow_models", False)
    neural = match.get("neural", False)
    study = match.get("study")
    start = study.get("start") if isinstance(study, dict) else None
    shadow_trace = shadow is True and neural is False
    neural_study = (
        neural is True
        and shadow is False
        and match.get("expand") is True
        and type(start) is int
        and type(limit) is int
        and 0 < start < limit
        and start % 4 == 0
    )
    if (
        not (shadow_trace or neural_study)
        or match.get("reinforce_models", False) is not False
        or not isinstance(rows, list)
        or not rows
        or type(end) is not int
        or type(limit) is not int
        or not 0 < end <= limit
        or result not in ("Limit", *RESULTS)
        or (result == "Limit" and end != limit)
        or not end <= 4 * len(rows) <= end + (0 if result == "Limit" else 4)
    ):
        raise ValueError(
            "expected a complete native shadow or neural expansion study trace"
        )
    digests = match.get("model_sha256", {})
    if not isinstance(digests, dict) or match.get("potential_model", False) is not (
        "potential" in digests
    ):
        raise ValueError("potential model flag disagrees with model digests")
    verify_shadow_prices(rows, has_potential="potential" in digests, trace="strategy")
    for i, row in enumerate(rows):
        if (
            not isinstance(row, dict)
            or type(row.get("tick")) is not int
            or row["tick"] != i * 4
        ):
            raise ValueError("missing or unordered decision loop")
        prediction = row.get("prediction")
        if (
            not isinstance(prediction, list)
            or len(prediction) != 12
            or not all(
                type(value) in (float, int) and math.isfinite(value) and value >= 0
                for value in (*prediction, row.get("visible_weighted"))
            )
        ):
            raise ValueError(f"invalid strategy record at loop {row['tick']}")
        if "believed_army" in row or "retained_unweighted" in row:
            memory = row.get("retained_unweighted")
            estimate = row.get("believed_army")
            if (
                type(memory) not in (float, int)
                or not math.isfinite(memory)
                or memory < 0
                or type(estimate) not in (float, int)
                or estimate != max(memory, prediction[5])
            ):
                raise ValueError(f"invalid remembered army at loop {row['tick']}")
    return rows


def verify_replay(match, game, events):
    side = match.get("player_id")
    if type(side) is not int or side not in (1, 2):
        raise ValueError("invalid native player ID")
    enemy = 3 - side
    roster = [
        event["m_playerId"]
        for event in events
        if event["_event"].endswith(".SPlayerSetupEvent")
    ]
    bases = game["bases"]
    race = RACES.get(bases.get(str(side), [None])[0])
    opponent = RACES.get(bases.get(str(enemy), [None])[0])
    result = match["result"]
    expected = (
        [0, 0]
        if result == "Limit"
        else (RESULTS[result] if side == 1 else RESULTS[result][::-1])
    )
    if (
        sorted(roster) != [1, 2]
        or set(bases) != {"1", "2"}
        or race is None
        or race != match.get("race")
        or match.get("requested") not in (race, "Random")
        or opponent is None
        or match.get("opponent") not in (opponent, "Random")
        or game["end"] != match["end_tick"]
        or game["result"] != expected
    ):
        raise ValueError("replay roster, cutoff or outcome differs from native match")
    return enemy, opponent


def error_stats(errors):
    return {
        "samples": len(errors),
        "mean_error": sum(errors) / len(errors) if errors else None,
        "mae": sum(map(abs, errors)) / len(errors) if errors else None,
    }


def summarize(rows):
    army = [
        (row["prediction"], label["army_proxy"])
        for row, label in rows
        if label["army_proxy"] is not None
    ]
    weighted = [(p, m + 1.5 * g) for p, (m, g) in army]
    # Keep a replay location for the largest error so that an aggregate
    # score can lead back to the visible units and the orders at that time.
    misses = []
    for row, label in rows:
        if label["army_proxy"] is None:
            continue
        actual = sum(label["army_proxy"])
        raw = row["prediction"][5]
        estimate = row.get("believed_army", raw)
        misses.append(
            {
                "tick": row["tick"],
                "proxy": actual,
                "raw_unweighted": raw,
                "estimate": estimate,
                "error": estimate - actual,
                "retained_unweighted": row.get("retained_unweighted"),
            }
        )
    return {
        "decisions": len(rows),
        "largest_army_error": max(misses, key=lambda m: abs(m["error"]), default=None),
        "workers": error_stats(
            [row["prediction"][0] - label["workers"] for row, label in rows]
        ),
        "town_halls": error_stats(
            [row["prediction"][1] - label["town_halls"] for row, label in rows]
        ),
        "completed_town_halls": error_stats(
            [
                row["prediction"][1] - label["completed_town_halls"]
                for row, label in rows
            ]
        ),
        "weighted_active_forces_proxy": error_stats(
            [p[3] - actual for p, actual in weighted]
        ),
        "unweighted_active_forces_proxy": error_stats(
            [p[5] - (m + g) for p, (m, g) in army]
        ),
        "believed_active_forces_proxy": error_stats(
            [
                row["believed_army"] - sum(label["army_proxy"])
                for row, label in rows
                if "believed_army" in row and label["army_proxy"] is not None
            ]
        ),
        "weighted_proxy_at_or_below_p80": (
            sum(actual <= p[4] for p, actual in weighted) / len(weighted)
            if weighted
            else None
        ),
    }


def score(rows, events, enemy):
    aligned = list(
        zip(rows, tracker_labels(events, enemy, (row["tick"] for row in rows)))
    )
    first_contact = next(
        (row["tick"] for row in rows if row["visible_weighted"] > 0), None
    )
    post_contact = [
        entry
        for entry in aligned
        if first_contact is not None and entry[0]["tick"] >= first_contact
    ]
    fog = [entry for entry in post_contact if entry[0]["visible_weighted"] == 0]
    return {
        "first_valued_army_contact_tick": first_contact,
        "all": summarize(aligned),
        "at_or_after_contact": summarize(post_contact),
        "no_valued_army_visible_after_contact": summarize(fog),
    }


def verify_advice(checkpoints, rows):
    """Check the planner's last forecast, which can persist after an accepted order."""
    if not isinstance(checkpoints, list) or not checkpoints:
        raise ValueError("missing neural expansion checkpoints")
    previous = -1
    checked = 0
    for checkpoint in checkpoints:
        advice = checkpoint.get("advice")
        if advice is None and previous < 0:
            continue
        tick = advice.get("tick") if isinstance(advice, dict) else None
        if (
            type(tick) is not int
            or tick % 4
            or tick < 0
            or tick < previous
            or tick >= checkpoint["tick"]
            or tick // 4 >= len(rows)
        ):
            raise ValueError("invalid expansion forecast loop")
        row = rows[tick // 4]
        expected = {
            "tick": row["tick"],
            "observed_race": row["observed_race"],
            "early_aggression": row["owm_features"][31],
            "estimated_bases": row["prediction"][1],
            "estimated_army": row["prediction"][5],
            "mineral_rate": row["income"]["minerals"],
            **{
                key: row[key]
                for key in (
                    "flow",
                    "believed_army",
                    "visible_weighted",
                    "retained_weighted",
                )
            },
        }
        if "shadow_prices" in row:
            seconds = row.get("reserve_seconds")
            if (
                type(seconds) not in (float, int)
                or not math.isfinite(seconds)
                or seconds <= 0
            ):
                raise ValueError("invalid expansion reserve window")
            expected.update(shadow_prices=row["shadow_prices"], reserve_seconds=seconds)
        elif "shadow_prices" in advice:
            raise ValueError("unexpected planner shadow prices")
        if any(advice.get(k) != v for k, v in expected.items()):
            raise ValueError(f"planner and strategy disagree at loop {tick}")
        previous = tick
        checked += 1
    return checked


def review(match):
    rows = trace_rows(match)
    checked = (
        verify_advice(match.get("checkpoints"), rows) if match.get("neural") else None
    )
    if not match.get("replay_path") or not match.get("replay_sha256"):
        raise ValueError("native trace has no linked replay")
    replay = Path(match["replay_path"])
    if sha256(replay) != match["replay_sha256"]:
        raise ValueError("replay hash differs from the recorded match")
    events = []
    game = parse(replay, on_tracker_event=events.append)
    enemy, opponent = verify_replay(match, game, events)
    return {
        "replay_sha256": match["replay_sha256"],
        "race": match["race"],
        "map": match.get("map"),
        "seed": match.get("seed"),
        "binary_sha256": match.get("binary_sha256"),
        "model_sha256": match.get("model_sha256"),
        "end_tick": game["end"],
        "opponent_player_id": enemy,
        "opponent_race": opponent,
        **({"advice_checkpoints": checked} if checked is not None else {}),
        "worker_label": "Completed live worker units from tracker lifetimes",
        "base_label": "Live town halls including construction and flying forms",
        "army_label": "SC2 Active Forces resource value at exact shared loops, a proxy for model army value",
        **score(rows, events, enemy),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    args = parser.parse_args()
    print(
        json.dumps(
            [review(json.loads(path.read_text())) for path in args.reports], indent=2
        )
    )
