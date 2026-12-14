"""Plan full catalog sweeps independently from quick, change-specific checks."""

import ast
import collections
import itertools
import json
from pathlib import Path

from loop import HOME, digest, read, require, sha

repo = Path.home() / "repos/mothman-sc2-bot"
arena = HOME.parent


def literal(file, name):
    for n in ast.parse(file.read_text()).body:
        if isinstance(n, ast.AnnAssign) and getattr(n.target, "id", None) == name:
            return ast.literal_eval(n.value)
    raise ValueError(name)


def breadth(repo=repo, out=HOME / "breadth"):
    policy = read(HOME / "policy.json")
    matrix = read(repo / "data/pro_situational_counter_matrix.json")
    scenarios = literal(repo / "tools/sc2_scenario_buckets.py", "SCENARIO_IDS")
    attackers = literal(
        repo / "tools/run-local-sc2-arena.py", "CHEESE_DEFENSE_DRILL_18"
    )
    roster = read(arena / "bots/roster.json")
    maps = sorted(
        p.stem
        for p in (arena / "maps").glob("*.SC2Map")
        if p.stem not in policy["confirmation_maps"]
    )
    pool = [r for r in roster if r["name"] not in policy["confirmation_opponents"]]

    def make(slot, opp, n, profile="", enemyprofile=""):
        cheese = slot.endswith("C")
        cohort = (
            "cheese_drill"
            if enemyprofile
            else "cheese_radar"
            if cheese
            else "core"
            if next(r for r in roster if r["name"] == opp)["gauntlet_core"]
            else "unseen"
        )
        return {
            "bot": "Mothman-" + slot,
            "opponent": opp,
            "map": maps[n % len(maps)],
            "p1_mode": "zip",
            "p2_mode": "zip",
            "cheese_profile": profile or ("auto" if cheese else ""),
            "p2_cheese_profile": enemyprofile,
            "random_seed": int(
                digest([policy["epoch"], slot, opp, n, profile, enemyprofile])[:7], 16
            )
            or 1,
            "cohort": cohort,
        }

    lanes = {"attack": [], "defense": [], "external": []}
    for i, (defender, attacker, profile) in enumerate(attackers):
        require((repo / "builds/cheese" / (profile + ".rkt")).is_file(), profile)
        opps = [r["name"] for r in pool if r["race"] == defender[-1]]
        lanes["attack"].append(
            make(attacker.split("-")[-1], opps[i % len(opps)], i, profile)
        )
        lanes["defense"].append(make(defender[-1], attacker, i, enemyprofile=profile))
    for i, (opp, b) in enumerate(
        itertools.product(pool, dict.fromkeys(policy["slots"]))
    ):
        lanes["external"].append(make(b, opp["name"], i))
    out.mkdir(exist_ok=True)

    def save(k, v):
        (out / (k + ".json")).write_text(json.dumps(v, indent=2) + "\n")

    for k, ms in lanes.items():
        save(k, {"matches": ms})
    catalog = read(repo / "tools/arena-scenarios.json")["scenarios"]
    queues = collections.defaultdict(collections.deque)
    for r in sorted(catalog, key=lambda r: (r["category"], r["id"])):
        queues[r["our_race"][0] + "v" + r["enemy_race"][0]].append(r["id"])
    ids = []
    while any(queues.values()):
        for mu in sorted(queues):
            if queues[mu]:
                ids.append(queues[mu].popleft())
    require(len(set(ids)) == len(catalog), "drill IDs")
    save(
        "drills",
        {
            "catalog_sha256": sha(repo / "tools/arena-scenarios.json"),
            "shards": [ids[i : i + 9] for i in range(0, len(ids), 9)],
        },
    )
    phases = list(matrix["game_phases"])
    cells = [
        {"matchup": m, "ours": a, "enemy": b, "phase": p}
        for m, a, b, p in itertools.product(
            sorted(matrix["matchups"]), scenarios, scenarios, phases
        )
    ]
    save(
        "questions",
        {
            "cells": cells,
            "phases": matrix["game_phases"],
            "situations": list(matrix["situations"]),
        },
    )
    print(
        len(cells),
        "questions,",
        len(ids),
        "drills,",
        {k: len(v) for k, v in lanes.items()},
    )


if __name__ == "__main__":
    breadth()
