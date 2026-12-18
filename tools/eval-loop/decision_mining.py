"""Mine independent local reactions and economic decisions from tracker snapshots."""

import json
import sqlite3
from bisect import bisect_right
from collections import Counter
from contextlib import closing

from clips import WORKERS
from play_review import BASE, FPS, encode, standard_start
from replay_archive import load
from situations import RADIUS, SCOUTS, STATIC, WINDOW, encounters, unit

VERSION = 7
# Tracker position batches in these replays are normally 240 loops apart.
# Keep a single interval and never look ahead to the next batch.
POSITION_INTERVAL = 240
FRONT = {
    "SupplyDepot",
    "Gateway",
    "Pylon",
    "Barracks",
    "Forge",
    "EvolutionChamber",
    "Bunker",
    "CyberneticsCore",
}


def contact_type(name):
    if name.startswith("Changeling"):
        return "Changeling"
    return unit(name).removesuffix("SiegeMode")


def credited_losses(outcome, threat):
    """Count confirmed worker kills by the initial threat, across unit modes."""
    return sum(
        contact_type(killer) == threat and killer != "Unknown"
        for _, killer in outcome.get("workerHits", [[], []])[0]
    )


def local_sample(positions, t, x, y):
    """Last reported position per index in the preceding tracker interval."""
    first = bisect_right(positions, t - POSITION_INTERVAL, key=lambda p: p[0])
    stop = bisect_right(positions, t, key=lambda p: p[0])
    latest = {}
    for row in positions[first:stop]:
        latest[row[-1]] = row
    for tick, side, name, xx, yy, idx in latest.values():
        if side in (1, 2) and (xx - x) ** 2 + (yy - y) ** 2 <= RADIUS**2:
            yield tick, side, contact_type(name), idx


def contacts(game, scene, positions=None, *, full_game=False):
    """Only evidence through the decision tick can influence matching."""
    t, x, y, b = (scene[k] for k in ("t", "x", "y", "base"))
    seen = {1: {}, 2: {}}
    types = {1: set(), 2: set()}
    damage = Counter()
    worker_hits = {1: [], 2: []}
    initial = {1: Counter(), 2: Counter()}
    opening_losses = {1: [], 2: []}
    later_losses = {1: [], 2: []}
    for event in scene["events"]:
        tick, p, name, _, _, src = event[:6]
        if full_game and len(event) == 7:
            losses = opening_losses if tick == t else later_losses
            losses[p].append([tick, name, event[3], event[4], src])
        if tick == t:
            if len(event) == 6:
                seen[p][src] = contact_type(name)
            else:
                if name in WORKERS:
                    initial[p][src or "Unknown"] += 1
                if not event[6]:
                    types[p].add(contact_type(name))
                if src:
                    types[3 - p].add(contact_type(src))
        elif len(event) == 7:
            damage[
                p, "worker" if name in WORKERS else "building" if event[6] else "unit"
            ] += 1
            if name in WORKERS:
                # Keep the observed unit mode and time of each kill. Only
                # the outcome may use events after the decision tick.
                worker_hits[p].append([tick - t, src or "Unknown"])
    # Friendly samples preceding the first hostile sample on this tick may
    # have been skipped by encounters. Include them without counting deaths as tags.
    if positions is None:
        positions = sorted(game["positions"], key=lambda p: p[0])
    sampled = {1: Counter(), 2: Counter()}
    for tick, p, name, idx in local_sample(positions, t, x, y):
        if tick == t:
            seen[p][idx] = name
        if name not in SCOUTS and name not in STATIC and not name.startswith("Beacon"):
            sampled[p][name] += 1
    for p, names in types.items():
        names.update(seen[p].values())
    for us in (1, 2):
        them = 3 - us
        owner = b[1] if b else us
        attackers = 3 - owner
        threat = min(
            types[attackers],
            key=lambda n: (n in SCOUTS, -list(seen[attackers].values()).count(n), n),
            default="Unknown",
        )
        role = "field" if not b else "defend" if us == owner else "raid"
        if scene.get("loss_only"):
            role = "loss"
        static = sorted(
            r[2]
            for r in game["buildings"]
            if r[1] == owner
            and r[2] in STATIC
            and r[5] is not None
            and r[5] <= t
            and (r[6] is None or r[6] > t)
            and (x - r[3]) ** 2 + (y - r[4]) ** 2 <= RADIUS**2
        )
        nearby = [
            [r[2], r[3] - x, r[4] - y, int(r[5] is not None and r[5] <= t)]
            for r in game["buildings"]
            if b
            and r[1] == owner
            and r[2] in FRONT
            and r[0] <= t
            and (r[6] is None or r[6] > t)
            and (x - r[3]) ** 2 + (y - r[4]) ** 2 <= RADIUS**2
        ]
        ctx = {
            "scout": threat in SCOUTS,
            "front": nearby,
            "role": role,
            "site": "field"
            if not b
            else "fallen base"
            if b[6] is not None and b[6] < t
            else "expansion"
            if b[0]
            else "main",
            "threat": threat,
            "ours": sorted(types[us]),
            "theirs": sorted(types[them]),
            "static": static,
            "hit": initial[owner].total(),
            "tags": sum(n == threat for n in seen[attackers].values()),
            "sample": [dict(sampled[us]), dict(sampled[them])],
        }
        # Preserve the reference library's owner-relative hit count. Full
        # reviews also need both sides' kill credit at the instant of contact.
        if full_game and (initial[us] or initial[them]):
            ctx["initialWorkerKillers"] = [dict(initial[us]), dict(initial[them])]
        if opening_losses[us] or opening_losses[them]:
            ctx["losses"] = [opening_losses[us], opening_losses[them]]
        if role == "loss":
            # Keep the actual casualties in the timeline for both players.
            # These are past events, never future damage or a scout label.
            ctx["scout"] = False
            ctx["ourLoss"] = us == attackers
            ctx["casualties"] = dict(
                Counter(
                    e[2] for e in scene["events"] if len(e) == 7 and e[1] == attackers
                )
            )
        outcome = {
            key: [damage[us, key], damage[them, key]]
            for key in ("worker", "unit", "building")
        }
        if worker_hits[us] or worker_hits[them]:
            outcome["workerHits"] = [worker_hits[us], worker_hits[them]]
        if later_losses[us] or later_losses[them]:
            outcome["losses"] = [later_losses[us], later_losses[them]]
        yield us, t, x, y, ctx, outcome


