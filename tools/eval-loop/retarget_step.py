"""Test a brief reload step and read enemy auto-acquisition from the opposing replay."""

import argparse
import json
import math
import tempfile
from pathlib import Path
from types import SimpleNamespace

from branch_drill import MAP, STEP
from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from rally_drill import point_order, trial
from risk_pull import check, select
from risk_pull_results import score
from support_risk import WINDOW
from target_context import catalog
from volley_controller import ScheduledGuards


def step_order(base, choice, distance):
    t, actor = choice["tick"], choice["risk"]
    frame = base["frames"][str(t)]
    origin = frame[str(actor)][2:4]
    enemies = [frame[str(k)][2:4] for k in base["foes"] if str(k) in frame]
    nearest = min(enemies, key=lambda p: math.dist(origin, p))
    length = math.dist(origin, nearest)
    if not length:
        raise ValueError("overlapping centers")
    dest = tuple(
        round(256 * (a + distance * (a - b) / length)) / 256
        for a, b in zip(origin, nearest, strict=True)
    )

    # The move lasts at most two observations. Resume as soon as the
    # weapon enters the guard controller's pre-aim interval.
    def act(now, units, orders):
        if now == t:
            orders.append(point_order([actor], 16, dest))
        elif now == t + delay and actor in units:
            orders.append(point_order([actor], 23, tuple(origin)))

    delay = STEP if frame[str(actor)][1] <= 5.5 + STEP else 2 * STEP
    return act


def opposing_view(home, folder, replay, row, tick):
    from s2clientprotocol import sc2api_pb2 as sc

    trace = {}
    with tempfile.TemporaryDirectory(dir=folder) as tmp, client(home, tmp) as rpc:
        req = sc.RequestStartReplay(
            replay_data=replay,
            map_data=(home / "Maps" / MAP).read_bytes(),
            observed_player_id=2,
            disable_fog=False,
            options=sc.InterfaceOptions(raw=True),
        )
        result = rpc(start_replay=req).start_replay
        if result.HasField("error"):
            raise ValueError(result.error_details)
        now = 0
        for at in range(tick, tick + WINDOW + 1, STEP):
            target = at + 2 * STEP
            rpc(step=sc.RequestStep(count=target - now))
            now = target
            obs = rpc(observation=sc.RequestObservation()).observation.observation
            if obs.game_loop != target:
                raise ValueError("replay clock drift")
            foes = {}
            for u in obs.raw_data.units:
                if u.owner != 2 or u.tag not in row["foes"]:
                    continue
                live = row["frames"][str(at)].get(str(u.tag))
                if live and live[2:4] != [u.pos.x, u.pos.y]:
                    raise ValueError("replay position mismatch")
                foes[u.tag] = u.orders[0].target_unit_tag if u.orders else 0
            if not trace and not foes:
                raise ValueError("missing opposing roster")
            trace[at] = foes
    return trace


def review(row, choice, trace):
    actor = choice["risk"]
    tick = choice["tick"]
    first = {k for k, tag in trace[tick].items() if tag == actor}
    team = set(row["line"] + row["reserve"]) - {actor}
    switched = set()
    shot = None
    distance = 0
    start = row["frames"][str(tick)][str(actor)]
    last = start
    for at in range(tick + STEP, tick + WINDOW + 1, STEP):
        u = row["frames"][str(at)].get(str(actor))
        if not u:
            break
        if at - tick <= 16:
            switched.update(k for k in first if trace[at].get(k) in team)
            distance = max(distance, math.dist(start[2:4], u[2:4]))
        if shot is None and u[1] > last[1]:
            shot = at - tick
        last = u
    return dict(
        score(row, choice),
        initial_attackers=sorted(first),
        switched=sorted(switched),
        next_shot=shot,
        displacement=distance,
    )


def run(args):
    from s2clientprotocol import sc2api_pb2 as sc

    ref = json.loads(args.capture.read_bytes())
    cfg = SimpleNamespace(**ref["case"])
    if (
        cfg.map != MAP
        or ref["build"] != BUILD
        or any(
            ref[key + "_sha256"] != sha256(path)
            for key, path in (
                ("map", args.home / "Maps" / MAP),
                ("dispatcher", args.dispatcher),
                ("data", args.data),
            )
        )
    ):
        raise ValueError("different reference inputs")
    calibration = json.loads(args.calibration.read_bytes())
    if calibration["models"][1] != sha256(args.model):
        raise ValueError("wrong risk weights")
    folder = args.output
    folder.mkdir(parents=True, exist_ok=False)
    trials = {}
    choice = select(
        cfg.matchup,
        ref["trials"]["hold"],
        catalog(args.data)[0],
        json.loads(args.model.read_bytes()),
        calibration["calibration"]["weights"]["combined"],
        on_reload=True,
    )
    if not choice:
        raise ValueError("no eligible step in reference")
    quiet = range(choice["tick"], choice["tick"] + 16)
    with tempfile.TemporaryDirectory(dir=folder) as tmp, client(args.home, tmp) as rpc:
        for arm in ("hold", "step", "step", "hold"):
            guard = ScheduledGuards(args.dispatcher, Path(tmp), cfg.caps)
            try:
                act = (
                    step_order(trials["hold"], choice, args.distance)
                    if arm == "step"
                    else None
                )
                row = trial(
                    rpc, cfg, guard, "hold", bool(trials), micro=act, quiet_enemy=quiet
                )
            finally:
                guard.close()
            row = json.loads(json.dumps(row))
            if sha256(Path(tmp) / "data.pb") != ref["data_sha256"]:
                raise ValueError("catalog changed")
            if arm in trials:
                if row != trials[arm]:
                    raise ValueError("non-reproducible trial")
                continue
            trials[arm] = row
            replay = rpc(save_replay=sc.RequestSaveReplay()).save_replay.data
            (folder / (arm + ".SC2Replay")).write_bytes(replay)
            check(ref["trials"]["hold"], row, choice["tick"])
    result = {
        "case": ref["case"],
        "distance": args.distance,
        "choice": choice,
        "trials": trials,
        "scores": {},
        "hashes": {
            k: sha256(getattr(args, k))
            for k in ("model", "calibration", "capture", "dispatcher", "data")
        },
    }
    if choice:
        for arm, row in trials.items():
            replay = folder / (arm + ".SC2Replay")
            trace = opposing_view(
                args.home, folder, replay.read_bytes(), row, choice["tick"]
            )
            result["hashes"][arm] = sha256(replay)
            result["scores"][arm] = review(row, choice, trace)
            row["enemy_targets"] = trace
        if (
            trials["hold"]["enemy_targets"][choice["tick"]]
            != trials["step"]["enemy_targets"][choice["tick"]]
        ):
            raise ValueError("opposing orders differed before step")
    save(folder / "report.json", json.dumps(result))


if __name__ == "__main__":
    import torch

    parser = argparse.ArgumentParser(description=__doc__)
    for key in (
        "home",
        "dispatcher",
        "data",
        "model",
        "calibration",
        "capture",
        "output",
    ):
        parser.add_argument(key, type=Path)
    parser.add_argument("--distance", type=float, default=0.75)
    args = parser.parse_args()
    if not math.isfinite(args.distance) or args.distance <= 0:
        parser.error("expected positive finite distance")
    torch.set_num_threads(1)
    run(args)
