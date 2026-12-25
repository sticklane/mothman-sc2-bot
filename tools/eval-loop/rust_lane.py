"""Select finite Rust comparisons without consuming the frozen Racket schedule."""

import sys
from pathlib import Path

from loop import digest, read, sha

# Same seeds as the real opening and approach studies. Check every profile
# against each opponent, including the race actually drawn by Random.
STARTS = (
    ("LeyLinesAIE_v3.SC2Map", "Terran", 5232806),
    ("TorchesAIE_v4.SC2Map", "Zerg", 5233450),
    ("MagannathaAIE_v2.SC2Map", "Protoss", 5228800),
)
ENTRY_BATCH = len(STARTS)
BATCHES = ENTRY_BATCH + 1


def plan(folder, project):
    pins = read(folder / "plan.json")
    tools = project / "tools"
    return {
        "plan": str(folder),
        "source": pins["source"],
        "revision": digest([pins, STARTS]),
        "entry_revision": digest(
            [
                sha(tools / path)
                for path in (
                    "sc2-tactics-arena.py",
                    "eval-loop/rust_entry.json",
                    "eval-loop/rust_entry.py",
                )
            ]
        ),
        "baseline": digest(pins["previous"]),
        "candidate": digest(pins["candidate"]),
        "batches": BATCHES,
    }


def choose(pool, state, now):
    if pool != "sc2":
        return None
    current = state["rust_practice"]
    job = state["jobs"].get("rust", {})
    if job.get("target") != current["revision"]:
        return "rust"
    if (
        job.get("count", 0) >= ENTRY_BATCH
        and job.get("entry_revision") != current["entry_revision"]
    ):
        return "rust"
    if job.get("retry", 0) > now or job.get("count", 0) >= current["batches"]:
        return None
    return "rust"


def prepare(state, job, path):
    current = state["rust_practice"]
    if job.get("target") != current["revision"]:
        job.clear()
    if job.get("count", 0) >= ENTRY_BATCH:
        job.update(count=ENTRY_BATCH, entry_revision=current["entry_revision"])
    worker = Path(current["project"]) / "tools/eval-loop/rust_practice.py"
    return (
        {**current, "number": job.get("count", 0)},
        [sys.executable, "-Bu", str(worker), str(path)],
    )
