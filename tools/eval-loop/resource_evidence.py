"""Offline evidence of gas construction and collection in one SC2 replay."""

import json
import re
from collections import Counter
from html import escape
from pathlib import Path

from clips import _streams

GAS = {
    name + suffix
    for name in (b"Assimilator", b"Refinery", b"Extractor")
    for suffix in (b"", b"Rich")
}


def _measure(events, player):
    owners = {}
    gas_tags = set()
    starts = []
    samples = positive = peak = 0
    first_income = last_sample = None
    for event in events:
        kind = event["_event"].rsplit(".", 1)[-1]
        loop = event["_gameloop"]
        if kind == "SPlayerStatsEvent" and event["m_playerId"] == player:
            rate = event["m_stats"]["m_scoreValueVespeneCollectionRate"]
            if type(rate) is not int or rate < 0:
                raise ValueError("Invalid gas collection rate")
            samples += 1
            last_sample = loop
            if rate:
                positive += 1
                peak = max(peak, rate)
                if first_income is None:
                    first_income = loop
            continue
        if kind not in (
            "SUnitBornEvent",
            "SUnitInitEvent",
            "SUnitTypeChangeEvent",
            "SUnitOwnerChangeEvent",
        ):
            continue
        # A Drone morph can keep its tag and omit the player on the type
        # change. A recycled index belongs to a different unit.
        tag = (event["m_unitTagIndex"], event["m_unitTagRecycle"])
        if "m_controlPlayerId" in event:
            owners[tag] = event["m_controlPlayerId"]
        if kind == "SUnitOwnerChangeEvent":
            continue
        if event["m_unitTypeName"] not in GAS:
            gas_tags.discard(tag)
        elif tag not in gas_tags:
            if tag not in owners:
                raise ValueError("Cannot attribute gas structure to a player")
            if owners[tag] == player:
                starts.append(loop)
            gas_tags.add(tag)
    if not samples:
        raise ValueError(f"No gas collection samples for player {player}")
    return {
        "structures": len(starts),
        "first_loop": min(starts, default=None),
        "income": bool(positive),
        "peak_rate": peak,
        "first_income_loop": first_income,
        "samples": samples,
        "positive_samples": positive,
        "last_sample_loop": last_sample,
    }


def measure(replay_path: Path, player: int, *, name=None) -> dict:
    """Read one-based tracker player IDs, independently of replay user IDs.

    Starts include canceled attempts. Income requires a positive observed
    collection rate, even when all gas was spent. A false result means no
    positive sample was observed. Missing evidence raises ValueError.
    """
    if type(player) is not int or player < 1:
        raise ValueError("Expected a positive tracker player ID")
    try:
        with _streams(Path(replay_path)) as (archive, header, protocol):
            if name is not None:
                details = protocol.decode_replay_details(
                    archive.read_file("replay.details")
                )
                names = [p["m_name"] for p in details["m_playerList"]]
                if (
                    len(names) != 2
                    or names.count(name.encode()) != 1
                    or names[player - 1] != name.encode()
                ):
                    raise ValueError("Replay does not confirm the reviewed player")
            raw = archive.read_file("replay.tracker.events")
            if not raw:
                raise ValueError("Replay missing tracker events")
            result = _measure(protocol.decode_replay_tracker_events(raw), player)
            return {**result, "base_build": header["m_version"]["m_baseBuild"]}
    except ValueError:
        raise
    except Exception as exc:
        # The MPQ reader and build-specific decoders use different exceptions.
        raise ValueError(f"Could not read gas evidence from {replay_path}") from exc


SCHEDULE = re.compile(r"\[SCBOT_STATE\] f=(\d+) .*?\bsched=\(([^)]*)\)")


def scheduled_orders(lines):
    """Current bot logs separate orders with commas. Older logs use spaces."""
    for line in lines:
        match = SCHEDULE.search(line)
        if match:
            yield int(match[1]), match[2].replace(",", " ").split()


def plans(path):
    """Count distinct sampled planner frames, never infer an intention from elapsed time."""
    frames = set()
    sampled = False
    with path.open(errors="replace") as stream:
        for tick, actions in scheduled_orders(stream):
            sampled = True
            if {"extractor", "refinery", "assimilator"}.intersection(actions):
                frames.add(tick)
    return len(frames) if sampled else None


def review(row, folder):
    data = {
        "entry": row.get("bot1"),
        "enemy": row.get("bot2"),
        "map": row.get("map"),
        "result": row.get("raw_result"),
        "scheduled_frames": None,
    }
    try:
        data["scheduled_frames"] = plans(folder / row["our_log_path"])
    except (OSError, KeyError, TypeError):
        pass
    try:
        # Local ladder runs always assign the tested bot to the first slot.
        data.update(measure(folder / row["replay_path"], 1))
    except (OSError, KeyError, TypeError, ValueError) as exc:
        data.update(status="unverified", error=str(exc)[:180])
        return data
    if data["income"]:
        status = "collected"
    elif data["structures"]:
        status = "started_without_observed_income"
    elif data["scheduled_frames"]:
        status = "scheduled_without_start"
    else:
        status = "no_observed_plan_or_start"
    data["status"] = status
    return data


