"""Exercise Rust command caps with captured entry-drill observations, offline."""

import argparse
import json
import shutil
from itertools import islice
from pathlib import Path
from tempfile import TemporaryDirectory

from native_opening import sha256
from rust_dispatch import dispatch
from s2clientprotocol import error_pb2, raw_pb2, sc2api_pb2

MOVE = 16
BURST_LOOPS = 112
MINUTE_LOOPS = 1344
CONTROL = (540, 260, 900)
LIMITS = {
    "apm": ((1, 260, 900), MINUTE_LOOPS),
    "epm": ((540, 1, 900), MINUTE_LOOPS),
    "burst": ((540, 260, 12), BURST_LOOPS),
}
SAMPLE_FRAMES = 64


def read_json(path):
    return json.loads(path.read_bytes())


def observation(frames, tick):
    frame = sc2api_pb2.Response.FromString((frames / f"{tick}.pb").read_bytes())
    if (
        not frame.HasField("observation")
        or frame.observation.observation.game_loop != tick
    ):
        raise ValueError(f"invalid observation at loop {tick} in {frames}")
    return frame


def wire_moves(frames, ticks, sent):
    # Prefer an actor that the packaged bot actually selected in the fight.
    selected = {
        tag for orders in sent.values() for order in orders for tag in order["units"]
    }
    catalog = sc2api_pb2.Response.FromString((frames / "data.pb").read_bytes())
    mobile = {unit.unit_id for unit in catalog.data.units if unit.movement_speed > 0}
    for tick in ticks:
        frame = observation(frames, tick)
        actor = next(
            (
                u
                for u in frame.observation.observation.raw_data.units
                if u.alliance == raw_pb2.Self
                and u.tag in selected
                and u.unit_type in mobile
                and u.health > 0
            ),
            None,
        )
        if actor is not None:
            yield (
                tick,
                {
                    "ability": MOVE,
                    "units": [actor.tag],
                    "point": True,
                    "x": actor.pos.x,
                    "y": actor.pos.y,
                },
            )


def rolling_admissions(ticks, window):
    """Expected admissions when one event fits and each proposal costs one."""
    admitted = []
    for tick in ticks:
        if not admitted or tick - admitted[-1] >= window:
            admitted.append(tick)
    return admitted


def drive(binary, frames, caps, proposals):
    admitted = []
    with dispatch(binary, frames, caps) as runtime:
        for tick, order in proposals:
            actions = runtime.plan(tick, [], [order])
            if actions:
                if len(actions) != 1 or actions[0]["units"] != order["units"]:
                    raise RuntimeError(
                        f"unexpected admission at loop {tick} under {caps}"
                    )
                admitted.append(tick)
                runtime.acknowledge(
                    sc2api_pb2.Response(
                        id=tick,
                        action=sc2api_pb2.ResponseAction(result=[error_pb2.Success]),
                    )
                )
    return admitted


def compare(binary, frames, proposals):
    ticks = [tick for tick, _ in proposals]
    expected = {"control": ticks}
    admitted = {"control": drive(binary, frames, CONTROL, proposals)}
    for name, (caps, window) in LIMITS.items():
        expected[name] = rolling_admissions(ticks, window)
        admitted[name] = drive(binary, frames, caps, proposals)
    if admitted != expected:
        raise RuntimeError(
            f"{frames} with input loops {ticks}: expected {expected}, got {admitted}"
        )
    return admitted


def expiry_check(binary, frames, proposal):
    # Entry drills can end before an entire minute has passed. Use the same
    # observation at exact boundary loops to isolate replenishment from combat.
    tick, order = proposal
    offsets = (0, BURST_LOOPS - 1, BURST_LOOPS, MINUTE_LOOPS - 1, MINUTE_LOOPS)
    with TemporaryDirectory(prefix="entry-budget-") as work:
        boundary = Path(work)
        for name in ("data.pb", "info.pb"):
            shutil.copyfile(frames / name, boundary / name)
        frame = observation(frames, tick)
        for offset in offsets:
            frame.observation.observation.game_loop = tick + offset
            (boundary / f"{tick + offset}.pb").write_bytes(frame.SerializeToString())
        checked = compare(
            binary, boundary, [(tick + offset, order) for offset in offsets]
        )
    return {name: [loop - tick for loop in loops] for name, loops in checked.items()}


def arm(binary, directory, scenario):
    (capture,) = directory.glob("replays/*.inputs-*/contacts.json")
    (game,) = read_json(capture)["games"]
    if game["name"] != scenario or game["side"] != 1:
        raise ValueError(f"wrong player-one capture at {capture}")
    ticks = game["wire_ticks"]
    if ticks != sorted(set(ticks)) or game["start"] not in ticks:
        raise ValueError(f"invalid wire loops in {capture}")
    frames = capture.parent / game["mid"]
    sent = read_json(frames / "sent.json")
    active_ticks = [tick for tick in ticks if tick >= game["start"]]
    proposals = list(islice(wire_moves(frames, active_ticks, sent), SAMPLE_FRAMES))
    if len(proposals) < 2:
        raise ValueError(f"too few observations with a recorded actor in {capture}")
    return {
        "replay_sha256": game["sha"],
        "proposed_wire_loops": [tick for tick, _ in proposals],
        "wire_admissions": compare(binary, frames, proposals),
        "expiry_admission_offsets": expiry_check(binary, frames, proposals[0]),
    }


def run(binary, batch):
    scenarios = read_json(batch / "scenarios.json")["scenarios"]
    names = [case["id"] for case in scenarios]
    if not names or len(names) != len(set(names)):
        raise ValueError(f"empty or duplicate scenario list in {batch}")
    return {
        "dispatch_sha256": sha256(binary),
        "source": "captured observations with synthetic Move proposals and success acknowledgements",
        "caps": {
            "control": CONTROL,
            **{name: caps for name, (caps, _) in LIMITS.items()},
        },
        "scenarios": {
            name: {
                side: arm(binary, batch / name / side, name)
                for side in ("previous", "candidate")
            }
            for name in names
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "batch", type=Path, help="entry-drill batch directory with both arms"
    )
    parser.add_argument(
        "--dispatch", type=Path, required=True, help="matching Rust dispatch binary"
    )
    args = parser.parse_args()
    print(json.dumps(run(args.dispatch.resolve(), args.batch), indent=2))


if __name__ == "__main__":
    main()
