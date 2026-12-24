"""Compare the minute after each expansion checkpoint with similar pro positions."""

import argparse
import base64
import gzip
import json
import re
from collections import Counter, defaultdict
from pathlib import Path
from statistics import mean, quantiles

HALLS = "Hatchery Lair Hive Nexus OrbitalCommand CommandCenter PlanetaryFortress"
FIELDS = "Extractor Assimilator Refinery ExtractorRich AssimilatorRich RefineryRich"
PRODUCTION = "Barracks Factory Starport Gateway WarpGate RoboticsFacility Stargate Hatchery Lair Hive"


def snapshot(path):
    # Read data only. Never evaluate scripts from a report.
    packed = re.search(
        rb'id="packed">\s*([A-Za-z0-9+/=]+)\s*</script>', path.read_bytes()
    )
    if packed is None:
        raise ValueError("missing packed replay data")
    return json.loads(gzip.decompress(base64.b64decode(packed[1], validate=True)))


def state(sample):
    _, supply, cap, workers, army, minerals, gas, income, _, lost, _, units = sample

    def count(names):
        return sum(units.get(name, 0) for name in names.split())

    return {
        "workers": workers,
        "supply": supply,
        "cap": cap,
        "army": army,
        "minerals": minerals,
        "gas": gas,
        "income": income,
        "lost": lost,
        "bases": count(HALLS),
        "extractors": count(FIELDS),
        "production": count(PRODUCTION),
    }


def windows(game):
    for minute in range(3, 7):
        a, b = [game["p"].get(f"t{60 * i}") for i in (minute, minute + 1)]
        if not a or not b or not 1120 <= b[0] - a[0] <= 1568:
            continue
        before, after = state(a), state(b)
        if before["bases"] < 2:
            continue
        changes = {k: after[k] - v for k, v in before.items()}
        # Active workers plus observed enemy kills is a proxy. It includes
        # Drone consumption and any workers leaving or entering active jobs.
        changes["growth"] = changes["workers"] + changes["lost"]
        key = game["mu"], game["opening"], minute, before["bases"], before["lost"] > 0
        yield key, before, changes


def nearest(pool, before):
    # Keep a single perspective per pro replay. Rank on the starting
    # economy and army, never on future growth or match outcome.
    def distance(entry):
        _, start, _ = entry
        return (
            abs(start["workers"] - before["workers"])
            + abs(start["army"] - before["army"]) / 100
            + abs(start["supply"] - before["supply"]) / 2
        )

    for year in sorted({g["year"] for g, _, _ in pool}, reverse=True):
        peers = {}
        for g, start, delta in sorted(pool, key=distance):
            if g["year"] == year:
                peers.setdefault(g["id"], (g, start, delta))
        if len(peers) >= 4:
            return list(peers.values())[:12]
    return []


def compare(data):
    pools = defaultdict(list)
    for game in data["pros"]:
        for key, start, delta in windows(game):
            pools[key].append((game, start, delta))
    rows = []
    coverage = Counter()
    for g in data["bots"]:
        for key, start, delta in windows(g):
            peers = nearest(pools.get(key, []), start)
            cohort = g["group"] + (" internal" if g["self"] else " external")
            coverage[cohort, "eligible"] += 1
            if not peers:
                continue
            coverage[cohort, "matched"] += 1
            floor = quantiles([d["growth"] for _, _, d in peers], method="inclusive")[0]
            gap = {
                k: round(value - mean(d[k] for _, _, d in peers), 2)
                for k, value in delta.items()
            }
            fields = (
                "id",
                "side",
                "bot",
                "group",
                "self",
                "mu",
                "opening",
                "result",
                "map",
                "date",
            )
            rows.append(
                {
                    **{k: g[k] for k in fields},
                    "minute": key[2],
                    "before": start,
                    "delta": delta,
                    "gap": gap,
                    "floor": floor,
                    "label": int(delta["growth"] < floor),
                    "year": peers[0][0]["year"],
                    "reference": [
                        [p["id"], p["side"], p["patch"]] for p, _, _ in peers
                    ],
                }
            )
    return rows, {" ".join(k): n for k, n in sorted(coverage.items())}


def diagnose(rows):
    groups = defaultdict(list)
    for r in rows:
        if r["self"]:
            continue
        for tag in ("all", r["result"], r["mu"]):
            groups[r["group"], r["minute"], tag].append(r)
    return [
        {
            "group": group,
            "minute": t,
            "subset": tag,
            "n": len(rs),
            "slow": sum(r["label"] for r in rs),
            "gap": {k: round(mean(r["gap"][k] for r in rs), 2) for k in rs[0]["gap"]},
            "examples": [
                r["id"] for r in sorted(rs, key=lambda r: r["gap"]["growth"])[:3]
            ],
        }
        for (group, t, tag), rs in sorted(groups.items())
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--train", action="store_true")
    args = parser.parse_args()
    data = snapshot(args.report)
    rows, coverage = compare(data)
    args.out.mkdir(parents=True, exist_ok=True)
    files = {
        "windows": rows,
        "diagnosis": {
            "snapshot": data["at"],
            "coverage": coverage,
            "groups": diagnose(rows),
        },
    }
    if args.train:
        from growth_learning import train

        files["growth-risk"] = {"snapshot": data["at"], **train(rows)}
    for name, doc in files.items():
        tmp = args.out / (name + ".tmp")
        tmp.write_text(json.dumps(doc, allow_nan=False))
        tmp.replace(args.out / (name + ".json"))
    print(len(rows), coverage)


if __name__ == "__main__":
    main()
