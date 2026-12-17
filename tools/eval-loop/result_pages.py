"""Offline comparison pages shared by the schedule and the result history."""

from html import escape
from math import isfinite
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


def drill_changes(row):
    """Compare the same objectives in both arms without changing the drill score."""
    if row.get("delta") is None:
        return []
    before, after = row.get("baseline_metrics") or {}, row.get("metrics") or {}
    fields = {
        "mineral-defense": (("workers_lost", "Workers lost"), ("minerals_gathered", "Minerals gathered")),
        "worker-runby": (("enemy_workers_killed", "Workers killed"), ("p1_lost_val", "Our losses in resources")),
        "combat": (("p1_lost_val", "Our losses in resources"), ("p2_lost_val", "Enemy losses in resources")),
    }
    changes = []
    objectives = fields.get(row.get("scoring_mode"), ())
    if before.get("feint") and after.get("feint"):
        objectives += fields["combat"]
    for key, title in objectives:
        old, new = before.get(key), after.get(key)
        if all(type(v) in (int, float) and isfinite(v) for v in (old, new)) and old != new:
            changes.append(f"{title} {old:g} to {new:g}")
    if before.get("feint") and after.get("feint"):
        for key, title in (("zealot_peak", "Farthest Zealot from Cannon"),
                           ("ling_return", "Closest Zergling to Nexus on approach")):
            old, new = before["feint"].get(key), after["feint"].get(key)
            if all(type(v) in (int, float) and isfinite(v) for v in (old, new)) and f"{old:.1f}" != f"{new:.1f}":
                changes.append(f"{title} {old:.1f} to {new:.1f} tiles")
    if "moving-shot-micro" in (row.get("patterns") or []):
        def movement(metrics):
            units = (metrics.get("p1_weapon_activity") or {}).values()
            if units and all("moving_cooldown_rises" in u and "moving_transitions" in u for u in units):
                rises = sum(u["moving_cooldown_rises"] for u in units)
                samples = sum(u["moving_transitions"] for u in units)
                return f"{rises} across {samples} moving intervals"
        old, new = movement(before), movement(after)
        if old and new and old != new:
            changes.append(f"Weapon cooldown rises under Move orders went from {old} to {new}")
    if before.get("focus") and after.get("focus"):
        check = after["focus_check"]
        for key, title in (("first_target", "First observed target"),
                           ("before_loss", "Weapon cooldown rises before first loss"),
                           ("cooldown_rises", "Total weapon cooldown rises"),
                           ("survivors", "Surviving " + check["shooter"] + " units"),
                           ("guards_lost", "Enemy " + check["guard"] + " units lost")):
            old, new = before["focus"][key], after["focus"][key]
            if old != new:
                changes.append(f"{title} {old if old is not None else 'unknown'} to {new if new is not None else 'unknown'}")
        if before["focus"]["cleared"] != after["focus"]["cleared"]:
            changes.append(check["target"] + (" cleared" if after["focus"]["cleared"] else " survived"))
    old, new = before.get("spell_verified"), after.get("spell_verified")
    if isinstance(old, bool) and isinstance(new, bool) and old != new:
        changes.append("Spell check now passes" if new else "Spell check now fails")
    return changes


def drill_details(data):
    rows, hidden = [], []
    worker_rows = []
    for r in data:
        delta = r.get("delta")
        name = label(r["id"])
        changes = drill_changes(r)
        evidence = r.get("diagnostic") or r.get("comparison", "")
        if changes:
            if delta == 0:
                group = worker_rows if r.get("scoring_mode") in ("mineral-defense", "worker-runby") else hidden
                group.append((name, r.get("result", "?"), " · ".join(changes)))
            else:
                evidence = " · ".join([*changes, evidence])
        rows.append((name, r.get("baseline_result", "?"), r.get("result", "?"), change(delta), evidence))
    summary = ""
    hidden = worker_rows + hidden
    if hidden:
        counts = []
        for key, plural in (("win", "wins"), ("loss", "losses"), ("draw", "draws")):
            n = sum(result == key for _, result, _ in hidden)
            if n:
                counts.append(f"{n} {key if n == 1 else plural}")
        summary = (
            "<h2>What changed despite the same result</h2>"
            f"<p>{' · '.join(counts)}</p>"
            '<p>Figures run from the reference to the tested version. <a href="#all-drills">See all drills</a></p>'
            + table(("Drill", "Both versions", "Observed change"), hidden)
            + '<h2 id="all-drills">All drills</h2>'
        )
    return summary + table(("Drill", "Reference", "Tested", "Score", "Evidence"), rows)


