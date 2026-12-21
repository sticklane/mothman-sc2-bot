"""Offline evaluation planner and paired summary reader. No container or network calls."""

import argparse
import collections
import hashlib
import json
import re
from pathlib import Path

HOME = Path(__file__).resolve().parent


def read(p):
    return json.loads(Path(p).read_text())


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def require(ok, msg):
    if not ok:
        raise ValueError(msg)


def add_practice(picks, ids, items, block):
    """Rotate repeated deficits. Keep one slot for issues outside parallel play."""
    evidence = {}
    pools = {True: [], False: []}
    for scenario, item in items.items():
        if scenario not in ids or item.get("games", 0) < 3:
            continue
        if scenario in picks:
            evidence[scenario] = item
        else:
            pools[bool(item.get("parallel"))].append(scenario)
    priority = min(len(pools[True]), 3 if pools[False] else 4)
    for pool, count in [(pools[True], priority), (pools[False], 4 - priority)]:
        if not pool:
            continue
        # Keep rotating through every drill, reserving at most one slot per
        # multi-slot pool for the least recently tested recurring problem.
        urgent = []
        if count > 1:
            for name in pool:
                history = items[name].get("practice_history", {})
                if history.get("retest"):
                    urgent.append((history["last"], name))
        width = count - bool(urgent)
        start = block * width % len(pool)
        selected = (pool[start:] + pool[:start])[:width]
        if urgent:
            extra = next((k for _, k in sorted(urgent) if k not in selected), None)
            if extra is None:
                extra = pool[(start + width) % len(pool)]
            selected.append(extra)
        for scenario in selected:
            evidence[scenario] = items[scenario]
    for scenario, item in evidence.items():
        source = "parallel" if item.get("parallel") else "archive"
        picks.setdefault(scenario, []).append(
            f"{source}/{item['match']}/{item['threat']}"
        )
    return evidence


def previous_losses(runs, ids):
    """Recheck declines from the latest complete target and rotation pairs."""
    latest = {}
    for lane in ("target", "drill"):
        for pair in sorted(runs.glob("*-" + lane), reverse=True):
            result = pair / "comparison.json"
            if result.is_file():
                latest[pair.name] = read(result)
                break
    seen = set()
    for job in sorted(latest, reverse=True):
        for row in latest[job]:
            sid = row["id"]
            if sid not in ids or sid in seen or row.get("delta") is None:
                continue
            seen.add(sid)
            if row["delta"] < 0:
                yield sid, job


