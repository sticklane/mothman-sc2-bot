"""Render the local Rust practice queue and matched results for this plan."""

import json
from html import escape
from pathlib import Path
from urllib.parse import quote


def _artifact(root, directory, filename):
    path = Path(directory) / filename
    if not path.is_absolute():
        path = root / path
    try:
        relative = path.resolve().relative_to(root.resolve())
    except (OSError, ValueError):
        return None, ""
    return path, quote(relative.as_posix())


def _batch_result(root, latest):
    if not latest:
        return {}, ""
    path, href = _artifact(root, latest, "comparison.json")
    try:
        data = json.loads(path.read_text()) if path else {}
    except (OSError, ValueError):
        return {}, ""
    return (data, href) if isinstance(data, dict) else ({}, "")


def _effect_row(pair):
    def metric(before, after):
        return f"{before:,g} → {after:,g}"

    before, after = pair["before"], pair["after"]

    def rates(key):
        values = [arm.get("apm", {}).get(key) for arm in (before, after)]
        return "Unavailable" if None in values else metric(*values)

    change = pair["change"]
    columns = (
        f"{pair['profile']} ({pair['race']})",
        f"{pair['map']} vs {pair['opponent']}, seed {pair['seed']}",
        f"Loop {change['tick']:,}" if change else "None observed",
        f"{pair['comparison_tick']:,}",
        metric(*pair["supply"]),
        metric(before["enemy"]["worker_losses"], after["enemy"]["worker_losses"]),
        metric(before["trade"], after["trade"]),
        rates("replay_apm"),
        rates("charged_events_per_minute"),
    )
    return (
        f'<tr><th scope="row">{escape(columns[0])}</th>'
        + "".join(f"<td>{escape(value)}</td>" for value in columns[1:])
        + "</tr>"
    )


def panel(state, root: Path):
    plan = state.get("rust_practice")
    if plan is None:
        return ""

    job = state.get("jobs", {}).get("rust", {})
    active = state.get("active", {}).get("sc2", {})
    completed = job.get("count", 0) if job.get("revision") == plan["revision"] else 0
    batches = plan["batches"]
    status = f"{completed} of {batches} batches complete"
    if active.get("lane") == "rust":
        path, _ = _artifact(root, active["path"], "job.json")
        pairs = (
            sum(1 for entry in path.parent.glob("*/pair.json") if entry.is_file())
            if path
            else 0
        )
        unit = "drills" if active["number"] == batches - 1 else "profiles"
        status += f" · Running batch {active['number'] + 1} · {pairs} matched {unit}"
    elif job.get("target") == plan["revision"] and job.get("failures"):
        status += " · Waiting to retry"
    elif completed < batches:
        status += " · Queued"
    else:
        status += " · Waiting for a new release plan"

    # A restart can leave an incomplete run between two successful batches.
    latest = job.get("latest")
    reports = {}
    if latest:
        paths = sorted((root / "runs").glob("*-rust"), reverse=True)
        for directory in [latest, *paths]:
            result, href = _batch_result(root, directory)
            if "entries" in result and result.get("entry_revision") != plan.get(
                "entry_revision"
            ):
                continue
            if result.get("revision") == plan["revision"]:
                reports.setdefault(result["number"], (result, href))
            if len(reports) >= completed:
                break
    pairs = [row for data, _ in reports.values() for row in data.get("pairs", [])]
    summary = ""
    if pairs:
        changes = sum(row["change"] is not None for row in pairs)
        summary = (
            f"<p>Orders changed in {changes} of {len(pairs)} matched openings.</p>"
        )
    output = []
    for number in sorted(reports, reverse=True):
        result, href = reports[number]
        evidence = _evidence(result, href)
        if output:
            label = (
                f"Openings against {escape(result['pairs'][0]['opponent'])}"
                if result.get("pairs")
                else f"Batch {number + 1}"
            )
            evidence = f"<details><summary>{label}</summary>{evidence}</details>"
        output.append(evidence)
    return (
        '<section id="rust-practice"><h2>Rust practice</h2>'
        f"<p>{status} · Candidate <code>{escape(plan['source'][:12])}</code></p>"
        + summary
        + "".join(output)
        + "</section>"
    )


def _defenders(prev, new):
    workers = (
        f"Workers killed {prev['enemy_workers_killed']} → {new['enemy_workers_killed']}"
    )
    if (
        not prev.get("p2_start_types")
        or "p2_end_types" not in prev
        or "p2_end_types" not in new
    ):
        return workers
    initial = prev["p2_start_types"]
    left, right = prev["p2_end_types"], new["p2_end_types"]
    counts = [
        f"{escape(kind.replace('-', ' '))} {left.get(kind, 0)} → {right.get(kind, 0)}"
        for kind in sorted(initial.keys() | left.keys() | right.keys())
    ]
    prefix = workers + " · " if {"scv", "drone", "probe"}.intersection(initial) else ""
    return prefix + "Remaining enemy units · " + ", ".join(counts)


def _evidence(result, href):
    if "entries" in result:
        rows = []
        for entry in result["entries"]:
            prev, new = entry["previous"], entry["candidate"]
            case = f"{escape(entry['id'])} · " if entry.get("id") else ""
            rival = f" vs {escape(entry['rival'])}" if entry.get("rival") else ""
            rows.append(
                f"<li>{case}{escape(entry['map'])} · {escape(entry['profile'])}{rival} · "
                f"Survivors {prev['p1_alive_cnt']} → {new['p1_alive_cnt']} · {_defenders(prev, new)}</li>"
            )
        for entry in result.get("excluded_entries", []):
            reasons = escape(". ".join(entry["excluded"]))
            rows.append(
                f"<li>{escape(entry['id'])} vs {escape(entry['rival'])} · Excluded. {reasons}</li>"
            )
        return (
            f"<h3>Attacking defended bases</h3><p>Previous Rust → tested Rust. "
            f'<a href="{href}">Starting forces and orders</a></p><ul>{"".join(rows)}</ul>'
        )
    evidence = ""
    if result.get("pairs"):
        headers = (
            "Profile",
            "Matchup",
            "First action change",
            "Comparison loop",
            "Supply",
            "Enemy workers killed",
            "Estimated net trade",
            "Replay APM",
            "Charged per minute",
        )
        headings = "".join(f'<th scope="col">{label}</th>' for label in headers)
        rows = "".join(_effect_row(pair) for pair in result["pairs"])
        evidence = (
            f"<h3>Opening batch {result['number'] + 1}</h3>"
            f"<p>Candidate <code>{escape(result['source'][:12])}</code>. "
            f"Previous Rust → tested Rust. Action rates cover each full run. "
            f'<a href="{href}">Comparison data</a></p>'
            f'<div style="overflow-x:auto"><table><thead><tr>{headings}</tr></thead><tbody>{rows}</tbody></table></div>'
        )
    return evidence
