"""Write one offline report from a drill comparison and optional spell trials."""

import json
import sys
from pathlib import Path


def render(folder):
    def read(name):
        return json.loads((folder / name).read_text())

    data = read("comparison.json")
    probes = []
    if (folder / "spell-results.json").is_file():
        catalog = {s["id"]: s for s in read("spell-drills.json")["scenarios"]}
        for result in read("spell-results.json"):
            row = catalog[result["id"]]
            probes.append({"local": result, "pro": row["reference"]})
    payload = json.dumps([data, probes], separators=(",", ":")).replace("<", r"\u003c")
    html = Path(__file__).with_name("drill_report.html").read_text()
    (folder / "drills.html").write_text(html.replace("/*data*/", payload))


if __name__ == "__main__":
    render(Path(sys.argv[1]))
