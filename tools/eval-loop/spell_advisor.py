"""Offline spell choice and unit target forecasts from the situation review."""

import argparse
import hashlib
import json
import shlex
import sys
from collections import Counter, defaultdict
from pathlib import Path

from loss_sources import source_type
from play_review import FPS

WINDOW = round(30 * FPS)
FOLLOW = round(8 * FPS)
QUIET = "No listed order"
SPELLS = {
    "HighTemplar": ("Feedback", "Psionic Storm"),
    "Viper": ("Abduct", "Blinding Cloud", "Parasitic Bomb"),
    "Ghost": ("EMP Round", "Steady Targeting"),
    "Infestor": ("Fungal Growth", "Neural Parasite", "Microbial Shroud"),
    "Raven": ("Auto-Turret", "Interference Matrix", "Anti-Armor Missile"),
    "Phoenix": ("Graviton Beam",),
    "Queen": ("Transfuse",),
    "Sentry": ("Guardian Shield", "Force Field"),
    "Ravager": ("Corrosive Bile",),
}


def samples(game, own):
    """First listed command per complete interval. Features stop before its start."""
    spells = game.get("spells") or {}
    if not spells.get("commands") or not own:
        return
    orders = defaultdict(list)
    for event in spells["events"]:
        if event[1] in SPELLS.get(event[2], ()):
            orders[event[2]].append(event)
    for caster in SPELLS:
        starts = own["seen"].get(caster)
        if not starts:
            continue
        first = min(starts)
        events = sorted(orders[caster], key=lambda e: e[0])
        previous = QUIET
        last_target = {}
        for i in range(10):
            start = first + i * WINDOW
            if start + WINDOW > game["end"]:
                break
            window = [e for e in events if start <= e[0] < start + WINDOW]
            label = window[0][1] if window else QUIET
            common = {
                "game": game["key"] if "side" in game else str(game["id"]),
                "side": game.get("side", game["key"].split("-")[-1]),
                "start": start,
                "matchup": game["matchup"],
                "caster": caster,
            }
            yield dict(
                **common,
                task="choice",
                group=caster,
                label=label,
                context=f"{min(i, 2)}|{previous}",
            )
            # One unit order per spell per window, even if preceded by a point cast.
            selected = set()
            for e in window:
                tick, ability, _, kind, target, relation = e[:6]
                if ability in selected:
                    continue
                selected.add(ability)
                follow = None
                if tick + FOLLOW <= game["end"]:
                    follow = sum(
                        h[3]
                        for h in own.get("events", {}).get(caster, [])
                        if tick < h[0] <= tick + FOLLOW
                    )
                yield dict(
                    **common,
                    task="followup",
                    group=ability,
                    loop=tick,
                    label=kind,
                    kills=follow,
                    point=e[6:8],
                )
                if kind != "unit" or not target or relation not in ("ally", "enemy"):
                    continue
                # Relation is chosen by spell mechanics, never inferred from its victim.
                expected = "ally" if ability == "Transfuse" else "enemy"
                if relation != expected:
                    continue
                produced = own["seen"] if expected == "ally" else game["seen"]
                before = sorted(
                    t for t, ticks in produced.items() if ticks and min(ticks) < start
                )
                yield dict(
                    **common,
                    task="target",
                    group=ability,
                    loop=tick,
                    label=source_type(target),
                    before=before,
                    context=last_target.get(ability, "none"),
                )
            for event in window:
                if event[3] == "unit" and event[4]:
                    last_target[event[1]] = source_type(event[4])
            previous = label


def cohorts(index):
    """Deduplicate by both production histories before splitting whole matches."""
    by_game = defaultdict(dict)
    for g in index["pro"]["games"]:
        by_game[g["key"]][g["side"]] = g
    seen = set()
    # Prefer newer copies if a replay appears twice with different metadata.
    for key, pair in sorted(
        by_game.items(), key=lambda it: -max(g["year"] for g in it[1].values())
    ):
        if set(pair) != {1, 2} or min(g["year"] for g in pair.values()) < 2024:
            continue
        signature = json.dumps(
            sorted(json.dumps(g["seen"], sort_keys=True) for g in pair.values())
        )
        digest = hashlib.sha256(signature.encode()).hexdigest()
        if digest in seen:
            continue
        seen.add(digest)
        split = (
            "recent"
            if max(g["year"] for g in pair.values()) >= 2025
            else ("heldout" if int(digest, 16) % 5 == 0 else "train")
        )
        for side, game in pair.items():
            yield split, game, pair[3 - side]
    for game in index["games"]:
        if game["key"] not in seen:
            seen.add(game["key"])
            yield "bot", game, game.get("attacks")


