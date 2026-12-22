"""Attach current evidence to the drill hypotheses. Never load these rows in gameplay."""

import argparse
import csv
import json
from collections import Counter
from pathlib import Path

from play_review import encode, save

CATALOG = Path(__file__).with_suffix(".tsv")
MATCHUPS = tuple(f"{a}v{b}" for a in "PTZ" for b in "PTZ")
MIN_GAMES = 5
FIELDS = ("matchup", "view", "name", "opening", "qualifier")
LABELS = {
    "ability": "games with an order within 90s of first appearance",
    "early": "games with a worker kill by this type within 90s of first appearance",
    "fielding": "fielded by cutoff",
    "asset_losses": "own losses per active minute",
    "offense_workers": "workers killed per attacker minute",
    "offense_buildings": "buildings destroyed per attacker minute",
    "offense_halls": "bases destroyed per attacker minute",
    "offense_kills": "kills per attacker minute",
    "offense_value": "estimated value destroyed per attacker minute",
    "defense_workers": "workers lost per enemy attacker minute",
    "defense_buildings": "buildings lost per enemy attacker minute",
    "defense_halls": "bases lost per enemy attacker minute",
}


def catalog(path=CATALOG):
    with path.open() as stream:
        rows = list(csv.DictReader(stream, delimiter="\t"))
    counts = Counter(r["matchup"] for r in rows)
    if set(counts) != set(MATCHUPS) or not all(10 <= n <= 20 for n in counts.values()):
        raise ValueError(f"Expected 10 to 20 drills per matchup, got {counts}")
    seen = set()
    for r in rows:
        key = tuple(r[k] for k in FIELDS)
        if key in seen or r["view"] not in LABELS or None in r or not all(r.values()):
            raise ValueError(f"Invalid or repeated selector {key}")
        seen.add(key)
        if r["layer"] not in {"0", "1", "1.5", "2", "3", "4"}:
            raise ValueError(f"Unknown layer in {key}")
    return rows


def evidence(assets, spells, year):
    if (assets["earliest_pro_year"] or 2024) != year or spells["pro_from"] != year:
        raise ValueError("Both reports must use the requested pro cohort")
    if spells["seconds"] != 90:
        raise ValueError("This catalog uses 90 seconds from first appearance")
    by_key = {}

    def add(r, key, num, denom):
        if key in by_key:
            raise ValueError(f"Ambiguous evidence for {key}")
        values = {}
        for side in ("bot", "pro"):
            row = r[side]
            n = row[denom]
            value = row[num] if num == "matched_rate" else row[num] / n if n else None
            values[side] = {"value": value, "n": n}
            if num == "matched_rate":
                values[side]["minutes"] = row["common_minutes"]
            else:
                values[side]["count"] = row[num]
        if all(v["value"] is not None and v["n"] >= MIN_GAMES for v in values.values()):
            by_key[key] = values

    for r in assets["rates"]:
        add(r, (r["matchup"], r["view"], r["name"], "-", "-"), "matched_rate", "common_games")
    for r in assets["fielding"]:
        add(r, (r["matchup"], "fielding", r["name"], r["opening"], str(r["seconds"])),
            "fielded", "reached")
    for r in spells["rows"]:
        if r["target"] is None:
            add(r, (r["matchup"], "ability", r["caster"], r["opening"], r["ability"]),
                "used", "games")
    for r in spells["outcomes"]:
        add(r, (r["matchup"], "early", r["caster"], r["opening"], "-"), "successful", "games")
    return by_key


def direction(pair):
    delta = pair["bot"]["value"] - pair["pro"]["value"]
    return (delta > 0) - (delta < 0)


def compare(rows, recent, extended):
    ranks = Counter()
    for row in rows:
        key = tuple(row[k] for k in FIELDS)
        a, b = recent.get(key), extended.get(key)
        if a and b:
            status = "Same direction" if direction(a) == direction(b) else "Direction changed"
            if not direction(a) or not direction(b):
                status = "Tied in one sample"
        elif a:
            status = "Recent only"
        elif b:
            status = "Needs older games"
        else:
            status = "No matched sample"
        ranks[row["matchup"]] += 1
        yield dict(row, recent=a, extended=b, status=status, rank=ranks[row["matchup"]],
                   metric=LABELS[row["view"]])


def publish(folder, out):
    def read(year):
        assets = json.loads((folder / str(year) / "matchup-gaps.json").read_text())
        spells = json.loads((folder / f"abilities{year}.json").read_text())
        return evidence(assets, spells, year)

    rows = list(compare(catalog(), read(2025), read(2024)))
    out.mkdir(parents=True, exist_ok=True)
    template = Path(__file__).with_suffix(".html").read_text()
    save(out / "opportunities.json", encode(rows))
    save(out / "opportunities.html", template.replace("/*DATA*/", encode(rows)))
    print(len(rows), dict(Counter(r["status"] for r in rows)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    publish(args.folder, args.out)
