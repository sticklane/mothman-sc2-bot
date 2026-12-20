"""Follow selected worker groups across the map around paired ladder contacts.

A redirect is a change in Move destination, not proof the path reversed.
Each game counts each full tag once per population. Groups and redirects
overlap. Repeated orders give more time at risk, so also score just the
first complete observation of each worker in each population.
"""

import argparse
import hashlib
import json
import math
from collections import Counter, defaultdict
from contextlib import contextmanager
from pathlib import Path

from clips import RENDERER_BUILD, WORKERS, _streams
from production_commands import (
    WINDOW as LOOKBACK,
)
from production_commands import (
    WORKER_GROUP_SIZE,
    read_tracker,
    selected_orders,
)
from situations import RADIUS, WINDOW


def replay(arena, game):
    paths = sorted(arena.glob(f"replay-review-*/{game['mid']}.SC2Replay"))
    for path in paths:
        if hashlib.sha256(path.read_bytes()).hexdigest() == game["sha"]:
            return path
    raise ValueError("replay digest mismatch" if paths else "missing replay")


def counts(visits, deaths):
    """Use complete, inclusive windows after each order. Never count a kill twice."""
    first = {}
    lost = set()
    for tick, tags in visits:
        for tag in tags:
            first.setdefault(tag, tick)
            if tick < deaths.get(tag, 0) <= tick + WINDOW:
                lost.add(tag)
    return {
        "orders": len(visits),
        "selections": sum(len(tags) for _, tags in visits),
        "workers": len(first),
        "lost": len(lost),
        "lost_after_first": sum(
            tick < deaths.get(tag, 0) <= tick + WINDOW for tag, tick in first.items()
        ),
    }


def worker_moves(orders, facts, stop):
    """Decoded worker selections, including individual clicks and repeated targets."""
    for tick, selected, event in orders:
        if tick > stop:
            break
        ability = event.get("m_abil") or {}
        point = event["m_data"].get("TargetPoint")
        if (ability.get("m_abilLink"), ability.get("m_abilCmdIndex")) != (
            42,
            0,
        ) or not point:
            continue
        tags = []
        for tag in selected - facts.illusions:
            owner, unit = facts.unit_at(tag, tick)
            if owner == facts.side and unit in WORKERS:
                tags.append(tag)
        if not tags:
            continue
        xy = (point["x"] / 4096, point["y"] / 4096)
        yield tick, tags, xy


def measure(orders, facts, contacts, end):
    if not contacts or any(not 0 <= c["tick"] <= end for c in contacts):
        raise ValueError("missing contact or contact outside replay")
    stop = max(c["tick"] for c in contacts) + WINDOW
    last = {}
    moves = []
    groups = []
    redirects = []
    deaths = {tag: t for t, tag in facts.deaths}
    for tick, tags, xy in worker_moves(orders, facts, stop):
        group = len(tags) >= WORKER_GROUP_SIZE
        # The preceding group can be before the contact window. A later
        # single-worker Move replaces that history even if it is not reported.
        changes = defaultdict(list)
        for tag in sorted(tags):
            prev = last.get(tag)
            if prev:
                at, target = prev
                if 0 < tick - at <= LOOKBACK and math.dist(xy, target) >= RADIUS:
                    changes[prev].append(tag)
            last[tag] = (tick, xy) if group else None
        if not group and not changes:
            continue
        nearby = [
            c["seq"]
            for c in contacts
            if c["tick"] - LOOKBACK <= tick <= c["tick"] + WINDOW
        ]
        if not nearby:
            continue
        complete = tick + WINDOW <= end
        changed = sorted(tag for members in changes.values() for tag in members)
        if group and complete:
            groups.append((tick, tags))
        if changed and complete:
            redirects.append((tick, changed))
        moves.append(
            {
                "tick": tick,
                "target": xy,
                "tags": sorted(tags),
                "group": group,
                "contacts": nearby,
                "complete": complete,
                "redirects": [
                    {"from_tick": at, "from_target": target, "tags": members}
                    for (at, target), members in changes.items()
                ],
                "deaths": [
                    {"tag": tag, "tick": deaths[tag], "xy": facts.death_points.get(tag)}
                    for tag in sorted(tags)
                    if tick < deaths.get(tag, 0) <= tick + WINDOW
                ],
            }
        )
    return {
        "groups": counts(groups, deaths),
        "redirects": counts(redirects, deaths),
        "incomplete_moves": sum(not m["complete"] for m in moves),
        "moves": moves,
    }


