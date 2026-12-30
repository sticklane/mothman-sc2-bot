"""Show completed paired evidence for exactly one revision."""

import json
import os
import re
from collections import Counter
from datetime import UTC, datetime
from functools import lru_cache
from html import escape
from pathlib import Path

from games import clock, document
from ladder_worker import reviewed_pairs
from loop import read
from progress import LADDER
from result_pages import contact_page
from situations import RADIUS, WINDOW
from worker_drills import paired_losses, panel


@lru_cache(maxsize=1024)
def result(folder, stamp):
    cmp = read(folder / "comparison.json")
    counts = Counter()
    if isinstance(cmp, list):
        for row in cmp:
            d = row.get("delta")
            counts[
                "invalid"
                if d is None
                else "better"
                if d > 0
                else "worse"
                if d < 0
                else "both lost"
                if row.get("result") == "loss"
                else "same"
            ] += 1
    elif "pairs" in cmp:
        arms = ("baseline", "candidate")
        docs = {arm: read(folder / arm / "summary.json") for arm in arms}
        cmp = reviewed_pairs(folder, cmp, docs)
        counts["expected"] = cmp["expected"]
        counts["valid"] = cmp["valid"]
        counts["up"] = cmp["gained"]
        counts["down"] = cmp["lost"]
        by_arm = {}
        for arm in arms:
            games = by_arm[arm] = {
                (r["bot1"], r["bot2"], r["map"], r["random_seed"]): r
                for r in docs[arm]["matches"]
            }
            if arm == "candidate":
                for row in games.values():
                    if row.get("paired_start"):
                        counts["checked"] += 1
                        counts["redrawn"] += len(row.get("rejected_lobbies", []))
                        xy = row.get("p1_start_xy")
                        race = (row.get("our_telemetry") or {}).get(
                            "actual_race_played"
                        )
                        random = row.get("bot1_race") == "R"
                        counts["random"] += random
                        if xy and race and [*xy, race] == row["paired_start"]:
                            counts["aligned"] += 1
                            counts["random_aligned"] += random
                        if "lobby_wait_sec" in row:
                            counts["timed"] += 1
                            counts["wait"] += row["lobby_wait_sec"]
                            counts["limited"] += bool(row.get("lobby_limit"))
            for pair in cmp["pairs"]:
                row = games[tuple(pair["fixture"])]
                counts[arm + row["raw_result"]] += 1
        for fixture, _ in cmp["missing_or_invalid"]:
            left, right = [by_arm[a].get(tuple(fixture), {}) for a in arms]
            if any(r.get("timed_out") for r in (left, right)):
                counts["timeouts"] += 1
            elif any(r.get("command_issue") for r in (left, right)):
                counts["commands"] += 1
            elif any(
                docs[a].get("max_game_time")
                and r.get("game_steps", 0) >= docs[a]["max_game_time"]
                for a, r in zip(arms, (left, right))
            ):
                counts["capped"] += 1
            if any(
                left.get(k) and right.get(k) and left[k] != right[k]
                for k in ("p1_start_xy", "p2_start_xy")
            ):
                counts["spawns"] += 1
    return counts


def summarize(root, revision, defenses=None):
    log = root / "events.jsonl"
    if not log.exists():
        return {}
    groups = {}
    seen = set()
    for line in log.read_text().splitlines():
        try:
            e = json.loads(line)
            if (
                e["event"] != "completed"
                or e["revision"] != revision
                or e["path"] in seen
            ):
                continue
            lane = e["lane"]
            if lane not in LADDER | {"target", "drill"}:
                continue
            folder = Path(e["path"])
            counts = result(folder, (folder / "comparison.json").stat().st_mtime_ns)
            groups.setdefault(lane, Counter()).update(counts)
            seen.add(e["path"])
            if defenses is not None and lane in ("target", "drill"):
                defenses.extend(
                    paired_losses(
                        folder, (folder / "comparison.json").stat().st_mtime_ns
                    )
                )
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return groups


def record(c, arm):
    return f"{c[arm + 'Player1Win']}W / {c[arm + 'Player2Win']}L / {c[arm + 'Tie']}D"


@lru_cache(maxsize=8192)
def metadata(path, stamp):
    return document(path)


