"""Compare tracker evidence with the bot's observations on the same replay tags."""

import argparse
import base64
import gzip
import hashlib
import json
import math
import shutil
from collections import Counter, defaultdict
from pathlib import Path

from drill_comparison import RADIUS, dice, perspective, prior_pairs, unit
from interactions import STRIDE, indexed_windows, windows
from observe_workers import BUILD
from pair_events import index_games
from pair_vision import visible
from play_review import FLYING_HALLS, HALLS, OMIT, exclusion, save
from replay_archive import OUTPUT, load

STEP = 16
END = 13440
FOLLOW = 224
ATTACK = {23, 24, 25, 3674}


def stage(work, play, *, all_games=False):
    """Take a recent archived external win and loss per entry after upload."""
    from performance import recent
    from scorecard import replay_snapshot

    snapshot = replay_snapshot(play.parents[2])
    listed = recent(snapshot) if snapshot else None
    if not listed:
        raise ValueError("missing verified ladder results")
    selected = {}
    paths = {}
    for r in reversed(listed["games"]):
        k = r["id"] if all_games else (r["bot"], r["result"])
        if (
            not r["after_upload"]
            or k in selected
            or (not all_games and r["result"] == "tie")
        ):
            continue
        path = snapshot[1].with_name(f"{r['id']}.SC2Replay")
        if not path.is_file():
            continue
        sha = hashlib.sha256(path.read_bytes()).hexdigest()
        try:
            game = load(play, sha)
        except FileNotFoundError:
            continue
        if game["build"] != BUILD or game["names"].count(r["bot"]) != 1:
            continue
        side = game["names"].index(r["bot"]) + 1
        selected[k] = {
            "mid": r["id"],
            "sha": sha,
            "side": side,
            "name": r["bot"],
            "enemy": r["opp"],
            "outcome": r["result"].upper(),
            "map": game["map"],
            "end": game["end"],
            "capture_forces": True,
            "capture_pairs": True,
            "sample_ticks": list(range(0, END, STEP)),
        }
        paths[sha] = path
    if not selected:
        raise ValueError("no compatible archived ladder replays")
    dest = work / "in"
    dest.mkdir(parents=True)
    (work / "out").mkdir()
    shutil.copy(Path(__file__).with_name("observe_workers.py"), dest)
    for path in paths.values():
        shutil.copy(path, dest)
    save(dest / "contacts.json", json.dumps({"games": list(selected.values())}))
    index_games(work / "local", paths, 2)


def indexed_frames(frames):
    result = {}
    for i, frame in enumerate(frames):
        t = frame["tick"]
        if t != i * STEP:
            raise ValueError("incomplete observation timeline")
        tags = {u[0] & 0xFFFFFFFF: u for u in frame["units"]}
        if len(tags) != len(frame["units"]):
            raise ValueError("ambiguous replay tags")
        result[t] = tags
    return result


def on_screen(pair, frame, side):
    """Require the correct owner and two real observations in player vision."""
    a, b = (frame.get(i) for i in pair["tags"])
    return (
        visible(a)
        and visible(b)
        and a[1] == (pair["side"] != side)
        and b[1] == (pair["side"] == side)
    )


