"""Compare local casualty exchanges using a common detector across three replay sources."""

import argparse
import csv
import hashlib
import json
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from clips import WORKERS
from friendly_fire import Tracker
from loss_sources import BUILDINGS, MODES, MORPHS, UNITS
from play_review import FPS, parse
from situations import RADIUS, WINDOW, hall_sites
from spell_timeline import cached

ALIASES = {"GhostAlternate": "Ghost", "RavagerBurrowed": "Ravager"}


def form(name):
    name = ALIASES.get(name, name)
    return MODES.get(name, name.removesuffix("Burrowed"))


def army(name):
    return (
        ALIASES.get(name, name) in UNITS
        and name not in WORKERS
        and name not in {"Overlord", "Interceptor"}
    )


def value(name):
    key = ALIASES.get(name, MORPHS.get(name, name))
    return UNITS.get(key, BUILDINGS.get(key, 0))


class Roster:
    """Track fielded army units by live tag, separate from local last hits."""

    def __init__(self):
        self.tracker = Tracker()
        self.deltas = []

    def observe(self, e):
        if "m_unitTagIndex" not in e:
            return
        tag = e["m_unitTagIndex"], e["m_unitTagRecycle"]
        before = self.tracker.live.get(tag)
        self.tracker.observe(e)
        after = self.tracker.live.get(tag)
        if before == after:
            return
        for who, delta in [(before, -1), (after, 1)]:
            if who and who[0] in (1, 2) and army(who[1]):
                self.deltas.append((e["_gameloop"], who[0], form(who[1]), delta))


def read(path):
    with path.open() as data:
        for line in data:
            yield json.loads(line)


def cases(pro, ladder, drills):
    for cohort, path in [("pro", pro), ("ladder", ladder), ("drill", drills)]:
        seen = set()
        for r in read(path):
            key = r.get("sha") or r["game"]
            if key in seen or (cohort == "pro" and r["year"] not in (2025, 2026)):
                continue
            seen.add(key)
            yield cohort, key, r


def extract(task):
    cohort, key, row = task
    path = Path(row["path"])
    if hashlib.sha256(path.read_bytes()).hexdigest() != key:
        raise ValueError(f"Replay changed: {key}")
    roster = Roster()
    g = parse(path, on_tracker_event=roster.observe)
    if cohort == "pro":
        sides = [1, 2]
    elif cohort == "drill":
        sides = [row["side"]]
    else:
        sides = [g["names"].index(row["name"]) + 1]
    start, end = row.get("exercise_start", 0), row.get("exercise_end", g["end"])
    halls = [
        (first, stop if stop != float("inf") else g["end"] + 1, b)
        for first, stop, b in hall_sites(g)
    ]
    games = []
    for s in sides:
        tag = g["names"][s - 1] if cohort == "pro" else row["name"]
        vs = (
            row["match"]
            if cohort == "drill"
            else g["bases"][str(s)][0] + "v" + g["bases"][str(3 - s)][0]
        )
        if cohort == "ladder" and vs != row["matchup"]:
            raise ValueError(f"matchup {vs} vs {row['matchup']} in {key}")
        outcome = (
            {1: "win", 2: "loss", 3: "tie"}.get(g["result"][s - 1], "unknown")
            if cohort == "pro"
            else row.get("outcome", "unknown").lower()
        )
        upgrades = {
            upgrade
            for tick, owner, upgrade in g["upgrades"]
            if owner == s and tick <= end
        }
        army_types = {
            kind
            for tick, owner, kind, delta in roster.deltas
            if owner == s and tick <= end and delta > 0
        }
        ability, required, unit = {
            "T": ("Stimpack", "Stimpack", "Marine"),
            "P": ("Blink", "BlinkTech", "Stalker"),
            "Z": ("Corrosive Bile", None, "Roach"),
        }[vs[0]]
        unlock = required in upgrades if required else "Ravager" in army_types
        access = (
            None if cohort == "drill" else [unit, unit in army_types, ability, unlock]
        )
        games.append(
            {"side": s, "name": tag, "match": vs, "result": outcome, "access": access}
        )
    return {
        "sha": key,
        "cohort": cohort,
        "patch": g["patch"],
        "start": start,
        "end": end,
        "game_end": g["end"],
        "players": games,
        "replay": row.get("id", row.get("scenario", key[:12])),
        "map": g["map"],
        "halls": halls,
        "changes": roster.deltas,
        "kills": [e for e in g["kills"] if start <= e[0] <= end],
    }


def orders(task):
    key, path, directory = task
    stream = cached(path, directory, key)
    return {
        "sha": key,
        "commands": stream["commands"],
        "events": [e for e in stream["events"] if e.get("code") is not None],
    }