ENTRIES = {
    f"Mothman-{race}{suffix}": version
    for race in "PTZX"
    for suffix, version in (("", "v1"), ("2", "v2"), ("C", "vc"))
}
COHORT_BY_SUFFIX = {
    "": "standard",
    "2": "macro_greed",
    "C": "cheese",
    "R": "timing_attack",
}
COHORT_LABELS = {
    "standard": "Standard",
    "macro_greed": "Greedy Macro",
    "cheese": "Cheese",
    "timing_attack": "Timing",
}
LEGACY_RACKET_SLOTS = frozenset(
    f"Mothman-{race}{suffix}" for race in "PTZX" for suffix in ("2", "C")
)
ENGINES = {
    f"Mothman-{race}{suffix}": "rust"
    for race in "PTZX"
    for suffix in ("", "2", "C", "R")
}
COHORTS = {
    f"Mothman-{race}{suffix}": cohort
    for race in "PTZX"
    for suffix, cohort in COHORT_BY_SUFFIX.items()
}
RUSH_ENTRIES = ENGINES.keys() - ENTRIES.keys()


REPLAY_ENTRIES = ENTRIES | dict.fromkeys(RUSH_ENTRIES, "vr")


def utc_time(value):
    """Normalize offset-aware AI Arena timestamps before comparing snapshots."""
    if not isinstance(value, str):
        return None
    try:
        dt = datetime.fromisoformat(value)
        if dt.tzinfo:
            return dt.astimezone(UTC)
    except (ValueError, OverflowError):
        pass
    return None


def replay_snapshot(arena):
    """Use one complete competition 38 GraphQL refresh, never a mix of entries."""
    best = None
    for path in sorted(arena.glob("replay-review-*/coverage.json")):
        doc = document(path)
        at = utc_time(doc.get("updated_at"))
        roster = doc.get("bots")
        if (
            not at
            or doc.get("competition_id", 38) != 38
            or not isinstance(roster, dict)
            or roster.keys() not in (ENTRIES.keys(), REPLAY_ENTRIES.keys())
            or (best and at <= best[0])
        ):
            continue
        bots = []
        for name, row in roster.items():
            if not isinstance(row, dict):
                break
            uploaded = utc_time(row.get("uploaded_at"))
            if (
                row.get("active") is not True
                or type(row.get("elo")) is not int
                or row["elo"] <= 0
                or row.get("version", REPLAY_ENTRIES[name]) != REPLAY_ENTRIES[name]
                or not uploaded
                or uploaded > at
            ):
                break
            bots.append(
                {"name": name, "elo": row["elo"], "updated": uploaded.isoformat()}
            )
        else:
            best = at, path, bots, doc
    return best


def production_index(root, source):
    """The reviewer publishes its HTML after each replay import."""
    if not re.fullmatch(r"replay-review-[a-zA-Z0-9_-]+", source):
        return None
    page = root.parent.parent / source / "situations/index.html"
    return os.path.relpath(page, root) if page.is_file() else None


def expanded_ratings(bots):
    rows = {}
    for bot in bots:
        if not isinstance(bot, dict):
            return None
        name, rating = bot.get("name"), bot.get("elo")
        allowed_engines = (
            ("rust", "racket") if name in LEGACY_RACKET_SLOTS else ("rust",)
        )
        if (
            not isinstance(name, str)
            or name not in ENGINES
            or name in rows
            or bot.get("active") is not True
            or bot.get("engine") not in allowed_engines
            or (rating is not None and (type(rating) is not int or rating < 0))
        ):
            return None
        rows[name] = bot | {"elo": rating or None}
    return list(rows.values()) if rows.keys() == ENGINES.keys() else None


