"""Compare the next foundation without conditioning on what was built later."""

from collections import Counter, defaultdict
from itertools import groupby
from operator import itemgetter

from play_review import BASE

TIMING_BUILDINGS = {
    "T": ("SupplyDepot", "Barracks"),
    "P": ("Pylon", "Gateway"),
    "Z": ("Hatchery", "SpawningPool"),
}


def choice_history(game, until):
    """Index zero is expansion vs production. Later indices count actual starts."""
    starts = sorted(
        (s for s in game["locations"] if 0 < s["tick"] <= until),
        key=itemgetter("tick"),
    )
    producer = TIMING_BUILDINGS[game["matchup"][0]][1]

    def ordered(sites):
        for tick, group in groupby(sites, key=itemgetter("tick")):
            batch = list(group)
            if len(batch) != 1:
                break  # Never invent an order within a single tracker loop.
            site = batch[0]
            yield {
                "kind": ("Forward " if site["forward_proxy"] else "") + site["kind"],
                "tick": tick,
                "finished": site["completed"] is not None
                and site["completed"] <= until,
            }

    major = (s for s in starts if s["kind"] in BASE or s["kind"] == producer)
    return [next(ordered(major), None), *ordered(starts)]


def _steps(game, history):
    if history[0] is not None:
        yield (game["matchup"], None), history[0]
    prefix = ()
    for choice in history[1:]:
        yield (game["matchup"], prefix), choice
        prefix = (*prefix, choice["kind"])


def match_choices(sides, subject, until):
    """Count sides and distinct recordings separately, including both mirror players."""
    groups = defaultdict(lambda: (set(), Counter(), Counter()))
    for game in sides:
        if game["split"] != "train" or (game["year"] or 0) < 2024:
            continue
        faced = game["against"]
        labels = [None] if not faced or faced == "Unknown" else [None, faced]
        for key, choice in _steps(game, choice_history(game, until)):
            for label in labels:
                games, counts, finished = groups[key, label]
                games.add(game["sha"])
                counts[choice["kind"]] += 1
                if choice["finished"]:
                    finished[choice["kind"]] += 1

    totals = {
        key: {"games": len(games), "counts": counts, "finished": finished}
        for key, (games, counts, finished) in groups.items()
    }
    empty = {"games": 0, "counts": {}, "finished": {}}
    for game in sides:
        if game["split"] != subject:
            continue
        game["choices"] = choice_history(game, until)
        for key, choice in _steps(game, game["choices"]):
            choice["all"] = totals.get((key, None), empty)
            choice["same"] = totals.get((key, game["against"] or "Unknown"), empty)
