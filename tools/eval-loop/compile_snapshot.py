import sys
from pathlib import Path

from freeze import BASE, daemon, index
from loop import read


def compile_snapshot(p):
    native = daemon(BASE)
    if index(p, p.name.startswith("ec090125-")) != read(p / "identity.json"):
        raise RuntimeError("snapshot inputs changed")
    count = native.precompile_snapshot_bytecode(p, jobs=2)
    if not count:
        raise RuntimeError("no bytecode produced")
    print(p, count, flush=True)


if __name__ == "__main__":
    for arg in sys.argv[1:]:
        compile_snapshot(Path(arg).resolve())