def plan(repo, arena, changes, block, policy, incidents):
    catalog = read(repo / "tools/arena-scenarios.json")["scenarios"]
    cats = collections.defaultdict(list)
    for r in catalog:
        cats[r["category"]].append(r["id"])
    ids = {s["id"] for s in catalog}
    require(len(ids) == len(catalog), "duplicate scenario")
    epoch = policy["epoch"]
    picks = {}

    def add(i, why):
        require(i in ids, "missing scenario " + i)
        picks.setdefault(i, []).append(why)

    def choose(c, n):
        require(cats[c], "missing category " + c)
        seq = sorted(cats[c], key=lambda i: digest([epoch, i]))
        return seq[n % len(seq)]

    for c in policy["anchors"]:
        add(choose(c, 0), "anchor")
    for item in incidents:
        require(item["status"] in ("active", "retired", "pending"), "incident status")
        if item["status"] == "active":
            for key in ("scenario", "control"):
                add(item[key], item["id"] + "/" + key)
    routes = set()
    for path in changes:
        hits = [
            v for k, v in policy["routes"].items() if re.search(k, path, re.IGNORECASE)
        ]
        if not hits:
            routes.update(cats)
        for hit in hits:
            routes.update(hit)
    if not changes:
        routes.update(cats)
    for c in sorted(routes):
        add(choose(c, block + 1), "change/" + c)
    order = sorted(cats)
    for j in range(policy["rotating_drills"]):
        cycle, index = divmod(block * policy["rotating_drills"] + j, len(order))
        add(choose(order[index], cycle + 2), "rotation")
    for sid, job in previous_losses(arena / "eval-loop/runtime/runs", ids):
        add(sid, "recheck/" + job)
    review_path = arena / "eval-loop/runtime/play/decisions/practice.json"
    items = read(review_path) if review_path.is_file() else {}
    evidence = add_practice(picks, ids, items, block)
    if items:
        from matchup_priorities import current, supplement
        from scorecard import replay_snapshot

        snapshot = replay_snapshot(arena)
        priority = supplement(current(snapshot), items, ids - picks.keys(), block)
        if priority:
            key, points = priority
            item = items[key]
            add(key, f"priority/{item['match']}/{points}")
            evidence[key] = dict(item, priority_at=snapshot[0].isoformat())
    roster = {r["name"]: r for r in read(arena / "bots/roster.json")}
    maps = {p.stem: p for p in (arena / "maps").glob("*.SC2Map")}
    held = policy["confirmation_opponents"]
    hm = policy["confirmation_maps"]
    require(
        len(held) == len(hm) == 3 and {roster[o]["race"] for o in held} == set("PTZ"),
        "need P/T/Z confirmation",
    )
    pool = sorted(
        {o for o in roster if roster[o]["race"] in ("P", "T", "Z")} - set(held),
        key=lambda o: digest([epoch, o]),
    )
    normal = sorted(set(maps) - set(hm))
    require(pool and normal and len(set(hm)) == 3, "insufficient fixtures")

    def fixture(slot, opp, mp, group, n, repeat):
        require((arena / "bots" / opp).is_dir() and mp in maps, "missing fixture input")
        cheese = slot.endswith("C")
        seed = int(digest([epoch, group, n, slot, opp, mp, repeat])[:7], 16) or 1
        return {
            "bot": "Mothman-" + slot,
            "opponent": opp,
            "map": mp,
            "random_seed": seed,
            "p1_mode": "zip",
            "cohort": "cheese_radar"
            if cheese
            else "core"
            if roster[opp]["gauntlet_core"]
            else "unseen",
            "cheese_profile": "auto" if cheese else "",
        }

    fast = []
    for n, slot in enumerate(policy["slots"]):
        offset = 0 if n < 3 else block
        fast.append(
            fixture(
                slot,
                pool[(n + offset) % len(pool)],
                normal[(n + offset) % len(normal)],
                "screen",
                n,
                offset,
            )
        )
    confirm = [
        fixture(s, o, hm[(i + j + block) % 3], "confirm", i * 3 + j, block)
        for i, s in enumerate(dict.fromkeys(policy["slots"]))
        for j, o in enumerate(held)
    ]
    details = {
        "policy": digest(policy),
        "incidents": digest(incidents),
        "catalog": digest(catalog),
        "roster": digest(roster),
        "maps": {k: sha(v) for k, v in maps.items()},
        "block": block,
        "changes": sorted(set(changes)),
        "reasons": picks,
        "practice_rotation": True,
        "replay_evidence": evidence,
    }
    return {
        "screen": {"matches": fast},
        "confirm": {"matches": confirm},
        "drills": {"scenario_ids": list(picks)},
        "details": details,
    }


def verified_random_bases(row):
    """Keep Random as the declared race. Require the same actual rolls and spawns."""
    try:
        evidence = row["random_start"]
        own, other = evidence["bases"]
        races = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}
        if (
            races[own[0]] == row["our_telemetry"]["actual_race_played"]
            and races[other[0]] == evidence["opponent"]
            and all(len(base) == 3 and all(type(x) is int for x in base[1:]) for base in (own, other))
            and own[1:] != other[1:]
            and sha(Path(row["replay_path"])) == evidence["sha256"]
        ):
            return own, other
    except (KeyError, TypeError, ValueError, IndexError, OSError):
        pass
    return None


