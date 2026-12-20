"""Write one offline report from a drill comparison and optional spell trials."""

import json
import sys
from pathlib import Path


def render(folder):
    def read(name):
        return json.loads((folder / name).read_text())

    data = read("comparison.json")

    def trials(catalog_name, results_name):
        if not (folder / results_name).is_file():
            return []
        refs = {s["id"]: s["reference"] for s in read(catalog_name)["scenarios"]}
        return [{"local": r, "pro": refs[r["id"]]} for r in read(results_name)]

    probes = trials("spell-drills.json", "spell-results.json")
    lines = trials("lines.json", "line-results.json")
    sight = read("sight.json") if (folder / "sight.json").is_file() else []
    excluded = (
        read("spell-exclusions.json")
        if (folder / "spell-exclusions.json").is_file()
        else []
    )
    mines = [
        (path.parent.name, json.loads(path.read_text()))
        for path in sorted((folder / "mine-trials").glob("*/mine-results.json"))
    ]
    pro_mines = read("pro-mines.json") if (folder / "pro-mines.json").is_file() else []
    exposure = [
        game
        for path in sorted((folder / "exposure").glob("*/exposure.json"))
        for game in json.loads(path.read_text())
    ]
    if len({game["sha"] for game in exposure}) != len(exposure):
        raise ValueError("duplicate replay in mine exposure report")
    approaches = [
        dict(batch=path.parent.name, **row)
        for path in sorted((folder / "approaches").glob("*/approach-results.json"))
        for row in json.loads(path.read_text()).values()
    ]
    repeats = folder / "repeated/repeated.json"
    review = read("repeated/repeated.json") if repeats.is_file() else None
    decisions = [
        dict(label=path.parent.name, **json.loads(path.read_text()))
        for path in sorted((folder / "order-checks").glob("*/orders.json"))
    ]
    payload = json.dumps(
        [
            data,
            probes,
            lines,
            sight,
            excluded,
            mines,
            pro_mines,
            exposure,
            review,
            approaches,
            decisions,
            read("live-orders.json") if (folder / "live-orders.json").is_file() else None,
        ],
        separators=(",", ":"),
    ).replace("<", r"\u003c")
    html = Path(__file__).with_name("drill_report.html").read_text()
    (folder / "drills.html").write_text(html.replace("/*data*/", payload))


if __name__ == "__main__":
    render(Path(sys.argv[1]))
