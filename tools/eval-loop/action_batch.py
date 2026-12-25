"""Run one frozen SC2 trial process per scenario, retaining all exclusions."""

import argparse
import json
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from action_study import collect
from play_review import save


def execute(args):
    cases = json.loads(args.manifest.read_bytes())
    output = args.output
    output.mkdir(parents=True, exist_ok=False)

    def launch(case):
        index, (key, source) = case
        path = output / f"{index}.json"
        catalog = isinstance(source, dict)
        cmd = [
            sys.executable,
            "-B",
            str(Path(__file__).with_name("action_drill.py")),
            str(args.home),
            str(args.manifest) if catalog else source,
            str(args.dispatch),
            str(path),
        ]
        if catalog:
            cmd.extend(["--composition", key])
        if args.two_step:
            cmd.append("--two-step")
        if args.controller:
            cmd.append("--controller")
        log = path.with_suffix(".log")
        with log.open("w") as stream:
            code = subprocess.run(
                cmd, check=False, stdout=stream, stderr=subprocess.STDOUT
            ).returncode
        reason = (
            log.read_text(errors="replace").strip().splitlines()[-1:] if code else []
        )
        print(index, code, *reason, flush=True)
        return key, {"file": path.name, "status": code, "reason": reason}

    with ThreadPoolExecutor(args.jobs) as pool:
        receipts = dict(pool.map(launch, enumerate(cases.items(), 1)))
    save(output / "receipts.json", json.dumps(receipts, indent=2))
    valid = [output / v["file"] for v in receipts.values() if not v["status"]]
    if not valid:
        raise RuntimeError("no usable SC2 trials")
    save(output / "examples.json", json.dumps(collect(valid), allow_nan=False))
    print(len(valid), "accepted of", len(cases))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("home", "dispatch", "manifest", "output"):
        p.add_argument(name, type=Path)
    p.add_argument("--jobs", type=int, choices=range(1, 13), default=4)
    p.add_argument("--two-step", action="store_true")
    p.add_argument("--controller", action="store_true")
    execute(p.parse_args())
