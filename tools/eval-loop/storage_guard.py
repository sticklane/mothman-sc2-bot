"""Pause arena writers below 40 GiB free and resume them at 55 GiB."""

import argparse
import fcntl
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ARENA = Path.home() / "sc2-local-arena"
GIB = 1024**3
WRITERS = (
    "mothman-archive-vision.service",
    "mothman-air-contacts.service",
    "mothman-archive-pairs.service",
    "mothman-archive-review.service",
    "mothman-parallel-orders.service",
    "mothman-local-eval.service",
    "mothman-replay-review.service",
)


def systemctl(*args):
    return subprocess.check_output(
        ["systemctl", "--user", *args], text=True, timeout=10
    )


def save(path, state):
    pending = path.with_suffix(".tmp")
    pending.write_text(json.dumps(state) + "\n")
    pending.replace(path)


def reconcile(path, state):
    owned = state["owned"]
    failed = False
    for unit in WRITERS:
        if not state["paused"] and unit not in owned:
            continue
        try:
            output = systemctl(
                "show", "-p", "ActiveState,FreezerState,InvocationID", unit
            )
            props = dict(line.split("=", 1) for line in output.splitlines())
            run = props.get("InvocationID")
            active = run and props["ActiveState"] == "active"
            freezer = props.get("FreezerState")
            if unit in owned and (
                not active or owned[unit] != run or freezer == "running"
            ):
                del owned[unit]
                save(path, state)
            if state["paused"] and active and freezer == "running":
                systemctl("freeze", unit)
                owned[unit] = run
                save(path, state)
                print("Froze", unit, run)
            elif not state["paused"] and unit in owned and freezer == "frozen":
                systemctl("thaw", unit)
                del owned[unit]
                save(path, state)
                print("Thawed", unit, run)
        except subprocess.SubprocessError as error:
            print(unit, error, file=sys.stderr)
            failed = True
    return int(failed)


def check(root, condition=False):
    # The user runtime directory stays writable if the arena volume fills.
    root.mkdir(mode=0o700, exist_ok=True)
    path = root / "state.json"
    with (root / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = (
            json.loads(path.read_text())
            if path.exists()
            else {"paused": False, "owned": {}}
        )
        free = shutil.disk_usage(ARENA).free
        paused = free < (55 if state["paused"] else 40) * GIB
        if paused != state["paused"]:
            state["paused"] = paused
            save(path, state)
            print(f"Arena has {free / GIB:.2f} GiB free, paused={paused}")
        if condition:
            return int(paused)
        return reconcile(path, state)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--condition", action="store_true", help="Skip a scheduled job under pressure"
    )
    args = parser.parse_args()
    runtime = Path(os.environ["XDG_RUNTIME_DIR"]) / "mothman-storage-guard"
    sys.exit(check(runtime, args.condition))
