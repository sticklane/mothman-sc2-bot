"""Read public competition 38 status. Run from the repo root with python3 -B.

Exit 0 means no alert, 1 means review the listed profiles, 2 means unknown.
An unstarted match is not evidence of a failed bot or an absent replay.
"""

import argparse
import json
import sys
from datetime import UTC, datetime, timedelta

from rating_trends import LISTING, query, relay
from scorecard import ENGINES

RUST = {name for name, engine in ENGINES.items() if engine == "rust"}


def ts(value):
    t = datetime.fromisoformat(value)
    if t.tzinfo is None:
        raise ValueError("Expected timezone")
    return t.astimezone(UTC)


def statuses(rows, since, now, alert_hours):
    name = rows[0]["name"]
    games = {}
    profile = None
    for row in rows:
        [cp] = [
            r["node"]
            for r in row["competitionParticipations"]["edges"]
            if r["node"]["competition"]["databaseId"] == 38
        ]
        stamp = ts(row["botZipUpdated"])
        snapshot = (row["name"], stamp, cp["active"])
        if profile and snapshot != profile:
            raise ValueError("Profile changed during listing")
        profile = snapshot
        for item in row["matchParticipations"]["edges"]:
            part = item["node"]
            m = part["match"]
            mid = m["databaseId"]
            participants = {m[f"participant{i}"]["name"] for i in (1, 2)}
            if len(participants) != 2 or name not in participants:
                raise ValueError("Wrong participant")
            start = ts(m["started"]) if m["started"] else None
            created = ts(m["created"])
            result = m["result"]
            side = 1 if m["participant1"]["name"] == name else 2
            kind = (result or {}).get("type") or part.get("resultCause")
            data = {
                "id": mid,
                "created": created.isoformat(),
                "opponent": (participants - {name}).pop(),
            }
            if result or kind or part["result"] in ("WIN", "LOSS", "TIE"):
                status = "finished"
                if str(kind).upper() in (
                    "INITIALIZATIONERROR",
                    "CRASH",
                    f"PLAYER{side}CRASH",
                    "ERROR",
                ) or part["result"] not in ("WIN", "LOSS", "TIE"):
                    status = "check_result"
                data.update(
                    result=part["result"],
                    cause=kind,
                    side=side,
                    completed=(result or {}).get("created"),
                )
            elif start:
                status = "running"
            else:
                status = "queued"
            data.update(status=status, started=start.isoformat() if start else None)
            if (
                games.get(mid, {}).get("status") in ("finished", "check_result")
                and not result
            ) or (games.get(mid, {}).get("status") == "running" and status == "queued"):
                continue
            games[mid] = data
    within = max(since, stamp)
    started = [ts(g["started"]) for g in games.values() if g["started"]]
    after = [s for s in started if s >= within]
    queued = sorted(
        [g for g in games.values() if g["status"] == "queued"],
        key=lambda g: g["created"],
    )
    running = [g for g in games.values() if g["status"] == "running"]
    issues = [
        g
        for g in games.values()
        if g["status"] == "check_result"
        and ts(g["started"] or g["completed"] or g["created"]) >= within
    ]
    latest = max(started).isoformat() if started else None
    elapsed = (now - max([within, *after])).total_seconds() / 3600
    oldest = (now - ts(queued[0]["created"])).total_seconds() / 3600 if queued else None
    if not cp["active"]:
        action = "review_activation"
    elif issues:
        action = "inspect_match_result"
    elif running:
        action = "playing"
    elif elapsed >= alert_hours:
        action = "check_arena_queue" if queued else "check_competition_schedule"
    elif not after:
        action = "waiting_for_start" if queued else "no_pairing_yet"
    else:
        action = "active"
    return {
        "elo": cp["elo"],
        "active": cp["active"],
        "upload": stamp.isoformat(),
        "count_from": within.isoformat(),
        "latest_start": latest,
        "starts": len(after),
        "last_start_id": max(
            (g for g in games.values() if g["started"]),
            key=lambda g: g["started"],
            default={},
        ).get("id"),
        "hours_without_start": round(elapsed, 2),
        "queued": queued,
        "running": running,
        "issues": issues,
        "oldest_queue_hours": round(oldest, 2) if oldest is not None else None,
        "action": action,
        "alert": action.startswith(("review_", "check_", "inspect_")),
    }


def fetch(session, since):
    roster = {k: [] for k in ENGINES}
    waiting = set(roster)
    for offset in range(0, 10000, 100):
        selection = LISTING.substitute(
            owner=relay("User", 3871),
            comp=relay("Competition", 38),
            since=since.isoformat(),
            offset=offset,
        )
        selection = selection.replace(
            "databaseId started", "databaseId created started"
        ).replace("result{created}", "result{type created}")
        rows = [
            e["node"]
            for e in query(session, selection)["bots"]["edges"]
            if e["node"]["name"] in waiting
        ]
        if sorted(r["name"] for r in rows) != sorted(waiting):
            raise ValueError("Incomplete roster")
        for row in rows:
            roster[row["name"]].append(row)
            if not row["matchParticipations"]["pageInfo"]["hasNextPage"]:
                waiting.remove(row["name"])
        if not waiting:
            return roster
    raise ValueError("Pagination incomplete")


def main():
    import requests

    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--hours", type=int, default=48, help="Hours of starts to scan")
    p.add_argument(
        "--alert-hours",
        type=int,
        default=24,
        help="Hours without starts since upload before flagging scheduling",
    )
    p.add_argument("--json", action="store_true")
    args = p.parse_args()
    if not 0 < args.alert_hours <= args.hours:
        p.error("use a positive alert threshold within the scan")
    since = datetime.now(UTC) - timedelta(hours=args.hours)
    try:
        with requests.Session() as session:
            session.trust_env = False
            rows = fetch(session, since)
        now = datetime.now(UTC)
        states = {k: statuses(v, since, now, args.alert_hours) for k, v in rows.items()}
    except (
        requests.RequestException,
        ValueError,
        KeyError,
        TypeError,
        IndexError,
    ) as exc:
        print(
            "Unknown Arena status. Retry the public listing.",
            type(exc).__name__,
            file=sys.stderr,
        )
        return 2
    bots = {n: v for n, v in states.items() if n in RUST}
    if args.json:
        print(
            json.dumps(
                {
                    "as_of": now.isoformat(),
                    "since": since.isoformat(),
                    "alert_hours": args.alert_hours,
                    "profiles": bots,
                    "controls": {n: v for n, v in states.items() if n not in RUST},
                },
                indent=2,
            )
        )
    else:
        print(
            "UTC", now.isoformat(), "starts since later of upload or", since.isoformat()
        )
        print("Bot   Elo   Starts Playing Queued Oldest(h) Last start (UTC) Action")
        for k, v in bots.items():
            print(
                k,
                v["elo"],
                v["starts"],
                len(v["running"]),
                len(v["queued"]),
                v["oldest_queue_hours"],
                v["latest_start"],
                v["action"],
            )
            for g in v["issues"] or (v["queued"][:1] if not v["starts"] else []):
                print(
                    "  https://aiarena.net/matches/" + str(g["id"]) + "/",
                    g["status"],
                    g.get("cause"),
                    g["opponent"],
                )
    return int(any(v["alert"] for v in bots.values()))


if __name__ == "__main__":
    sys.exit(main())
