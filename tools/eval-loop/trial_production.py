"""Trace worker production around defenses in a frozen release trial study."""

import argparse
import hashlib
import json
import sqlite3
import sys
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path

from clips import WORKERS, _streams
from decision_risk import ARENA_BUILD
from larva_capacity import measure
from play_review import clean
from production_commands import COMMAND, larva_starts, read_tracker
from replay_archive import digest
from situations import WINDOW

ARMS = ("baseline", "candidate")


def fixtures(trial):
    """Use the study's reviewed pairs, including wins and Random's actual race."""
    groups = defaultdict(dict)
    for arm in ARMS:
        for row in trial[arm]:
            mid = row["mid"]
            sha, side, _ = row["link"]
            identity = sha, row["entry"], row["match"], row["outcome"]
            group = groups[mid].setdefault(arm, (identity, []))
            if side != 1 or group[0] != identity:
                raise ValueError(f"inconsistent trial reference for game {mid}")
            if row["role"] == "defend" and row["site"] != "fallen base":
                group[1].append(row)
    if set(map(str, groups)) != set(trial["opponents"]):
        raise ValueError("missing trial perspectives")
    for mid, arms in sorted(groups.items()):
        if set(arms) != set(ARMS):
            raise ValueError(f"incomplete trial pair {mid}")
        (a, _), (b, _) = (arms[k] for k in ARMS)
        if a[1:3] != b[1:3]:
            raise ValueError(f"mismatched entries or actual races for game {mid}")
        yield mid, trial["opponents"][str(mid)], arms


def replay_path(db, sha):
    for (name,) in db.execute(
        "select path from files where sha=? order by path", (sha,)
    ):
        p = Path(name)
        if p.is_file() and digest(p) == sha:
            return p
    raise ValueError(f"cannot verify archived replay {sha}")


def trace(path, zerg):
    with _streams(path) as (archive, header, protocol):
        if header["m_version"]["m_baseBuild"] != ARENA_BUILD:
            raise ValueError(f"unexpected replay build in {path}")
        tracker = archive.read_file("replay.tracker.events")
        if not tracker:
            raise ValueError(f"missing tracker in {path}")
        events = list(protocol.decode_replay_tracker_events(tracker))
        user, facts = read_tracker(events, 1, protocol.unit_tag)
        births = []
        for e in events:
            if e["_event"].endswith(".SUnitBornEvent") and e["m_controlPlayerId"] == 1:
                tag = protocol.unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"])
                if tag not in facts.illusions:
                    births.append((e["_gameloop"], clean(e["m_unitTypeName"])))
        data = {
            "end": header["m_elapsedGameLoops"],
            "births": births,
            "deaths": sorted(t for t, _ in facts.deaths),
        }
        if zerg:
            # Reuse the decoded tracker for the main interval and each contact.
            data["tracker"] = [e for e in events if "m_unitTagIndex" in e]
            data["unit_tag"] = protocol.unit_tag
            raw = archive.read_file("replay.game.events")
            if not raw:
                raise ValueError(f"missing command stream in {path}")
            # Replay links are build-specific. Count explicit commands regardless
            # of selection size, separately from actual Larva to Egg transitions.
            data["eggs"] = [(r["tick"], len(r["tags"])) for r in larva_starts(facts)]
            data["orders"] = [
                (e["_gameloop"], e["m_abil"]["m_abilCmdIndex"])
                for e in protocol.decode_replay_game_events(raw)
                if e["_event"] == COMMAND
                and e["_userid"]["m_userId"] == user
                and (e.get("m_abil") or {}).get("m_abilLink") == 193
            ]
        return data


def window(data, start, end):
    """Use (start, end]. A short replay contributes no apparent zero."""
    if start < 0 or end > data["end"]:
        return None
    born = Counter(name for t, name in data["births"] if start < t <= end)
    result = {
        "start_exclusive": start,
        "end_inclusive": end,
        "born": born,
        "workers_born": sum(born[name] for name in WORKERS),
        "workers_killed_by_enemy": sum(start < t <= end for t in data["deaths"]),
    }
    if "eggs" in data:
        eggs = {t: n for t, n in data["eggs"] if start < t <= end}
        orders = [(t, i) for t, i in data["orders"] if start < t <= end]
        result.update(
            # Convert (start, end] to the stock counter's [first, stop).
            larva_capacity=measure(
                data["tracker"], data["unit_tag"], 1, start + 1, end + 1
            ),
            eggs_started=sum(eggs.values()),
            larva_commands=Counter(str(i) for _, i in orders),
            drone_command_loops=[t for t, i in orders if i == 0],
            command_loops_without_egg=sorted({t for t, _ in orders} - eggs.keys()),
            egg_loops_without_command=sorted(eggs.keys() - {t for t, _ in orders}),
        )
    return result


