"""Learn next construction starts from pro games and propose replay drills."""

import argparse
import hashlib
import json
import sqlite3
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from contextlib import closing
from pathlib import Path

from local_comparison import inventory, opening_at
from play_review import BASE, WORKERS, encode, exclusion, parse, save, standard_start
from recent_decisions import partition, roster
from replay_archive import load

STEP = 672  # 30 seconds at Faster
ACTIONS = {
    "expansion": tuple(BASE),
    "gas": ("Assimilator", "Refinery", "Extractor"),
    "production": (
        "Gateway",
        "RoboticsFacility",
        "Stargate",
        "Barracks",
        "Factory",
        "Starport",
    ),
    "tech": (
        "CyberneticsCore",
        "Forge",
        "TwilightCouncil",
        "RoboticsBay",
        "TemplarArchive",
        "FleetBeacon",
        "DarkShrine",
        "EngineeringBay",
        "Armory",
        "FusionCore",
        "GhostAcademy",
        "SpawningPool",
        "RoachWarren",
        "BanelingNest",
        "HydraliskDen",
        "EvolutionChamber",
        "Spire",
        "InfestationPit",
        "UltraliskCavern",
        "LurkerDenMP",
    ),
    "defense": (
        "ShieldBattery",
        "PhotonCannon",
        "Bunker",
        "MissileTurret",
        "SporeCrawler",
        "SpineCrawler",
    ),
    "supply": ("SupplyDepot", "Pylon"),
}
CATEGORY = {unit: k for k, units in ACTIONS.items() for unit in units}


def samples(game, side, replay, **meta):
    """One training row at a fixed clock, including intervals with no start."""
    if not standard_start(game):
        return
    race, enemy = (game["bases"][str(i)][0] for i in (side, 3 - side))
    own = [r for r in game["buildings"] if r[1] == side and r[2] in CATEGORY]
    losses = [r for r in game["kills"] if r[1] == side]
    births = [r for r in game["born"] if r[1] == side and r[0] > 0]
    for n in range(1, 17):
        t = n * STEP
        if t + STEP > game["end"]:
            break
        opening = opening_at(game, side, t)[0]
        stock = inventory(game, side, t)
        features = {
            f"race={race}": 1,
            f"match={race}v{enemy}": 1,
            f"opening={opening}": 1,
            f"clock={n}": 1,
            "minutes": n / 2,
        }
        for name in CATEGORY:
            for prefix in ("", "pending "):
                if stock.get(prefix + name):
                    features[prefix + name] = stock[prefix + name]
        for action, names in ACTIONS.items():
            features["count " + action] = sum(stock.get(name, 0) for name in names)
            prior = [r[0] for r in own if r[2] in names and 0 < r[0] <= t]
            if prior:
                features["since " + action] = min(4, (t - max(prior)) / STEP)
        for label, rows in (("lost", losses), ("born", births)):
            for tick, _, name, *_ in rows:
                if t - 2 * STEP < tick <= t:
                    key = label + " " + ("worker" if name in WORKERS else "other")
                    features[key] = features.get(key, 0) + 1
        starts = [(r[0], r[2]) for r in own if t < r[0] <= t + STEP]
        # Observe consequences strictly after the entire decision interval.
        # Count actual births only. Burrow and unburrow also emit type changes.
        later = None
        if t + 3 * STEP <= game["end"]:
            later = [
                sum(
                    t + STEP < r[0] <= t + 3 * STEP
                    and r[2] in WORKERS
                    and len(r) > 3
                    and r[3] is not None
                    for r in births
                ),
                sum(
                    t + STEP < r[0] <= t + 3 * STEP and r[2] in WORKERS for r in losses
                ),
                sum(
                    t + STEP < r[0] <= t + 3 * STEP and r[2] not in WORKERS
                    for r in losses
                ),
            ]
        yield dict(
            later=later,
            replay=replay,
            side=side,
            mu=race + "v" + enemy,
            tick=t,
            opening=opening,
            features=features,
            starts=starts,
            patch=game["patch"],
            **meta,
        )


def ladder_rows(job):
    path, mid, entries = job
    if not path.is_file():
        return [], "missing replay"
    try:
        game = parse(path)
        rows = []
        for e in entries:
            side = game["names"].index(e["bot"]) + 1
            rows.extend(
                samples(
                    game,
                    side,
                    mid,
                    bot=e["bot"],
                    result=e["result"],
                    profile=e["engine"] + (" rush" if e["rush"] else " standard"),
                    current=e["after_upload"],
                )
            )
        return rows, "" if rows else "no complete standard window"
    except (ValueError, KeyError, IndexError, OSError) as error:
        return [], str(error)[:160]


