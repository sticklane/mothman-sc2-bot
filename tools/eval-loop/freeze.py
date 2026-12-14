"""Content-addressed arena snapshots. Ignore old bytecode and development artifacts."""

import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path

from loop import HOME, digest, sha

ARENA = HOME.parent
REPO = Path.home() / "repos/mothman-sc2-bot"
ROOT = ARENA / "snapshots/eval-loop"
BASE = HOME / "runtime/base-ec090125"
PARTS = [
    "bots",
    "builds",
    "compiler",
    "config.json",
    "data",
    "info.rkt",
    "ladder",
    "lib",
    "main.rkt",
    "run.py",
    "sc-bot",
    "scripts",
    "sim",
    "tools",
]


def daemon(root):
    spec = importlib.util.spec_from_file_location(
        "eval_native", root / "tools/continuous-eval-daemon.py"
    )
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def index(root, base=False):
    result = {}
    for part in PARTS:
        p = root / part
        for f in p.rglob("*") if p.is_dir() else [p]:
            rel = f.relative_to(root)
            if {"compiled", "__pycache__"} & set(rel.parts):
                continue
            if f.is_symlink():
                raise ValueError(str(f))
            if (
                f.is_file()
                and f.name != "racket_native_match_telemetry.jsonl"
                and (
                    base
                    or not (part == "ladder" and f.suffix == ".zip" and f.parent == p)
                )
            ):
                result[str(rel)] = sha(f)
    return result


def freeze(root, base=False):
    native = daemon(BASE)
    files = index(root, base)
    key = ("ec090125-" if base else "candidate-") + digest(files)[:20]
    dest = ROOT / key
    if dest.is_dir():
        return dest
    ROOT.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        stage = Path(tmp)
        for name in PARTS:
            if (root / name).exists():
                native._copy_entry_cow(root / name, stage / name)
        native._prune_snapshot_exclusions(stage, prune_zo=True)
        (stage / "data/racket_native_match_telemetry.jsonl").unlink(missing_ok=True)
        if not base:
            for p in (stage / "ladder").glob("*.zip"):
                p.unlink()
        if index(stage, base) != files or index(root, base) != files:
            raise RuntimeError("source changed during copy")
        (stage / ".snapshot_meta.json").write_text(
            json.dumps(
                {
                    "rev_id": key,
                    "commit_id": "ec090125" if base else None,
                    "source_sha256": digest(files),
                }
            )
        )
        (stage / "identity.json").write_text(json.dumps(files, sort_keys=True))
        os.rename(stage, dest)
    return dest


if __name__ == "__main__":
    print(freeze(BASE, True))
    print(freeze(REPO))
