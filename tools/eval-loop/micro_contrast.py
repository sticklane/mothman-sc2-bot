"""Credit only the first accepted command family the two policies disagree on."""

import asyncio
from collections import defaultdict

from duel_replay import replay
from micro_duels import entrypoint, load_roster
from micro_imitation import ACTIONS
from micro_receipts import ATTACK, MOVE
from micro_transfer import army_exchange


def families(request):
    """One unambiguous immediate tactical order per actor, independent of batching."""
    labels = defaultdict(list)
    for action in request.get("action", {}).get("actions", []):
        order = action.get("action_raw", {}).get("unit_command")
        if not order or order.get("queue_command"):
            continue
        kind = None
        if order.get("ability_id") in ATTACK:
            if order.get("target_unit_tag"):
                kind = "target"
            elif order.get("target_world_space_pos"):
                kind = "attack"
        elif order.get("ability_id") in MOVE and order.get("target_world_space_pos"):
            kind = "move"
        for tag in order["unit_tags"]:
            labels[int(tag)].append(kind)
    return {tag: v[0] for tag, v in labels.items() if len(v) == 1 and v[0]}


def differences(report, rows):
    """Group accepted receipt rows by (recorded action, alternative action)."""
    change = report["runs"][1]["first_difference"]
    groups = defaultdict(list)
    if not change or change["tick"] is None or change["tick"] < report["start"]:
        return groups
    before, after = (families(change[key]) for key in ("recorded", "alternate"))
    for row in rows:
        sha, tick, tag = row[0], row[3], row[4]
        if sha != report["sha"] or tick != change["tick"]:
            continue
        kind = ACTIONS[row[10]]
        label = "move" if kind in ("back", "side") else kind
        if before.get(tag) == label and tag in after and after[tag] != label:
            # Match the actor, closest sampled foe, base and decision time.
            context = (row[6], row[7], row[12], tick - report["start"])
            groups[context, label, after[tag]].append(row)
    return groups


def reciprocal(reports, rows, note):
    left, right = (differences(r, x) for r, x in zip(reports, rows, strict=True))
    common = sorted(key for key in left if (key[0], key[2], key[1]) in right)
    note["first_changes"] = [
        (r["runs"][1]["first_difference"] or {}).get("tick") for r in reports
    ]
    note["switches"] = [
        {
            "actor": c[0],
            "nearest": c[1],
            "front": c[2],
            "offset": c[3],
            "left": a,
            "right": b,
        }
        for c, a, b in common
    ]
    return (
        [r for key in common for r in left[key]],
        [r for c, a, b in common for r in right[c, b, a]],
    )


def paired_reports(dirs, arenas, scenarios, note):
    """Reproduce each trace with its own package before replaying the challenger."""
    if scenarios[0]["p1_bot"] != scenarios[1]["p1_bot"]:
        raise ValueError("different player-one profiles")
    name = scenarios[0]["p1_bot"]
    packages = [entrypoint(a, load_roster(a)[name]) for a in arenas]
    reports = [
        asyncio.run(replay(dirs[0], packages)),
        asyncio.run(replay(dirs[1], packages[::-1])),
    ]
    note["packages"] = list(map(str, packages))
    return reports


def contrast(dirs, arenas, scenarios, rows, note):
    return reciprocal(paired_reports(dirs, arenas, scenarios, note), rows, note)


def line_preferences(rows, outcomes, note, *, combat=False):
    """Keep the two battles separate even when the paired games tie overall."""
    rewards = [o["line_rewards"] for o in outcomes]
    note["line_rewards"] = rewards if not combat else [{}, {}]
    note["credited_fronts"] = []
    for site in ("main", "natural"):
        x, y = ([row for row in group if row[12] == site] for group in rows)
        if not x or not y:
            continue
        if combat:
            (tick,) = {row[3] for row in x + y}
            scores = [
                army_exchange(r[site]["army_deaths"], tick, o["end_loop"])
                for r, o in zip(rewards, outcomes, strict=True)
            ]
            if None in scores:
                note.setdefault("excluded_fronts", {})[site] = "short_window"
                continue
            for arm, result, reward in zip(
                note["line_rewards"], scores, rewards, strict=True
            ):
                result["local_score"] = reward[site]["score"]
                arm[site] = result
            left, right = scores
            delta = right["score"] - left["score"]
            # Later army losses and local economic damage can veto an early
            # advantage. Income and kills on another front never supply a vote.
            if any(
                delta * (right[k] - left[k]) < 0
                for k in ("at_10s", "at_end", "local_score")
            ):
                note.setdefault("excluded_fronts", {})[site] = "reversal"
                continue
        a, b = (r[site]["score"] for r in note["line_rewards"])
        if a != b:
            note["credited_fronts"].append(site)
            yield x, y, b - a
    if not note["credited_fronts"]:
        note["skip"] = "no_combat_preference" if combat else "line_tie"