def collect(play, ratings, replays, output):
    sets = {name: [] for name in ("train", "validation", "ladder")}
    with closing(
        sqlite3.connect(
            (play / "decisions/decisions.sqlite").as_uri() + "?mode=ro", uri=True
        )
    ) as db:
        games = db.execute(
            "select sha,split from games where source='pro' and split in ('train','validation') and error='' order by sha"
        ).fetchall()
    for key, split in games:
        game = load(play, key)
        for side in (1, 2):
            sets[split].extend(samples(game, side, key))
    # Fresh tournament downloads may precede the next full archive refresh.
    known = {key for key, _ in games}
    for path in sorted((play.parent.parent / "inputs/pro-packs").glob("*/*.SC2Replay")):
        key = path.stem
        if (
            key in known
            or len(key) != 64
            or hashlib.sha256(path.read_bytes()).hexdigest() != key
        ):
            continue
        known.add(key)
        game = parse(path)
        if exclusion(game) or game["speed"] != 4 or len(game["bases"]) != 2:
            continue
        split = "validation" if int(key[:8], 16) % 5 == 0 else "train"
        for side in (1, 2):
            sets[split].extend(samples(game, side, key))
    external, _ = partition(roster(json.loads(ratings.read_bytes())))
    jobs = [
        (replays / f"{mid}.SC2Replay", mid, [e for e in es if not e["internal"]])
        for mid, es in sorted(external.items())
        if any(not e["internal"] for e in es)
    ]
    skipped = {}
    with ProcessPoolExecutor(4) as pool:
        for (_, mid, _), (rows, reason) in zip(
            jobs, pool.map(ladder_rows, jobs), strict=True
        ):
            sets["ladder"].extend(rows)
            if reason:
                skipped[mid] = reason
    output.mkdir(parents=True, exist_ok=True)
    if not all(sets.values()):
        raise ValueError("Empty split during refresh")
    for label, rows in sets.items():
        save(output / (label + ".json"), json.dumps(rows, separators=(",", ":")))
        print(label, len(rows), len({r["replay"] for r in rows}), flush=True)
    save(output / "skipped.json", json.dumps(skipped))


def label(row):
    return {CATEGORY[name] for _, name in row["starts"]}


def condition(row):
    return row["mu"], row["tick"]


def reference_rates(rows):
    counts = defaultdict(Counter)
    for r in rows:
        counts[condition(r)].update(label(r) | {"total"})
    return {k: [v[a] / v["total"] for a in ACTIONS] for k, v in counts.items()}


def evaluate(train, valid, ladder):
    import torch
    from torch import nn

    if not train or not valid or not ladder:
        raise ValueError("Need pro train, validation and bot windows")
    if {r["replay"] for r in train} & {r["replay"] for r in valid}:
        raise ValueError("Pro replay assigned to both splits")
    torch.set_num_threads(2)
    torch.manual_seed(1700)
    names = sorted({k for r in train for k in r["features"]})

    def tensor(rows):
        return torch.tensor(
            [[r["features"].get(k, 0) for k in names] for r in rows],
            dtype=torch.float32,
        ).log1p()

    def targets(rows):
        return torch.tensor(
            [[a in label(r) for a in ACTIONS] for r in rows], dtype=torch.float32
        )

    x = tensor(train)
    scale = x.std(0, unbiased=False).clamp_min(0.25)
    x = x / scale
    y = targets(train)
    net = nn.Sequential(
        nn.Linear(len(names), 64),
        nn.ReLU(),
        nn.Dropout(0.15),
        nn.Linear(64, len(ACTIONS)),
    )
    optimizer = torch.optim.AdamW(net.parameters(), lr=0.004)
    for _ in range(18):
        for ids in torch.randperm(len(train)).split(256):
            logits = net(x[ids])
            loss = nn.functional.binary_cross_entropy_with_logits(logits, y[ids])
            optimizer.zero_grad()
            loss.backward()
            optimizer.step()
    net.eval()
    rates = reference_rates(train)
    with torch.no_grad():
        pred = net(tensor(valid) / scale).sigmoid()
        fallback = y.mean(0).tolist()
        base = torch.tensor([rates.get(condition(r), fallback) for r in valid])
        actual = targets(valid)
        error = (pred - actual).square()
        naive = (base - actual).square()
        scores = {}
        for k, idx in [
            ("all", slice(None)),
            *[
                (p, [i for i, r in enumerate(valid) if r["patch"] == p])
                for p in sorted({r["patch"] for r in valid})
            ],
        ]:
            scores[k] = {
                a: {
                    "brier": float(error[idx, j].mean()),
                    "baseline": float(naive[idx, j].mean()),
                    "positives": int(actual[idx, j].sum()),
                }
                for j, a in enumerate(ACTIONS)
            }
        model = {
            "features": names,
            "scale": scale.tolist(),
            "actions": list(ACTIONS),
            "weights": {k: v.tolist() for k, v in net.state_dict().items()},
        }
        probabilities = net(tensor(ladder) / scale).sigmoid().tolist()
    return scores, model, probabilities