def standings(root, snapshot=None):
    """Prefer a complete expanded roster and keep each snapshot together."""
    latest = None
    expanded = None
    if snapshot is None:
        snapshot = replay_snapshot(root.resolve().parent.parent)
    for path in (root / "ratings").glob("*.json"):
        report = document(path)
        at = utc_time(report.get("at"))
        if (
            not at
            or report.get("competition_id", 38) != 38
            or not isinstance(report.get("bots"), list)
        ):
            continue
        if any(
            isinstance(b, dict)
            and (
                "engine" in b
                or (isinstance(b.get("name"), str) and b["name"] in RUSH_ENTRIES)
            )
            for b in report["bots"]
        ):
            bots = expanded_ratings(report["bots"])
            if bots and (not expanded or at > expanded[0]):
                expanded = (
                    at,
                    {
                        "at": at.isoformat().replace("+00:00", "Z"),
                        "roster_size": len(ENGINES),
                        "bots": bots,
                    },
                )
                if type(report.get("run_id")) is int:
                    expanded[1]["run_id"] = report["run_id"]
            continue
        if type(report.get("run_id")) is not int:
            continue
        bots = [
            b
            for b in report["bots"]
            if isinstance(b, dict)
            and b.get("active") is True
            and type(b.get("elo")) is int
            and b["elo"] > 0
            and isinstance(b.get("name"), str)
            and b["name"] in ENTRIES
        ]
        if snapshot and (
            len(bots) != len(ENTRIES) or {b["name"] for b in bots} != ENTRIES.keys()
        ):
            continue
        if bots and (not latest or at > latest[0]):
            latest = (
                at,
                {
                    "at": at.isoformat().replace("+00:00", "Z"),
                    "run_id": report["run_id"],
                    "bots": bots,
                },
            )
    if snapshot:
        at, path, bots, _ = snapshot
        report = {"at": at.isoformat(), "source": path.parent.name, "bots": bots}
        if len(bots) == len(ENGINES):
            if not expanded or at >= expanded[0]:
                expanded = at, report | {"roster_size": len(ENGINES)}
        elif not latest or at >= latest[0]:
            latest = at, report
    if expanded:
        expanded[1]["bots"].sort(key=lambda b: -(b["elo"] or 0))
        return expanded[1]
    if latest:
        latest[1]["bots"].sort(key=lambda b: -b["elo"])
        return latest[1]
    return None


def upload_time(bot):
    updated = utc_time(bot.get("updated"))
    return updated.strftime("%Y-%m-%d %H:%M:%S") if updated else "Unknown"


def recent_summary(root, latest):
    """Only combine the results and ratings from the same replay refresh."""
    recent = document(root / "performance.json").get("recent")
    if not isinstance(recent, dict) or recent.get("at") != latest["at"]:
        return ""
    games = recent.get("games")
    since = utc_time(recent.get("since"))
    if not games or not isinstance(games, list) or not since:
        return ""
    counts = Counter()
    for g in games:
        if (
            not isinstance(g, dict)
            or g.get("result") not in ("win", "loss", "tie")
            or type(g.get("delta")) is not int
            or type(g.get("after_upload")) is not bool
        ):
            return ""
        counts[g["result"]] += 1
        counts["delta"] += g["delta"]
        counts["after"] += g["after_upload"]
    return (
        f"<p>Since {since:%Y-%m-%d %H:%M} UTC · {len(games)} games against other teams · "
        f"{counts['win']}W / {counts['tie']}D / {counts['loss']}L · {counts['delta']:+d} net Elo. "
        f"{counts['after']} {'game' if counts['after'] == 1 else 'games'} started after the respective bot’s latest upload.</p>"
    )


