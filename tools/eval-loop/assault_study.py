"""Mine offensive contacts and check matched interventions against the source replay."""

import argparse
import json
import math
from collections import Counter
from pathlib import Path

from clips import WORKERS
from loss_sources import BUILDINGS, UNITS
from native_match_review import RACES
from native_opening import sha256
from replay_losses import parse_losses


def replay(match):
    path = Path(match["replay_path"])
    if sha256(path) != match["replay_sha256"]:
        raise ValueError("replay hash mismatch")
    game = parse_losses(path)
    side = match["player_id"]
    if (
        side not in (1, 2)
        or game["end"] != match["end_tick"]
        or RACES[game["bases"][str(side)][0]] != match["race"]
        or match["opponent"] not in ("Random", RACES[game["bases"][str(3 - side)][0]])
    ):
        raise ValueError("replay clock or races differ")
    return game


def nearby(rows, xy, radius, start, end):
    return [r for r in rows if start < r[0] <= end and math.dist(r[3:5], xy) <= radius]


def score(rows, side):
    counts = Counter()
    buildings = []
    unknown = Counter()
    value = workers = 0
    for tick, owner, name, _, _, _, structure in rows:
        if owner != side:
            continue
        counts[name] += 1
        if structure:
            buildings.append([tick, name])
        workers += name in WORKERS
        cost = (BUILDINGS if structure else UNITS).get(name)
        if cost is None:
            unknown[name] += 1
        else:
            value += cost
    return {
        "losses": counts,
        "worker_losses": workers,
        "structures": buildings,
        "known_value": value,
        "unpriced": unknown,
    }


