"""Branch at the first disagreement between a risk model and missing health."""

import argparse
import json
import tempfile
from pathlib import Path
from types import SimpleNamespace

from branch_drill import MAP, STEP
from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from rally_drill import END, trial
from rally_results import before, inputs, outcome, validate
from risk_drills import features
from support_risk import WINDOW, risk
from target_context import catalog
from volley_controller import ScheduledGuards


def select(mu, base, names, model, weights):
    frames = base["frames"]
    for t in range(16, END - WINDOW + 1, STEP):
        frame = frames[str(t)]
        live = [k for k in base["line"] if str(k) in frame]
        if len(live) < 2:
            break
        damage = {}
        for k in live:
            cap = frames["0"][str(k)][0]
            hp = frame[str(k)][0]
            prior = frames[str(t - 16)][str(k)][0]
            damage[k] = (max(0, 1 - hp / cap), max(0, prior - hp) / cap)
        if not any(v[0] > 0 for v in damage.values()):
            continue
        rows = inputs(mu, base, t, names, with_support=True)
        if not all(r[2][4] for r in rows):
            continue
        probs = risk(model, rows)
        ranking = {
            k: sum(x * w for x, w in zip(features(p, damage[k]), weights, strict=True))
            for k, p in zip(live, probs, strict=True)
        }
        wounded = max(live, key=lambda k: damage[k][0])
        danger = max(live, key=ranking.get)
        if wounded != danger:
            return {
                "tick": t,
                "wounded": wounded,
                "risk": danger,
                "damage": damage,
                "logits": ranking,
            }
    return None


def check(base, row, t):
    if (
        base["prefix"] != row["prefix"]
        or before(base, t) != before(row, t)
        or any(
            base["frames"][str(k)] != row["frames"][str(k)]
            for k in range(0, t + STEP, STEP)
        )
    ):
        raise ValueError("different state before pull")


def play(rpc, config, folder, base, choice):
    rows = {}
    t = choice["tick"]
    for arm in ("wounded", "risk", "risk", "wounded"):
        guard = ScheduledGuards(config.dispatcher.resolve(), folder, config.caps)
        try:
            new = trial(rpc, config, guard, "hold", bool(rows), pull=(t, choice[arm]))
        finally:
            guard.close()
        row = json.loads(json.dumps(new))
        check(base, row, t)
        if rows.setdefault(arm, row) != row:
            raise ValueError("pull did not reproduce")
    return rows


def run(args):
    ref = json.loads(args.capture.read_bytes())
    case = ref["case"]
    validate(ref["trials"], case["delay"], case.get("return_after", "joined"))
    config = SimpleNamespace(dispatcher=args.dispatcher, **case)
    if (
        ref["build"] != BUILD
        or case["map"] != MAP
        or ref["map_sha256"] != sha256(args.home / "Maps" / MAP)
        or ref["dispatcher_sha256"] != sha256(args.dispatcher)
        or ref["data_sha256"] != sha256(args.data)
    ):
        raise ValueError("changed inputs")
    model = json.loads(args.model.read_bytes())
    calibration = json.loads(args.calibration.read_bytes())
    if not model["allies"] or calibration["models"][1] != sha256(args.model):
        raise ValueError("calibration does not match risk model")
    weights = calibration["calibration"]["weights"]["combined"]
    base = ref["trials"]["hold"]
    choices = select(case["matchup"], base, catalog(args.data)[0], model, weights)
    result = {
        "case": case,
        "choice": choices,
        "hashes": {
            k: sha256(getattr(args, k))
            for k in ("model", "calibration", "capture", "dispatcher")
        },
    }
    if choices:
        with (
            tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
            client(args.home.resolve(), tmp) as rpc,
        ):
            rows = play(rpc, config, Path(tmp), base, choices)
            if sha256(Path(tmp) / "data.pb") != ref["data_sha256"]:
                raise ValueError("unit catalog changed")
        result["trials"] = rows
        result["outcomes"] = {
            arm: outcome(row) for arm, row in {"hold": base, **rows}.items()
        }
    save(args.output, json.dumps(result))


if __name__ == "__main__":
    import torch

    p = argparse.ArgumentParser(description=__doc__)
    for name in (
        "home",
        "dispatcher",
        "data",
        "model",
        "calibration",
        "capture",
        "output",
    ):
        p.add_argument(name, type=Path)
    torch.set_num_threads(1)
    run(p.parse_args())
