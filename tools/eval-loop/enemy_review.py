"""Report frozen forecast errors, direct orders and actual player-view freshness."""

import argparse
import base64
import gzip
import json
from pathlib import Path
from statistics import median

import numpy as np
from enemy_forecast import (
    ECON,
    HORIZONS,
    TECH,
    UNITS,
    examples,
    forward,
    restore,
    scores,
    vector,
)
from maxout_roster import canonical
from scout_contacts import CATEGORIES

SIGHT = {k: {canonical(n) for n in v} for k, v in CATEGORIES.items()}
SIGHT.update(
    workers={"Drone", "Probe", "SCV"}, gas={"Assimilator", "Refinery", "Extractor"}
)


def freshness(features, names, seconds):
    # Age has a one-second offset so zero stays reserved for never seen.
    return any(
        features.get("age/" + name, float("inf")) < 1 + seconds for name in names
    )


def coverage(games):
    """Disjoint windows ending at each 30s boundary through minute five."""
    full = [g for g in games if len(g["features"]) >= 20]
    result = {}
    for category, names in SIGHT.items():
        first = []
        windows = 0
        for game in full:
            observed = [
                tick for tick, x in game["features"][1:20:2] if freshness(x, names, 30)
            ]
            windows += len(observed)
            if observed:
                first.append(observed[0] * 5 / 112)
        result[category] = {
            "games": len(full),
            "seen": len(first),
            "windows": windows,
            "total": len(full) * 10,
            "first_window_end": median(first) if first else None,
        }
    return result


def paired_sight(games, contacts):
    first = contacts.get("rust_first_targets", {})
    pairs = {}
    for category in CATEGORIES:
        seen_before = targeted = sight_alone = absent = total = 0
        for g in games:
            if g["sha"] not in first or len(g["features"]) < 20:
                continue
            total += 1
            target = first[g["sha"]][category]
            end = next(
                (t for t, f in g["features"][:20] if freshness(f, SIGHT[category], 15)),
                None,
            )
            if target is None:
                sight_alone += int(end is not None)
            else:
                targeted += 1
                absent += int(end is None)
                seen_before += int(end is not None and end + 672 <= target)
        pairs[category] = {
            "games": total,
            "targeted": targeted,
            "seen_before": seen_before,
            "sight_alone": sight_alone,
            "absent": absent,
        }
    return pairs


def test_games(training, held):
    past = set()
    opponents = set()
    test = []
    with training.open() as f:
        for line in f:
            row = json.loads(line)
            if row["split"] != "test":
                past.add(row["sha"])
                if row["split"] == "train":
                    opponents.add(row["opponent"].casefold())
    with held.open() as f:
        for line in f:
            game = json.loads(line)
            if game["split"] != "test":
                continue
            if game["sha"] in past:
                raise ValueError("test replay reused")
            past.add(game["sha"])
            game["novel"] = game["opponent"].casefold() not in opponents
            test.append(game)
    if not test:
        raise ValueError("empty test set")
    return test


def evaluate(weights, games):
    columns = {k: i for i, k in enumerate(weights["columns"])}
    rows = [(g["novel"], *row) for g in games for row in examples(g, columns)]
    new, x, y, mask = map(np.asarray, zip(*rows, strict=True))
    p = forward(weights, x)
    return {
        "test": scores(y, p, mask),
        "new_opponents": scores(y[new], p[new], mask[new]),
    }


def intelligence(games, predictions):
    """Weigh each checkpoint once within phase, independently for each cue."""
    groups = {}
    for game in games:
        for tick, features in game["features"]:
            forecast = next(predictions)[0]
            actual = game["targets"].get(str(tick))
            if actual is None:
                continue
            phase = 0 if tick <= 6720 else 1 if tick <= 13440 else 2
            for label, metric, index in (("workers", "workers", 2), ("gas", "gas", 1)):
                status = (
                    "recent"
                    if freshness(features, SIGHT[label], 30)
                    else "no recent sight"
                )
                key = phase, label, status
                groups.setdefault(key, []).append(
                    abs(float(forecast[index]) - actual[metric])
                )
    return [
        {
            "minutes": ("0 to 5", "5 to 10", "10+")[a],
            "cue": b,
            "sight": c,
            "n": len(v),
            "mae": sum(v) / len(v),
        }
        for (a, b, c), v in sorted(groups.items())
    ]


