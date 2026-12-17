"""Offline comparison pages shared by the schedule and the result history."""

from html import escape
from pathlib import Path
from tempfile import NamedTemporaryFile

from games import RESULTS, document
from ladder_worker import reviewed_pairs
from loop import read

ARMS = ("baseline", "candidate")


def text(value):
    return escape(str(value))


def label(value):
    return str(value).replace("_", " ").replace("-", " ")


def table(headers, rows):
    body = []
    for row in rows:
        cells = "".join(
            f'<td data-label="{text(name)}">{text(value)}</td>'
            for name, value in zip(headers, row, strict=True)
        )
        body.append(f"<tr>{cells}</tr>")
    if not body:
        return ""
    head = "".join(f'<th scope="col">{text(name)}</th>' for name in headers)
    return (
        f"<table><thead><tr>{head}</tr></thead><tbody>{''.join(body)}</tbody></table>"
    )


def macro(folder, data):
    def scenarios(arm):
        directory = folder / arm
        raw = document(directory / "result.json").get("artifacts", {}).get("raw")
        if not raw or Path(raw).is_absolute() or ".." in Path(raw).parts:
            return {}
        return {
            (r["race"], r["script"]): r
            for r in document(directory / raw).get("trajectories", [])
        }

    def describe(r):
        if not r:
            return "Missing"
        state = "Passed" if r.get("passed") else "Failed"
        return (
            f"{state} · {r.get('final_workers', '?')} workers · "
            f"{r.get('final_bases', '?')} bases · {r.get('final_army_supply', '?')} army supply"
        )

    a, b = map(scenarios, ARMS)
    rows = [
        (
            race,
            label(name),
            describe(a.get((race, name))),
            describe(b.get((race, name))),
        )
        for race, name in sorted(a.keys() | b.keys())
    ]
    return (
        f"<p>{int(data['trajectories'])} scenarios per version. "
        f"Failures went from {int(data['baseline_failed'])} to {int(data['candidate_failed'])}.</p>"
        + table(("Race", "Scenario", "Reference", "Tested"), rows)
    )


def simulation(data):
    sections = [
        (
            f"<p>Means across {int(data['episodes'])} simulated episodes. "
            "Each metric uses its recorded samples.</p>"
        )
    ]
    for axis, group in data["candidate"].items():
        if not isinstance(group, dict):
            continue
        rows = []
        for key, stats in group.items():
            old = data["baseline"].get(axis, {}).get(key)
            if not all(
                isinstance(v, dict) and isinstance(v.get("mean"), (float, int))
                for v in (old, stats)
            ):
                continue
            rows.append(
                (
                    label(key),
                    f"{old['mean']:g}",
                    f"{stats['mean']:g}",
                    f"{stats['mean'] - old['mean']:+.3g}",
                )
            )
        if rows:
            sections.append(
                f"<h2>{text(label(axis.split('_', 2)[-1]).capitalize())}</h2>"
                + table(("Metric", "Reference", "Tested", "Change"), rows)
            )
    return "".join(sections)


def change(delta):
    if delta is None:
        return "Excluded"
    return "Better" if delta > 0 else "Worse" if delta < 0 else "Same"


def details(folder, data):
    if isinstance(data, list):
        return table(
            ("Drill", "Reference", "Tested", "Change", "Evidence"),
            (
                (
                    label(r["id"]),
                    r.get("baseline_result", "?"),
                    r.get("result", "?"),
                    change(r.get("delta")),
                    r.get("diagnostic") or r.get("comparison", ""),
                )
                for r in data
            ),
        )
    if "trajectories" in data:
        return macro(folder, data)
    if "candidate_failed" in data:
        return ""  # Older runs only recorded the verdict.
    if "episodes" in data:
        return simulation(data)
    matches = {}
    for arm in ARMS:
        for r in document(folder / arm / "summary.json").get("matches", []):
            key = (r["bot1"], r["bot2"], r["map"], r["random_seed"])
            matches[arm, key] = RESULTS.get(r.get("raw_result"), "Unscored")
    rows = []
    for pair in data["pairs"]:
        fixture = tuple(pair["fixture"])
        ours, foe, name, seed = fixture
        rows.append(
            (
                f"{ours} vs {foe}",
                f"{name} · {seed}",
                *(matches.get((arm, fixture), "Unknown") for arm in ARMS),
                change(pair["delta"]),
            )
        )
    excluded = [
        (f"{ours} vs {foe}", f"{name} · {seed}", reason)
        for (ours, foe, name, seed), reason in data.get("missing_or_invalid", [])
    ]
    return (
        f"<p>{int(data['valid'])} of {int(data['expected'])} game pairs counted.</p>"
        + table(("Match", "Map and seed", "Reference", "Tested", "Change"), rows)
        + (
            "<h2>Excluded games</h2>"
            + table(("Match", "Map and seed", "Reason"), excluded)
            if excluded
            else ""
        )
    )


STYLE = """
*{box-sizing:border-box}body{margin:0 auto;padding:clamp(16px,4vw,52px);max-width:1150px;background:#101b23;color:#eff6fa;font:16px/1.5 system-ui;overflow-wrap:anywhere}
a{color:#74dcbe}nav{display:flex;gap:22px;flex-wrap:wrap}h1{line-height:1.15;font-size:clamp(26px,4vw,42px)}
aside,th{background:#203340}aside{white-space:pre-line;border-left:4px solid #74dcbe;padding:16px}small{color:#b5cbdb}
table{border-collapse:collapse;width:100%;margin:18px 0}td,th{text-align:left;padding:12px;border-bottom:1px solid #354d5c;vertical-align:top}
@media(max-width:760px){table,tbody,tr{display:block}thead{position:absolute;clip-path:inset(50%);height:1px;width:1px;overflow:hidden}
tr{background:#192b37;margin-bottom:16px}td{display:grid;grid-template-columns:34% 1fr;gap:8px;padding:10px}
td:before{content:attr(data-label);color:#a3bdce}}
"""


def result_page(folder, lane, title, outcome):
    """Generate a self-contained sibling of comparison.json, including for file URLs."""
    path = folder / "comparison.html"
    data = reviewed_pairs(folder, read(folder / "comparison.json"))
    summary = outcome(lane, data)
    job = document(folder / "job.json")
    review = (
        '<a href="review/index.html">Review games</a>'
        if (folder / "review/index.html").is_file()
        else ""
    )
    body = f"""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{text(title)} · Mothman</title><style>{STYLE}</style><main>
<nav><a href="../../index.html#history">← All results</a>{review}</nav>
<h1>{text(title)}</h1><small>Run {text(folder.name)} · Revision {text(job.get("revision", "unknown"))}</small>
<p>Reference {text(job.get("baseline", "unknown"))} · Tested {text(job.get("candidate", "unknown"))}</p>
<aside>{text(summary)}</aside>{details(folder, data)}</main></html>"""
    if not path.exists() or path.read_text() != body:
        with NamedTemporaryFile(mode="w", dir=folder, delete=False) as tmp:
            tmp.write(body)
        Path(tmp.name).replace(path)
    return path, summary
