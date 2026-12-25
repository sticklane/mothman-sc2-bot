"""Compare frozen order and arrival forecasts on the same two-spawn observations."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

from motion_advisor import drill_rows, examples, metrics, predict, split_pro
from native_opening import sha256
from play_review import save


def compare(rows, before, after, training=None):
    games = defaultdict(Counter)
    routes = defaultdict(Counter)
    actors = defaultdict(set)
    for row, a, b in zip(rows, before, after, strict=True):
        for i, task in enumerate(("order", "arrival")):
            actual = row[4 + i]
            if actual is None:
                continue
            delta = int(b[i] == actual) - int(a[i] == actual)
            games[row[1]][task] += delta
            if i and row[2][-1] != actual:
                key = (row[2][0], row[2][-1], actual)
                actors[key].add(row[2][1])
                route = routes[key]
                route["samples"] += 1
                route["before"] += int(a[i] == actual)
                route["after"] += int(b[i] == actual)
    exposure = defaultdict(Counter)
    if training is not None:
        for r in training:
            key = (r[2][0], r[2][-1], r[5])
            if key in actors and r[2][1] in actors[key]:
                exposure[key][r[1]] += 1
    crossings = []
    for key, counts in sorted(routes.items()):
        mu, origin, destination = key
        entry = dict(
            matchup=mu,
            origin=origin,
            destination=destination,
            units=sorted(actors[key]),
            **counts,
        )
        if training is not None:
            entry.update(
                training_games=len(exposure[key]),
                training_samples=exposure[key].total(),
            )
        crossings.append(entry)
    outcomes = {}
    for task in ("order", "arrival"):
        outcomes[task] = Counter(
            "better" if g[task] > 0 else "worse" if g[task] < 0 else "same"
            for g in games.values()
            if task in g
        )
    return {
        "before": metrics(rows, before),
        "after": metrics(rows, after),
        "games": outcomes,
        "change_in_correct_by_replay": games,
        "crossings": crossings,
    }


def evaluate(models, runtime, batches, *, orders_only=False):
    a, b = models
    train = set(a["train_games"])
    contact = a.get("contact", False)
    if train != set(b["train_games"]) or contact != b.get("contact", False):
        raise ValueError("expected matching pro training games and contact features")
    extended = any(m.get("support") for m in models)
    result = {}
    seen = train.copy()
    fit = None

    def score(name, rows):
        if name in result:
            raise ValueError("duplicate dataset name")
        before, after = [predict(m, rows) for m in models]
        if orders_only:
            after = [(new[0], old[1]) for old, new in zip(before, after, strict=True)]
        result[name] = compare(rows, before, after, fit)

    if runtime:
        fit, validation = split_pro(
            examples(runtime, contact=contact, lanes=True, with_support=extended)
        )
        if {r[1] for r in fit} != train:
            raise ValueError("pro split changed")
        seen.update(r[1] for r in validation)
        score("validation", validation)
    for path in batches:
        batch = json.loads(path.read_bytes())
        games = batch["duels"]
        ids = {g["replay"] for g in games}
        if seen & ids:
            raise ValueError("a replay occurs in multiple sets")
        seen.update(ids)
        rows = list(drill_rows(games, contact=contact, with_support=extended))
        for r in rows:
            for z in (r[2][3], r[2][-1], r[5]):
                if z and " base " in z and not z.endswith(" base 1"):
                    raise ValueError("expected only the two starting bases")
        score(path.stem, rows)
    return result


if __name__ == "__main__":
    import torch

    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("before", type=Path)
    p.add_argument("after", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("drills", type=Path, nargs="+")
    p.add_argument("--runtime", type=Path, help="also evaluate the held-out pro split")
    p.add_argument(
        "--orders-only", action="store_true", help="keep the original arrival forecast"
    )
    args = p.parse_args()
    torch.set_num_threads(3)
    paths = [args.before, args.after]
    hashes = [sha256(path) for path in paths]
    scores = evaluate(
        [json.loads(path.read_bytes()) for path in paths],
        args.runtime,
        args.drills,
        orders_only=args.orders_only,
    )
    if hashes != [sha256(path) for path in paths]:
        raise ValueError("model changed during comparison")
    save(
        args.output,
        json.dumps(
            {"weights": hashes, "scores": scores, "orders_only": args.orders_only},
            indent=2,
        ),
    )
