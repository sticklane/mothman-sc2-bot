"""Rank external matchups by the score missing against a 1700 benchmark."""

import base64
import json
from collections import defaultdict
from datetime import datetime, timedelta
from statistics import mean
from string import Template

TARGET = 1700
POINTS = {"win": 1, "loss": 0, "tie": 0.5}
INVERSE = {"win": "LOSS", "loss": "WIN", "tie": "TIE"}


def expected(elo, opponent):
    return 1 / (1 + 10 ** ((opponent - elo) / 400))


def estimate(rows):
    # The same one-draw regularization as performance.html keeps sweeps finite.
    ratings = [g["elo"] for g in rows]
    score = sum(POINTS[g["result"]] for g in rows)
    gap = sum(expected(TARGET, e) for e in ratings) - score
    ratings.append(mean(ratings))
    lo, hi = min(ratings) - 5000, max(ratings) + 5000
    for _ in range(42):
        mid = (lo + hi) / 2
        if sum(expected(mid, e) for e in ratings) > score + 0.5:
            hi = mid
        else:
            lo = mid
    return {"elo": round(mid), "games": len(rows), "gap": gap}


def rank(rows):
    groups = defaultdict(list)
    contributions = defaultdict(lambda: defaultdict(float))
    for g in rows:
        race = g["mu"][2]
        groups[race].append(g)
        contributions[g["opp"]][race] += (
            expected(TARGET, g["elo"]) - POINTS[g["result"]]
        )
    cells = {k: estimate(v) for k, v in groups.items()}
    order = sorted(cells, key=lambda k: (-cells[k]["gap"], k))
    # A lead is fragile if omitting any one opponent changes or erases it.
    alternatives = set()
    if order:
        for omit in contributions.values():
            residual = {k: v["gap"] - omit[k] for k, v in cells.items()}
            best = max(residual.values())
            if best <= 0:
                alternatives.add("none")
            else:
                alternatives.update(
                    k for k, v in residual.items() if best - v < 1e-9 and k != order[0]
                )
    for cell in cells.values():
        cell["gap"] = round(cell["gap"], 3)
    return {"order": order, "cells": cells, "alternatives": sorted(alternatives)}


def priorities(games):
    by_entry = defaultdict(list)
    for g in games:
        if g["after_upload"]:
            key = g["bot"]
            by_entry[key].append(g)
            if key.startswith("Mothman-X"):
                by_entry[key + "/" + g["mu"][0]].append(g)
    return {key: rank(rows) for key, rows in sorted(by_entry.items())}


def pregame(pages):
    """Walk a complete competition history backward in result order."""
    rating = None
    events = {}
    for page in pages:
        current = next(
            row["node"]["elo"]
            for row in page["competitionParticipations"]["edges"]
            if row["node"]["competition"]["databaseId"] == 38
        )
        if rating is not None and rating != current:
            raise ValueError("Opponent rating changed during pagination")
        rating = current
        for edge in page["matchParticipations"]["edges"]:
            row = edge["node"]
            if row["eloChange"] is None:
                continue
            match = row["match"]
            mid = match["databaseId"]
            if mid in events:
                raise ValueError("Overlapping rating pages")
            events[mid] = (
                datetime.fromisoformat(match["result"]["created"]),
                row["eloChange"],
                row["result"],
            )
    if not pages or pages[-1]["matchParticipations"]["pageInfo"]["hasNextPage"]:
        raise ValueError("Incomplete rating history")
    earlier = {}
    for mid, (_, delta, result) in sorted(
        events.items(), key=lambda item: item[1][0], reverse=True
    ):
        rating -= delta
        earlier[mid] = (rating, delta, result)
    return earlier


def relay(kind, number):
    return base64.b64encode(f"{kind}Type:{number}".encode()).decode()


def query(session, selection):
    reply = session.get(
        "https://aiarena.net/graphql/",
        params={"query": "{" + selection + "}"},
        timeout=30,
    )
    reply.raise_for_status()
    payload = reply.json()
    if payload.get("errors"):
        raise ValueError("Incomplete AI Arena ratings response")
    return payload["data"]