def compare_kills(pairs, frames, side, stop):
    rows = []
    for e in pairs:
        t = e["loop"]
        if e["kind"] != "kill" or not 0 < t <= stop:
            continue
        first = (t - 1) // STRIDE * STRIDE
        seen = [
            s
            for s in range((t - 1) // STEP * STEP, max(-1, t - STRIDE - 1), -STEP)
            if on_screen(e, frames[s], side)
        ]
        rows.append(
            {
                "loop": t,
                "tags": e["tags"],
                "source": e["source"],
                "target": e["target"],
                "lost": e["side"] != side,
                "tracker": any(tick == first for tick, _ in e["separation"]),
                "same_tick": first in seen,
                "last_seen": seen[0] if seen else None,
            }
        )
    return rows


def active(frame):
    for i, a in frame.items():
        if a[1] or not a[14] or a[2] in OMIT:
            continue
        ability, raw = a[14][0]
        j = raw & 0xFFFFFFFF
        if ability not in ATTACK or not j:
            continue
        b = frame.get(j)
        if not visible(b) or not b[1] or b[2] in OMIT or not visible(a):
            continue
        if math.dist(a[3:5], b[3:5]) > 2 * RADIUS:
            continue
        xy = [(x + y) / 2 for x, y in zip(a[3:5], b[3:5])]
        yield i, j, xy


def simultaneous(xy, centers):
    """Conservative count of separated active orders, starting with this pair."""
    points = [xy]
    for candidate in sorted(centers):
        if all(math.dist(candidate, point) >= 32 for point in points):
            points.append(candidate)
    return points


def visible_context(frame, side, xy):
    bases = set()
    armies = [Counter(), Counter()]
    for u in frame.values():
        if not visible(u) or u[2] in OMIT:
            continue
        p = 3 - side if u[1] else side
        d = math.dist(xy, u[3:5])
        if d <= 12 and u[2] in HALLS - FLYING_HALLS:
            bases.add(p)
        if d <= RADIUS:
            armies[p - 1][unit(u[2])] += 1
    return armies, sorted(bases)


def attack_pairs(frames, side):
    """First observed active attack for each directed tag pair, independent of kills."""
    seen = set()
    for t, frame in frames.items():
        orders = list(active(frame))
        for i, j, xy in orders:
            if (i, j) in seen:
                continue
            a, b = frame[i], frame[j]
            seen.add((i, j))
            armies, bases = visible_context(frame, side, xy)
            yield perspective(
                {
                    "loop": t,
                    "xy": xy,
                    "centers": simultaneous(xy, [pt for _, _, pt in orders]),
                    "tags": [i, j],
                    "pair": [unit(a[2]), unit(b[2])],
                    "armies": armies,
                    "bases": bases,
                },
                side,
            )


def pro_index(play, pair_dir):
    keys = sorted(
        {
            r["key"]
            for r in json.loads((play / "players.json").read_text())["rows"]
            if r["year"] in (2025, 2026)
        }
    )
    groups = defaultdict(list)
    counts = Counter()
    for key in keys:
        g = load(play, key)
        if exclusion(g):
            continue
        pairs, orders = indexed_windows(pair_dir, key, g, RADIUS)
        if orders is None:
            raise ValueError(f"missing pair index for {key}")
        counts["games"] += 1
        for s in prior_pairs(key, g, pairs, counts):
            add_reference(groups, g, s)
    return groups, counts


def add_reference(groups, g, s):
    e = s["interaction"]
    p = e["side"]
    for side in (1, 2) if e["kind"] == "near" else (p,):
        pair = (unit(e["source"]), unit(e["target"]))
        if side != p:
            pair = pair[::-1]
        site = perspective(s, side)
        groups[matchup(g, side), site["role"], pair].append(site)


def matchup(g, side):
    return g["bases"][str(side)][0] + "v" + g["bases"][str(3 - side)][0]


def peers(row, mu, groups):
    """Retrieve both kinds of evidence without ranking by the local outcome."""
    examples = {}
    for site in groups.get((mu, row["role"], tuple(row["pair"])), ()):
        e = site["interaction"]
        kind = "movement" if e["kind"] == "near" else "direct"
        score = min(dice(site[k], row[k]) for k in ("our", "enemy"))
        if kind not in examples or score > examples[kind]["overlap"]:
            examples[kind] = {
                "key": site["key"],
                "map": site["map"],
                "patch": site["patch"],
                "players": site["players"],
                "loop": site["loop"],
                "side": site["side"],
                "armies": site["armies"],
                "xy": site["xy"],
                "upgrades": site["upgrades"],
                "tags": e["tags"] if site["side"] == e["side"] else e["tags"][::-1],
                "kind": e["kind"],
                "event": e["loop"],
                "overlap": score,
            }
    return examples


def outcome(row, deaths, stop):
    """Check for a credited loss on either tag. Missing credit is not survival."""
    t = row["loop"]
    if t + FOLLOW > stop:
        return "short"
    own, enemy = [t < deaths.get(i, -1) <= t + FOLLOW for i in row["tags"]]
    return (
        "both" if own and enemy else "own" if own else "enemy" if enemy else "neither"
    )


def opening_stop(frames, end):
    # SC2 can report the result at the final scheduled observation. Keep
    # only the observed prefix and never bridge gaps earlier in the game.
    observed = max(frames) + STEP if frames else 0
    cutoff = min(END, end)
    if not observed or (observed < cutoff and (end > END or end - observed >= STEP)):
        raise ValueError("missing opening observations")
    return min(cutoff, observed)


def review_game(work, play, g, groups):
    mid, sha, side = g["mid"], g["sha"], g["side"]
    with gzip.open(work / "out" / f"{mid}.json.gz") as f:
        capture = json.load(f)
    game = load(play, sha)
    data = json.loads((work / "local" / f"{sha}.json").read_text())
    if (
        capture["game"] != g
        or capture["build"] != BUILD
        or game["build"] != BUILD
        or data["build"] != BUILD
        or game["names"][side - 1] != g["name"]
        or g["sample_ticks"] != list(range(0, END, STEP))
        or hashlib.sha256((work / "in" / f"{mid}.SC2Replay").read_bytes()).hexdigest()
        != sha
    ):
        raise ValueError(f"{mid} capture mismatch")
    frames = indexed_frames(capture["frames"])
    stop = opening_stop(frames, game["end"])
    kills = compare_kills(windows(data, RADIUS), frames, side, stop)
    deaths = {e[4]: e[0] for e in data["events"] if e[1] == "kill"}
    mu = matchup(game, side)
    attacks = []
    for row in attack_pairs(frames, side):
        if row["loop"] >= stop:
            break
        row["peers"] = peers(row, mu, groups)
        row["loss"] = outcome(row, deaths, stop)
        attacks.append(row)
    return {
        "mid": mid,
        "sha": sha,
        "bot": g["name"],
        "enemy": g["enemy"],
        "result": g["outcome"],
        "matchup": mu,
        "stop": stop,
        "truncated": stop < min(END, game["end"]),
        "kills": kills,
        "attacks": attacks,
    }


def review(work, play, pairs):
    games = json.loads((work / "in/contacts.json").read_text())["games"]
    if (
        not games
        or len({g["mid"] for g in games}) != len(games)
        or len({g["sha"] for g in games}) != len(games)
    ):
        raise ValueError("expected distinct games")
    groups, stats = pro_index(play, pairs)
    rows = [review_game(work, play, g, groups) for g in games]
    payload = json.dumps({"pro": stats, "games": rows}, separators=(",", ":"))
    save(work / "audit.json", payload)
    save(work / "audit.html", report_html(payload))


def report_html(payload):
    # Avoid compiling the entire archive as one JavaScript object literal.
    html = Path(__file__).with_suffix(".html").read_text()
    data = gzip.compress(payload.encode(), compresslevel=3, mtime=0)
    return html.replace("/*payload*/", base64.b64encode(data).decode())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--stage", action="store_true")
    mode.add_argument(
        "--stage-all",
        action="store_true",
        help="all archived external games after upload in the current listing",
    )
    mode.add_argument("--pairs", type=Path)
    args = parser.parse_args()
    if args.stage or args.stage_all:
        stage(args.work, args.play, all_games=args.stage_all)
    else:
        review(args.work, args.play, args.pairs)