def economy(game, us, *, full_game=False):
    buildings = [r for r in game["buildings"] if r[1] == us]
    bases = [b for b in buildings if b[2] in BASE]

    def workers(events):
        return [
            t
            for t, p, n, x, *_ in events
            if p == us and n in WORKERS and x is not None and t
        ]

    births, deaths = workers(game["born"]), workers(game["kills"])
    enemy = [r for r in game["buildings"] if r[1] != us]
    pool = min((r[0] for r in enemy if r[2] == "SpawningPool"), default=float("inf"))
    natural = min(
        (r[0] for r in enemy if r[0] and r[2] == "Hatchery"), default=float("inf")
    )
    # Keep the opening sample stable for the reference library. Production
    # reviews also need recovery and spending decisions after minute ten.
    start, stop = (
        (0, game["end"])
        if full_game
        else (2 * WINDOW, min(game["end"], 20 * WINDOW + 1))
    )
    for t in range(start, stop, WINDOW):
        # Opponent build is retrospective context for comparison only.
        opening = "unknown"
        if pool <= t and pool < natural:
            opening = "early pool" if pool <= 30 * FPS else "pool first"
        elif natural <= t:
            opening = "hatch first"
        live = [b for b in bases if b[0] <= t and (b[6] is None or b[6] > t)]
        ctx = {
            "role": "economy",
            "site": "global",
            "threat": opening,
            "bases": len(live),
            "ready": sum(b[5] is not None and b[5] <= t for b in live),
            "lost": sum(t - WINDOW < d <= t for d in deaths),
            "workers": sum(t - WINDOW < d <= t for d in births),
        }
        starts = [
            b
            for b in buildings
            if t < b[0] <= t + WINDOW and not b[2].startswith("CreepTumor")
        ]
        placements = [[b[2], b[3], b[4], b[0]] for b in starts]
        yield (
            us,
            t,
            None,
            None,
            ctx,
            {
                "workers": sum(t < d <= t + WINDOW for d in births),
                "expansions": sum(b[2] in BASE for b in starts),
                "starts": placements,
            },
        )


def extract(game, *, full_game=False):
    positions = sorted(game["positions"], key=lambda p: p[0])
    records = [
        r
        for scene in encounters(game, follow_base_loss=True)
        for r in contacts(game, scene, positions, full_game=full_game)
    ]
    if len(game["bases"]) == 2:
        for side in (1, 2):
            records.extend(economy(game, side, full_game=full_game))
    for side, t, x, y, c, outcome in records:
        # Count other windows already opened. Later contacts never alter this state.
        recent = Counter(
            ctx["role"]
            for s, start, _, _, ctx, _ in records
            if s == side
            and t - WINDOW < start <= t
            and ctx is not c
            and ctx["role"] in ("raid", "defend", "field")
            and ctx["threat"] not in SCOUTS
            and ctx["threat"] != "Unknown"
        )
        c["parallel"] = [recent[k] for k in ("defend", "raid", "field")]
        yield side, t, x, y, c, outcome


def connect(folder):
    folder.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(folder / "decisions.sqlite", timeout=30)
    db.row_factory = sqlite3.Row
    db.executescript("""
    pragma journal_mode=wal;
    create table if not exists games(
        sha text primary key, stamp text, source text, split text, modified integer,
        map text, duration integer, error text);
    create table if not exists sides(
        sha text, side integer, name text, matchup text, result integer, bot integer,
        primary key(sha,side));
    create table if not exists cases(
        sha text, side integer, seq integer, tick integer, x integer, y integer,
        role text, threat text, complete integer, context text, outcome text,
        primary key(sha,side,seq));
    create index if not exists by_contact on cases(role,threat);
    create table if not exists game_builds(
        sha text primary key, baseBuild integer, year integer);
    """)
    return db


