"""Starting replay actors and comparability shared by battle auditing and review."""

import ast
from collections import Counter
import hashlib

from choice_contacts import TECH
from drill_comparison import UPGRADES, unit


def runner_unit_kinds(path, expected_sha256=None):
    """Read the actual runner's unit IDs without importing its executable code."""
    source = path.read_bytes()
    if expected_sha256 and hashlib.sha256(source).hexdigest() != expected_sha256:
        raise ValueError("Arena runner digest disagrees with qualification request")
    for node in ast.parse(source, filename=str(path)).body:
        if isinstance(node, ast.AnnAssign):
            targets = [node.target]
        elif isinstance(node, ast.Assign):
            targets = node.targets
        else:
            continue
        if any(isinstance(target, ast.Name) and target.id == "UNIT_IDS" for target in targets):
            unit_ids = ast.literal_eval(node.value)
            if not isinstance(unit_ids, dict) or not unit_ids or not all(
                isinstance(k, str) and type(v) is int for k, v in unit_ids.items()
            ):
                raise ValueError("Invalid unit IDs in arena runner")
            return {value: unit(name) for name, value in unit_ids.items()}
    raise ValueError("Arena runner is missing its unit IDs")


def decision_loop(row, fallback):
    """Delayed setup samples can identify a decision only from their own tick."""
    t = row.get("start_loop")
    if t is None:
        return fallback
    sample = (row.get("fight_snapshots") or {}).get("start") or {}
    if (
        row.get("concurrent")
        or sample.get("p2_source") != "owner"
        or sample.get("loop", t) <= t
    ):
        return t
    for key in ("p1", "p2"):
        observed = Counter(unit(u["type"]) for u in sample.get(key, []))
        planned = Counter(
            {unit(k): v for k, v in (row.get(key + "_start_types") or {}).items()}
        )
        if not planned or observed != planned:
            return t
    return sample["loop"]


def actors(row, fight, side, tick, unit_kinds):
    """Only bind an API tag to a replay tag at the exact initial snapshot."""
    if fight:
        positions = fight["positions"][side - 1]
        tags = (fight.get("starting_tags") or [[], []])[side - 1]
        army = Counter(unit_kinds.get(i, str(i)) for i, *_ in positions)
        if len(tags) != len(positions):
            return army, {}
        return army, {
            t & 0xFFFFFFFF: (unit_kinds.get(i, str(i)), x, y)
            for t, (i, x, y) in zip(tags, positions)
        }
    key = f"p{side}"
    start = (row.get("fight_snapshots") or {}).get("start") or {}
    team = {
        u["tag"] & 0xFFFFFFFF: (unit(u["type"]), u["x"], u["y"])
        for u in start.get(key, [])
        if start.get("loop") == tick and start.get("p2_source") != "stale"
    }
    return Counter(
        {unit(k): v for k, v in (row.get(key + "_start_types") or {}).items()}
    ), team


def front_end(row, fight, end):
    if (
        fight
        and fight.get("end_loop") is not None
        and row.get("start_loop") is not None
    ):
        return min(end, row["start_loop"] + fight["end_loop"])
    return end


def compatible(drill, scene):
    """Do not borrow a charged Zealot's decision for an uncharged Zealot."""
    for p, field in [("own", "upgrades"), ("enemy", "opposing")]:
        for actors, uid, name in TECH:
            if actors.intersection(drill[p]):
                ids = drill[p + "_ids"]
                if ids is None or (uid in ids) != (name in scene[field]):
                    return False
        requested = drill[p + "_upgrades"]
        if requested is None:
            return False
        for u in requested:
            if UPGRADES.get(u, u) not in scene[field]:
                return False
    return True