def compare(a, b, expected=None):
    fields = [
        "image",
        "max_game_time",
        "max_frame_time",
        "timeout_sec",
        "mothman_mode",
        "concurrency",
    ]
    for k in fields:
        require(a.get(k) != None and a[k] == b.get(k), "incompatible " + k)
    if expected:
        require(
            {r.get("p1_mode", "zip") for r in expected["matches"]}
            == {a["mothman_mode"]},
            "plan mode mismatch",
        )

    def key(r):
        return (r["bot1"], r["bot2"], r["map"], r["random_seed"])

    # Incidental self-play remains excluded. A planned defense practice
    # game compares both arms to the same frozen opponent archive.
    practice = {}
    for row in (expected or {}).get("matches", []):
        if row.get("cohort") != "selfplay":
            continue
        opponent = row["opponent"]
        fixture = (row["bot"], opponent, row["map"], row["random_seed"])
        practice[fixture] = False
        if (
            row.get("p1_mode") != "source"
            or row.get("p2_mode") != "zip"
            or not re.fullmatch(r"Mothman-[PTZ]2?", opponent)
        ):
            continue
        pins = [
            doc.get("ladder_worker", {}).get("baseline_zip_pins", {}).get(opponent, {})
            for doc in (a, b)
        ]
        if pins[0].get("sha256") and pins[0] == pins[1]:
            practice[fixture] = True

    def index(doc):
        out = collections.defaultdict(list)
        for r in doc["matches"]:
            fixture = key(r)
            if r.get("cohort") == "selfplay" and fixture not in practice:
                continue
            out[fixture].append(r)
        return out

    x, y = index(a), index(b)
    target = set(x) | set(y)
    if expected is not None:
        target = {
            (r["bot"], r["opponent"], r["map"], r["random_seed"])
            for r in expected["matches"]
        }
        require(len(target) == len(expected["matches"]) and target, "bad plan")
    bad = []
    pairs = []
    faults = []
    points = {"Player1Win": 1, "Player2Win": 0, "Tie": 0.5}
    for k in sorted(target):
        for arm, rs in [("baseline", x[k]), ("candidate", y[k])]:
            for r in rs:
                if (
                    r.get("raw_result") not in points
                    or r.get("exit_code") != 0
                    or r.get("timed_out")
                ):
                    faults.append([k, arm, r.get("raw_result")])
        if k in practice and (
            not practice[k] or any(r.get("cohort") != "selfplay" for r in x[k] + y[k])
        ):
            bad.append([k, "unverified self-play opponent"])
            continue
        if len(x[k]) != 1 or len(y[k]) != 1:
            bad.append([k, "missing or duplicate"])
            continue
        u, v = x[k][0], y[k][0]

        def observed(r):
            return (
                r.get("p1_start_xy"),
                r.get("p2_start_xy"),
                (r.get("our_telemetry") or {}).get("actual_race_played"),
                r.get("bot2_race"),
            )

        if (
            not k[-1]
            or not all(observed(u))
            or observed(u) != observed(v)
        ):
            bad.append([k, "unverified race, spawn or seed"])
            continue
        if u.get("bot2_race") in ("R", "Random"):
            starts = verified_random_bases(u)
            if not starts or starts != verified_random_bases(v):
                bad.append([k, "unverified or different Random opening"])
                continue
        if any(
            r.get("timed_out")
            or r.get("exit_code") != 0
            or r.get("raw_result") not in points
            or r.get("game_steps", 0) <= 0
            or (a["max_game_time"] and r["game_steps"] >= a["max_game_time"])
            for r in (u, v)
        ):
            bad.append([k, "fault or censored"])
            continue
        issue = u.get("command_issue") or v.get("command_issue")
        if issue:
            bad.append([k, issue])
            continue
        pairs.append(
            {
                "fixture": k,
                "race": observed(u)[2],
                "delta": points[v["raw_result"]] - points[u["raw_result"]],
            }
        )
    return {
        "scope": "diagnostic only",
        "expected": len(target),
        "valid": len(pairs),
        "missing_or_invalid": bad,
        "faults": faults,
        "gained": sum(r["delta"] > 0 for r in pairs),
        "lost": sum(r["delta"] < 0 for r in pairs),
        "delta": sum(r["delta"] for r in pairs) / len(pairs) if pairs else None,
        "pairs": pairs,
    }


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="command", required=True)
    q = sub.add_parser("plan")
    q.add_argument("--repo", type=Path, default=Path.home() / "repos/mothman-sc2-bot")
    q.add_argument("--arena", type=Path, default=HOME.parent)
    q.add_argument("--block", type=int, required=True)
    q.add_argument("--out", type=Path, required=True)
    q.add_argument("paths", nargs="*")
    q = sub.add_parser("compare")
    q.add_argument("baseline")
    q.add_argument("candidate")
    q.add_argument("--plan")
    a = p.parse_args()
    if a.command == "compare":
        print(
            json.dumps(
                compare(
                    read(a.baseline),
                    read(a.candidate),
                    read(a.plan) if a.plan else None,
                ),
                indent=2,
            )
        )
    else:
        data = plan(
            a.repo,
            a.arena,
            a.paths,
            a.block,
            read(HOME / "policy.json"),
            read(HOME / "incidents.json"),
        )
        a.out.mkdir(parents=True, exist_ok=False)
        for name, doc in data.items():
            (a.out / (name + ".json")).write_text(json.dumps(doc, indent=2) + "\n")
