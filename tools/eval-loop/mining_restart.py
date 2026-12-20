"""Can the workers seen at first contact get back to a mineral line?"""

import argparse
import gzip
import json
import math
import shutil
import subprocess
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from line_support import FOLLOW_UP, MINING, WINDOW
from observe_workers import BUILD
from pair_audit import STEP

MASK = 0xFFFFFFFF


def visits(game):
    return [
        c
        for c in game["contacts"]
        if c["mining"] == []
        and c["lost"] == []
        and c["hall_lost"] is False
        and c["workers"]
        and set(c["workers"]) == set(c["observed_workers"])
    ]


def schedule(game):
    probes = defaultdict(set)
    ticks = {0}
    for c in visits(game):
        t = c["tick"]
        ticks.update(
            range(max(0, t - 112), min(t + max(FOLLOW_UP) + 1, game["stop"]), 8)
        )
        for delay in FOLLOW_UP:
            at = t + delay
            if at >= game["stop"]:
                continue
            probes[str(at)].update(c["workers"])
            ticks.update(range(at - 96, at + 1, 4))
    return sorted(ticks), {k: sorted(v) for k, v in probes.items()}


def candidates(source):
    if (source / "reviews").is_dir():
        # Freeze only completed reviews. The archive can keep growing during capture.
        for path in sorted((source / "reviews").glob("*.json.gz")):
            with gzip.open(path) as f:
                review = json.load(f)
            rec = review["job"]
            if (
                path.name != f"{rec['sha']}-{rec['side']}.json.gz"
                or path.name != rec["mid"] + ".json.gz"
            ):
                raise ValueError("archive key mismatch")
            g = dict(rec, stop=review["stop"], contacts=review["lines"])
            if not visits(g):
                continue
            with gzip.open(source.parent / "sites" / (rec["sha"] + ".json.gz")) as f:
                game = json.load(f)
            result = game["result"][rec["side"] - 1]
            g["outcome"] = {1: "WIN", 2: "LOSS", 3: "TIE"}.get(result, "UNKNOWN")
            yield g, rec
        return
    index = {
        g["mid"]: g
        for g in json.loads((source / "in/contacts.json").read_text())["games"]
    }
    for g in json.loads((source / "line-support.json").read_text()):
        if visits(g):
            yield g, index[g["mid"]]


def air_candidates(source, events):
    """Follow intact groups that switched to Move and still have no mining orders."""
    queue = {g["mid"]: g for g in json.loads((source / "in/queue.json").read_text())}
    for line in events.read_text().splitlines():
        row = json.loads(line)
        rec = row["job"]
        if queue.get(rec["mid"]) != rec:
            raise ValueError("air study does not match vision queue")
        contacts = []
        for e in row.get("events", []):
            outcome = e["outcome"]
            if e["kind"] != "move" or not outcome or outcome["hall_lost"]:
                continue
            if set(outcome["workers"]) - {"idle", "other"}:
                continue
            workers = [tag & MASK for tag in e["miners"]]
            contacts.append(
                {
                    "tick": e["tick"],
                    "workers": workers,
                    "observed_workers": workers,
                    "hall": e["hall"] & MASK,
                    "attack": Counter(p[0] for p in e["pairs"]),
                    "mining": [],
                    "lost": [],
                    "hall_lost": False,
                }
            )
        if contacts:
            result = {1: "WIN", 2: "LOSS", 3: "TIE"}.get(row["result"], "UNKNOWN")
            yield dict(rec, stop=row["stop"], contacts=contacts, outcome=result), rec


def stage(source, work, air=None):
    dest = work / "in"
    dest.mkdir(parents=True)
    (work / "out").mkdir(exist_ok=True)
    games = []
    planned = []
    selected = air_candidates(source, air) if air else candidates(source)
    for g, rec in selected:
        mid = g["mid"]
        games.append(g)
        if any(rec[k] != g[k] for k in ("sha", "side")):
            raise ValueError(f"wrong source for {mid}")
        ticks, probes = schedule(g)
        planned.append(
            dict(
                rec,
                capture_forces=True,
                capture_pairs=True,
                sample_ticks=ticks,
                wire_ticks=ticks,
                return_ticks=probes,
            )
        )
        shutil.copy(source / "in" / f"{mid}.SC2Replay", dest)
    shutil.copy(Path(__file__).with_name("observe_workers.py"), dest)
    (dest / "contacts.json").write_text(json.dumps({"games": planned}))
    (dest / "visits.json").write_text(json.dumps(games))
    return len(planned)


def deposit(approach, hall):
    """Intersect the patch approach ray with the near edge of the 5x5 hall."""
    dx, dy = approach[0] - hall[0], approach[1] - hall[1]
    span = max(abs(dx), abs(dy))
    if span <= 2.5:
        raise ValueError("mineral approach overlaps hall")
    scale = 2.5 / span
    return [hall[0] + scale * dx, hall[1] + scale * dy]


