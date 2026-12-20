"""Follow the two replay tags in each matched example through later decisions."""

import json
import math
from collections import defaultdict

from interactions import STRIDE, form
from play_review import parse

TEMPLARS = {"HighTemplar", "DarkTemplar"}


def merge_evidence(events, units):
    """Infer a pair only for an isolated completion with two nearby removals."""
    from pair_events import tag

    starts = {}
    done = defaultdict(list)
    lost = defaultdict(list)
    for event in events:
        tick = event["_gameloop"]
        kind = event["_event"].split(".")[-1]
        i = tag(event)
        u = units.get(i)
        if not u:
            continue
        key = tick, u[0]
        if kind == "SUnitInitEvent" and u[2] == "Archon":
            starts[i] = tick, (event["m_x"], event["m_y"])
        elif kind == "SUnitDoneEvent" and i in starts:
            done[key].append(i)
        elif (
            kind == "SUnitDiedEvent"
            and form(u, tick) in TEMPLARS
            and event.get("m_killerPlayerId") is None
            and tag(event, "m_killerUnit") is None
        ):
            lost[key].append((i, (event["m_x"], event["m_y"])))
    for key, archons in done.items():
        if len(archons) != 1:
            continue
        start, xy = starts[archons[0]]
        members = sorted(i for i, pt in lost[key] if math.dist(pt, xy) <= 2)
        if len(members) == 2 and all(units[i][1] <= start for i in members):
            yield {
                "loop": key[0],
                "kind": "merge",
                "start": start,
                "archon": archons[0],
                "tags": members,
            }


def follow(scene, units, events, merges):
    """Keep later evidence out of example selection and the practice input."""
    anchor = scene["interaction"]
    tags = set(anchor["tags"])
    stop = anchor["loop"] + 3 * STRIDE
    rows = []
    for t, kind, _, a, b, _, _, ability in events:
        if not scene["loop"] < t <= stop or (a not in tags and b not in tags):
            continue
        if a not in units or (kind != "product" and b not in units):
            continue
        rows.append(
            {
                "loop": t,
                "kind": kind,
                "tags": [a, b],
                "source": form(units[a], t),
                "target": ability if kind == "product" else form(units[b], t),
            }
        )
    rows.extend(
        m
        for m in merges
        if scene["loop"] < m["start"]
        and m["loop"] <= stop
        and tags.intersection(m["tags"])
    )
    return {"through": stop, "events": sorted(rows, key=lambda r: r["loop"])}


def add_followups(result, pair_dir, play):
    from drill_comparison import sources

    examples = defaultdict(list)
    for row in result["drills"].values():
        for label in result["cohorts"]:
            for k in ("setup", "movement_setup"):
                if match := row[label].get(k):
                    scene = match["example"]
                    examples[scene["key"]].append(scene)
    paths = None
    for key, scenes in examples.items():
        data = json.loads((pair_dir / (key + ".json")).read_text())
        units = {int(i): u for i, u in data["units"].items()}
        merges = []
        if any(
            units[i][2] in TEMPLARS for s in scenes for i in s["interaction"]["tags"]
        ):
            if paths is None:
                paths = sources(play)
            if key in paths:
                tracker = []
                parse(paths[key], on_tracker_event=tracker.append)
                merges = list(merge_evidence(tracker, units))
        for scene in scenes:
            scene["followup"] = follow(scene, units, data["events"], merges)
