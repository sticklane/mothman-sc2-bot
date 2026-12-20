"""Recover prior local situations from every distinct replay, including drills."""

import argparse
import gzip
import hashlib
import json
import math
import os
import time
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from functools import lru_cache
from pathlib import Path

from archive_scenarios import recover_partial, write_compressed
from drill_comparison import RADIUS, perspective, prior_pairs, unit
from interactions import indexed_windows
from pair_audit import add_reference, matchup, peers, simultaneous
from pair_events import write_index
from play_review import MissingReplayStream, NonDuel, exclusion, save
from replay_archive import HOME, OUTPUT, cache_game, connect, digest, inventory, load


def prepare(work, play, key, path):
    cache = work / "pairs"
    folder = play if (play / (key + ".js")).exists() else work / "games"
    missing = not (folder / (key + ".js")).exists()
    need_pairs = not (cache / (key + ".json")).exists()
    if (missing or need_pairs) and digest(path) != key:
        raise OSError("replay changed during scan")
    game = cache_game(path, key, folder) if missing else load(folder, key)
    if need_pairs:
        write_index((key, path, cache))
    return game


def recover(key, game, pairs):
    counts = Counter(e["kind"] for e in pairs)
    sites = list(prior_pairs(key, game, pairs, counts))
    centers = defaultdict(set)
    for s in sites:
        centers[s["loop"]].add(s["xy"])
    for points in centers.values():
        n = len(simultaneous(min(points), points))
        counts["sites"] += n
        counts[f"ticks_{min(n, 5)}"] += 1
    return sites, counts


def separated(rows, limit):
    """Largest subset up to limit. A greedy first point can block two others."""
    best = []

    def visit(chosen, remaining):
        nonlocal best
        if len(chosen) > len(best):
            best = chosen
        while len(best) < limit and len(chosen) + len(remaining) > len(best):
            pick = remaining.pop()
            visit(
                chosen + [pick],
                [r for r in remaining if math.dist(r["xy"], pick["xy"]) >= 32],
            )

    # Keep the first pair at a given center. Recompute after screening visibility.
    unique = {}
    for row in rows:
        unique.setdefault(tuple(row["xy"]), row)
    visit([], list(reversed(list(unique.values()))))
    return best


def direct_coverage(sites):
    """Count each game once per threshold, even across many frames and tags."""
    frames = defaultdict(lambda: defaultdict(list))
    for site in sites:
        if site["interaction"]["kind"] not in ("target", "kill"):
            continue
        centers = frames[site["loop"]]
        centers["direct"].append(site)
        for cohort in ("recent", "2024"):
            if site.get("peers", {}).get(cohort, {}).get("direct"):
                centers[cohort].append(site)
                centers["either"].append(site)
    counts = Counter(direct_games_1=0)
    for centers in frames.values():
        for label, rows in centers.items():
            for n in range(1, len(separated(rows, 5)) + 1):
                counts[f"{label}_games_{n}"] = 1
                counts[f"{label}_frames_{n}"] += 1
    return counts


def matcher(groups):
    # Keep the first example on identical scores, as in pair_audit.peers.
    for bucket, rows in groups.items():
        distinct = {}
        for row in rows:
            signature = (
                row["interaction"]["kind"] == "near",
                frozenset(row["our"].items()),
                frozenset(row["enemy"].items()),
            )
            distinct.setdefault(signature, row)
        groups[bucket] = list(distinct.values())

    # Many different unit tags share an identical local roster. Rank it once.
    @lru_cache(maxsize=32768)
    def find(mu, role, pair, ours, enemy):
        row = {
            "role": role,
            "pair": pair,
            "our": Counter(dict(ours)),
            "enemy": Counter(dict(enemy)),
        }
        return {
            kind: {
                k: v[k]
                for k in (
                    "key",
                    "side",
                    "loop",
                    "tags",
                    "event",
                    "kind",
                    "patch",
                    "overlap",
                )
            }
            for kind, v in peers(row, mu, groups).items()
            if v["overlap"] >= 2 / 3
        }

    def match(mu, site):
        if "interaction" in site:
            e = site["interaction"]
            row = perspective(site, e["side"])
            pair = (unit(e["source"]), unit(e["target"]))
        else:
            row = site
            pair = tuple(site["pair"])
        return find(
            mu,
            row["role"],
            pair,
            tuple(sorted(row["our"].items())),
            tuple(sorted(row["enemy"].items())),
        )

    return match


def compare(game, sites, counts, matchers):
    if set(game["bases"]) != {"1", "2"}:
        counts["unknown_matchup"] += 1
        return
    for s in sites:
        e = s["interaction"]
        mu = matchup(game, e["side"])
        s["peers"] = {}
        for cohort, find in matchers.items():
            hits = find(mu, s)
            if hits:
                s["peers"][cohort] = hits
                for evidence in hits:
                    counts[f"{cohort}_{e['kind']}_{evidence}"] += 1


def analyze(work, play, key, path, matchers, year=None):
    game = prepare(work, play, key, path)
    if year:
        game = load(play, "pro" + key)
        if exclusion(game) or game["year"] != year:
            raise ValueError("reference eligibility changed")
    pairs, orders = indexed_windows(work / "pairs", key, game, RADIUS)
    if orders is None:
        raise FileNotFoundError(key)
    sites, counts = recover(key, game, pairs)
    counts["orders_decoded" if orders else "tracker_only"] += 1
    if not year:
        compare(game, sites, counts, matchers)
    counts.update(direct_coverage(sites))
    payload = {
        "sha": key,
        "players": game["names"],
        "map": game["map"],
        "build": game["build"],
        "end": game["end"],
        "result": game["result"],
        "bases": game["bases"],
        "year": year,
        "counts": counts,
        "sites": sites,
        "products": [e for e in pairs if e["kind"] == "product"],
    }
    write_compressed(work / "sites" / (key + ".json.gz"), payload)
    return game, sites, counts