def latest_report(root, target):
    latest = standings(root)
    if not latest:
        return None
    from matchup_priorities import (
        TARGET,
        current_report,
        matchup_rolling_panel,
        panel,
        rolling_panel,
    )

    priorities = ""
    if target == TARGET:
        snapshot = replay_snapshot(root.resolve().parent.parent)
        report = current_report(snapshot)
        priorities = rolling_panel(report, latest["bots"])
        priorities += matchup_rolling_panel(report)
        if snapshot and snapshot[0] == utc_time(latest["at"]):
            priorities += panel(report.get("entries", {}))
    bots = latest["bots"]
    ratings = {b["name"]: b["elo"] for b in bots}
    expanded = latest.get("roster_size") == len(ENGINES)
    has_racket_controls = any(b.get("engine") == "racket" for b in bots)
    columns = (
        (
            ("", "Rust v1"),
            ("2", "Racket v2"),
            ("C", "Racket cheese"),
            ("R", "Rust cheese"),
        )
        if expanded and has_racket_controls
        else (
            ("", "Standard"),
            ("2", "Greedy Macro"),
            ("C", "Cheese"),
            ("R", "Timing"),
        )
        if expanded
        else (("", "Standard v1"), ("2", "Standard v2"), ("C", "Cheese"))
    )
    matrix = []
    has_history = (root / "performance.html").is_file()
    recorded = set()
    if expanded and has_history:
        games = document(root / "performance.json").get("games", [])
        if isinstance(games, list):
            recorded = {
                game["bot"]
                for game in games
                if isinstance(game, dict) and isinstance(game.get("bot"), str)
            }
    reached = 0
    for race, slot in (
        ("Protoss", "P"),
        ("Terran", "T"),
        ("Zerg", "Z"),
        ("Random", "X"),
    ):
        cells = []
        for suffix, _ in columns:
            ident = f"Mothman-{slot}{suffix}"
            rating = ratings.get(ident)
            if rating is None:
                cells.append(
                    "<td>Unranked</td>" if ident in ratings else "<td>Unverified</td>"
                )
                continue
            reached += int(rating >= target)
            score = f"{rating:,}"
            if has_history and (not expanded or ident in recorded):
                score = f'<a href="performance.html#{ident}">{score}</a>'
            gap = (
                f"{target - rating} points to go"
                if rating < target
                else "Target reached"
            )
            cells.append(f'<td><b>{score}</b><br><span class="note">{gap}</span></td>')
        matrix.append(f"<tr><th>{race}</th>{''.join(cells)}</tr>")
    history = (
        '<p><a href="performance.html">Review recent results and historical matchup Elo</a> · Filter by entry, race and date, then review individual games.</p>'
        if has_history
        else ""
    )
    if expanded and (root / "rating-trends.html").is_file():
        history += '<p><a href="rating-trends.html">Elo changes since the Rust switch</a> · Compare recent gains, acceleration and external opponents.</p>'
    date = escape(latest["at"][:19].replace("T", " "))
    if "source" in latest:
        source = f"AI Arena competition 38 · Replay refresh on {date} UTC"
        review = production_index(root, latest["source"])
        if review:
            source += f' · <a href="{escape(review)}">Review all production games</a>'
    elif "run_id" in latest:
        url = f"https://github.com/sticklane/mothman-sc2-bot/actions/runs/{latest['run_id']}"
        source = f'<a href="{url}">Standings on {date} UTC</a>'
    else:
        source = f"AI Arena competition 38 · Standings on {date} UTC"
    rows = []
    for b in bots:
        rating = b["elo"]
        score = f"{rating:,}" if rating is not None else "Unranked"
        gap = str(max(0, target - rating)) if rating is not None else ""
        rows.append(
            f"<tr><td>{escape(b['name'])}</td><td>{score}</td><td>{gap}</td><td>{upload_time(b)}</td></tr>"
        )
    headings = "".join(f"<th>{label}</th>" for _, label in columns)
    inherited = (
        "<p>Rust v1 entries inherited their existing AI Arena account Elo when the Rust builds were uploaded. Their ratings include games from earlier builds.</p>"
        if expanded
        else ""
    )
    return (
        latest["at"],
        f"""<section class="series"><small>AI Arena · Goal {target:,}</small>
    <h2>{reached} of {len(columns) * 4} entries at {target:,} or higher</h2>
    <table><thead><tr><th>Race</th>{headings}</tr></thead>
    <tbody>{"".join(matrix)}</tbody></table>
    {inherited}
    {recent_summary(root, latest) if not expanded else ""}
    {priorities}
    {history}
    <p>{source}. These ratings belong to deployed bots. Local test games do not change them.</p>
    <details><summary>All {len(bots)} active bots</summary>
    <table><thead><tr><th>Bot</th><th>Rating</th><th>Gap</th><th>Last upload (UTC)</th></tr></thead><tbody>{"".join(rows)}</tbody></table></details></section>""",
    )


