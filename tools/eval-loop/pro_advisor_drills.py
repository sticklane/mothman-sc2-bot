"""Score frozen construction forecasts against a local trial and its controls."""

import argparse
import hashlib
import json
from pathlib import Path

from play_review import parse, save
from pro_advisor import ACTIONS, condition, deduplicate, label, reference_rates, samples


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


def score(folder, paths):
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
        if run["replay_sha256"] != digest:
            raise ValueError(f"Replay mismatch {path}")
        rows = [
            r
            for r in samples(parse(replay), run["player_id"], digest)
            if condition(r) in baseline
        ]
        if not rows:
            raise ValueError(f"No comparable opening in {path}")
        pred = predict(model, rows)

        def brier(probs, rows=rows):
            errors = [
                (v - (a in label(r))) ** 2
                for r, p in zip(rows, probs, strict=True)
                for a, v in zip(ACTIONS, p, strict=True)
            ]
            return sum(errors) / len(errors)

        games.append(
            {
                "path": str(path),
                "replay": digest,
                "windows": len(rows),
                "model": brier(pred),
                "baseline": brier([baseline[condition(r)] for r in rows]),
                "used": run["checkpoints"][-1]["used"],
                "tick": run["checkpoints"][-1]["tick"],
            }
        )
    return {"weights": hashlib.sha256(raw).hexdigest(), "games": games}


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("folder", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("trials", type=Path, nargs="+")
    args = p.parse_args()
    save(args.out, json.dumps(score(args.folder, args.trials), indent=2))