def publish(summary):
    """Preserve all results, including wins and losses with inconclusive evidence."""
    folder = summary.parent
    matches = json.loads(summary.read_text())["matches"]
    rows = [review(row, folder) for row in matches]
    data = {"games": rows, "counts": dict(Counter(row["status"] for row in rows))}
    target = folder / "gas-evidence.json"
    temporary = target.with_suffix(".tmp")
    temporary.write_text(json.dumps(data, indent=2) + "\n")
    temporary.replace(target)
    return data


def ladder_window(games):
    return [g for g in games if g.get("after_upload") is True][-12:]


def ladder_income(folder, games):
    """Cross-check the review side against the replay before reading income."""
    for game in ladder_window(games):
        mid = game["id"]
        review = Path(game.get("review", "")).name
        if review not in (f"{mid}-1.html", f"{mid}-2.html"):
            continue
        try:
            game["gas"] = measure(
                folder / f"{mid}.SC2Replay",
                int(Path(review).stem[-1]),
                name=game["bot"],
            )
        except ValueError:
            continue


def ladder_panel(root):
    try:
        report = json.loads((root / "performance.json").read_text())
        recent = report["recent"]
        games = ladder_window(recent["games"])
        if not games:
            return ""
        rows = []
        verified = collected = 0
        for g in reversed(games):
            gas = g.get("gas")
            label = "Unverified"
            if gas:
                verified += 1
                if gas["income"]:
                    collected += 1
                    label = "Collected"
                elif gas["structures"]:
                    label = "Started, no income observed"
                else:
                    label = "No start or income observed"
            mid = int(g["id"])
            link = g.get("review", "")
            match = f"#{mid}"
            if (
                re.fullmatch(
                    rf"\.\./\.\./replay-review-[\w-]+/situations/{mid}-[12]\.html", link
                )
                and (root / link).is_file()
            ):
                match = f'<a href="{escape(link)}">{match}</a>'
            rows.append(
                f"<tr><td>{escape(g['bot'])}</td><td>{escape(g['mu'])}</td>"
                f"<td>{escape(g['opp'])}</td><td>{escape(g['result'])}</td>"
                f"<td>{label}</td><td>{match}</td></tr>"
            )
        summary = (
            f"Gas income appeared in <b>{collected} of {verified}</b> verified replays."
            if verified
            else "No verified gas readings yet."
        )
        if 0 < verified < len(rows):
            summary += f" We could not verify the remaining {len(rows) - verified}."
        return f"""<section class="series"><small>AI Arena · {escape(recent["at"])}</small>
        <h2>Did the ladder bots collect gas?</h2>
        <p>{summary} This covers up to 12 recent external
        games that started at or after each entry’s upload.
        The start time alone cannot verify which build played. Replays show gas income
        and construction, but cannot tell us what the bot planned.</p>
        <details{" open" if len(rows) <= 4 else ""}><summary>Review {len(rows)} games</summary>
        <div style="overflow-x:auto"><table><thead><tr><th>Entry</th><th>Matchup</th>
        <th>Opponent</th><th>Result</th><th>Gas</th><th>Game</th></tr></thead>
        <tbody>{"".join(rows)}</tbody></table></div></details></section>"""
    except (OSError, KeyError, ValueError, TypeError, AttributeError):
        return ""


def panel(root):
    from result_pages import gas_page

    ladder = ladder_panel(root)
    rows = []
    for path in sorted(
        (root / "runs").glob("*/candidate/gas-evidence.json"), reverse=True
    ):
        folder = path.parent.parent
        if not (folder / "comparison.json").is_file():
            continue
        try:
            job = json.loads((folder / "job.json").read_text())
            data = json.loads(path.read_text())
            counts = data["counts"]
            games = data["games"]
            missing = int(counts.get("unverified", 0))
            collected = int(counts.get("collected", 0))
            failed = [
                game for game in games if game["status"] == "scheduled_without_start"
            ]
            wins = sum(game["result"] == "Player1Win" for game in failed)
            win_label = "win" if wins == 1 else "wins"
            title = f"{job['lane'].title()} {job['number']}"
            name = escape(title)
            report = gas_page(path.parent, title, job["revision"], games)
            detail = escape(str(report.relative_to(root)))
            comparison = escape(str((folder / "comparison.html").relative_to(root)))
            if (folder / "comparison.html").is_file():
                name = f'<a href="{comparison}">{name}</a>'
            rows.append(
                f"<tr><td>{name} · {escape(job['revision'][:8])}</td>"
                f"<td>{collected}/{len(games) - missing}</td><td>{len(failed)} ({wins} {win_label})</td>"
                f"<td>{int(counts.get('started_without_observed_income', 0))}</td>"
                f'<td>{missing}</td><td><a href="{detail}">Review games</a></td></tr>'
            )
            if len(rows) == 5:
                break
        except (OSError, KeyError, ValueError, TypeError):
            continue
    if not rows:
        return ladder
    return (
        ladder
        + f"""<section class="series"><small>Local SC2 · Candidate replays</small>
    <h2>Did workers collect gas?</h2>
    <p>Income comes from the collection rate in each replay, even when the bot spent all its gas.
    A scheduled building that never started deserves a look, including in wins. A game can also
    end before the worker arrives.</p><div style="overflow-x:auto"><table><thead><tr>
    <th>Run and revision</th><th>Income observed</th><th>Planned but never started</th>
    <th>Started without income</th><th>Unverified</th><th>Details</th>
    </tr></thead><tbody>{"".join(rows)}</tbody></table></div></section>"""
    )