def prepare(pro, ladder, drills, output):
    with ProcessPoolExecutor(2) as pool, output.open("w") as out:
        for data in pool.map(extract, cases(pro, ladder, drills), chunksize=5):
            print(json.dumps(data, separators=(",", ":")), file=out)
        todo = (
            (key, r["path"], output.parent / "order-cache")
            for _, key, r in cases(pro, ladder, drills)
        )
        with (output.parent / "spell.jsonl").open("w") as spell:
            for record in pool.map(orders, todo):
                print(json.dumps(record, separators=(",", ":")), file=spell)


def battles(kills):
    """A casualty is assigned to the closest active group in range, exactly once."""
    groups = []
    active = []
    for death in sorted(kills, key=lambda e: e[0]):
        t, side, name, x, y, *_ = death
        if not value(name) or side not in (1, 2):
            continue
        active = [group for group in active if t - group[0][0] < WINDOW]

        def distance(group, x=x, y=y):
            return (x - group[0][3]) ** 2 + (y - group[0][4]) ** 2

        nearest = min(active, key=distance, default=None)
        if nearest is None or distance(nearest) > RADIUS**2:
            nearest = []
            groups.append(nearest)
            active.append(nearest)
        nearest.append(death)
    return groups


def place(game, t, x, y):
    nearby = []
    for first, stop, b in game["halls"]:
        if not (
            first <= t < stop
            and b[5] is not None
            and b[5] <= t
            and (b[6] is None or t <= b[6])
        ):
            continue
        d = (b[3] - x) ** 2 + (b[4] - y) ** 2
        if d <= RADIUS**2:
            nearby.append((d, b[1], int(b[0] != 0)))
    return min(nearby)[1:] if nearby else None


def local_orders(groups, events):
    """Each located order may attach to one exchange. Keep unlocated orders separate."""
    per_group = [set() for _ in groups]
    for event in events:
        point = event.get("point")
        if not point or point == [0, 0]:
            continue
        t = event["loop"]
        choices = []
        for i, group in enumerate(groups):
            start, _, _, x, y = group[0][:5]
            if start > t + 8 * FPS:
                break
            if t >= start + WINDOW:
                continue
            d = (x - point[0]) ** 2 + (y - point[1]) ** 2
            if d <= RADIUS**2:
                choices.append((d, abs(start - t), i))
        if choices:
            per_group[min(choices)[2]].add(event["ability"])
    return per_group


def starting_armies(changes, groups):
    players = {1: Counter(), 2: Counter()}
    i = 0
    for group in groups:
        while i < len(changes) and changes[i][0] < group[0][0]:
            _, s, n, d = changes[i]
            players[s][n] += d
            if players[s][n] < 0:
                raise ValueError(f"negative {n} count")
            i += 1
        yield {
            s: {k: v for k, v in roster.items() if v} for s, roster in players.items()
        }


def summarize(game, player, groups, rosters, orders):
    side = player["side"]
    data = []
    valid = orders is not None and orders["commands"]
    events = (
        [
            e
            for e in orders["events"]
            if e["side"] == side
            and e.get("code") is not None
            and game["start"] <= e["loop"] <= game["end"]
        ]
        if valid
        else []
    )
    located = local_orders(groups, events)
    for ix, (group, armies) in enumerate(zip(groups, rosters, strict=True)):
        t, _, _, x, y = group[0][:5]
        home = place(game, t, x, y)
        region = (
            "Field"
            if not home
            else ("Home" if home[0] == side else "Enemy")
            + (" expansion" if home[1] else " main")
        )
        cash = Counter()
        workers = Counter()
        types = {1: set(), 2: set()}
        for _, s, n, _, _, killer, *_ in group:
            cash[s] += value(n)
            workers[s] += int(n in WORKERS)
            types[s].add(form(n))
            if killer:
                types[3 - s].add(form(killer))
        parallel = any(
            j != ix
            and abs(g[0][0] - t) <= 12 * FPS
            and (g[0][3] - x) ** 2 + (g[0][4] - y) ** 2 >= 25**2
            for j, g in enumerate(groups)
        )
        data.append(
            [
                t,
                region,
                cash[3 - side] - cash[side],
                workers[side],
                workers[3 - side],
                len(group),
                sorted(types[side]),
                sorted(types[3 - side]),
                armies[side],
                sorted(located[ix]),
                int(parallel),
                x,
                y,
            ]
        )
    return dict(
        **player,
        cohort=game["cohort"],
        id=game["replay"],
        map=game["map"],
        patch=game["patch"],
        sha=game["sha"],
        seconds=(game["end"] - game["start"]) / FPS,
        orders=Counter(e["ability"] for e in events) if valid else None,
        rows=data,
    )