def worker(task):
    key, path, backfill = task
    try:
        if backfill:
            # Reuse the existing comparisons when only the report changed.
            with gzip.open(WORK / "sites" / (key + ".json.gz")) as stream:
                game = json.load(stream)
            if game["sha"] != key:
                raise ValueError("cached replay identity mismatch")
            counts = game["counts"]
            counts.update(direct_coverage(game["sites"]))
            return key, "other", counts, ""
        try:
            _, _, counts = analyze(WORK, PLAY, key, path, MATCHERS)
        except (NonDuel, MissingReplayStream) as info:
            label, counts = recover_partial(WORK, key, path, info)
            return key, label, counts, ""
        return key, "other", counts, ""
    except Exception as exc:  # noqa: BLE001 - record each unreadable replay and continue
        return key, "other", {}, f"{type(exc).__name__} {str(exc)[:160]}"


def scan(work, play, roots, workers):
    import multiprocessing

    global WORK, PLAY, MATCHERS
    WORK, PLAY, MATCHERS = work, play, {}
    for sub in ("games", "pairs", "sites", "scenarios"):
        (work / sub).mkdir(exist_ok=True, parents=True)
    db = connect(work)
    db.execute("""create table if not exists results(
        sha text primary key, reference text, cohort text, counts text, error text)""")
    paths = inventory(db, roots)
    players = json.loads((play / "players.json").read_text())["rows"]
    years = {
        r["key"].removeprefix("pro"): r["year"]
        for r in players
        if r["year"] in (2024, 2025, 2026)
    }
    groups = defaultdict(lambda: defaultdict(list))
    totals = defaultdict(Counter)
    reasons = Counter()
    stats = Counter(requested=len(paths), processed=0, failed=0)

    def publish():
        db.commit()
        save(
            work / "progress.json",
            json.dumps(
                dict(stats, counts=totals, errors=reasons, updated=time.time()),
                indent=2,
            ),
        )
        print(dict(stats), flush=True)

    def count(label, counters, error):
        stats["processed"] += 1
        if error:
            stats["failed"] += 1
            reasons[error.split(" /")[0][:70]] += 1
            return
        totals[label].update(counters)
        totals[label]["games"] += 1
        for metric, fields in (
            ("with_pairs", ("near", "target", "kill", "product")),
            ("with_setup", ("sites",)),
            ("with_parallel", ("ticks_2", "ticks_3", "ticks_4", "ticks_5")),
        ):
            if any(counters.get(k) for k in fields):
                totals[label][metric] += 1

    def record(key, label, counters, error):
        db.execute(
            "insert or replace into results values(?,?,?,?,?)",
            (key, revision, label, json.dumps(counters), error),
        )
        count(label, counters, error)
        if label == "other" and stats["processed"] % 100 == 0:
            publish()

    refs = {}
    revision = ""
    for key in sorted(years.keys() & paths.keys()):
        year = years[key]
        label = "2024" if year == 2024 else "recent"
        try:
            game, sites, counts = analyze(work, play, key, paths[key], {}, year)
            for s in sites:
                s["key"] = "pro" + key
                add_reference(groups[label], game, s)
        except Exception as exc:  # noqa: BLE001 - record each unreadable replay and continue
            record(key, label, {}, f"{type(exc).__name__} {str(exc)[:160]}")
            continue
        refs[key] = year
        record(key, label, counts, "")
    MATCHERS = {label: matcher(group) for label, group in groups.items()}
    revision = hashlib.sha256(json.dumps(refs, sort_keys=True).encode()).hexdigest()
    done = set()
    backfill = set()
    for key, label, raw in db.execute(
        "select sha,cohort,counts from results where error='' and cohort in ('solo','custom','inputs')"
    ):
        if (
            key in paths
            and key not in years
            and (work / "scenarios" / (key + ".json.gz")).is_file()
        ):
            done.add(key)
            count(label, json.loads(raw), "")
    for key, raw in db.execute(
        "select sha,counts from results where reference=? and error='' and cohort='other'",
        (revision,),
    ):
        if key in paths and (work / "sites" / (key + ".json.gz")).is_file():
            counts = json.loads(raw)
            if "direct_games_1" not in counts:
                backfill.add(key)
            else:
                done.add(key)
                count("other", counts, "")
    publish()
    todo = [
        (k, p, k in backfill)
        for k, p in paths.items()
        if k not in years and k not in done
    ]
    todo.sort(
        key=lambda item: (
            not (work / "pairs" / (item[0] + ".json")).exists(),
            "/eval-loop/runtime/runs/" not in str(item[1]),
        )
    )
    # Fork shares the reference data. Workers write only per-game files.
    with ProcessPoolExecutor(
        workers, mp_context=multiprocessing.get_context("fork")
    ) as pool:
        for key, label, counters, error in pool.map(worker, todo):
            record(key, label, counters, error)
    publish()
    db.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--root", action="append", type=Path)
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--watch", type=int, default=0, metavar="SECONDS")
    args = parser.parse_args()
    if args.work.resolve() == args.play.resolve():
        parser.error("choose a separate work directory")
    os.nice(5)
    while True:
        scan(args.work, args.play, args.root or [HOME], args.workers)
        if not args.watch:
            break
        time.sleep(args.watch)


if __name__ == "__main__":
    main()