def peers_key(r):
    return *condition(r), r["opening"]


def suggestions(train, ladder, probabilities, scores):
    # A high model probability on its own is weak evidence off distribution.
    # Check the direction with distinct games that also match the opening.
    peers = defaultdict(list)
    for r in train:
        peers[peers_key(r)].append(r)
    output = []
    # Check for small clock differences only after model inference. No bot
    # future events enter the features, peer selection or training.
    following = {(r["replay"], r["side"], r["tick"]): r["starts"] for r in ladder}
    for row, probs in zip(ladder, probabilities, strict=True):
        if row["opening"] == "Unknown":
            continue
        f = row["features"]

        def distance(r, f=f):
            return sum(
                abs(f.get(k, 0) - r["features"].get(k, 0))
                for k in (
                    "count expansion",
                    "count gas",
                    "count production",
                    "count tech",
                    "count defense",
                    "count supply",
                    "lost worker",
                )
            )

        same = {}
        for r in peers[peers_key(row)]:
            d = distance(r)
            if f["count expansion"] != r["features"]["count expansion"]:
                continue
            if d <= 4 and (r["replay"] not in same or d < same[r["replay"]][0]):
                same[r["replay"]] = (d, r)
        nearest = sorted(same.values(), key=lambda pair: pair[0])[:20]
        if len(nearest) < 8:
            continue
        for action, p in zip(ACTIONS, probs, strict=True):
            skill = scores["all"][action]
            if skill["brier"] >= skill["baseline"]:
                continue
            done = action in label(row)
            matches = [r for _, r in nearest if (action in label(r)) != done]
            if (p if not done else 1 - p) < 0.65 or len(matches) / len(nearest) < 0.6:
                continue
            units = Counter(
                name
                for r in (matches if not done else [row])
                for _, name in r["starts"]
                if CATEGORY[name] == action
            )
            unit = units.most_common(1)[0][0]
            # Don't label every unusual purchase a mistake. Only suggest
            # deferral with a concrete, common competing use of the resources.
            # Require the same ordinal purchase. If a pro started a second
            # hall and our second is already on the way, it isn't a third.
            soon = {
                n
                for t, n in following.get(
                    (row["replay"], row["side"], row["tick"] + STEP), []
                )
                if t <= row["tick"] + STEP + 224
            }
            alternatives = Counter(
                n
                for r in matches
                for n in {n for _, n in r["starts"]}
                if CATEGORY[n] not in label(row)
                and (done or CATEGORY[n] == action)
                and f.get(n, 0) == r["features"].get(n, 0)
                and n not in soon
            )
            if not alternatives:
                continue
            swap, votes = min(alternatives.items(), key=lambda v: (-v[1], v[0]))
            if votes < len(nearest) * 0.5:
                continue
            if not done:
                unit = swap
            ref = next(
                r
                for r in matches
                if any(n == swap for _, n in r["starts"])
                and r["features"].get(swap, 0) == f.get(swap, 0)
            )
            output.append(
                {k: v for k, v in row.items() if k != "features"}
                | {
                    "action": action,
                    "proposal": "delay" if done else "start",
                    "building": unit,
                    "alternative": swap,
                    "votes": votes,
                    "probability": round(p, 4),
                    "support": len(matches),
                    "peers": len(nearest),
                    "pro": ref["replay"],
                    "pro_side": ref["side"],
                    "pro_starts": ref["starts"],
                    "stock": {k: v for k, v in f.items() if k in CATEGORY},
                }
            )
    unique = {}
    for item in output:
        key = (item["bot"], item["replay"], item["tick"], item["alternative"])
        if key not in unique or item["proposal"] == "start":
            unique[key] = item
    return list(unique.values())