def build(games, spells):
    for game in games:
        groups = battles(game["kills"])
        rosters = list(starting_armies(game["changes"], groups))
        for player in game["players"]:
            yield summarize(game, player, groups, rosters, spells.get(game["sha"]))


def expansion_windows(rows):
    """Index contact evidence, including successful trades, to support drill selection."""
    for p in rows:
        for b in p["rows"]:
            if b[1] != "Home expansion":
                continue
            yield {
                "source": p["cohort"],
                "matchup": p["match"],
                "patch": p["patch"],
                "game": p["id"],
                "sha256": p["sha"],
                "side": p["side"],
                "player": p["name"],
                "result": p["result"],
                "loop": b[0],
                "seconds": round(b[0] / FPS, 2),
                "x": b[11],
                "y": b[12],
                "parallel": b[10],
                "net": b[2],
                "workers_lost": b[3],
                "workers_killed": b[4],
                "priced_losses": b[5],
                "ours_in_contact": "|".join(b[6]),
                "theirs_in_contact": "|".join(b[7]),
                "our_map_army": json.dumps(b[8], sort_keys=True),
                "nearby_orders": "|".join(b[9])
                if p["orders"] is not None
                else "unknown",
            }


def write_csv(path, records):
    with path.open("w", newline="") as f:
        writer = None
        for row in records:
            if writer is None:
                writer = csv.DictWriter(f, fieldnames=row.keys())
                writer.writeheader()
            writer.writerow(row)


def home_comparison(rows):
    """Standardize pro risk to the covered ladder mix. Keep common support visible."""
    prices = {form(k): v for k, v in UNITS.items()}
    pros = defaultdict(list)
    ladder = defaultdict(list)
    for p in rows:
        if p["cohort"] == "drill":
            continue
        for b in p["rows"]:
            if not b[1].startswith("Home"):
                continue
            army_value = sum(count * prices[name] for name, count in b[8].items())
            band = sum(army_value >= t for t in (500, 1500, 3000, 6000))
            key = p["match"], b[1], int(b[0] // (180 * FPS)), band
            if p["cohort"] == "pro":
                pros[key].append((p["sha"], b[2] <= -500))
            else:
                ladder[key[0]].append((key, b[2] <= -500))
    rates = {
        k: sum(bad for _, bad in observations) / len(observations)
        for k, observations in pros.items()
        if len({game for game, _ in observations}) >= 5
    }
    for match in ["All", *sorted(ladder)]:
        events = (
            [e for cases in ladder.values() for e in cases]
            if match == "All"
            else ladder[match]
        )
        matched = [(bad, rates[k]) for k, bad in events if k in rates]
        n = len(matched)
        yield {
            "matchup": match,
            "home_exchanges": len(events),
            "net_loss_500": sum(bad for _, bad in events),
            "covered": n,
            "covered_loss_500": sum(bad for bad, _ in matched),
            "covered_rust_rate": sum(bad for bad, _ in matched) / n if n else None,
            "weighted_pro_rate": sum(rate for _, rate in matched) / n if n else None,
        }


def stats(rows):
    for cohort in ("pro", "ladder", "drill"):
        part = [p for p in rows if p["cohort"] == cohort]
        fights = [r for p in part for r in p["rows"]]
        print(
            cohort,
            len(part),
            len(fights),
            sum(p["orders"] is not None for p in part),
            Counter(f[1] for f in fights),
            Counter(
                "plus" if f[2] > 0 else "minus" if f[2] < 0 else "even" for f in fights
            ),
        )


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory", type=Path)
    cli.add_argument(
        "--index",
        type=Path,
        help="Rebuild the replay cache from a professional macro index",
    )
    args = cli.parse_args()
    h = args.directory
    if args.index:
        prepare(args.index, h / "ladder.jsonl", h / "live.jsonl", h / "rosters.jsonl")
    spells = {}
    for game in read(h / "spell.jsonl"):
        if game["sha"] in spells:
            raise ValueError("duplicate spell evidence")
        spells[game["sha"]] = game
    rows = list(build(read(h / "rosters.jsonl"), spells))
    if {row["sha"] for row in rows} != spells.keys():
        raise ValueError("replay and spell cohorts disagree")
    stats(rows)
    write_csv(h / "home-comparison.csv", home_comparison(rows))
    write_csv(h / "expansion-windows.csv", expansion_windows(rows))
    raw = json.dumps(rows, separators=(",", ":"), allow_nan=False)
    (h / "battles.json").write_text(raw)
    template = Path(__file__).with_suffix(".html").read_text()
    (h / "battles.html").write_text(
        template.replace("__BATTLES__", raw.replace("<", r"\u003c"))
    )
