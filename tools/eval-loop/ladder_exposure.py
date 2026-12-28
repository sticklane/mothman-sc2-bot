"""Protect each AI Arena entry's observation window between uploads.

A game starting after an upload is evidence of ladder activity. It does not
identify the executable that played or establish that a release improved.
"""

from collections import Counter
from datetime import UTC, datetime
from pathlib import Path

import performance
from games import document
from scorecard import ENTRIES, replay_snapshot, utc_time


def _checked_games(snapshot):
    at, path, _, doc = snapshot
    # The display can fall back to older standings. A promotion must not use
    # that fallback if a later refresh might describe a different upload.
    for other in path.parent.parent.glob("replay-review-*/coverage.json"):
        if other != path:
            updated = utc_time(document(other).get("updated_at"))
            if not updated or updated >= at:
                raise ValueError(
                    "Cannot verify a unique latest complete ladder listing"
                )
    if doc.get("listing_regressions", []) != []:
        raise ValueError("The latest AI Arena listing has missing or regressed results")

    # Queued and unfinished matches do not enter expected. A missing replay
    # for a listed completed match is a gap, even if other entries have enough.
    expected = doc.get("expected")
    if not isinstance(expected, list) or any(
        not isinstance(pair, list)
        or len(pair) != 2
        or type(pair[0]) is not int
        or pair[0] <= 0
        or not isinstance(pair[1], str)
        or pair[1] not in doc["bots"]
        for pair in expected
    ):
        raise ValueError("Missing or invalid expected ladder match list")
    keys = {tuple(pair) for pair in expected}
    multiplicity = Counter(mid for mid, _ in keys)
    events = path.with_name("all-events.json")
    stat = events.stat()
    data = performance.recent(snapshot)
    if data is None:
        raise ValueError("Missing or invalid ladder replay results")
    # Self-play and verified interruptions never earn exposure.
    allowed = {
        "Self-play perspectives",
        performance.CONFIRMED_TIMEOUT,
        performance.OPPONENT_CRASH,
    }
    if any(key not in allowed for key in data["excluded"]):
        raise ValueError("Invalid or conflicting ladder result records")
    rows = performance.event_headers(events, stat.st_mtime_ns, stat.st_size)
    observed = {(row.get("id"), row.get("name")) for row in rows}
    if (
        len(keys) != len(expected)
        or observed != keys
        or len(rows) != len(keys)
        or doc.get("perspectives", len(rows)) != len(rows)
        or doc.get("matches", len(multiplicity)) != len(multiplicity)
    ):
        raise ValueError("Ladder replay results do not match the complete listing")
    # Include excluded interruptions here. A second listing cannot turn
    # an external match into a self-play match.
    if any(
        multiplicity[row["id"]] != 1
        and not row["enemy"].strip().lower().startswith("mothman-")
        for row in rows
    ):
        raise ValueError("An external match has multiple ladder perspectives")
    # Refresh writes events before coverage. A change to either invalidates
    # this evaluation even when the set of match IDs stayed the same.
    current = events.stat()
    if (
        stat.st_ino != current.st_ino
        or stat.st_mtime_ns != current.st_mtime_ns
        or stat.st_size != current.st_size
        or document(path) != doc
    ):
        raise ValueError("The ladder listing changed during verification")
    return data["games"]


def evaluate(runtime: Path, *, minimum=10, max_age_seconds=1800, now=None) -> dict:
    """Check verified external starts per entry, independent of match outcomes."""
    counts = dict.fromkeys(ENTRIES, 0)
    reasons = []
    uploads = {}
    try:
        if type(minimum) is not int or minimum < 1:
            raise ValueError("The minimum game count must be a positive integer")
        if type(max_age_seconds) is not int or max_age_seconds < 1:
            raise ValueError("Maximum listing age must be positive seconds")
        now = datetime.now(UTC) if now is None else now
        if not isinstance(now, datetime) or now.utcoffset() is None:
            raise ValueError("The reference time must include a time zone")
        snapshot = replay_snapshot(runtime.resolve().parent.parent)
        if not snapshot:
            raise ValueError("No complete verified listing for all 12 active entries")
        at, _, bots, _ = snapshot
        uploads = {b["name"]: b["updated"] for b in bots if b["name"] in counts}
        age = (now - at).total_seconds()
        if age < 0 or age > max_age_seconds:
            raise ValueError(f"Stale or future ladder listing from {at.isoformat()}")
        for game in _checked_games(snapshot):
            name = game["bot"]
            if name in counts and utc_time(game["at"]) > utc_time(uploads[name]):
                counts[name] += 1
        for bot, n in counts.items():
            if n < minimum:
                reasons.append(
                    f"{bot} has {n} of {minimum} external games since upload"
                )
    except (OSError, KeyError, TypeError, ValueError, RecursionError) as exc:
        reasons.append(str(exc) or "Cannot verify ladder exposure")
    return {
        "eligible": not reasons,
        "reasons": reasons,
        "counts": counts,
        "uploads": uploads,
    }