def contacts_panel(root):
    """Keep different snapshots and test types separate, including older revisions."""
    events = root / "events.jsonl"
    if not events.exists():
        return ""
    rows = []
    seen = set()
    for line in reversed(events.read_text().splitlines()):
        try:
            job = json.loads(line)
            if job["event"] != "completed" or job["lane"] not in LADDER | {"target", "drill"}:
                continue
            folder = Path(job["path"])
            if folder in seen or folder.resolve().parent != (root / "runs").resolve():
                continue
            seen.add(folder)
            counts = document(folder / "candidate/contacts.json")
            if not counts.get("windows"):
                continue
            valid = counts["independent"]
            opened = counts["independent_openings"]
            title = f"{job['lane'].title()} {job['number']}"
            page = contact_page(folder / "candidate", title, job["revision"], counts)
            name = escape(title)
            if counts.get("legacy_windows"):
                name += " (setup unverified)"
            link = escape(str(page.relative_to(root)))
            rows.append(
                f'<tr><td><a href="{link}">{name}</a> · {escape(job["revision"][:8])}</td>'
                f'<td>{int(counts["windows"])}</td><td>{int(valid)}</td>'
                f'<td>{int(opened.get("accepted", 0))}</td>'
                f'<td>{int(opened.get("unconfirmed", 0))}</td>'
                f'<td>{int(opened.get("no_proposal", 0))}</td></tr>'
            )
            if len(rows) == 6:
                break
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
    if not rows:
        return ""
    return f"""<section class="series"><small>Local SC2 · Latest tested bots with squad observations</small>
    <h2>Did the squad’s orders reach the game?</h2>
    <p>Each row covers one run. We can score a contact when the same units can be tracked,
    no other observation shares them during that time and the orders are unambiguous.</p>
    <div style="overflow-x:auto"><table><thead><tr><th>Run and revision</th><th>Contacts</th>
    <th>Scorable</th><th>Order accepted</th><th>Unconfirmed</th><th>No new order</th></tr></thead>
    <tbody>{"".join(rows)}</tbody></table></div>
    <p>For each scorable contact we check the first observation. Accepted means SC2 confirmed
    at least one proposed order for the same unit and target. Changed or deferred orders may
    be unconfirmed. An existing order can continue without a new one. These counts measure
    execution and do not tell us whether the decision helped. Older drills with unverified
    setup can include scripted damage. Use them for diagnosis only.</p></section>"""


def ladder(root, target=1700):
    root = root.resolve()
    report = latest_report(root, target)
    if report:
        from resource_evidence import panel as gas_panel

        return report[1] + gas_panel(root) + contacts_panel(root)
    source = root.parent.parent / "prod_aiarena"
    latest = {}
    for path in source.glob("run_*/aiarena-replays/*_meta.json"):
        try:
            game = metadata(path, path.stat().st_mtime_ns)
            name = game["our_bot_name"]
            date = game["created"]
            elo = game["resultant_elo"]
            if (
                name.startswith("Mothman-")
                and isinstance(elo, int)
                and date
                and date > latest.get(name, ("", 0))[0]
            ):
                latest[name] = date, elo
        except (KeyError, TypeError, OSError, AttributeError):
            continue
    if not latest:
        return ""
    name = max(latest, key=lambda k: latest[k][1])
    date, elo = latest[name]
    difference = target - elo
    gap = f"{difference} points short" if difference > 0 else "at or above target"
    return f"""<section class="series"><small>AI Arena · Goal {target:,}</small>
    <h2>{escape(name)} scored {elo:,} on {escape(date[:10])} UTC</h2>
    <p>Highest of the latest saved ratings across {len(latest)} bots, {gap}. This is an archived match result. The local candidate has no verified live rating here.</p></section>"""