def checks(samples):
    for t, f in samples.items():
        groups = defaultdict(dict)
        economy = f["economy"]
        workers = {w[0]: w[:3] for w in economy["workers"]}
        minerals = {m[0]: m[1:3] for m in economy["minerals"]}
        halls = {h[0]: h[1:3] for h in economy["halls"]}
        for w, h, m, point, length in f["routes"]:
            if length > 0:
                groups[h, m, tuple(point)][w] = workers[w]
        for (h, m, point), ws in groups.items():
            yield {
                "tick": t,
                "hall": h,
                "mineral": m,
                "target": minerals[m],
                "workers": list(ws.values()),
                "shuttle": [point, deposit(point, halls[h])],
            }


def screen(samples, folder, side, snapshot):
    rows = list(checks(samples))
    job = {
        "folder": str(folder.resolve()),
        "side": side,
        "rows": rows,
        "returning": True,
    }
    tool = Path(__file__).resolve().with_name("worker-routes.rktl")
    result = subprocess.run(
        ["racket", "-f", tool],
        cwd=snapshot,
        input=json.dumps(job),
        text=True,
        stdout=subprocess.PIPE,
        check=True,
        timeout=120,
    )
    blocked = set()
    result_data = json.loads(result.stdout)
    for row, flags, unsafe in zip(
        rows, result_data["exposed"], result_data["shuttle"], strict=True
    ):
        if unsafe:
            blocked.add((row["tick"], row["hall"], row["mineral"]))
        for w, flag in zip(row["workers"], flags, strict=True):
            if flag:
                blocked.add((row["tick"], w[0], *row["target"]))
    return blocked


def slots(options, halls, occupied):
    """Max flow from workers through individual mineral patches to halls."""
    capacity = defaultdict(Counter)
    for w, choices in options.items():
        capacity["start"][w] = 1
        for h, m in sorted(choices):
            capacity[w][m] = 1
            capacity[m][h] = max(0, 2 - occupied[m])
            used, ideal = halls[h]
            capacity[h]["end"] = max(0, ideal - used)

    def augment(node, seen):
        if node == "end":
            return True
        seen.add(node)
        for other, room in capacity[node].items():
            if room and other not in seen and augment(other, seen):
                capacity[node][other] -= 1
                capacity[other][node] += 1
                return True
        return False

    matched = 0
    while augment("start", set()):
        matched += 1
    return matched


def probe(f, tags, blocked):
    t = f["tick"]
    e = f["economy"]
    halls = {h[0]: h[3:] for h in e["halls"]}
    minerals = {m[0]: m[1:3] for m in e["minerals"]}
    occupied = Counter(
        target
        for _, _, _, order, target, *_ in e["workers"]
        if order in MINING and target in minerals
    )
    # Each patch feeds the closest completed hall. Otherwise overlapping
    # resource radii could give the same patch four slots.
    owner = (
        {
            m: min(e["halls"], key=lambda h: (math.dist(xy, h[1:3]), h[0]))[0]
            for m, xy in minerals.items()
        }
        if halls
        else {}
    )
    routes = defaultdict(list)
    for w, h, m, _, length in f["routes"]:
        if length > 0 and owner[m] == h:
            routes[w].append((length, h, m))
    counts = Counter(workers=len(tags))
    examples = []
    options = {}
    for w, _, _, order, *_ in e["workers"]:
        if w & MASK not in tags:
            continue
        counts["observed"] += 1
        if order:
            counts["mining" if order in MINING else "other"] += 1
            continue
        counts["idle"] += 1
        if not routes[w]:
            continue
        counts["path"] += 1
        clear = [
            (d, h, m) for d, h, m in routes[w] if (t, w, *minerals[m]) not in blocked
        ]
        if not clear:
            continue
        counts["clear"] += 1
        cycle = [(d, h, m) for d, h, m in clear if (t, h, m) not in blocked]
        if not cycle:
            continue
        counts["cycle"] += 1
        spare = [
            (d, h, m)
            for d, h, m in cycle
            if halls[h][0] < halls[h][1] and occupied[m] < 2
        ]
        if spare:
            counts["spare"] += 1
            options[w] = {(h, m) for _, h, m in spare}
        d, h, m = min(spare or cycle)
        examples.append(
            {"worker": w, "hall": h, "patch": m, "distance": d, "spare": bool(spare)}
        )
    counts["slots"] = slots(options, halls, occupied)
    return {"tick": t, "counts": dict(counts), "options": examples, "halls": halls}