def inventory(out):
    catalog = json.loads((out / "players.json").read_text())
    pro = {r["key"][3:]: r["year"] for r in catalog["rows"]}
    with closing(
        sqlite3.connect(f"file:{out / 'archive.sqlite'}?mode=ro", uri=True)
    ) as src:
        rows = src.execute("""select sha, status, version, max(mtime), max(path like '%-confirm/%'),
          max(path like '%/replays/arena_%'), max(path like '%/eval-loop/runtime/runs/%'),
          max(path like '%/runtime/release/trials/runs/%/arena/runs/ladder/replays/%')
          from files join games using(sha) group by sha""")
        for sha, status, version, mtime, confirm, practice, current, trial in rows:
            label = (
                "trial"
                if trial
                else "pro"
                if sha in pro
                else "drill"
                if practice or status == "scenario"
                else "loop"
                if current
                else "archive"
            )
            split = (
                "exclude"
                if confirm or label == "drill" or sha in catalog["excluded"]
                else "trial"
                if trial
                else "validation"
                if int(sha[:8], 16) % 5 == 0
                else "train"
            )
            yield (
                sha,
                status,
                f"{VERSION}:{version}:{status}:{label}:{split}:{mtime}"
                + (f":{pro[sha]}" if sha in pro else ""),
                label,
                split,
                mtime,
                pro.get(sha),
            )


def remove(db, sha):
    if db.execute("select 1 from sqlite_master where name='matched'").fetchone():
        db.execute("delete from matched where sha=?", (sha,))
        db.execute("delete from pairs where sha=?", (sha,))
    for table in ("cases", "sides", "games", "game_builds"):
        db.execute(f"delete from {table} where sha=?", (sha,))


def ingest(db, out):
    old = dict(
        db.execute("select sha, stamp from games where error='' or error='unreadable'")
    )
    todo = []
    for row in inventory(out):
        if old.pop(row[0], None) != row[2]:
            todo.append(row)
    for sha in old:
        remove(db, sha)
    for i, (sha, status, stamp, source, split, mtime, year) in enumerate(
        sorted(todo, key=lambda r: (r[3] != "pro", -r[5]))
    ):
        remove(db, sha)
        game = {}
        error = "unreadable" if status == "error" else ""
        if not error:
            try:
                game = load(out, sha)
                if (
                    game["speed"] != 4
                    or game["build"] < 38215
                    or not standard_start(game)
                    or "MicroDummy" in game["names"]
                    or len(game["bases"]) != 2
                ):
                    split = "exclude"
                db.execute(
                    "insert into game_builds values(?,?,?)",
                    (sha, game["build"], year or game.get("year")),
                )
                records = list(extract(game))
                for side, name in enumerate(game["names"], 1):
                    matchup = "v".join(
                        game["bases"].get(str(s), ["?"])[0] for s in (side, 3 - side)
                    )
                    db.execute(
                        "insert into sides values(?,?,?,?,?,?)",
                        (
                            sha,
                            side,
                            name,
                            matchup,
                            game["result"][side - 1],
                            int("mothman" in name.lower()),
                        ),
                    )
                db.executemany(
                    "insert into cases values(?,?,?,?,?,?,?,?,?,?,?)",
                    (
                        (
                            sha,
                            s,
                            i,
                            t,
                            x,
                            y,
                            c["role"],
                            c["threat"],
                            int(t + WINDOW <= game["end"]),
                            encode(c),
                            encode(yields),
                        )
                        for i, (s, t, x, y, c, yields) in enumerate(records)
                    ),
                )
            except (OSError, ValueError, KeyError, IndexError, TypeError) as exc:
                remove(db, sha)
                error = str(exc)[:140]
        db.execute(
            "insert into games values(?,?,?,?,?,?,?,?)",
            (sha, stamp, source, split, mtime, game.get("map"), game.get("end"), error),
        )
        if i % 100 == 0:
            db.commit()
        if i % 2000 == 0:
            print(i, "of", len(todo), flush=True)
    db.commit()
    # Older caches already contain the starting births. Read them once without
    # regenerating every decision window.
    missing = list(
        db.execute("""select sha from games where error='' and
        not exists(select 1 from game_builds b where b.sha=games.sha)""")
    )
    for i, (sha,) in enumerate(missing):
        game = load(out, sha)
        if not standard_start(game):
            db.execute("update games set split='exclude' where sha=?", (sha,))
        db.execute(
            "insert into game_builds values(?,?,?)",
            (sha, game["build"], game.get("year")),
        )
        if i % 500 == 0:
            db.commit()
    db.commit()
    return len(todo) + len(old) + len(missing)
