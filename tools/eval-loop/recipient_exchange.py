"""Verify and score one change to the recipients of a direct attack in SC2."""

import argparse
import json
from math import dist
from pathlib import Path

from play_review import save
from recipient_context import context
from scheduled_formation import STEP, first_repeat
from volley_choice import measure


def normalize(trial):
    trial["frames"] = {
        int(t): {int(k): v for k, v in frame.items()}
        for t, frame in trial["frames"].items()
    }
    trial["deaths"] = {int(k): t for k, t in trial["deaths"].items()}
    if "visible_foes" in trial:
        trial["visible_foes"] = {
            int(t): tags for t, tags in trial["visible_foes"].items()
        }
    return trial


def recipients(commands):
    by_actor = {}
    for cmd in commands:
        for tag in cmd["units"]:
            if tag in by_actor:
                raise ValueError("overlapping orders in one step")
            by_actor[tag] = {k: v for k, v in cmd.items() if k != "units"}
    return by_actor


def check_change(hold, arm, tick):
    start = hold["start_tick"]
    at = tick - start
    if any(hold[k] != arm[k] for k in ("prefix", "start_tick", "ours", "theirs")):
        raise ValueError("different setup")
    for t in range(0, at + 1, STEP):
        if hold["frames"][t] != arm["frames"][t]:
            raise ValueError("different pre-command observations")
    x, y = [dict(v["commands"]) for v in (hold, arm)]
    if any(x.get(t) != y.get(t) for t in x.keys() | y.keys() if t < tick):
        raise ValueError("different earlier command")
    before, after = recipients(x[tick]), recipients(y.get(tick, []))
    if any(before.get(k) != cmd for k, cmd in after.items()):
        raise ValueError("other orders changed")
    removed = sorted(before.keys() - after.keys())
    frame = hold["frames"][at]
    if not removed:
        raise ValueError("no omitted attack")
    for k in removed:
        c = before[k]
        if (
            c["ability"] not in (23, 3674)
            or c["queued"]
            or not c["target"]
            or c["target"] != frame[k][4]
            or c not in after.values()
        ):
            raise ValueError("removed a different attack or its entire group")
    return removed


def outcome(arm, at, omitted, span):
    frames = arm["frames"]
    end = max(frames) if span is None else at + span
    if end > max(frames):
        return None
    window = {t: frames[t] for t in range(at, end + 1, STEP)}

    def active(tags):
        return [k for k in tags if arm["deaths"].get(k, end + 1) > at]

    ours, theirs = active(arm["ours"]), active(arm["theirs"])
    if not window[at].keys() >= set(ours + theirs):
        raise ValueError("incomplete roster at decision")
    deaths = {k: t for k, t in arm["deaths"].items() if at < t <= end}
    score = measure(
        {t - at: frame for t, frame in window.items()},
        {k: t - at for k, t in deaths.items()},
        ours,
        theirs,
        None,
    )
    rises = {}
    for k in omitted:
        rises[k] = next(
            (
                t - at
                for t in range(at + STEP, end + 1, STEP)
                if k in window[t]
                and k in window[t - STEP]
                and window[t][k][1] > window[t - STEP][k][1]
            ),
            None,
        )
    return {
        "first_cooldown_rise": rises,
        "group_cooldown_rises": score["shots"],
        "lost": score["lost"],
        "kills": score["kills"],
        "taken": score["taken"],
        "net": score["net"],
    }


def neighborhood(hold, at, actor, target):
    """Use the line to the target as the first axis. Missing history stays unknown."""
    now = hold["frames"][at]
    prior = hold["frames"].get(at - STEP, {})
    x, y = now[actor][2:4]
    tx, ty = now[target][2:4]
    length = dist((x, y), (tx, ty))
    if not length:
        return None
    dx, dy = (tx - x) / length, (ty - y) / length

    def project(a, b):
        return [a * dx + b * dy, b * dx - a * dy]

    result = []
    for ally, tags in ((True, hold["ours"]), (False, hold["theirs"])):
        for tag in tags:
            if tag not in now:
                continue
            hp, cd, u, v, aim = now[tag]
            last = prior.get(tag)
            result.append(
                {
                    "ally": ally,
                    "actor": tag == actor,
                    "target": tag == target,
                    "position": project(u - x, v - y),
                    "hp": hp,
                    "ally_cooldown": cd if ally else None,
                    "ally_on_target": aim == target if ally else None,
                    "motion": project(u - last[2], v - last[3]) if last else None,
                    "hp_change": hp - last[0] if last else None,
                }
            )
    return sorted(
        result,
        key=lambda r: (not r["actor"], not r["target"], not r["ally"], *r["position"]),
    )