def lookup(session, missing):
    """Request only opponents with new results, using the exact match participants."""
    if not missing:
        return {}
    first = {g["opp"]: g for g in missing}
    names = list(first)
    ids = {}
    for pos in range(0, len(names), 20):
        batch = names[pos : pos + 20]
        fields = (
            "...on MatchType{databaseId participant1{id name} participant2{id name}}"
        )
        data = query(
            session,
            " ".join(
                f'm{i}:node(id:"{relay("Match", first[n]["id"])}"){{{fields}}}'
                for i, n in enumerate(batch)
            ),
        )
        for i, n in enumerate(batch):
            match = data[f"m{i}"]
            bots = {
                match[k]["name"]: match[k]["id"]
                for k in ("participant1", "participant2")
            }
            if match["databaseId"] != first[n]["id"] or bots.keys() != {
                n,
                first[n]["bot"],
            }:
                raise ValueError("Mismatched match participants")
            ids[n] = bots[n]
    # Include games already in progress at the start of the missing window.
    since = (
        min(datetime.fromisoformat(g["at"]) for g in missing) - timedelta(days=1)
    ).isoformat()
    pages = defaultdict(list)
    for offset in range(0, 2000, 100):
        if not names:
            break
        fields = Template("""...on BotType{name competitionParticipations(first:10){edges{node{elo competition{databaseId}}}}
        matchParticipations(first:100,offset:$offset,competitionId:"$comp",matchStartedAfter:"$since"){
          pageInfo{hasNextPage} edges{node{result eloChange match{databaseId result{created}}}}}}""").substitute(
            offset=offset,
            comp=relay("Competition", 38),
            since=since,
        )
        more = []
        for pos in range(0, len(names), 5):
            batch = names[pos : pos + 5]
            data = query(
                session,
                " ".join(
                    f"b{i}:node(id:{json.dumps(ids[n])}){{{fields}}}"
                    for i, n in enumerate(batch)
                ),
            )
            for i, n in enumerate(batch):
                bot = data[f"b{i}"]
                if bot["name"] != n:
                    raise ValueError("Wrong opponent rating history")
                pages[n].append(bot)
                if bot["matchParticipations"]["pageInfo"]["hasNextPage"]:
                    more.append(n)
        names = more
    return {n: pregame(p) for n, p in pages.items()}


def join(session, games, cache, *, cached_only=False):
    found = {}
    missing = []
    for g in games:
        existing = cache.get(str(g["id"]), {})
        if (
            type(existing.get("elo")) is int
            and existing["elo"] > 0
            and all(existing.get(k) == v for k, v in g.items() if k != "after_upload")
        ):
            found[str(g["id"])] = dict(g, elo=existing["elo"])
        else:
            missing.append(g)
    if cached_only:
        return found
    records = lookup(session, missing)
    for g in missing:
        elo, delta, result = records[g["opp"]][g["id"]]
        if (
            type(elo) is not int
            or elo <= 0
            or delta != -g["delta"]
            or result != INVERSE[g["result"]]
        ):
            raise ValueError("Conflicting opponent evidence")
        found[str(g["id"])] = dict(g, elo=elo)
    return found


WINDOWS = (25, 50, 100)
MATCHUP_WINDOWS = (15, 25, 50)
BOT_MATCHUP_WINDOWS = (15, 25)
MATCHUPS = ("PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ")
RACE_SUBTOTALS = ("P", "T", "Z")
RACE_LABELS = {"P": "Protoss (P)", "T": "Terran (T)", "Z": "Zerg (Z)"}
COHORT_BOTS = {
    "rust": frozenset(f"Mothman-{r}{s}" for r in "PTZX" for s in ("", "2", "C", "R")),
    "rust_standard": frozenset(f"Mothman-{r}" for r in "PTZX"),
    "rust_macro_greed": frozenset(f"Mothman-{r}2" for r in "PTZX"),
    "rust_cheese": frozenset(f"Mothman-{r}C" for r in "PTZX"),
    "rust_timing": frozenset(f"Mothman-{r}R" for r in "PTZX"),
}
HISTORICAL_RACKET_BOTS = frozenset(
    f"Mothman-{r}{s}" for r in "PTZX" for s in ("2", "C")
)


