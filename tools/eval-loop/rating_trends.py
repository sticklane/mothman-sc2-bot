"""Reconcile competition 38 changes against the first verified 16-account release."""

import argparse
import json
import time
from datetime import UTC, datetime, timedelta
from pathlib import Path
from string import Template

from matchup_priorities import query, relay
from play_review import encode, save
from scorecard import ENGINES, expanded_ratings, utc_time

BASELINE = 51403101944
LISTING = Template("""
bots(userId:"$owner",first:50){edges{node{
  name botZipUpdated
  competitionParticipations(first:10){edges{node{active elo competition{databaseId}}}}
  matchParticipations(first:100,offset:$offset,competitionId:"$comp",matchStartedAfter:"$since"){
    pageInfo{hasNextPage}
    edges{node{result resultCause eloChange match{
      databaseId started participant1{name} participant2{name} result{created}
    }}}
  }
}}}""")
RETRY_STATUSES = {408, 429, 500, 502, 503, 504}


def fetch_page(session, selection):
    from requests.exceptions import ConnectionError, HTTPError, SSLError, Timeout

    # Retry the same offset without advancing the roster or yielding any rows.
    for delay in (1, 2, None):
        try:
            return query(session, selection)
        except HTTPError as exc:
            if (
                delay is None
                or exc.response is None
                or exc.response.status_code not in RETRY_STATUSES
            ):
                raise
        except SSLError:
            raise
        except (ConnectionError, Timeout):
            if delay is None:
                raise
        time.sleep(delay)


def fetch(session, since):
    pending = set(ENGINES)
    for offset in range(0, 100000, 100):
        selection = LISTING.substitute(
            owner=relay("User", 3871),
            comp=relay("Competition", 38),
            since=since.isoformat(),
            offset=offset,
        )
        nodes = [e["node"] for e in fetch_page(session, selection)["bots"]["edges"]]
        page = [n for n in nodes if n["name"] in pending]
        if sorted(n["name"] for n in page) != sorted(pending):
            raise ValueError("Roster changed or incomplete")
        yield {"at": datetime.now(UTC).isoformat(), "bots": page}
        pending = {
            n["name"]
            for n in page
            if n["matchParticipations"]["pageInfo"]["hasNextPage"]
        }
        if not pending:
            return
    raise ValueError("Unfinished rating history")


def series(base, pages, capture):
    """Date by game start for version boundaries, by result for Elo accounting."""
    name = base["name"]
    since = utc_time(base["updated"]) if base["engine"] == "rust" else capture
    events = {}
    state = None
    more = True
    for page in pages:
        if page["name"] != name or not more:
            raise ValueError("Mismatched rating pages")
        [entry] = [
            e["node"]
            for e in page["competitionParticipations"]["edges"]
            if e["node"]["competition"]["databaseId"] == 38
        ]
        now = (entry["elo"], utc_time(page["botZipUpdated"]))
        if not entry["active"] or not now[1] or state and now != state:
            raise ValueError("Account changed during pagination")
        state = now
        batch = page["matchParticipations"]
        more = batch["pageInfo"]["hasNextPage"]
        for edge in batch["edges"]:
            row = edge["node"]
            match = row["match"]
            delta = row["eloChange"]
            if delta is None:
                continue
            mid = match["databaseId"]
            start = utc_time(match["started"])
            end = utc_time(match["result"]["created"])
            if type(delta) is not int or not start or not end or end < start:
                raise ValueError(f"Invalid rated match {mid}")
            if start < since:
                if end > capture:
                    raise ValueError(f"Game {mid} overlaps the engine change")
                continue
            opponents = {match[k]["name"] for k in ("participant1", "participant2")}
            if mid in events or name not in opponents or len(opponents) != 2:
                raise ValueError(f"Repeated or misattributed match {mid}")
            opp = (opponents - {name}).pop()
            events[mid] = {
                "id": mid,
                "at": end.isoformat(),
                "started": start.isoformat(),
                "opponent": opp,
                "internal": opp in ENGINES,
                "after_upload": start >= now[1],
                "result": row["result"],
                "cause": row["resultCause"],
                "delta": delta,
            }
    if more:
        raise ValueError("Incomplete match history")
    games = sorted(events.values(), key=lambda r: r["at"])
    initial = base["elo"] if base["elo"] is not None else base["seed_elo"]
    elo = initial
    for game in games:
        elo += game["delta"]
        game["elo"] = elo
    if elo != state[0] and not (state[0] is None and not games):
        raise ValueError(f"{name} calculated {elo}, live {state[0]}")
    return {
        "start": initial,
        "current": state[0],
        "since": since.isoformat(),
        "updated": state[1].isoformat(),
        "games": games,
    }


def build(baseline, pages):
    accounts = expanded_ratings(baseline["bots"])
    if (
        not accounts
        or baseline["competition_id"] != 38
        or baseline["run_id"] != BASELINE
    ):
        raise ValueError("Expected the original 16-account snapshot")
    capture = utc_time(baseline["at"])
    by_name = {name: [] for name in ENGINES}
    for page in pages:
        for bot in page["bots"]:
            by_name[bot["name"]].append(bot)
    return {
        "at": pages[0]["at"],
        "baseline": baseline["run_id"],
        "bots": {b["name"]: series(b, by_name[b["name"]], capture) for b in accounts},
    }


def publish(runtime, report):
    template = Path(__file__).with_suffix(".html").read_text()
    save(runtime / "rating-trends.json", encode(report))
    save(runtime / "rating-trends.html", template.replace("__REPORT__", encode(report)))


def main():
    import requests

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    args = parser.parse_args()
    baseline = json.loads((args.runtime / "ratings" / f"{BASELINE}.json").read_bytes())
    since = utc_time(baseline["at"]) - timedelta(days=1)
    with requests.Session() as session:
        pages = list(fetch(session, since))
    report = build(baseline, pages)
    publish(args.runtime, report)
    print(
        report["at"],
        len(report["bots"]),
        sum(len(b["games"]) for b in report["bots"].values()),
    )


if __name__ == "__main__":
    main()