def scorecard(root, revision, names):
    defenses = []
    groups = summarize(root, revision, defenses)
    if not groups:
        return ""
    c = sum(groups.values(), Counter())
    rows = []
    for lane, d in groups.items():
        if lane in LADDER:
            rows.append(
                f"<tr><td>{names[lane]}</td><td>{d['valid']} of {d['expected']}</td><td>{record(d, 'baseline')}</td><td>{record(d, 'candidate')}</td></tr>"
            )
    headline = "Waiting for comparable games"
    if c["valid"]:
        headline = (
            "No change in paired results"
            if not c["up"] and not c["down"]
            else f"{c['up']} better outcomes · {c['down']} worse"
        )
        rows.append(
            f"<tr><td><b>All matched games</b></td><td>{c['valid']} of {c['expected']}</td><td>{record(c, 'baseline')}</td><td>{record(c, 'candidate')}</td></tr>"
        )
    checks = ""
    if c["checked"]:
        random = (
            f" Among Random entries, {c['random_aligned']} of {c['random']} matched."
            if c["random"]
            else ""
        )
        timing = (
            f" Discarded lobbies took {c['wait']:.0f} seconds. "
            f"The runner reached the retry limit in {c['limited']} of {c['checked']} games."
            if c["timed"] == c["checked"]
            else ""
        )
        checks = (
            f"<p>Our starting position and race matched the reference in "
            f"{c['aligned']} of {c['checked']} checked games.{random} "
            f"The runner discarded {c['redrawn']} lobbies before play.{timing}</p>"
        )
    return f"""<section class="series"><small>Local results · {escape(revision[:8])}</small><h2>{headline}</h2>
    <p>Of {c["expected"]} matchups, {c["valid"]} counted. Starting positions differed in {c["spawns"]}. {c["capped"]} reached the game limit and {c["timeouts"]} timed out. In {c["commands"]} pairs, orders from both players could not be verified. These games do not establish a ladder rating.</p>
    {checks}
    <table><thead><tr><th>Games</th><th>Comparable</th><th>Reference</th><th>Tested bot</th></tr></thead><tbody>{"".join(rows)}</tbody></table>
    <p><b>Drills</b> · {c["better"]} better, {c["worse"]} worse, {c["both lost"]} lost by both versions. {c["invalid"]} could not be compared.</p>{panel(defenses)}</section>"""


def comparison(root, job):
    """Pick one local fight near the center of the clip, without judging the game by it."""
    review = root / "play" / (job["key"] + ".review.js")
    if not review.exists():
        return "", ""
    link = f"play/index.html#{job['key']}:1"
    try:
        scenes = json.loads(review.read_text().split(",", 1)[1][:-1])[1]["1"]
        x, y = job["focus_hint"]
        nearby = [
            a
            for a in scenes
            if a["t"] < job["stop"]
            and a["t"] + WINDOW > job["start_loop"]
            and (a["x"] - x) ** 2 + (a["y"] - y) ** 2 <= RADIUS**2
            and "gap" in a
        ]
        if nearby:
            a = max(
                nearby,
                key=lambda a: (
                    min(a["t"] + WINDOW, job["stop"]) - max(a["t"], job["start_loop"])
                ),
            )
            metric = {
                "Nonworker kill balance": "Net nonworker kills",
                "Workers lost": "Workers lost",
                "Workers killed": "Workers killed",
            }[a["metric"]]
            caveat = (
                " Different builds. Use this to review the response."
                if a.get("crossBuild")
                else ""
            )
            return (
                f"<p><b>{escape(a['area'])} · {escape(a['threat'])}</b> at {clock(a['t'])} over {WINDOW / 22.4:g}s. {metric} {a['value']:g} vs a median of {a['median']:g} in {len(a['peers'])} similar pro games.{caveat}</p>",
                f'<a href="{link}:{a["t"]}">Compare the fight</a>',
            )
    except (OSError, ValueError, IndexError, KeyError, TypeError):
        return "", ""
    return (
        "<p>Too few comparable pro situations for a score here.</p>",
        f'<a href="{link}">Review the full game</a>',
    )


def game_video(folder, key, title):
    """Reserve inline playback and its poster for frames from the SC2 client."""
    if not re.fullmatch(r"[a-z0-9-]+", key):
        return ""
    video = folder / (key + ".game.mp4")
    if not video.is_file() or not video.stat().st_size:
        return ""
    poster = video.with_suffix(".jpg")
    preview = f' poster="highlights/{poster.name}"' if poster.is_file() else ""
    return (f'<video controls playsinline preload="none" aria-label="{escape(title)}"'
            f'{preview} src="highlights/{video.name}"></video>')


def order_panel(root):
    folder = root / "highlights"
    study = document(folder / "orders.json")
    cards = []
    players = 0
    for row in study.get("examples", []):
        key = row["video"]
        if not re.fullmatch(r"[a-f0-9]{64}", key):
            return ""
        video = game_video(folder, key, row["title"])
        players += bool(video)
        ours, theirs = row["losses"]
        cards.append(f"""<article><small>{escape(row["label"])} · {clock(row["loop"])}</small>
        <h3>{escape(row["title"])}</h3><p>{escape(row["decision"])}</p>{video}
        <p><b>{ours} defenders and {theirs} attackers lost</b> in the next {int(study["seconds"])} seconds nearby.</p>
        <p>{escape(row["note"])}</p>
        <a href="play/index.html#{escape(row["sha"])}:{int(row["side"])}">Review the replay</a></article>""")
    if len(cards) != 2:
        return ""
    play = ('<div class="filters"><button id="play-pair">Play both from the start</button></div>'
            if players == 2 else "")
    return f"""<section id="decisions"><small>Decision review</small>
    <h2>{escape(study["question"])}</h2>{play}
    <div class="clips">{"".join(cards)}</div><p>{escape(study["test"])}</p></section>"""


