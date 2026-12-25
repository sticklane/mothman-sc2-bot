"""Run the Rust guard policy on every observation of the matched volley fixture."""

import argparse
import json
import subprocess
import tempfile
from contextlib import ExitStack
from pathlib import Path

from native_opening import sha256
from observe_workers import BUILD, client
from play_review import save
from volley_choice import options, play
from worker_choice import send


def translate(commands, tags):
    orders = []
    for c in commands:
        if (
            c["queued"]
            or c["ability"] not in (16, 23, 3674)
            or not c["units"]
            or not set(c["units"]) <= set(tags)
        ):
            raise ValueError("unsupported guard action")
        destination = c["target"] or (c["x"], c["y"])
        orders.append((c["units"], c["ability"], destination))
    return orders


def stage(rpc, folder, obs, first):
    from s2clientprotocol import sc2api_pb2 as sc

    if first:
        for name, resp in (
            ("data", rpc(data=sc.RequestData(unit_type_id=True, ability_id=True))),
            ("info", rpc(game_info=sc.RequestGameInfo())),
        ):
            (folder / (name + ".pb")).write_bytes(resp.SerializeToString())
    response = sc.Response(observation=sc.ResponseObservation(observation=obs))
    (folder / f"{obs.game_loop}.pb").write_bytes(response.SerializeToString())


class ScheduledGuards:
    """Keep a Rust runtime and its actual SC2 acknowledgements for one trial."""

    def __init__(self, binary, folder, caps):
        self.binary = binary
        self.folder = folder
        self.caps = caps
        self.intercept_banelings = False
        self.skip_duplicates = False
        self.stack = ExitStack()
        self.runtime = None
        self.log = []

    def __call__(self, rpc, obs, tags, *, orders=()):
        from rust_dispatch import dispatch
        from s2clientprotocol import sc2api_pb2 as sc

        stage(rpc, self.folder, obs, self.runtime is None)
        if self.runtime is None:
            self.runtime = self.stack.enter_context(
                dispatch(self.binary, self.folder, self.caps)
            )
        tick = obs.game_loop
        commands = self.runtime.plan(
            tick,
            tags,
            orders,
            intercept_banelings=self.intercept_banelings,
            skip_duplicates=self.skip_duplicates,
        )
        if commands:
            request = sc.Request.FromString(self.runtime.request_bytes)
            reply = rpc(id=request.id, action=request.action)
            self.runtime.acknowledge(reply)
            if self.runtime.summary()["rejected"]:
                raise RuntimeError(f"SC2 rejected a scheduled action at {tick}")
            self.log.append([tick, commands])
        return commands

    def close(self):
        self.stack.close()


class Guards:
    def __init__(self, binary, folder, ranged_volley):
        self.ranged_volley = ranged_volley
        self.intercept_banelings = False
        self.binary = binary
        self.folder = folder
        self.proc = None
        self.log = []

    def __call__(self, rpc, obs, tags):
        stage(rpc, self.folder, obs, self.proc is None)
        if self.proc is None:
            self.proc = subprocess.Popen(
                [self.binary, self.folder],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                text=True,
            )
        tick = obs.game_loop
        print(
            json.dumps(
                {
                    "tick": tick,
                    "tags": tags,
                    "ranged_volley": self.ranged_volley,
                    "intercept_banelings": self.intercept_banelings,
                }
            ),
            file=self.proc.stdin,
            flush=True,
        )
        commands = json.loads(self.proc.stdout.readline())
        if self.ranged_volley or self.intercept_banelings:
            flag = "ranged_volley" if self.ranged_volley else "intercept_banelings"
            if not isinstance(commands, dict) or commands.get(flag) is not True:
                raise RuntimeError(f"guard binary did not confirm {flag} policy")
            commands = commands["commands"]
        if commands:
            send(rpc, translate(commands, tags))
            self.log.append([tick, commands])

    def close(self):
        if self.proc:
            self.proc.stdin.close()
            self.proc.stdout.close()
            if self.proc.wait(timeout=10):
                raise RuntimeError("guard process failed")


def run(rpc, args, folder):
    trials = {}
    for name in ("before", "after", "after", "before"):
        guards = Guards(
            getattr(args, name).resolve(),
            folder,
            args.ranged_volley and name == "after",
        )
        try:
            result = play(rpc, args, "controller", bool(trials), guards)
        finally:
            guards.close()
        result["orders"] = guards.log
        if trials and any(
            result[k] != trials["before"][k] for k in ("prefix", "decision")
        ):
            raise ValueError("different states before first command")
        if trials.setdefault(name, result) != result:
            raise ValueError(f"{name} did not reproduce")
    return trials


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for field in ("home", "before", "after", "output"):
        p.add_argument(field, type=Path)
    options(p)
    p.add_argument(
        "--ranged-volley",
        action="store_true",
        help="enable ranged volley limits only in the after controller",
    )
    args = p.parse_args()
    hashes = {k: sha256(getattr(args, k)) for k in ("before", "after")}
    with (
        tempfile.TemporaryDirectory(dir=args.output.parent) as tmp,
        client(args.home.resolve(), tmp) as rpc,
    ):
        trials = run(rpc, args, Path(tmp))
    if hashes != {k: sha256(getattr(args, k)) for k in hashes}:
        raise ValueError("controller changed during trial")
    report = {
        "build": BUILD,
        "binaries": hashes,
        "map_sha256": sha256(args.home / "Maps" / args.map),
        "case": {k: v for k, v in vars(args).items() if not isinstance(v, Path)},
        "trials": trials,
    }
    save(args.output, json.dumps(report))
    for name, trial in trials.items():
        print(name, len(trial["orders"]), trial["result"])
