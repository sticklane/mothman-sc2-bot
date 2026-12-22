"""Create a small offline companion to the time histograms for matchup drill selection."""

import argparse
import json
from pathlib import Path

from play_review import encode, save


def summary(assets, spells):
    rows = []
    for r in assets["rates"]:
        b, p = r["bot"], r["pro"]
        if b["matched_rate"] is None or p["matched_rate"] is None:
            continue
        rows.append([r["matchup"], r["view"], r["name"], r["category"],
                     b["matched_rate"], p["matched_rate"], b["common_games"], p["common_games"],
                     b["common_minutes"], p["common_minutes"]])
    for r in assets["fielding"]:
        b, p = r["bot"], r["pro"]
        if r["opening"] == "Unknown" or not min(b["reached"], p["reached"]):
            continue
        rows.append([r["matchup"], "fielding", r["name"],
                     f'{r["opening"]} · by {r["seconds"] // 60} min',
                     b["fielded"]/b["reached"], p["fielded"]/p["reached"],
                     b["reached"], p["reached"], b["fielded"], p["fielded"]])
    for r in spells.get("outcomes", []):
        b, p = r["bot"], r["pro"]
        if min(b["games"], p["games"]) and b["kills"] + p["kills"]:
            rows.append([r["matchup"], "early", r["caster"], r["opening"],
                         b["successful"]/b["games"], p["successful"]/p["games"],
                         b["games"], p["games"], b["successful"], p["successful"]])
    for r in spells["rows"]:
        b, p = r["bot"], r["pro"]
        if not r["support"]:
            continue
        target = r["target"]
        if target and target[0] != "unit":
            continue
        title = r["caster"] + " · " + r["ability"]
        if target:
            title += " → " + " ".join(t for t in [target[2], target[1] or "unknown unit"] if t)
        rows.append([r["matchup"], "targets" if target else "spells", title, r["opening"],
                     b["rate"], p["rate"], b["games"], p["games"], b["used"], p["used"]])
    return dict(rows=rows, seconds=spells["seconds"], year=spells["pro_from"],
                files=assets["files"], errors=len(assets["errors"]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("assets", type=Path)
    parser.add_argument("spells", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--recent", nargs=2, metavar=("ASSETS", "SPELLS"), type=Path)
    args = parser.parse_args()
    def cohort(a, s):
        assets, spells = json.loads(a.read_text()), json.loads(s.read_text())
        if (assets.get("earliest_pro_year") or 2024) != spells["pro_from"]:
            parser.error("The earliest pro year must match across reports")
        return summary(assets, spells)
    data = [cohort(args.assets, args.spells)]
    if args.recent:
        data.insert(0, cohort(*args.recent))
    template = Path(__file__).with_suffix(".html").read_text()
    save(args.output, template.replace("/*DATA*/", encode(data)))