def featured_clips(root):
    """Keep annotated diagrams and replay notes in their own studies."""
    folder = root / "highlights"
    cards = []
    for item in document(folder / "studies.json").get("items", []):
        key = item.get("key", "")
        if not re.fullmatch(r"[a-z][a-z0-9-]+", key):
            continue
        report = item.get("report", "")
        if not re.fullmatch(r"situations-[0-9]+[.]html", report) or not (root / report).is_file():
            continue
        video = game_video(folder, key, item["title"])
        cards.append(f"""<article id="{key}"><small>Replay study</small>
        <h3><a href="{report}#{key}">{escape(item["title"])}</a></h3>{video}
        <p>{escape(item["caption"])}</p></article>""")
    return cards


def gallery(root):
    out = root / "highlights"
    cards = []
    for job in document(out / "playlist.json").get("items", []):
        key = job["key"]
        if not re.fullmatch(r"[a-z0-9-]+", key):
            continue
        video = game_video(out, key, job["title"])
        label = "SC2 footage" if video else "Replay analysis"
        note, link = comparison(root, job)
        cards.append(f"""<article><small>{label} · {escape(job["revision"][:8])} · {escape(job["result"])}</small>
        <h3>{escape(job["title"])}</h3>{video}
        <p>{escape(job["caption"])}</p>{note}{link}</article>""")
    studies = featured_clips(root)
    if not cards and not studies:
        return ""
    archive = (f'<details><summary>Replay studies and annotated diagrams ({len(studies)})</summary>'
               f'<div class="clips">{"".join(studies)}</div></details>' if studies else "")
    return f"""<section id="clips"><h2>Fights from this run</h2>
    <p>SC2 footage uses observer vision. Pro comparisons cover a local 30-second window that can extend beyond the clip.</p>
    <div class="clips">{"".join(cards)}</div>{archive}</section>"""


def new_references(root):
    play = root / "play"
    players = document(play / "players.json")
    stats = document(play / "coverage.json").get("stats", {})
    if not players or "graded" not in stats:
        return ""
    imported = {entry[0] for entry in players["stamp"][1]}
    links = []
    games = set()
    years = Counter(r.get("year") for r in players["rows"] if r["side"] == 1)
    recent = {r["match"] for r in players["rows"] if r.get("year") in (2025, 2026)}
    missing = sorted({"PvP", "PvT", "PvZ", "TvT", "TvZ", "ZvZ"} - recent)
    gaps = f"No 2025 or 2026 examples for {', '.join(missing)}." if missing else ""
    for row in sorted(players["rows"], key=lambda r: r.get("year") or 0):
        key = row["key"].removeprefix("pro")
        games.add(key)
        if (
            key not in imported
            or row["side"] != 1
            or not (play / (key + ".review.js")).is_file()
        ):
            continue
        text = escape(
            f"{row.get('year', '')} · {row['name']} vs {row['opp']} on {row['map']}"
        )
        links.append(f'<a href="play/index.html#{key}:1">{text}</a>')
    examples = " · ".join(links[-3:])
    return f"""<section class="series"><h3>What can we compare to pro play?</h3>
    <p>Pro games by year · 2026 ({years[2026]}) · 2025 ({years[2025]}) · 2024 ({years[2024]}). <b>{gaps}</b> We set aside {len(players.get("excluded", {}))} games, including patch 5.0.16.</p>
    <p>Across builds, use worker losses to find responses worth reviewing. Economy and combat scores require matching builds.</p>
    <p>We could score {stats["graded"]:,} of {stats["episodes"]:,} local situations in the bot archive against {len(games):,} pro games. Each score requires a complete encounter and at least three similar games. The comparisons show where to investigate, without assigning a cause.</p>
    {examples}</section>"""