def forecast(train, valid, ladder, advice, model):
    """Predict the following minute, holding the initial state fixed.

    Compare two entire observed construction bundles, never a fabricated
    purchase. These regressions describe associations in surviving games.
    """
    import torch

    metrics = ("workers born", "workers lost", "other losses")
    cols = model["features"]
    actions = sorted(CATEGORY)

    def bundle(r):
        return tuple(sorted(n for _, n in r["starts"]))

    def vector(rows, choices):
        f = torch.tensor(
            [[r["features"].get(k, 0) for k in cols] for r in rows], dtype=torch.float32
        ).log1p()
        state = torch.cat(
            (torch.ones(len(rows), 1), f / torch.tensor(model["scale"])), dim=1
        )
        purchases = torch.tensor(
            [[bundle(r).count(a) for a in actions] for r in choices],
            dtype=torch.float32,
        )
        return state, torch.cat((state, purchases), dim=1)

    def dataset(rows):
        complete = [r for r in rows if r["later"] is not None]
        return vector(complete, complete), torch.tensor(
            [r["later"] for r in complete], dtype=torch.float32
        )

    xs, y = dataset(train)
    vs, z = dataset(valid)

    def fit(x):
        return torch.linalg.solve(x.T @ x + 10 * torch.eye(x.size(1)), x.T @ y)

    baseline, weights = map(fit, xs)

    def mse(x, w):
        return ((x @ w).relu() - z).square().mean(0).tolist()

    base = mse(vs[0], baseline)
    score = mse(vs[1], weights)
    model["forecast"] = {
        "purchases": actions,
        "weights": weights.tolist(),
        "metrics": metrics,
    }
    summary = {
        "train": len(y),
        "validation": len(z),
        "mse": {
            m: {"state": b, "with_build": v}
            for m, b, v in zip(metrics, base, score, strict=True)
        },
    }
    # Require both actual and suggested bundles in the same pro context.
    support = defaultdict(set)

    def key(r, choice):
        return peers_key(r), r["features"]["count expansion"], bundle(choice)

    for row in train:
        if row["later"] is not None:
            support[key(row, row)].add(row["replay"])
    states = {(r["replay"], r["side"], r["tick"]): r for r in ladder}
    for item in advice:
        r = states[item["replay"], item["side"], item["tick"]]
        alt = {"starts": item["pro_starts"]}
        counts = [len(support[key(r, c)]) for c in [r, alt]]
        item["bundle_games"] = counts
        if min(counts) < 3:
            continue
        _, design = vector([r, r], [r, alt])
        pair = (design @ weights).relu().T.tolist()
        item["forecast"] = {
            m: [round(k, 2) for k in vals]
            for m, vals, b, v in zip(metrics, pair, base, score, strict=True)
            if v < b
        }
    return summary


def deduplicate(train, valid):
    """Different uploads may describe the identical pair of game histories."""
    seen = set()

    def keep(rows):
        by_game = defaultdict(list)
        for r in rows:
            by_game[r["replay"]].append(r)
        for game in by_game.values():
            sides = defaultdict(list)
            for r in game:
                sides[r["side"]].append(
                    [r["tick"], r["features"], r["starts"], r["later"]]
                )
            sig = hashlib.sha256(
                json.dumps(
                    sorted(json.dumps(side, sort_keys=True) for side in sides.values())
                ).encode()
            ).digest()
            if sig not in seen:
                seen.add(sig)
                yield from game

    # Preserve held-out examples first, even if another upload was training.
    validation = list(keep(valid))
    return list(keep(train)), validation


def run(out):
    train, valid, ladder = (
        json.loads((out / (name + ".json")).read_bytes())
        for name in ("train", "validation", "ladder")
    )
    train, valid = deduplicate(train, valid)
    scores, model, probabilities = evaluate(train, valid, ladder)
    advice = suggestions(train, ladder, probabilities, scores)
    later = forecast(train, valid, ladder, advice, model)
    save(out / "weights.json", json.dumps(model))
    save(out / "advice.json", json.dumps(advice))
    report = {
        "consequences": later,
        "scores": scores,
        "coverage": {},
        "recommendations": len(advice),
    }
    for name, rows in (("train", train), ("validation", valid), ("ladder", ladder)):
        report["coverage"][name] = {
            "windows": len(rows),
            "games": len({r["replay"] for r in rows}),
            "patches": dict(Counter({r["replay"]: r["patch"] for r in rows}.values())),
        }
    report["skipped"] = len(json.loads((out / "skipped.json").read_bytes()))
    report["accounts"] = len({r["bot"] for r in ladder})
    save(out / "evaluation.json", json.dumps(report, indent=2))
    template = Path(__file__).with_suffix(".html").read_text()
    ordered = sorted(
        advice, key=lambda r: (not r["current"], -int(r["replay"]), r["tick"])
    )
    save(
        out / "report.html",
        template.replace("__REPORT__", encode(report | {"rows": ordered})),
    )
    print(report["coverage"], len(advice), flush=True)
    return advice


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--refresh", nargs=3, metavar=("PLAY", "RATINGS", "REPLAYS"), type=Path
    )
    args = parser.parse_args()
    if args.refresh:
        collect(*args.refresh, args.output)
    run(args.output)