def next_orders(probe_row, orders):
    """Observe five more seconds for each idle miner with an individual option."""
    start = probe_row["tick"]
    counts = Counter()
    for option in probe_row["options"]:
        if not option["spare"]:
            continue
        tag = option["worker"]
        seen = [
            orders.get(t, {}).get(tag)
            for t in range(start + 8, start + WINDOW // 4 + 1, 8)
        ]
        if any(a in MINING for a in seen):
            counts["resumed"] += 1
        elif None in seen:
            counts["incomplete"] += 1
        elif any(seen):
            counts["other_order"] += 1
        else:
            counts["remained_idle"] += 1
    return dict(counts)


def score(game, data, folder, snapshot):
    _, plan = schedule(game)
    rec = data["game"]
    if (
        data["build"] != BUILD
        or any(rec[k] != game[k] for k in ("mid", "side", "sha"))
        or {k: sorted(set(v)) for k, v in rec["return_ticks"].items()} != plan
    ):
        raise ValueError("wrong return capture")
    samples = {}
    before = {c["tick"] - STEP for c in visits(game)}
    miners = {}
    known = {}
    orders = {}
    for f in data["frames"]:
        t = f["tick"]
        orders[t] = {}
        for w, _, _, order, *_ in f["economy"]["workers"]:
            if known.setdefault(w & MASK, w) != w:
                raise ValueError("ambiguous worker tag")
            orders[t][w] = order
        if t in before:
            miners[t] = {
                w & MASK for w, _, _, a, *_ in f["economy"]["workers"] if a in MINING
            }
        if str(t) not in plan:
            continue
        if t in samples or f["economy"]["tick"] != t:
            raise ValueError("duplicate or mismatched probe")
        samples[t] = f
    if set(samples) != set(map(int, plan)):
        raise ValueError("missing return probe")
    blocked = screen(samples, folder, game["side"], snapshot)
    for c in visits(game):
        rows = {}
        prior = miners.get(c["tick"] - STEP)
        if prior is None and c["tick"] >= STEP:
            raise ValueError("missing pre-contact orders")
        for dt in FOLLOW_UP:
            t = c["tick"] + dt
            if t >= game["stop"]:
                continue
            row = probe(samples[t], set(c["workers"]), blocked)
            if dt == WINDOW:
                row["next_orders"] = next_orders(row, orders)
            if dt == WINDOW and (
                row["counts"].get("observed", 0) != len(c["workers"])
                or row["counts"].get("mining")
            ):
                raise ValueError("opening and return observations disagree")
            if prior is not None:
                seen = prior.intersection(c["workers"])
                row["prior_miners"] = probe(samples[t], seen, blocked)["counts"]
            rows[dt] = row
        yield {
            "mid": game["mid"],
            "sha": game["sha"],
            "side": game["side"],
            "name": game["name"],
            "outcome": game["outcome"],
            "tick": c["tick"],
            "hall": c["hall"],
            "attack": c["attack"],
            "probes": rows,
        }


def summarize(rows):
    result = {}
    for dt in FOLLOW_UP:
        totals = Counter()
        for r in rows:
            if dt not in r["probes"]:
                totals["short"] += 1
                continue
            c = r["probes"][dt]["counts"]
            totals.update(c)
            totals.update(
                {
                    "next_" + k: v
                    for k, v in r["probes"][dt].get("next_orders", {}).items()
                }
            )
            previous = r["probes"][dt].get("prior_miners")
            if previous is not None:
                totals.update({"prior_" + k: v for k, v in previous.items()})
            else:
                totals["no_prior_sample"] += 1
            totals["visits"] += 1
            if c.get("spare"):
                totals["visits_spare"] += 1
                totals["wins_spare"] += r["outcome"] == "WIN"
            if c.get("observed") == c["workers"]:
                totals["full"] += 1
                totals["full_no_mining"] += not c.get("mining")
        result[dt] = dict(totals)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--stage", type=Path, metavar="SOURCE")
    mode.add_argument("--snapshot", type=Path)
    parser.add_argument("--workers", type=int, default=3)
    parser.add_argument(
        "--air", type=Path, help="stage moves from air_contacts events.jsonl"
    )
    args = parser.parse_args()
    if args.air and not args.stage:
        parser.error("--air requires --stage")
    if args.stage:
        print(stage(args.stage, args.work, args.air), "games staged")
        return
    games = json.loads((args.work / "in/visits.json").read_text())

    def read(g):
        stem = args.work / "out" / str(g["mid"])
        with gzip.open(stem.with_suffix(".json.gz")) as f:
            return list(score(g, json.load(f), stem, args.snapshot))

    with ThreadPoolExecutor(args.workers) as pool:
        rows = [r for group in pool.map(read, games) for r in group]
    report = {
        "snapshot": str(args.snapshot.resolve()),
        "games": len({g["sha"] for g in games}),
        "views": len(games),
        "summary": summarize(rows),
        "visits": rows,
    }
    (args.work / "restart.json").write_text(json.dumps(report))
    print(json.dumps(report["summary"], indent=2))


if __name__ == "__main__":
    main()