def windows(games):
    # Select by verified start time before joining opponent ratings. Never
    # replace a missing recent result with an easier-to-rate older one.
    grouped = defaultdict(list)
    for g in games:
        grouped[g["bot"]].append(g)
    return {
        name: sorted(rows, key=lambda g: (g["at"], g["id"]), reverse=True)[
            : max(WINDOWS)
        ]
        for name, rows in grouped.items()
    }


def _horizon_games(games):
    """Select the exact per-bot refresh horizon (newest max(WINDOWS) plus after_upload)."""
    grouped = defaultdict(list)
    for g in games:
        grouped[g["bot"]].append(g)
    selected = []
    for rows in grouped.values():
        ordered = sorted(rows, key=lambda g: (g["at"], g["id"]), reverse=True)
        after_cnt = sum(1 for g in ordered if g.get("after_upload"))
        selected.extend(ordered[: max(max(WINDOWS), after_cnt)])
    return selected


def _window_scores(rows, rated, win_sizes, *, include_all=False):
    ordered = sorted(rows, key=lambda g: (g["at"], g["id"]), reverse=True)
    scores = {}
    if not ordered:
        return {"count": 0, "scores": scores}
    for n in win_sizes:
        sample = [rated.get(str(g["id"])) for g in ordered[:n]]
        if None not in sample:
            scores[str(n)] = estimate(sample)["elo"]
    if include_all:
        sample = [rated.get(str(g["id"])) for g in ordered]
        if None not in sample:
            scores["all"] = estimate(sample)["elo"]
    return {"count": len(ordered), "scores": scores}


def rolling(games, rated):
    report = {}
    for name, rows in windows(games).items():
        scores = {}
        for n in WINDOWS:
            sample = [rated.get(str(g["id"])) for g in rows[:n]]
            if None not in sample:
                scores[str(n)] = estimate(sample)["elo"]
        report[name] = {"count": len(rows), "scores": scores}
    return report


def rolling_matchups(games, rated):
    """Compute rolling opponent-pregame synthetic Elo by cohort x matchup and bot x opp race."""
    pool = _horizon_games(games)
    cohorts = {}
    for cohort, members in COHORT_BOTS.items():
        by_key = defaultdict(list)
        for g in pool:
            if g.get("engine") == "racket" or g["bot"] not in members:
                continue
            mu = g.get("mu", "")
            if mu in MATCHUPS:
                by_key[mu].append(g)
                by_key[mu[0]].append(g)
        cohorts[cohort] = {
            key: _window_scores(
                by_key[key], rated, MATCHUP_WINDOWS, include_all=True
            )
            for key in (*MATCHUPS, *RACE_SUBTOTALS)
        }

    racket_by_key = defaultdict(list)
    for g in pool:
        if g.get("engine") != "racket" or g["bot"] not in HISTORICAL_RACKET_BOTS:
            continue
        mu = g.get("mu", "")
        if mu in MATCHUPS:
            racket_by_key[mu].append(g)
            racket_by_key[mu[0]].append(g)
    if racket_by_key:
        cohorts["racket_control"] = {
            key: _window_scores(
                racket_by_key[key], rated, MATCHUP_WINDOWS, include_all=True
            )
            for key in (*MATCHUPS, *RACE_SUBTOTALS)
        }

    by_bot_raw = defaultdict(lambda: defaultdict(list))
    for g in pool:
        mu = g.get("mu", "")
        if len(mu) == 3 and mu[2] in RACE_SUBTOTALS:
            by_bot_raw[g["bot"]][mu[2]].append(g)
    by_bot = {
        bot: {
            opp_race: _window_scores(
                by_bot_raw[bot][opp_race],
                rated,
                BOT_MATCHUP_WINDOWS,
                include_all=True,
            )
            for opp_race in RACE_SUBTOTALS
        }
        for bot in sorted(by_bot_raw)
    }
    return {
        "windows": list(MATCHUP_WINDOWS),
        "bot_windows": list(BOT_MATCHUP_WINDOWS),
        "cohorts": cohorts,
        "by_bot": by_bot,
    }


