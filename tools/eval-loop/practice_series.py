"""Plan a fixed set of parallel defense pairs. Run only with --run."""

import argparse
import tempfile
from pathlib import Path

import parallel_practice as practice
from drill_worker import write_json
from loop import read


def execute(folder, commands):
    try:
        practice.run(folder, commands)
    except RuntimeError:
        # Keep both played games when the paired scorer rejects the comparison.
        # A missed spawn or failed worker must still stop the series.
        path = folder / "comparison.json"
        if not path.exists() or not any(r["delta"] is None for r in read(path)):
            raise


def series(
    arena, seeds, starts, baseline, candidate, harness, run=False, transfer=None
):
    checks = arena / "eval-loop/runtime/checks"
    checks.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix="practice-series-", dir=checks))
    print(root, flush=True)
    pairs = []
    planned = []
    for seed in seeds:
        for start in starts:
            folder, commands = practice.plan(
                arena, seed, baseline, candidate, harness, start, transfer
            )
            pairs.append({"seed": seed, "spawn": start, "folder": str(folder)})
            planned.append((folder, commands))
            print(seed, *start, folder, flush=True)
    write_json(root / "pairs.json", pairs)
    if run:
        for folder, commands in planned:
            execute(folder, commands)
    return root


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    for name in ("baseline", "candidate", "harness"):
        parser.add_argument("--" + name, required=True, help="frozen snapshot name")
    parser.add_argument("--seeds", type=int, nargs="+", required=True)
    parser.add_argument("--start", type=float, nargs=2, action="append", required=True)
    parser.add_argument("--run", action="store_true")
    parser.add_argument(
        "--transfer",
        choices=("Terran", "Zerg"),
        help="run a synthetic defense for this race",
    )
    args = parser.parse_args()
    series(
        args.arena.resolve(),
        args.seeds,
        args.start,
        args.baseline,
        args.candidate,
        args.harness,
        args.run,
        args.transfer,
    )


if __name__ == "__main__":
    main()