def mine(game, side, radius):
    """Anchor on either side's casualties closer to the opposing start than our own."""
    home, away = (game["bases"][str(i)][1:3] for i in (side, 3 - side))
    anchors = []
    for row in sorted(game["kills"], key=lambda r: r[0]):
        tick, xy = row[0], row[3:5]
        if math.dist(home, xy) <= math.dist(away, xy) or any(
            tick <= a["end"] and math.dist(xy, a["xy"]) <= radius for a in anchors
        ):
            continue
        start = max(4, (tick - 160) // 4 * 4)
        end = min(game["end"] // 4 * 4, start + 448)
        if not start < tick <= end:
            continue
        local = nearby(game["kills"], xy, radius, start, end)
        anchors.append(
            {
                "start": start,
                "end": end,
                "xy": xy,
                "ours": score(local, side),
                "enemy": score(local, 3 - side),
            }
        )
    return anchors


def frames(match, *, allow_terminal=False):
    study = match["study"]
    start = study["start"]
    end = match["loop_limit"]
    samples = study["frames"]
    terminal = allow_terminal and match["result"] in ("Victory", "Defeat", "Tie")
    if terminal and match["end_tick"] <= end:
        end = match["end_tick"]
    if (
        (not terminal and match["result"] != "Limit")
        or match["end_tick"] != end
        or not 0 < start < end
        or start % 4
        or end % 4
        or len(samples) != end // 4 + 1
    ):
        raise ValueError("expected a complete fixed-clock study")
    for i, sample in enumerate(samples):
        if (
            sample["tick"] != 4 * i
            or not sample["digest"]
            or not isinstance(sample["commands"], list)
            or (4 * i >= start and not isinstance(sample.get("units"), list))
        ):
            raise ValueError("incomplete observation trace")
    return samples


def orders(frame):
    return {
        tag: (c["ability"], c["target"], c["code"])
        for c in frame["commands"]
        if c["source"] == 2
        for tag in c["tags"]
    }


def first_change(base, arm, start):
    churn = 0
    for a, b in zip(base, arm, strict=True):
        tick = a["tick"]
        churn += a["neutral_tags"] != b["neutral_tags"]
        if a["digest"] != b["digest"] or a.get("units") != b.get("units"):
            raise ValueError(f"observation changed before command at {tick}")
        if a["commands"] == b["commands"]:
            continue
        if tick < start or any(
            c["code"] != 1 for f in (a, b) for c in f["commands"] if c["source"] == 2
        ):
            raise ValueError(f"premature or rejected intervention at {tick}")
        old, new = orders(a), orders(b)
        actors = sorted(
            tag for tag in old.keys() | new.keys() if old.get(tag) != new.get(tag)
        )
        if not actors or [c for c in a["commands"] if c["source"] != 2] != [
            c for c in b["commands"] if c["source"] != 2
        ]:
            raise ValueError(f"first change was not an isolated army order at {tick}")
        units = {u[0]: u for u in a["units"]}
        targets = {units[tag][7] for tag in actors}
        targets.update(
            orders[tag][1] for orders in (old, new) for tag in actors if tag in orders
        )
        return {
            "tick": tick,
            "targets": [units[t] for t in sorted(targets - {None}) if t in units],
            "neutral_tag_differences": churn,
            "actors": [
                {"unit": units[tag], "base": old.get(tag), "alternative": new.get(tag)}
                for tag in actors
            ],
        }
    return {"tick": None, "neutral_tag_differences": churn, "actors": []}


def follow(samples, rows, side, start, end, actors):
    """Cumulative local trades at ten-second intervals plus the final clock."""
    timeline = []
    for tick in [*range(start + 224, end, 224), end]:
        events = [r for r in rows if r[0] <= tick]
        ours, enemy = (score(events, i) for i in (side, 3 - side))
        timeline.append(
            {
                "tick": tick,
                "trade": enemy["known_value"] - ours["known_value"],
                "worker_delta": enemy["worker_losses"] - ours["worker_losses"],
                "actors": [
                    u
                    for u in samples[tick // 4]["units"]
                    if u[0] in actors and not u[1]
                ],
            }
        )
    return timeline


def compare(source, runs, xy, radius):
    side = source["player_id"]
    original = replay(source)
    base = runs["base"]
    start = base["study"]["start"]
    end = base["loop_limit"]
    if source.get("counterattack") or source.get("detachment") or end > original["end"]:
        raise ValueError("expected a baseline replay covering the window")
    expected = nearby(original["kills"], xy, radius, start, end)
    if not expected:
        raise ValueError("no local casualties in the source window")
    result = {}
    reference = frames(base)
    for name in ("base", "counterattack", "detachment"):
        arm = runs[name]
        if (
            any(
                arm[k] != source[k]
                for k in (
                    "requested",
                    "race",
                    "seed",
                    "caps",
                    "difficulty",
                    "opponent",
                    "map_sha256",
                    "player_id",
                )
            )
            or any(arm[k] != base[k] for k in ("binary_sha256", "loop_limit"))
            or any(
                arm.get(k, False) != source.get(k, False)
                for k in ("gas", "expand", "cohesion", "neural", "model_sha256")
            )
            or arm["study"]["start"] != start
            or arm["counterattack"] != (name == "counterattack")
            or arm["detachment"] != (name == "detachment")
        ):
            raise ValueError(f"unmatched settings for {name}")
        game = replay(arm)
        if (game["patch"], game["bases"]) != (original["patch"], original["bases"]):
            raise ValueError("different patch or starting positions")
        rows = nearby(game["kills"], xy, radius, start, end)
        if name == "base" and rows != expected:
            raise ValueError("control failed to reproduce source casualties")
        change = first_change(reference, frames(arm), start)
        stop = change["tick"] if change["actors"] else end
        if [r for r in rows if r[0] <= stop] != [r for r in expected if r[0] <= stop]:
            raise ValueError("local deaths diverged before an accepted change")
        if change["actors"] and not all(
            math.dist(actor["unit"][3:5], xy) <= radius for actor in change["actors"]
        ):
            raise ValueError("first intervention is outside the study area")
        ours, enemy = (score(rows, i) for i in (side, 3 - side))
        result[name] = {
            "change": change,
            "ours": ours,
            "enemy": enemy,
            "trade": enemy["known_value"] - ours["known_value"],
            "end_state": arm["checkpoints"][-1],
            "events": rows,
        }
    tags = {
        actor["unit"][0] for arm in result.values() for actor in arm["change"]["actors"]
    }
    for name, arm in result.items():
        arm["timeline"] = follow(
            runs[name]["study"]["frames"], arm["events"], side, start, end, tags
        )
    return {
        "start": start,
        "end": end,
        "xy": xy,
        "radius": radius,
        "before": nearby(
            original["kills"], xy, radius, max(0, start - (end - start)), start
        ),
        "source": source["replay_sha256"],
        "binary": base["binary_sha256"],
        "arms": result,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--runs", type=Path)
    parser.add_argument("--xy", nargs=2, type=float)
    parser.add_argument("--radius", type=float, default=10)
    args = parser.parse_args()
    if not 0 < args.radius < math.inf or bool(args.runs) != bool(args.xy):
        parser.error("use a positive finite radius and supply --runs and --xy together")
    source = json.loads(args.source.read_text())
    if args.runs:
        runs = {
            n: json.loads((args.runs / f"{n}.json").read_text())
            for n in ("base", "counterattack", "detachment")
        }
        output = compare(source, runs, args.xy, args.radius)
    else:
        output = mine(replay(source), source["player_id"], args.radius)
    print(json.dumps(output, indent=2))