def keys(row):
    base = row["task"] + "|" + row["group"]
    matchup = base + "|" + row["matchup"]
    return base, matchup, matchup + "|" + row["context"]


def fit(rows):
    counts = defaultdict(Counter)
    for row in rows:
        if row["task"] == "followup":
            continue
        for k in keys(row):
            counts[k][row["label"]] += 1
    return dict(counts)


def predict(model, row, baseline=False):
    """Smooth context counts toward matchup counts and then the overall prior."""
    base, race, context = keys(row)
    counts = model.get(base)
    if not counts:
        return {}
    p = {k: v / sum(counts.values()) for k, v in sorted(counts.items())}
    for key, strength in ((race, 12), (context, 8)):
        c = model.get(key, {})
        total = sum(c.values()) + strength
        p = {k: (value * strength + c.get(k, 0)) / total for k, value in p.items()}
        if baseline:
            return p
    # Production is a soft prior only. A new unit could appear during the window.
    if row["task"] == "target" and any(k in row["before"] for k in p):
        adjusted = {k: v if k in row["before"] else v * 0.1 for k, v in p.items()}
        total = sum(adjusted.values())
        p = {k: v / total for k, v in adjusted.items()}
    return p


def evaluate(model, rows):
    scores = defaultdict(Counter)
    games = defaultdict(set)
    examples = {}
    for row in rows:
        if row["task"] == "followup":
            continue
        p = predict(model, row)
        baseline = predict(model, row, True)
        label = row["label"]
        name = row["task"] + "/" + row["group"]
        if row["task"] == "choice" and label != QUIET:
            active = scores["given_listed_order"]
            games["given_listed_order"].add(row["game"])
            active["n"] += 1
            for tag, values in [("", p), ("baseline_", baseline)]:
                ranked = [k for k in values if k != QUIET]
                if ranked:
                    active[tag + "accuracy"] += int(
                        max(ranked, key=values.get) == label
                    )
        for key in (row["task"], name):
            if not p:
                scores[key]["unsupported"] += 1
                continue
            games[key].add(row["game"])
            scores[key]["n"] += 1
            scores[key]["unseen"] += int(label not in p)
            for tag, values in [("", p), ("baseline_", baseline)]:
                scores[key][tag + "accuracy"] += int(
                    max(values, key=values.get) == label
                )
                scores[key][tag + "brier"] += (
                    1 - 2 * values.get(label, 0) + sum(v * v for v in values.values())
                )
        if p and label != QUIET and name not in examples:
            examples[name] = {**row, "predicted": max(p, key=p.get), "probabilities": p}
    result = {}
    for name, counts in scores.items():
        result[name] = dict(counts, games=len(games[name]))
        for key in counts:
            if key.endswith(("accuracy", "brier")):
                result[name][key] /= counts["n"]
    return result, examples


def summarize(rows):
    results = defaultdict(Counter)
    for r in rows:
        key = "/".join((r["task"], r["group"], r["matchup"]))
        counts = results[key]
        if r["task"] == "followup":
            if r["kills"] is not None:
                counts["full_intervals"] += 1
                counts["with_caster_last_hit"] += int(r["kills"] > 0)
                counts["caster_last_hits"] += r["kills"]
        else:
            counts[r["label"]] += 1
    return dict(results)


def train(index, output):
    partitions = defaultdict(list)
    ids = defaultdict(set)
    for split, game, own in cohorts(index):
        rows = list(samples(game, own))
        if rows:
            ids[split].add(game["key"] if split != "bot" else str(game["id"]))
            partitions[split].extend(rows)
    if not partitions["train"] or not partitions["heldout"]:
        raise ValueError("Need disjoint training and held-out tournament games")
    model = fit(partitions["train"])
    output.mkdir(parents=True, exist_ok=True)

    def save(name, data):
        (output / name).write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")

    save("weights.json", model)
    save("games.json", {k: sorted(v) for k, v in ids.items()})
    scores = {}
    for split, rows in partitions.items():
        save(split + "-counts.json", summarize(rows))
        if split != "train":
            scores[split], examples = evaluate(model, rows)
            save(split + "-examples.json", examples)
    save("evaluation.json", scores)
    return scores


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    raw = args.index.read_bytes()
    index = json.loads(raw)
    digest = hashlib.sha256(raw).hexdigest()
    del raw
    scores = train(index, args.output)
    (args.output / "input.sha256").write_text(f"{digest}  {args.index.resolve()}\n")
    print(shlex.join([sys.executable, "-B", *sys.argv]))
    for split, report in scores.items():
        print(split, report.get("choice"), report.get("target"))
