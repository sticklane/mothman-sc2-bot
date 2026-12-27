"""Turn reciprocal target switches into paired preferences on the affected mining line."""

from collections import defaultdict

from micro_contrast import families, paired_reports
from micro_imitation import WINDOW
from micro_receipts import ATTACK, capture_games, load, observation, receipts
from micro_transfer import front
from target_samples import AIRBORNE, alternatives, vocabulary, weapons


def shots(request):
    kinds = families(request)
    return {
        int(tag): int(command["target_unit_tag"])
        for action in request.get("action", {}).get("actions", [])
        if (command := action.get("action_raw", {}).get("unit_command"))
        and not command.get("queue_command")
        and command.get("target_unit_tag")
        for tag in command["unit_tags"]
        if kinds.get(int(tag)) == "target"
    }


def first_shot(window, tag, target):
    """Require a discharge at the intended target before any replacement order."""
    for elapsed, units, orders in window:
        unit = units.get(tag)
        if unit is None or not unit.HasField("weapon_cooldown"):
            return "unknown", elapsed
        # The observation precedes the command sent at this same loop.
        if unit.weapon_cooldown > 0:
            return (
                "fired" if unit.engaged_target_tag == target else "unconfirmed_target"
            ), elapsed
        if any(
            tag in order["units"]
            and order.get("result") == 1
            and not order.get("queued")
            and (order.get("target") != target or order["ability"] not in ATTACK)
            for order in orders
        ):
            return "replaced", elapsed
    return "no_discharge", None


def firing_window(report, game, frames):
    tick = (report["runs"][1]["first_difference"] or {}).get("tick")
    if tick is None or tick < report["start"]:
        return []
    sent = load(frames / "sent.json")
    return [
        (
            t - tick,
            {
                u.tag: u
                for u in observation(frames / f"{t}.pb", t).raw_data.units
                if u.alliance == 1
            },
            sent.get(str(t), []),
        )
        for t in game["wire_ticks"]
        if tick < t <= tick + WINDOW
    ]


def switches(report, scene, records, ranges, flying, window, evidence):
    change = report["runs"][1]["first_difference"]
    if not change or change["tick"] is None or change["tick"] < report["start"]:
        return {}
    a, b = (shots(change[k]) for k in ("recorded", "alternate"))
    result = defaultdict(list)
    for row in records:
        if row["tick"] > change["tick"]:
            break
        tag = row["actor_tag"]
        if (
            row["tick"] != change["tick"]
            or row["sha"] != report["sha"]
            or row["label"] != "target"
            or tag not in a
            or tag not in b
            or a[tag] == b[tag]
            or row["target_tag"] != a[tag]
        ):
            continue
        obs = row["observation"]
        unit = obs["actor"]
        if unit["kind"] not in ranges or unit["weapon_cooldown"] != 0:
            continue
        foes = {
            u["tag"]: (u["kind"], u["point"])
            for u in obs["enemies"]
            if u["tag"] in (a[tag], b[tag])
        }
        # Only the switching recipient is known to have both shots.
        opts = alternatives([(unit["kind"], unit["point"], None)], foes, ranges, flying)
        if len(opts) != 2 or opts[a[tag]][0] == opts[b[tag]][0]:
            continue
        site = front(scene, unit["point"])
        if any(front(scene, point) != site for _, point in foes.values()):
            continue
        key = (
            row["matchup"],
            change["tick"] - report["start"],
            site,
            *row["inputs"][:2],
            opts[a[tag]][0],
            opts[b[tag]][0],
        )
        status, elapsed = first_shot(window, tag, a[tag])
        evidence.append(
            {
                "context": key,
                "tag": tag,
                "target": a[tag],
                "status": status,
                "elapsed": elapsed,
            }
        )
        if status != "fired":
            continue
        result[key].append([opts[a[tag]], opts[b[tag]]])
    return result


def local_preferences(left, right, rewards):
    for key, rows in left.items():
        other = (*key[:-2], key[-1], key[-2])
        if other not in right:
            continue
        site = key[2]
        a, b = (r[site]["score"] for r in rewards)
        if a == b:
            continue
        yield key, a, b, rows + [pair[::-1] for pair in right[other]]


def feedback(pairs, splits, audit):
    from micro_feedback import RESERVED, verified_pairs

    reserved = {r["origin_match_id"] for r in load(RESERVED)["scenarios"]}
    flying = {k for n, k in vocabulary().items() if n in AIRBORNE}
    used = set()
    for dirs, arenas, scenes, outcomes, note in verified_pairs(
        pairs, splits, reserved, audit, used
    ):
        reports = paired_reports(dirs, arenas, scenes, note)
        if [r["sha"] for r in reports] != note["replays"]:
            raise ValueError("replay and capture disagree")
        sides = []
        note["shots"] = []
        for d, report, scene in zip(dirs, reports, scenes, strict=True):
            ((_, _, game, frames),) = capture_games(d)
            note["shots"].append([])
            sides.append(
                switches(
                    report,
                    scene,
                    receipts(d),
                    weapons(frames / "data.pb"),
                    flying,
                    firing_window(report, game, frames),
                    note["shots"][-1],
                )
            )
        rewards = [o["line_rewards"] for o in outcomes]
        note["changes"] = [list(side) for side in sides]
        votes = list(local_preferences(*sides, rewards))
        if not votes:
            note["skip"] = "no_reciprocal_preference"
            continue
        used.update(note["replays"])
        note["votes"] = []
        note["line_rewards"] = rewards
        note["credited_fronts"] = sorted({context[2] for context, *_ in votes})
        for context, a, b, rows in votes:
            note["votes"].append(
                {"context": context, "scores": [a, b], "samples": len(rows)}
            )
            for options in rows:
                yield [
                    note["origin"],
                    "train",
                    context[0],
                    0,
                    context[1],
                    -1,
                    int(b > a),
                    options,
                ]


def supported_switches(audit):
    """Support a proposed switch only if both the local trade and net score improved.

    Aggregate repeats within a pro origin first. A large command, a long fight
    and many copies of the same fixture must not count as independent games.
    """
    from statistics import mean

    by_origin = defaultdict(lambda: defaultdict(set))
    for pair in audit:
        for vote in pair.get("votes", []):
            _, _, site, actor, _, before, after = vote["context"]
            left, right = (r[site] for r in pair["line_rewards"])
            # Each front votes once per switch, even if several nearest types occur.
            by_origin[actor, before, after][pair["origin"]].add(
                (
                    *pair["replays"],
                    site,
                    right["trade"] - left["trade"],
                    right["score"] - left["score"],
                )
            )
    results = []
    for key, origins in sorted(by_origin.items()):
        trade, net = (
            mean(mean(row[index] for row in samples) for samples in origins.values())
            for index in (-2, -1)
        )
        results.append(
            {
                "switch": list(key),
                "origins": len(origins),
                "trade": trade,
                "net": net,
                "supported": trade > 0 and net > 0,
            }
        )
    return results
