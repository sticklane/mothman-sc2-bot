"""Build a local companion page for the matching replay snapshot and paired drills."""

import argparse
import json
from html import escape
from pathlib import Path
from statistics import mean

from growth_learning import external_rust_standard
from growth_study import snapshot


def load(path):
    return json.loads(path.read_bytes())


def table(headers, rows):
    head = "".join(f"<th>{escape(t)}</th>" for t in headers)
    body = "".join(
        "<tr>" + "".join(f"<td>{x}</td>" for x in row) + "</tr>" for row in rows
    )
    return (
        f"<div><table><thead><tr>{head}</tr></thead><tbody>{body}</tbody></table></div>"
    )


def match(r):
    mid = int(r["id"])
    side = int(r["side"])
    return f'<a href="../replay-review-867078a6/situations/{mid}-{side}.html">{mid}</a>'


def summary(rows):
    for minute in sorted({r["minute"] for r in rows}):
        group = [r for r in rows if r["minute"] == minute]

        def fraction(outcome=None, group=group):
            sample = [r for r in group if not outcome or r["result"] == outcome]
            return (
                f"{sum(r['label'] for r in sample)} / {len(sample)}"
                if sample
                else "n/a"
            )

        def delta(k, group=group):
            return f"{mean(r['gap'][k] for r in group):+.1f}"

        yield [
            f"{minute} to {minute + 1}",
            fraction(),
            fraction("WIN"),
            fraction("LOSS"),
            delta("growth"),
            delta("extractors"),
            delta("minerals"),
            delta("army"),
        ]