@contextmanager
def replay_orders(path, side):
    with _streams(path) as (archive, header, protocol):
        build = header["m_version"]["m_baseBuild"]
        if build != RENDERER_BUILD:
            raise ValueError(f"unverified Move link for build {build}")
        end = header["m_elapsedGameLoops"]
        tracker = archive.read_file("replay.tracker.events")
        commands = archive.read_file("replay.game.events")
        if not tracker or not commands:
            raise ValueError("missing tracker or command stream")
        user, facts = read_tracker(
            protocol.decode_replay_tracker_events(tracker),
            side,
            protocol.unit_tag,
        )
        events = protocol.decode_replay_game_events(commands)
        yield selected_orders(events, user, []), facts, end, build


def drill_moves(path, start, stop):
    """Use the player-one worker tags also used in the player vision capture."""
    with replay_orders(path, 1) as (orders, facts, end, _):
        return [
            {"tick": tick, "tags": sorted(tags), "xy": xy}
            for tick, tags, xy in worker_moves(orders, facts, min(end, stop))
            if tick >= start
        ]


def analyze(path, game):
    with replay_orders(path, game["side"]) as (orders, facts, end, build):
        result = measure(orders, facts, game["contacts"], end)
    return {"replay": str(path), "base_build": build, "end": end, **result}


def report(arena, study):
    path = study / "contacts.json" if study.is_dir() else study
    raw = path.read_bytes()
    games = json.loads(raw)["games"]
    ids = set()
    digests = set()
    rows, excluded = [], []
    totals = {key: Counter(counts([], {})) for key in ("groups", "redirects")}
    for game in games:
        mid, sha = game["mid"], game["sha"]
        if type(mid) is not int or game["side"] not in (1, 2):
            raise ValueError("invalid match id or side")
        if mid in ids or sha in digests:
            raise ValueError(f"duplicate match or replay {mid}")
        ids.add(mid)
        digests.add(sha)
        try:
            data = analyze(replay(arena, game), game)
        except (OSError, ValueError, KeyError, EOFError) as exc:
            excluded.append({"mid": mid, "sha": sha, "reason": str(exc)})
            continue
        for name, total in totals.items():
            total.update(data[name])
        row = {k: game[k] for k in ("mid", "sha", "side", "entry", "match", "result")}
        rows.append({**row, **data})
    return {
        "contacts_sha256": hashlib.sha256(raw).hexdigest(),
        "contact_window_loops": [-LOOKBACK, WINDOW],
        "min_workers": WORKER_GROUP_SIZE,
        "max_redirect_loops": LOOKBACK,
        "min_destination_distance": RADIUS,
        "follow_up_loops": WINDOW,
        "included_games": len(rows),
        "incomplete_moves": sum(r["incomplete_moves"] for r in rows),
        **totals,
        "games": rows,
        "excluded": excluded,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument(
        "study", type=Path, help="situation study directory or contacts.json"
    )
    parser.add_argument("--out", type=Path, help="write JSON here instead of stdout")
    args = parser.parse_args()
    try:
        data = report(args.arena, args.study)
        text = json.dumps(data, indent=2, sort_keys=True, allow_nan=False)
        if args.out:
            args.out.write_text(text + "\n")
        else:
            print(text)
    except (OSError, ValueError, KeyError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