def _fmt_window_cells(record, win_sizes):
    count = record.get("count", 0)
    scores = record.get("scores", {})
    cells = []
    previous = 0
    for n in win_sizes:
        rating = scores.get(str(n))
        if count <= previous:
            value = "&mdash;"
        elif rating is None:
            value = "Incomplete"
        elif count < n:
            value = f"{rating} ({count})"
        else:
            value = str(rating)
        previous = n
        cells.append(f"<td>{value}</td>")
    return "".join(cells)


def _fmt_all_cell(record):
    count = record.get("count", 0)
    if count <= 0:
        return "<td>&mdash;</td>"
    rating = record.get("scores", {}).get("all")
    if rating is None:
        return "<td>Incomplete</td>"
    return f"<td>{rating} ({count})</td>"


def matchup_rolling_panel(report):
    from html import escape

    rm = report.get("rolling_matchups")
    if not isinstance(rm, dict) or not rm.get("cohorts"):
        return ""
    cohorts = rm["cohorts"]
    rust = cohorts.get("rust", {})
    rust_std = cohorts.get("rust_standard", {})
    rust_greed = cohorts.get("rust_macro_greed", {})
    rust_cheese = cohorts.get("rust_cheese", {})
    rust_timing = cohorts.get("rust_timing") or cohorts.get("rust_rush", {})
    racket_ctrl = cohorts.get("racket_control", {})
    show_racket = any(
        isinstance(rec, dict) and rec.get("count", 0) > 0
        for rec in racket_ctrl.values()
    )

    rows = []
    for key in (*MATCHUPS, *RACE_SUBTOTALS):
        label = RACE_LABELS.get(key, key)
        if key in RACE_SUBTOTALS:
            label_html = f"<strong>{escape(label)}</strong>"
        else:
            label_html = escape(label)
        r_rec = rust.get(key, {})
        rs_rec = rust_std.get(key, {})
        rg_rec = rust_greed.get(key, {})
        rc_cheese_rec = rust_cheese.get(key, {})
        rt_rec = rust_timing.get(key, {})
        extra_cells = ""
        if show_racket:
            rc_rec = racket_ctrl.get(key, {})
            r_all = r_rec.get("scores", {}).get("all")
            rc_all = rc_rec.get("scores", {}).get("all")
            delta_cell = (
                f"<td>{r_all - rc_all:+d}</td>"
                if isinstance(r_all, int) and isinstance(rc_all, int)
                else "<td>&mdash;</td>"
            )
            extra_cells = f"{_fmt_all_cell(rc_rec)}{delta_cell}"
        rows.append(
            f"<tr><th>{label_html}</th>"
            f"{_fmt_window_cells(r_rec, MATCHUP_WINDOWS)}"
            f"{_fmt_all_cell(r_rec)}"
            f"{_fmt_all_cell(rs_rec)}"
            f"{_fmt_all_cell(rg_rec)}"
            f"{_fmt_all_cell(rc_cheese_rec)}"
            f"{_fmt_all_cell(rt_rec)}"
            f"{extra_cells}</tr>"
        )

    bot_section = ""
    by_bot = rm.get("by_bot") or {}
    if by_bot:
        bot_rows = []
        for bot in sorted(by_bot):
            recs = by_bot[bot]
            cells = "".join(
                _fmt_window_cells(recs.get(opp, {}), BOT_MATCHUP_WINDOWS)
                for opp in RACE_SUBTOTALS
            )
            bot_rows.append(
                f"<tr><th>{escape(bot.removeprefix('Mothman-'))}</th>{cells}</tr>"
            )
        bot_section = (
            '<details><summary>Per-bot rolling synthetic Elo by opponent race (Last 15 / Last 25)</summary>'
            '<div style="overflow-x:auto"><table><thead><tr>'
            "<th>Bot</th><th>vs P L15</th><th>vs P L25</th>"
            "<th>vs T L15</th><th>vs T L25</th>"
            "<th>vs Z L15</th><th>vs Z L25</th>"
            f"</tr></thead><tbody>{''.join(bot_rows)}</tbody></table></div></details>"
        )

    extra_headers = (
        "<th>Racket Control</th><th>Rust-Ctrl</th>" if show_racket else ""
    )
    date = escape(str(report.get("at", ""))[:19].replace("T", " "))
    return (
        f'<details open><summary>Synthetic Elo by matchup across releases</summary>'
        f"<p>External games through {date} UTC, ordered by start time. Regularized opponent-pregame synthetic Elo by played matchup and race subtotal across the active rolling horizon (parentheses show sample size).</p>"
        f'<div style="overflow-x:auto"><table><thead><tr>'
        f"<th>Matchup</th><th>Rust L15</th><th>Rust L25</th><th>Rust L50</th>"
        f"<th>Rust All</th><th>Standard</th><th>Greedy Macro</th>"
        f"<th>Cheese</th><th>Timing</th>{extra_headers}"
        f"</tr></thead><tbody>{''.join(rows)}</tbody></table></div>"
        f"{bot_section}</details>"
    )


