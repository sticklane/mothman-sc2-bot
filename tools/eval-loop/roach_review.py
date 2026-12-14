"""Trace Roach production and Ravager decisions using full tracker tags."""

import json
import logging
from collections import Counter
from html import escape

from play_review import FPS, clean, encode, save
from pro import _replay_tools

CUTOFF = round(8 * 60 * FPS)
ROACH = {"Roach", "RoachBurrowed"}
RAVAGER = {"Ravager", "RavagerBurrowed", "RavagerCocoon"}


def trace(events, side):
    # A unit index can be recycled. A canceled morph or unburrow can also
    # produce another Roach type-change event for the very same unit.
    units = {}
    counts = Counter()
    parents = set()
    starts = []
    for event in events:
        tick = event["_gameloop"]
        if tick > CUTOFF:
            break
        if "m_unitTagIndex" not in event:
            continue
        tag = event["m_unitTagIndex"], event["m_unitTagRecycle"]
        kind = event["_event"].split(".")[-1]
        owner, old = units.get(tag, (None, None))
        if kind in ("SUnitBornEvent", "SUnitInitEvent", "SUnitTypeChangeEvent"):
            new = clean(event["m_unitTypeName"])
        elif kind == "SUnitOwnerChangeEvent":
            new = old
        elif kind == "SUnitDiedEvent":
            new = None
        else:
            continue
        if owner is not None:
            counts[owner, old] -= 1
        owner = event.get("m_controlPlayerId", owner)
        if new is None:
            units.pop(tag, None)
            continue
        units[tag] = owner, new
        counts[owner, new] += 1
        if owner != side:
            continue
        if new in ROACH:
            parents.add(tag)
        if old in ROACH and new == "RavagerCocoon":
            left = sum(counts[side, k] for k in ROACH)
            support = sum(counts[side, k] for k in RAVAGER)
            enemy = 3 - side
            # Tracker context only. It cannot establish what the player saw.
            pressure = (
                counts[enemy, "Sentry"] + counts[enemy, "PhotonCannon"] >= 2
                or counts[enemy, "Immortal"] > 0
            )
            starts.append([tick, left, support, pressure])
    return {"roaches": len(parents), "starts": starts}


def publish_roaches(out, games):
    """Only decode new qualifying games. Keep failure independent of scoring."""
    path = out / "roach-review.json"
    cache = json.loads(path.read_text())["games"] if path.exists() else {}
    rows = {}
    failed = 0
    for key, side, source, group in games:
        try:
            old = cache.get(key)
            if old and old["side"] == side:
                result = old["data"]
            else:
                tools = _replay_tools()
                replay = tools.StdlibMPQArchive(str(source))
                protocol = tools.StdlibS2Protocol
                header = protocol.decode_replay_header(
                    replay.header["user_data_header"]["content"]
                )
                result = None
                if header["m_elapsedGameLoops"] >= CUTOFF:
                    events = protocol.decode_replay_tracker_events(
                        replay.read_file("replay.tracker.events")
                    )
                    result = trace(events, side)
            rows[key] = {"group": group, "side": side, "data": result}
        except Exception:
            failed += 1
            logging.getLogger(__name__).exception("Cannot trace Roaches for %s", key)
    save(path, encode({"games": rows, "failed": failed}))


def panel(root, revision):
    path = root / "play/roach-review.json"
    if not path.is_file():
        return ""
    report = json.loads(path.read_text())
    results = {}
    for g in report["games"].values():
        data = g["data"]
        if data is None or data["roaches"] < 3:
            continue
        c = results.setdefault(g["group"], Counter())
        c["games"] += 1
        c["roaches"] += data["roaches"]
        c["starts"] += len(data["starts"])
        last = sum(left == 0 for _, left, _, _ in data["starts"])
        c["last"] += last
        c["affected"] += int(last > 0)
    keys = ["Pro", "Z2 wins", "Z2 losses"]
    if not any(k in results for k in keys):
        return ""
    rows = []
    for group in keys + [f"baseline {revision[:8]}", f"candidate {revision[:8]}"]:
        c = results.get(group)
        if not c:
            continue
        last = f"{c['last']}/{c['starts']}" if c["starts"] else "No morphs"
        rows.append(
            f"<tr><td>{escape(group)}</td><td>{c['games']}</td>"
            f"<td>{c['roaches']}</td><td>{last}</td><td>{c['affected']}/{c['games']}</td></tr>"
        )
    pending = (
        ""
        if f"candidate {revision[:8]}" in results
        else "<p>Waiting for a qualifying game from this version.</p>"
    )
    skipped = (
        f"<p>Could not read {report['failed']} replays.</p>" if report["failed"] else ""
    )
    return f"""<section class="series"><small>Zerg vs Protoss · First eight minutes</small>
<h2>How often do we morph the last Roach?</h2>
<p>The change aims to keep Roaches in front of the Ravagers. It allows more Ravagers against Sentries, Cannons and Immortals.</p>
<table><thead><tr><th>Group</th><th>Games</th><th>Roaches made</th><th>Last Roach / all morphs</th><th>Games affected</th></tr></thead>
<tbody>{"".join(rows)}</tbody></table>{pending}{skipped}
<p>Games reaching eight minutes with at least three Roaches by then. A game counts once if any Ravager morph left zero Roaches on the map. Morph totals include canceled attempts. The groups faced different opponents.</p></section>"""