def features(hold, at, omitted):
    """Actor-relative geometry from the decision frame. Keep IDs out of learning inputs."""
    if "visible_foes" in hold:
        # Some captures retain an enemy over a fogged tile for one sample.
        # Filter every pre-decision frame, including samples in the history.
        friendly = set(hold["ours"])
        hold = dict(
            hold,
            frames={
                t: {
                    k: u
                    for k, u in frame.items()
                    if k in friendly or k in hold["visible_foes"].get(t, ())
                }
                for t, frame in hold["frames"].items()
                if t <= at
            },
        )
    frame = hold["frames"][at]
    ours = [frame[k] for k in hold["ours"] if k in frame]
    foes = [frame[k] for k in hold["theirs"] if k in frame]
    result = []
    for k in omitted:
        hp, cooldown, x, y, target = frame[k]
        if target not in frame or target not in hold["theirs"]:
            raise ValueError("missing enemy target at decision")
        victim = frame[target]
        neighbors = neighborhood(hold, at, k, target)
        result.append(
            {
                "hp": hp,
                "cooldown": cooldown,
                "target_hp": victim[0],
                "target_distance": dist((x, y), victim[2:4]),
                "nearest_enemy": min(dist((x, y), foe[2:4]) for foe in foes),
                "others_on_target": sum(u[4] == target for u in ours) - 1,
                "allies": len(ours),
                "enemies": len(foes),
                "neighbors": neighbors,
                "context": context(hold, at, k, target, neighbors, STEP),
            }
        )
    return result


def example(data):
    if not data.get("recipients"):
        raise ValueError("need a recipient trial")
    arms = {k: normalize(data["trials"][k]) for k in ("hold", "first", "all")}
    hold = arms["hold"]
    if len({arm.get("warmup", 0) for arm in arms.values()}) != 1:
        raise ValueError("different warmup windows")
    tick = first_repeat(hold)
    if tick is None:
        if any(v != hold for v in arms.values()):
            raise ValueError("unexplained divergence")
        return {"scenario": data["scenario"], "changed": False}
    at = tick - hold["start_tick"]
    omitted = check_change(hold, arms["first"], tick)
    if check_change(hold, arms["all"], tick) != omitted:
        raise ValueError("interventions differ at first order")
    result = {
        "scenario": data["scenario"],
        "changed": True,
        "tick": tick,
        "relative": at,
        "features": features(hold, at, omitted),
        "omitted": omitted,
        "outcomes": {
            name: {
                key: outcome(arm, at, omitted, span)
                for key, span in (("16", 16), ("48", 48), ("final", None))
            }
            for name, arm in arms.items()
        },
    }
    if "weapon_state" in hold:
        state = hold["weapon_state"]
        if state["tick"] != tick or [
            (row["actor"], row["target"]) for row in state["actors"]
        ] != [(tag, hold["frames"][at][tag][4]) for tag in omitted]:
            raise ValueError("weapon observation does not match the paired decision")
        result["weapon_state"] = state
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("paths", type=Path, nargs="+")
    args = parser.parse_args()
    results = {}
    sources = set()
    for path in args.paths:
        data = json.loads(path.read_bytes())
        sources.add(
            (
                data["build"],
                data["before_sha256"],
                data["map_sha256"],
                tuple(data["caps"]),
            )
        )
        results[str(path)] = {
            "formation": data["arena_sha256"],
            "warmup": data["trials"]["hold"].get("warmup", 0),
            "seed": data["seed"],
            "offset": data["offset"],
            "press": data["press"],
            **example(data),
        }
    if len(sources) != 1:
        raise ValueError("mixed builds, binaries, maps or command budgets")
    save(args.out, json.dumps(results, indent=2))