def rolling_panel(report, bots):
    from html import escape

    from scorecard import utc_time

    if not report.get("rolling"):
        return ""
    current_games = defaultdict(list)
    for game in report["games"].values():
        if game["after_upload"]:
            current_games[game["bot"]].append(game)
    rows = []
    for bot in sorted(bots, key=lambda b: b["name"]):
        name = bot["name"]
        record = report["rolling"].get(name, {})
        count = record.get("count", 0)
        release = "&mdash;"
        uploaded = utc_time(report["uploads"].get(name))
        if (
            uploaded
            and uploaded == utc_time(bot.get("updated"))
            and current_games[name]
        ):
            result = estimate(current_games[name])
            release = f"{result['elo']} ({result['games']})"
        cells = []
        previous = 0
        for n in WINDOWS:
            rating = record.get("scores", {}).get(str(n))
            value = "&mdash;" if rating is None else str(rating)
            if count <= previous:
                value = "&mdash;"
            elif rating is None:
                value = "Incomplete"
            elif count < n:
                value = f"{rating} ({count})"
            previous = n
            cells.append(f"<td>{value}</td>")
        rows.append(
            f"<tr><th>{escape(name.removeprefix('Mothman-'))}</th><td>{bot.get('elo') or '&mdash;'}</td><td>{release}</td>{''.join(cells)}</tr>"
        )
    date = escape(report["at"][:19].replace("T", " "))
    return f"""<details open><summary>Synthetic Elo across releases</summary>
    <p>External games through {date} UTC, ordered by start time. Each window uses opponent pregame ratings and one added draw at the average opponent rating. Account history can span engine changes.</p>
    <div style="overflow-x:auto"><table><thead><tr><th>Bot</th><th>Ladder</th><th>Since upload</th><th>Last 25</th><th>Last 50</th><th>Last 100</th></tr></thead>
    <tbody>{"".join(rows)}</tbody></table></div>
    <p>Parentheses show sample size. A short sample appears once. Incomplete means a pregame rating is missing. A dash means no additional games or an unverified upload.</p></details>"""


