"""Score the model's opening against the actual alternatives from identical starts."""

import argparse
import hashlib
import json
from collections import Counter, defaultdict
from pathlib import Path

from first_attack import BACK, FORCES, POINT, RESET
from first_attack_results import summarize
from motion_advisor import predict
from motion_opening import ARRIVAL, observations, sites, zone
from native_opening import sha256
from target_context import catalog


def vote(units):
    # Each drill issues one group command. Do not invent unsupported spells.
    counts = Counter(u["order"] for u in units)
    order, n = counts.most_common(1)[0]
    if n * 2 <= len(units) or order not in ("attack", "target", "move"):
        return "abstain"
    return order


def check_openings(trials):
    base = trials["point"]
    tags, front, rear = base["groups"]
    choice = base["choices"]["rank"]
    expected = {
        "point": (23, list(POINT)),
        "rank": (23, choice),
        "forward": (16, list(POINT)),
        "back": (16, list(BACK)),
    }
    if set(expected) != set(trials) or choice not in front + rear:
        raise ValueError("missing arm or invalid focus target")
    for key, (ability, goal) in expected.items():
        if trials[key]["initial"] != [[tags, ability, goal]]:
            raise ValueError("different opening command")
    m = base["prediction"]["motion"]
    if [u["tag"] for u in m["units"]] != tags:
        raise ValueError("missing unit forecast")
    return m


def direction_vote(model, names, matchup, spawns, groups, initial):
    # Only frame zero and the known roster can inform the direction vote.
    actor, _, (front, _), (rear, _) = FORCES[matchup]
    us, near, far = groups
    allies = [(k, names[actor], initial[str(k)][2:4]) for k in us]
    enemies = [
        (names[kind], initial[str(k)][2:4])
        for kind, tags in ((front, near), (rear, far))
        for k in tags
    ]
    rows = observations(matchup, spawns, allies, enemies)
    votes = Counter(d for (d,) in predict(model, rows))
    direction, n = votes.most_common(1)[0]
    return direction if n * 2 > len(rows) else "abstain"


def score(trial, prediction):
    end = trial["checks"][str(ARRIVAL)]
    pos = trial["frames"][str(ARRIVAL)]
    bases = sites(*prediction["spawns"])
    total = Counter(
        starts=1,
        lost=end["lost"],
        taken=end["taken"],
        shots_by_reset=trial["checks"][str(RESET)]["shots"],
    )
    us, front, rear = trial["groups"]
    for t, prefix in ((ARRIVAL, ""), (2 * ARRIVAL, "later_")):
        check = trial["checks"].get(str(t))
        if not check:
            continue
        if prefix:
            total["later_lost"] = check["lost"]
            total["later_taken"] = check["taken"]
        survived = check["lost"] < len(us)
        total[prefix + "wiped"] = int(not survived)
        total[prefix + "cleared"] = int(
            survived and check["kills"] == len(front) + len(rear)
        )
        total[prefix + "unseen_enemy_end"] = int(check["net"] is None)
        if check["net"] is not None:
            total[prefix + "net_when_visible"] = check["net"]
    for unit in prediction["units"]:
        tag = str(unit["tag"])
        if trial["deaths"].get(tag, ARRIVAL + 1) <= ARRIVAL:
            continue
        actual = zone(pos[tag][2:4], 1, ARRIVAL, bases)
        total["observed"] += 1
        total["correct"] += actual == unit["arrival"]
        total["same_zone"] += actual == unit["zone"]
        total["crossings"] += actual != unit["zone"]
    return total


def evaluate(reports, direction_path=None, data=None):
    if not reports or not all(r.get("motion_sha256") for r in reports):
        raise ValueError("expected --motion reports")
    summarize(reports)  # Validate common starts, hashes, frames and checkpoints.
    hashes = {k: v for k, v in reports[0].items() if k.endswith("_sha256")}
    if direction_path:
        if not data or sha256(data) != hashes["data_sha256"]:
            raise ValueError("expected matching SC2 unit data")
        names, _ = catalog(data)
        raw = direction_path.read_bytes()
        hashes["direction_sha256"] = hashlib.sha256(raw).hexdigest()
        model = json.loads(raw)
        if (
            model["labels"] != [["back", "forward", "lateral"]]
            or not model.get("contact")
            or not model.get("spawn_only")
        ):
            raise ValueError("expected a contact direction model")
    scores = defaultdict(lambda: defaultdict(Counter))
    details = []
    for report in reports:
        trials = report["trials"]
        m = check_openings(trials)
        order = vote(m["units"])
        mu = report["case"]["matchup"]
        arms = {k: score(t, m) for k, t in trials.items()}
        output = scores[mu]
        output["votes"][order] += 1
        output["given_attack"][m["arm"]] += 1
        for k, result in arms.items():
            output[k].update(result)
        output["attack_only"].update(arms[m["arm"]])
        selected = {"attack": "point", "target": "rank"}.get(order)
        if order == "move" and direction_path:
            start = trials["point"]
            direction = direction_vote(
                model, names, mu, m["spawns"], start["groups"], start["frames"]["0"]
            )
            output["directions"][direction] += 1
            if direction in ("forward", "back"):
                selected = direction
        if selected:
            result = output["model"]
            result.update(arms[selected])
            result["better_lost"] += arms[selected]["lost"] < arms["point"]["lost"]
            result["worse_lost"] += arms[selected]["lost"] > arms["point"]["lost"]
            output["matched_point"].update(arms["point"])
        details.append(
            {
                "case": report["case"],
                "order": order,
                "selected": selected,
                "given_attack": m["arm"],
                "outcomes": arms,
            }
        )
    return {
        "hashes": hashes,
        "scores": scores,
        "cases": details,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", nargs="+", type=Path)
    parser.add_argument("--direction", type=Path)
    parser.add_argument("--data", type=Path)
    args = parser.parse_args()
    print(
        json.dumps(
            evaluate(
                [json.loads(p.read_bytes()) for p in args.reports],
                args.direction,
                args.data,
            ),
            indent=2,
        )
    )