def pairs(folder):
    cases = load(folder / "cases.json")
    for mu, pair in load(folder / "results.json").items():
        case = cases[mu]
        a, b = pair["baseline"], pair["trial"]

        def change(minute, k, a=a, b=b):
            if minute not in a["jobs"] or minute not in b["jobs"]:
                return "n/a"
            return f"{b['jobs'][minute][k] - a['jobs'][minute][k]:+}"

        def timing(k, a=a, b=b):
            left = a.get("opening_orders", {}).get(k)
            right = b.get("opening_orders", {}).get(k)
            if left is None and right is None:
                return "n/a"
            return f"{left if left is not None else 'n/a'} → {right if right is not None else 'n/a'}"

        yield [
            escape(mu),
            match(case),
            escape(case["map"]),
            timing("expansion"),
            timing("army_point"),
            timing("enemy_main"),
            timing("main_group"),
            change("3", "workers"),
            change("6", "workers"),
            change("8", "workers"),
            change("8", "mineral_jobs"),
            change("8", "gas_jobs"),
            change("8", "supply"),
            f"{b['worker_losses'] - a['worker_losses']:+}",
            f"{b['net_trade'] - a['net_trade']:+}",
            "Check orders" if any(a["errors"] + b["errors"]) else "OK",
        ]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("report", type=Path)
    p.add_argument("study", type=Path)
    p.add_argument(
        "--pair", nargs=2, action="append", default=[], metavar=("TITLE", "DIR")
    )
    args = p.parse_args()
    diag = load(args.study / "diagnosis.json")
    if diag["snapshot"] != snapshot(args.report)["at"]:
        raise ValueError("refresh the study for this dashboard")
    rows = [r for r in load(args.study / "windows.json") if external_rust_standard(r)]
    count = diag["coverage"].get("Rust standard external eligible", 0)
    html = [
        """<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Mothman · Expansion review</title><style>
body{background:#f3f5f3;color:#172b32;font:16px/1.5 system-ui;margin:auto;max-width:1120px;padding:4vw}
h1{font-size:clamp(1.7rem,4vw,3.2rem);line-height:1.1}h2{margin:2em 0 .4em}
a{color:#00665d}p{max-width:83ch}div{overflow:auto;border-radius:9px}
table{font-size:14px;background:white;width:100%;border-collapse:collapse}
th,td{padding:10px;text-align:right;white-space:nowrap;border-bottom:1px solid #e1e9e6}
th{background:#173d42;color:white}tr:hover{background:#e1f4ef}td:first-child,th:first-child{text-align:left}
summary{cursor:pointer;margin:1em 0;color:#00665d;font-weight:bold}
</style><a href="report.html">← Replay comparison</a>
<h1>When does worker growth stall?</h1>""",
        f"<p>Standard Rust against external opponents · {escape(diag['snapshot'][:16])} UTC</p>",
        f"<p>{len(rows)} of {count} eligible minutes matched across {len({r['id'] for r in rows})} ladder games. A slow minute falls below the lower quarter of comparable pro games. Gaps compare changes during the minute. A positive mineral gap means more minerals accumulated in the bank.</p>",
        table(
            [
                "Minutes",
                "Slow",
                "In wins",
                "In losses",
                "Workers",
                "Gas sites",
                "Mineral bank",
                "Army value",
            ],
            summary(rows),
        ),
        """<p>We match the same matchup, opponent opening, minute, completed base count and prior worker damage status. We take up to 12 similar starts from the most recent year with at least four distinct replays. Patches differ from the ladder. Active worker change plus recorded enemy kills approximates growth. Drone construction and job changes also affect it.</p>""",
    ]
    for title, path in args.pair:
        html.extend(
            [
                f"<h2>{escape(title)}</h2>",
                "<p>The arrows show control and candidate in order. Expand gives the first base order loop. Army point includes defense. Enemy main gives the first army attack order aimed at the opposing start tile. Group size counts units on that command. Orders can be replaced before arrival.</p><p>Other changes show candidate minus control at eight minutes unless marked otherwise. These short local games share the source map and matchup. The built-in opponent chooses its own opening. Positive trade means a better estimated resource exchange. n/a means the checkpoint was unavailable.</p>",
                table(
                    [
                        "Matchup",
                        "Source",
                        "Map",
                        "Expand",
                        "Army point",
                        "Enemy main",
                        "Group size",
                        "Workers 3m",
                        "Workers 6m",
                        "Workers 8m",
                        "Mineral jobs",
                        "Gas jobs",
                        "Supply",
                        "Workers lost",
                        "Trade",
                        "Commands",
                    ],
                    pairs(Path(path)),
                ),
            ]
        )
    risk = args.study / "growth-risk.json"
    learned = load(risk) if risk.exists() else {}
    if learned.get("snapshot") == diag["snapshot"]:
        held = learned["held"]
        scores = []
        for key, label in [
            ("all", "All profiles"),
            ("external_rust_standard", "Standard Rust vs external"),
        ]:
            s = held[key]
            scores.append(
                [
                    label,
                    s["games"],
                    s["windows"],
                    *[
                        f"{x:.3f}" if x is not None else "n/a"
                        for x in (
                            s["brier"][k]
                            for k in ("neural", "conditioned", "train_frequency")
                        )
                    ],
                ]
            )
        html.extend(
            [
                "<h2>Can we predict the slowdown?</h2><p>Offline validation. Lower Brier scores are better. Each replay gets one vote. The simple estimate uses race, profile group and minute. Both sides of each game stay together.</p>",
                table(
                    [
                        "Held out",
                        "Games",
                        "Minutes",
                        "Neural",
                        "Simple",
                        "Overall rate",
                    ],
                    scores,
                ),
            ]
        )
    html.append("<h2>Replay evidence</h2>")
    for mu in sorted({r["mu"] for r in rows}):
        group = sorted(
            (r for r in rows if r["mu"] == mu), key=lambda r: r["gap"]["growth"]
        )
        html.extend(
            [
                f"<details><summary>{escape(mu)} · {len(group)} minutes</summary>",
                table(
                    [
                        "Game",
                        "Bot",
                        "Outcome",
                        "Opening",
                        "Minute",
                        "Workers at start",
                        "Growth",
                        "Pro gap",
                        "Pro year",
                        "Pro games",
                    ],
                    (
                        [
                            match(r),
                            escape(r["bot"]),
                            escape(r["result"]),
                            escape(r["opening"]),
                            r["minute"],
                            r["before"]["workers"],
                            r["delta"]["growth"],
                            r["gap"]["growth"],
                            int(r["year"]),
                            len(r["reference"]),
                        ]
                        for r in group
                    ),
                ),
                "</details>",
            ]
        )
    output = args.report.with_name("growth.html")
    output.with_suffix(".partial").write_text("".join(html) + "</html>")
    output.with_suffix(".partial").replace(output)


if __name__ == "__main__":
    main()