def refresh(root, session, write):
    from games import document
    from performance import recent
    from scorecard import replay_snapshot

    snapshot = replay_snapshot(root.parent)
    if not snapshot or snapshot[1].parent != root:
        return
    data = recent(snapshot)
    if not data:
        return
    path = root / "matchup-priorities.json"
    cache = document(path).get("games", {})
    games = join(session, [g for g in data["games"] if g["after_upload"]], cache)
    history = [
        g
        for rows in windows(data["games"]).values()
        for g in rows
        if not g["after_upload"]
    ]
    # Historical lookup failures must not discard the release report or
    # cached pregame ratings that still match the refreshed result.
    games.update(join(session, history, cache, cached_only=True))
    try:
        games.update(join(session, history, cache))
    except (OSError, ValueError, KeyError, TypeError, StopIteration) as error:
        print(f"Rolling Elo backfill incomplete ({type(error).__name__})")
    report = {
        "at": data["at"],
        "target": TARGET,
        "uploads": data["uploads"],
        "games": games,
        "entries": priorities(games.values()),
        "rolling": rolling(data["games"], games),
        "rolling_matchups": rolling_matchups(data["games"], games),
    }
    write(path, report)
    print(f"Matchup priorities from {len(games)} rated external games")


def current_report(snapshot):
    from games import document

    if not snapshot:
        return {}
    at, path, bots, _ = snapshot
    report = document(path.with_name("matchup-priorities.json"))
    if (
        report.get("at") != at.isoformat()
        or report.get("target") != TARGET
        or report.get("uploads") != {b["name"]: b["updated"] for b in bots}
    ):
        return {}
    return report


def current(snapshot):
    return current_report(snapshot).get("entries", {})


def supplement(entries, items, candidates, block=0):
    """Choose one unresolved drill in a stable top matchup. Never pool Random twice."""
    weights = defaultdict(float)
    for key, row in entries.items():
        race = key.split("/")[-1] if "/" in key else key[8:9]
        if race not in ("P", "T", "Z") or row["alternatives"] or len(row["order"]) != 3:
            continue
        rival = row["order"][0]
        cell = row["cells"][rival]
        if cell["gap"] > 0:
            weights[race + "v" + rival] += cell["gap"]
    due = defaultdict(list)
    for key in candidates:
        item = items.get(key, {})
        history = item.get("practice_history", {})
        weight = weights.get(item.get("match"), 0)
        if weight and item.get("games", 0) >= 3 and history.get("retest"):
            due[item["match"]].append((history["last"], key))
    if due:
        # Give the largest deficit every other slot and rotate the others.
        matches = sorted(due, key=lambda m: (-weights[m], m))
        i = 1 + block // 2 % (len(matches) - 1) if block % 2 and len(matches) > 1 else 0
        match = matches[i]
        _, key = min(due[match])
        return key, round(weights[match], 3)
    return None


def panel(entries):
    from html import escape

    if not entries:
        return ""
    rows = []
    for name, record in entries.items():
        cells = record["cells"]
        order = record["order"]
        if not order:
            continue
        first = order[0]
        gap = cells[first]["gap"]
        label = "vs " + first if gap > 0 else "On target"
        if len(order) < 3:
            label = "Partial"
        elif record["alternatives"] and gap > 0:
            label += " *"
        scores = "".join(
            f"<td>{cells[r]['elo']} ({cells[r]['games']})</td>"
            if r in cells
            else "<td></td>"
            for r in "PTZ"
        )
        rows.append(
            f"<tr><th>{escape(name[8:])}</th>{scores}<td>{escape(label)}</td><td>{max(0, gap):.1f}</td></tr>"
        )
    return (
        """<details><summary>Training priorities by bot and opponent race</summary>
    <p>Synthetic Elo (games) since each upload. First priority has the largest gap in game points between actual results and a 1700 player facing those opponents. A draw counts as half a point. * The choice changes or disappears when one opponent is removed. X/P means Random rolled Protoss.</p>
    <div style="overflow-x:auto"><table><thead><tr><th>Bot</th><th>vs P</th><th>vs T</th><th>vs Z</th><th>First</th><th>Points short</th></tr></thead>
    <tbody>"""
        + "".join(rows)
        + "</tbody></table></div></details>"
    )