def table(data, group):
    out = [
        "| Ahead | Samples | Minerals/min | Gas/min | Workers | Gas buildings | Army count error | Upgrade F1 |",
        "|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for h in HORIZONS:
        full = data["vision"][group].get(h)
        if full is None:
            continue
        own = data["own"][group][h]
        values = [
            f"{full[k]:.2f} ({own[k]:.2f})" for k in (*ECON, "army", "upgrade_f1")
        ]
        out.append(f"| {h}s | {full['n']:,} | " + " | ".join(values) + " |")
    return out


def report(data, contacts):
    out = [
        "# How much does scouting tell us?",
        "",
        (
            f"The test set has {data['games']} Rust games against {data['opponents']} opponents. "
            f"{data['new_games']} games were against the {data['new_names']} opponents absent from training."
        ),
        "",
        "## Opponent forecasts",
        "",
        (
            "Each cell shows the model using player vision, followed by a separate model using just our own units, buildings and clock in parentheses. "
            "Errors are means across eligible 15-second samples. Army error sums absolute count errors across types. "
            "Upgrade F1 uses a 50% threshold over all research labels. Higher F1 is better. "
            "Longer games contribute more samples. A forecast is scored only if its target was observed before the replay ended."
        ),
        "",
        *table(data, "test"),
        "",
        "### Against opponents absent from training",
        "",
        *table(data, "new_opponents"),
        "",
        "## What the bot could see",
        "",
        (
            "Each game contributes ten non-overlapping 30-second windows through minute five. A sighting requires an identified opponent unit under player vision. "
            "Production includes bases and tech structures. Economy includes workers, MULEs and gas buildings. Sight of those assets can inform income estimates. The collection rate itself is hidden."
        ),
        "",
        "| Rust vision | Seen by five | Windows with sight | Median first window end |",
        "|---|---:|---:|---:|",
    ]
    for name, d in data["sight"].items():
        if d["games"]:
            out.append(
                f"| {name} | {d['seen']}/{d['games']} | {d['windows']}/{d['total']} ({d['windows'] / d['total']:.1%}) | {d['first_window_end'] or 'n/a'} |"
            )
    out += [
        "",
        "## When the last sighting matters",
        "",
        "Recent means the bot saw a worker or gas building, respectively, in the last 30 seconds. The error is in active workers or gas per minute at the current sample. These groups include different fights and openings, so the comparison cannot establish the effect of scouting.",
        "",
        "| Minutes | Cue | Sight | Samples | Mean absolute error |",
        "|---|---|---|---:|---:|",
    ]
    for r in data["freshness"]:
        out.append(
            f"| {r['minutes']} | {r['cue']} | {r['sight']} | {r['n']} | {r['mae']:.2f} |"
        )
    out += [
        "",
        "## How often each bot saw the opponent",
        "",
        "Share of the same 30-second windows with at least one identified contact.",
        "",
        "| Account | Games | Production | Army | Workers | Gas |",
        "|---|---:|---:|---:|---:|---:|",
    ]
    for name, group in sorted(data["bots"].items()):
        if group["workers"]["games"]:
            rates = " | ".join(
                f"{group[k]['windows'] / group[k]['total']:.1%}"
                for k in ("production", "army", "workers", "gas")
            )
            out.append(f"| {name} | {group['workers']['games']} | {rates} |")
    if contacts:
        out += [
            "",
            "## Shared evidence from explicit enemy targets",
            "",
            (
                "Percentage of 30-second windows containing a command targeting that category through five minutes. "
                "Weighted to Rust's matchup mix. The last column is the unweighted median first worker or gas target among players who issued one. "
                "These are active orders. The local game engine cannot reconstruct passive professional vision on these builds. "
                "Players can scout without issuing a target command, and bots often issue many direct attacks."
            ),
            "",
            "| Cohort | Player sides | Production | Army | Economy | First economy target |",
            "|---|---:|---:|---:|---:|---:|",
        ]
        for k, label in [
            ("pro_2025_plus", "Pros 2025+"),
            ("pro_older", "Pros 2024"),
            ("rust", "Rust"),
        ]:
            group = contacts["cohorts"][k]
            weights = group["targets_at_rust_matchup_mix"]
            values = " | ".join(
                f"{weights[c]['window_fraction']:.1%}" for c in CATEGORIES
            )
            first = group["target"]["economy"]["first_median_seconds"]
            out.append(
                f"| {label} | {group['target_indexed_sides']} | {values} | {first:.1f}s |"
            )
        out += [
            "",
            "### How much do orders miss in Rust?",
            "",
            "These counts pair each Rust replay with its own fog-of-war view. Early sight requires the first 15-second window with any sight of that category to end at least 30 seconds before the first targeted command. The unit need not be the same. A command can land between captured frames.",
            "",
            "| Category | Games | Targeted | Early sight | Sight without targeting | Targeted without sampled sight |",
            "|---|---:|---:|---:|---:|---:|",
        ]
        for k, d in data["paired_sight"].items():
            out.append(
                f"| {k} | {d['games']} | {d['targeted']} | {d['seen_before']} | {d['sight_alone']} | {d['absent']} |"
            )
    return "\n".join(out) + "\n"


def viewer(weights, games):
    """Freeze forecasts before joining actual outcomes in the review page."""
    columns = {k: i for i, k in enumerate(weights["columns"])}
    x = np.stack([vector(f, columns) for g in games for _, f in g["features"]])
    forecast = forward(weights, x)
    predictions = iter(forecast)
    items = []
    for game in games:
        frames = []
        for tick, features in game["features"]:
            batch = next(predictions)
            ages = [
                min(features.get("age/" + name, float("inf")) for name in kinds)
                for kinds in SIGHT.values()
            ]
            frames.append(
                [
                    tick * 5 // 112,
                    [None if not np.isfinite(a) else round(a - 1) for a in ages],
                    np.round(batch.astype(float), 2).tolist(),
                    game["targets"].get(str(tick)),
                ]
            )
        items.append(
            [
                game.get("id", game["sha"][:10]),
                game["name"],
                game["opponent"],
                game["novel"],
                frames,
            ]
        )
    data = {"units": UNITS, "tech": TECH, "games": items}
    payload = gzip.compress(
        json.dumps(data, separators=(",", ":"), allow_nan=False).encode(),
        compresslevel=2,
        mtime=0,
    )
    template = Path(__file__).with_name("enemy_review.html").read_text()
    return template.replace(
        "__FORECAST_DATA__", base64.b64encode(payload).decode()
    ), intelligence(games, iter(forecast))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("training", type=Path)
    p.add_argument("held", type=Path)
    p.add_argument("models", type=Path)
    p.add_argument("dest", type=Path)
    p.add_argument("--contacts", type=Path)
    args = p.parse_args()
    games = test_games(args.training, args.held)
    names = {g["opponent"].casefold() for g in games}
    novel = [g for g in games if g["novel"]]
    data = {
        "games": len(games),
        "opponents": len(names),
        "new_games": len(novel),
        "new_names": len({g["opponent"].casefold() for g in novel}),
        "sight": coverage(games),
        "bots": {
            bot: coverage([g for g in games if g["name"] == bot])
            for bot in {g["name"] for g in games}
        },
    }
    for model in ("vision", "own"):
        data[model] = evaluate(restore(args.models / (model + ".npz")), games)
    contacts = json.loads(args.contacts.read_text()) if args.contacts else None
    if contacts:
        data["paired_sight"] = paired_sight(games, contacts)
    args.dest.mkdir(parents=True, exist_ok=True)
    page, data["freshness"] = viewer(restore(args.models / "vision.npz"), games)
    (args.dest / "report.md").write_text(report(data, contacts))
    (args.dest / "scores.json").write_text(json.dumps(data, indent=2) + "\n")
    (args.dest / "index.html").write_text(page)


if __name__ == "__main__":
    main()
