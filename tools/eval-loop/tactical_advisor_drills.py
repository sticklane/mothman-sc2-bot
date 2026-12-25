"""Evaluate frozen pro forecasts on verified SC2 drill starts and later events."""

import argparse
import json
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from choice_contacts import decode
from clips import _streams
from drill_choices import actors, decision_loop, detail, front_end
from drill_comparison import unit
from drill_gallery import digest, save
from interactions import form
from pair_events import extract
from tactical_advisor import TASKS, WINDOW, predict, samples


def assess(clip, row, data, orders):
    """Keep the original tags and coordinates of each recorded front."""
    tick = decision_loop(row, clip["start"])
    fights = (row.get("concurrent") or {}).get("fights") or [None]
    starts = []
    owners = {}
    for i, f in enumerate(fights):
        points = []
        for side in (1, 2):
            _, team = actors(row, f, side, tick)
            if not team:
                points = []
                break
            for k, (name, x, y) in team.items():
                if k in owners:
                    return [], {"duplicate_tag": len(fights)}
                owners[k] = i
                points.append((k, name, side, x, y))
        starts.append(points)
    misses = Counter()
    decisions = []
    for i, (f, points) in enumerate(zip(fights, starts, strict=True)):
        end = front_end(row, f, clip["end"])
        if end < tick + WINDOW:
            misses["short"] += 1
            continue
        if not points:
            misses["missing_positions"] += 1
            continue
        units = data["units"]
        if any(
            k not in units
            or units[k][0] != side
            or unit(form(units[k], tick)) != name
            or units[k][1] > tick
            or (units[k][5] is not None and units[k][5] <= tick)
            for k, name, side, _, _ in points
        ):
            misses["tag_mismatch"] += 1
            continue
        frame = dict(data, positions=[(tick, k, x, y) for k, _, _, x, y in points])
        # A selection spanning fronts is ambiguous even if one front lacks labels.
        local = (
            None
            if orders is None
            else [
                a
                for a in orders
                if tick < a[0] <= tick + WINDOW
                and {owners[k] for k in a[2] if k in owners} == {i}
            ]
        )
        meta = {
            "replay": clip["sha"],
            "name": clip["name"],
            "front": i + 1,
            "fronts": len(fights),
        }
        rows = list(samples(frame, local, {1: meta}, end))
        if not rows:
            misses["no_ground_contact"] += 1
        decisions.extend(rows)
    return decisions, dict(misses)


def read(clip):
    path = Path(clip["replay"])
    count = max(1, len(clip["fronts"]))
    if not path.is_file() or not Path(clip["report"]).is_file():
        return [], {"missing_file": count}
    if digest(path) != clip["sha"]:
        raise ValueError("Replay digest changed: " + clip["name"])
    row = detail(clip)
    if (
        row.get("start_loop") is None
        or row.get("win_type") == "invalid_setup"
        or (row.get("concurrent") or {}).get("valid") is False
    ):
        return [], {"invalid_start": count}
    with _streams(path) as (archive, h, protocol):
        if h["m_elapsedGameLoops"] != clip["end"]:
            raise ValueError("Replay duration changed: " + clip["name"])
        tr = list(
            protocol.decode_replay_tracker_events(
                archive.read_file("replay.tracker.events")
            )
        )
        orders = decode(
            tr,
            protocol.decode_replay_game_events(archive.read_file("replay.game.events")),
            h["m_version"]["m_baseBuild"],
        )
    return assess(clip, row, extract(tr, [], scenario=True), orders)


def score(rows, weights):
    result = {}
    for task in TASKS:
        cases = [r for r in rows if task in r["y"]]
        if not cases:
            continue
        errs = [0.0, 0.0]
        predicted = 0.0
        for r in cases:
            probs = predict(weights, r["x"], task)
            predicted += probs[0]
            for i, p in enumerate(probs[:2]):
                errs[i] += (p - r["y"][task]) ** 2
        result[task] = {
            "labels": len(cases),
            "games": len({r["replay"] for r in cases}),
            "observed": sum(r["y"][task] for r in cases),
            "mean_prediction": predicted / len(cases),
            "brier": errs[0] / len(cases),
            "role_baseline": errs[1] / len(cases),
        }
    return result


def run(index, weights, output, jobs):
    frozen = digest(weights)
    model = json.loads(weights.read_bytes())
    clips = json.loads(index.read_bytes())["clips"]
    if len({c["sha"] for c in clips}) != len(clips):
        raise ValueError("Duplicate replay in gallery")
    coverage = Counter()
    misses = Counter()
    evidence = []
    with ProcessPoolExecutor(jobs) as pool:
        for clip, (rows, skipped) in zip(
            clips, pool.map(read, clips, chunksize=8), strict=True
        ):
            n = max(1, len(clip["fronts"]))
            eligible = len({r["front"] for r in rows})
            if n != eligible + sum(skipped.values()):
                raise ValueError("Front count mismatch: " + clip["name"])
            coverage.update(
                games=1,
                fronts=n,
                eligible_fronts=eligible,
                eligible_games=bool(eligible),
                multi_games=n > 1,
                concurrent_games=eligible > 1,
            )
            misses.update(skipped)
            for r in rows:
                r["concurrent"] = eligible > 1
                r["loss_probability"], r["role_baseline"], r["support_games"] = predict(
                    model, r["x"], "loss"
                )
            evidence.append(
                {
                    "sha": clip["sha"],
                    "name": clip["name"],
                    "skipped": skipped,
                    "rows": rows,
                }
            )
    if digest(weights) != frozen:
        raise ValueError("Weights changed during evaluation")
    rows = [r for e in evidence for r in e["rows"]]
    report = {
        "weights_sha256": frozen,
        "gallery_sha256": digest(index),
        "coverage": dict(coverage),
        "missing_fronts": dict(misses),
        "all": score(rows, model),
        "concurrent": score([r for r in rows if r["concurrent"]], model),
    }
    output.mkdir(parents=True, exist_ok=True)
    save(output / "evaluation.json", report)
    save(output / "evidence.json", evidence)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for arg in ("index", "weights", "output"):
        p.add_argument(arg, type=Path)
    p.add_argument("--jobs", type=int, default=3)
    args = p.parse_args()
    run(args.index, args.weights, args.output, args.jobs)