def review(data, defenses, start, end):
    return {
        "last_loop": data["end"],
        "first_worker_killed_by_enemy": next(iter(data["deaths"]), None),
        "interval": window(data, start, end),
        "defenses": [
            {
                "visit": row,
                "before": window(data, row["tick"] - WINDOW, row["tick"]),
                "after": window(data, row["tick"], row["tick"] + WINDOW),
            }
            for row in defenses
        ],
    }


def report(arena, study, start, end, matchup=None):
    if not 0 <= start < end:
        raise ValueError("expected 0 <= start < end")
    raw = (study / "exposure.js").read_bytes()
    sha = hashlib.sha256(raw).hexdigest()
    expected = json.loads((study / "curriculum.json").read_text())["source_sha256"]
    if sha != expected["exposure.js"]:
        raise ValueError("study exposure hash mismatch")
    prefix, _, body = raw.partition(b"=")
    if prefix != b"const EXPOSURE" or not (trial := json.loads(body).get("trial")):
        raise ValueError("study has no release trial")
    archive = arena.resolve() / "eval-loop/runtime/play/archive.sqlite"
    sys.path.append(str(arena.resolve() / "pylibs"))
    rows = []
    with closing(sqlite3.connect(archive.as_uri() + "?mode=ro", uri=True)) as db:
        for mid, enemy, arms in fixtures(trial):
            _, entry, match, _ = arms["baseline"][0]
            if matchup and match != matchup:
                continue
            pair = {"mid": mid, "entry": entry, "matchup": match, "opponent": enemy}
            for arm, ((key, _, _, outcome), defenses) in arms.items():
                data = trace(replay_path(db, key), match.startswith("Z"))
                pair[arm] = dict(
                    replay=key, outcome=outcome, **review(data, defenses, start, end)
                )
            rows.append(pair)
    if not rows:
        raise ValueError("no matching reviewed trial pairs")
    return {
        "exposure_sha256": sha,
        "snapshots": trial["snapshots"],
        "build": ARENA_BUILD,
        "start_exclusive": start,
        "end_inclusive": end,
        "contact_window_loops": WINDOW,
        "pairs": rows,
    }


def summary(result):
    def line(arm):
        w = arm["interval"]
        detail = sum(d["visit"]["level"] == "detail" for d in arm["defenses"])
        visits = len(arm["defenses"])
        counts = "short"
        if w is not None:
            counts = f"{w['workers_born']}/{w['workers_killed_by_enemy']}"
            if "eggs_started" in w:
                counts += f" {len(w['drone_command_loops'])}/{w['eggs_started']}"
        return f"{arm['outcome']} {counts} {detail}/{visits}"

    print(
        "Each arm shows outcome, workers born/killed, Drone commands/eggs (Zerg only),"
    )
    print("and defenses with detailed prior exposure/all defenses in the game.")
    print(
        "Pair  Entry       Match  Opponent                  Baseline                     Candidate"
    )
    for p in result["pairs"]:
        print(
            f"{p['mid']:4}  {p['entry']:10}  {p['matchup']:5}  {p['opponent']:24}  "
            f"{line(p['baseline']):27}  {line(p['candidate'])}"
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("study", type=Path)
    parser.add_argument("--start", type=int, required=True, help="exclusive game loop")
    parser.add_argument("--end", type=int, required=True, help="inclusive game loop")
    parser.add_argument("--matchup", help="actual matchup, e.g. ZvT")
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    try:
        result = report(args.arena, args.study, args.start, args.end, args.matchup)
        output = json.dumps(result, indent=2, sort_keys=True, allow_nan=False)
        if args.out:
            args.out.write_text(output + "\n")
            summary(result)
        else:
            print(output)
    except (ValueError, OSError, sqlite3.Error, KeyError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