def details(folder, data):
    if isinstance(data, list):
        return drill_details(data)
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
    write_page(path, body)
    return path, summary


def write_page(path, body):
    if not path.exists() or path.read_text() != body:
        with NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as tmp:
            tmp.write(body)
        Path(tmp.name).replace(path)


def contact_page(folder, name, revision, counts):
    """Give squad observations a readable destination alongside their downloads."""
    path = folder / "contacts.html"
    sections = []
    for key, title in (
        ("independent_openings", "First orders in scorable contacts"),
        ("validation", "Tracking checks"),
        ("actor_orders", "Orders by unit"),
        ("worker_handoffs", "Worker releases"),
        ("issues", "Recording issues"),
    ):
        rows = counts.get(key)
        if isinstance(rows, dict) and rows:
            sections.append(
                f"<h2>{title}</h2>"
                + table(("Measure", "Count"), [
                    (label(k).capitalize(), v) for k, v in rows.items()
                ])
            )
    caution = (
        "<aside>Setup unverified. Scripted damage may affect these observations.</aside>"
        if counts.get("legacy_windows") else ""
    )
    body = f"""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{text(name)} · Squad orders</title><style>{STYLE}</style><main>
<nav><a href="../../../index.html">← Dashboard</a></nav>
<h1>{text(name)} · Squad orders</h1><small>Revision {text(revision)}</small>
<p>{int(counts["independent"])} of {int(counts["windows"])} contacts could be scored independently.
{int(counts.get("overlap", 0))} overlapped with another observation.</p>{caution}
<p>SC2 can accept an order for several units. The first table counts each contact once.
The orders table counts each unit separately. Acceptance alone cannot tell us whether the choice helped.</p>
{"".join(sections)}
<a download href="contacts.json">Download counts (JSON)</a></main></html>"""
    write_page(path, body)
    return path


def gas_page(folder, name, revision, games):
    """Show replay observations even when the command log is missing."""
    def clock(loop):
        if loop is None:
            return "Unobserved"
        minutes, seconds = divmod(int(loop / 22.4), 60)
        return f"{minutes}:{seconds:02d}"

    statuses = {
        "collected": "Gas collected",
        "started_without_observed_income": "Started without observed income",
        "scheduled_without_start": "Planned without a start",
        "no_observed_plan_or_start": "No plan or start observed",
        "unverified": "Unverified",
    }
    rows = []
    for game in games:
        frames = game.get("scheduled_frames")
        result = game.get("result")
        status = game["status"]
        note = statuses.get(status, label(status))
        if game.get("error"):
            note += f" · {game['error']}"
        rows.append((
            f"{game.get('entry') or '?'} vs {game.get('enemy') or '?'}",
            game.get("map") or "Unknown",
            RESULTS.get(result, result or "Unknown"),
            frames if frames is not None else "Unknown",
            clock(game.get("first_loop")),
            clock(game.get("first_income_loop")),
            note,
        ))
    headers = ("Match", "Map", "Result", "Planned frames", "First start", "First income", "Evidence")
    path = folder / "gas-evidence.html"
    body = f"""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{text(name)} · Gas collection</title><style>{STYLE}</style><main>
<nav><a href="../../../index.html">← Dashboard</a></nav>
<h1>{text(name)} · Gas collection</h1><small>Candidate · {text(revision)}</small>
<p>Planned frames count distinct logged frames with a gas building scheduled.
Times show the first construction start and first positive collection rate observed in the replay.
A game can end before the next sample.</p>
{table(headers, rows) or "<p>No games recorded.</p>"}
<a download href="gas-evidence.json">Download observations (JSON)</a></main></html>"""
    write_page(path, body)
    return path
