"""Score frozen construction, order and arrival forecasts on local SC2 trials."""

import argparse
import hashlib
import itertools
import json
from pathlib import Path

from play_review import parse, save
from pro_advisor import (
    ACTIONS,
    STEP,
    condition,
    deduplicate,
    label,
    reference_rates,
    samples,
)


def predict(model, rows):
    import torch
    from torch.nn.functional import linear

    x = torch.tensor(
        [[row["features"].get(key, 0) for key in model["features"]] for row in rows],
        dtype=torch.float32,
    )
    w = {k: torch.tensor(v) for k, v in model["weights"].items()}
    hidden = linear(
        x.log1p() / torch.tensor(model["scale"]), w["0.weight"], w["0.bias"]
    ).relu()
    return linear(hidden, w["3.weight"], w["3.bias"]).sigmoid().tolist()


def attack_target(frame, actor):
    """Resolve a scored direct attack for review only, at issue time."""
    target = next(
        (
            cmd["target"]
            for cmd in frame.get("commands", ())
            if cmd.get("code") == 1
            and cmd.get("ability") in (23, 3674)
            and cmd.get("target")
            and any((tag & 0xFFFFFFFF) == actor for tag in cmd["tags"])
        ),
        None,
    )
    if target is None:
        return None
    return next((u[2] for u in frame.get("units", ()) if u[0] == target), None)


def movement(path, run, model, *, observed=False, until=None):
    """Score accepted orders with replay samples or full drill observations."""
    from map_orders import drill
    from motion_advisor import contact_matches, example, grouped_metrics, infer, metrics

    digest = run["replay_sha256"]
    if digest in model["train_games"]:
        raise ValueError(f"Training replay in drill set {path}")
    frames = run.get("study", {}).get("frames", [])
    if (
        not frames
        or frames[0]["tick"] > 4
        or frames[-1]["tick"] != run["end_tick"]
        or any(b["tick"] - a["tick"] != 4 for a, b in itertools.pairwise(frames))
    ):
        raise ValueError(f"Capture the whole trial with --study-from 4 in {path}")
    rows, review = [], []
    for record, vector in drill(
        path,
        with_motion=True,
        run=run,
        observed=observed,
        spawn_only=model.get("spawn_only", False),
        with_support=bool(model.get("support")),
        with_history=bool(model.get("history")),
    ):
        sample = example(
            "drill", digest, record, vector, contact=model.get("contact", False)
        )
        if until is not None:
            # The two heads require different amounts of future observation.
            order = sample[4] if record[3] + 90 <= until else None
            arrival = sample[5] if record[3] + 240 <= until else None
            sample = (*sample[:4], order, arrival)
        if sample[4:] == (None, None):
            continue
        rows.append(sample)
        review.append(
            {
                "tick": record[3],
                "tag": record[5],
                "unit": record[1],
                "zone": record[-1]["location"],
                "previous": record[7],
                "prior_goal": record[8],
                "destination": record[-1].get("destination"),
                "movement": record[-1].get("movement"),
                "order_tick": record[6],
                "order": sample[4],
                "arrival": sample[5],
            }
        )
    if not rows:
        return {"samples": [], "scores": None}
    predicted, probabilities = infer(model, rows)
    by_tick = {frame["tick"]: frame for frame in frames}
    for item, (order, arrival) in zip(review, predicted, strict=True):
        if item["order"] == "target":
            item["target_type"] = attack_target(
                by_tick[item["order_tick"]], item["tag"]
            )
        item.update(predicted_order=order, predicted_arrival=arrival)
    result = {"samples": review, "scores": metrics(rows, predicted, probabilities)}
    result["by_unit"] = grouped_metrics(rows, predicted, probabilities, field=1)
    if "contact_counts" in model:
        result["contacts"] = contact_matches(rows, model["contact_counts"])
    return result


def player_run(capture, digest):
    """Read standalone trials or the host view of a native duel."""
    host = capture.get("host", capture)
    if host["replay_sha256"] != digest or capture["replay_sha256"] != digest:
        raise ValueError("Replay mismatch")
    if host is not capture:
        guest = capture["guest"]
        if (
            guest["replay_sha256"] != digest
            or guest["player_id"] != 3 - host["player_id"]
            or guest["race"] != host["opponent"]
        ):
            raise ValueError("Mismatched duel participants")
    return host


def score(folder, paths, motion=None, *, until=None, observed=False):
    from native_opening import sha256

    network = json.loads(motion.read_bytes()) if motion else None
    seen = set()
    raw = (folder / "weights.json").read_bytes()
    model = json.loads(raw)
    if model["actions"] != list(ACTIONS):
        raise ValueError("Model action schema changed")
    training, _ = deduplicate(
        *(
            json.loads((folder / (k + ".json")).read_bytes())
            for k in ("train", "validation")
        )
    )
    baseline = reference_rates(training)
    games = []
    for path in paths:
        run = json.loads(path.read_bytes())
        replay = path.with_suffix(".SC2Replay")
        digest = hashlib.sha256(replay.read_bytes()).hexdigest()
        try:
            run = player_run(run, digest)
        except ValueError as e:
            raise ValueError(f"{e} {path}") from e
        if digest in seen:
            raise ValueError(f"Duplicate replay {path}")
        seen.add(digest)
        rows = [
            r
            for r in samples(parse(replay), run["player_id"], digest)
            if condition(r) in baseline and (until is None or r["tick"] + STEP <= until)
        ]
        if not rows and network is None:
            raise ValueError(f"No comparable opening in {path}")
        pred = predict(model, rows) if rows else []

        def brier(probs, rows=rows):
            errors = [
                (v - (a in label(r))) ** 2
                for r, p in zip(rows, probs, strict=True)
                for a, v in zip(ACTIONS, p, strict=True)
            ]
            return sum(errors) / len(errors) if errors else None

        games.append(
            {
                "path": str(path),
                "matchup": run["race"][0] + "v" + run["opponent"][0],
                "replay": digest,
                "windows": len(rows),
                "model": brier(pred),
                "baseline": brier([baseline[condition(r)] for r in rows]),
                "used": run["checkpoints"][-1]["used"],
                "tick": run["checkpoints"][-1]["tick"],
            }
        )
        if network is not None:
            games[-1]["motion"] = movement(
                path, run, network, observed=observed, until=until
            )
    report = {"weights": hashlib.sha256(raw).hexdigest(), "games": games}
    if motion:
        report["observed"] = observed
        report["motion_weights"] = sha256(motion)
    return report


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("folder", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("trials", type=Path, nargs="+")
    p.add_argument(
        "--motion", type=Path, help="Frozen pro motion weights for full study captures"
    )
    p.add_argument(
        "--observed",
        action="store_true",
        help="Use player study positions for motion forecasts",
    )
    args = p.parse_args()
    if args.observed and not args.motion:
        p.error("--observed requires --motion")
    save(
        args.out,
        json.dumps(
            score(args.folder, args.trials, args.motion, observed=args.observed),
            indent=2,
        ),
    )
