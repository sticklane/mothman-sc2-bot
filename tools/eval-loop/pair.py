"""One isolated, reproducible pair of simulator or arena runs."""

import json
import re
import subprocess
import sys
import time
from pathlib import Path

from breadth import breadth
from freeze import ARENA, index
from loop import HOME, compare, digest, read, require


def save(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")
    tmp.replace(path)


def invoke(*args):
    print(time.ctime(), *args, flush=True)
    subprocess.run(
        [sys.executable, "-B", str(HOME / args[0]), *map(str, args[1:])], check=True
    )


def sim(lane, snap, out):
    from sim_worker import simulate

    text = (snap / "lib/headless-macro-sim.rkt").read_text()
    scripts = re.search(r"\(define CANONICAL-MACRO-SIM-SCRIPTS\s+'\(([^)]+)\)", text)[
        1
    ].split()
    return simulate(
        snap,
        out,
        lane,
        episodes=["all"],
        races=list("PTZ"),
        scripts=scripts,
        workers=2,
        timeout=900,
    )


def delta(lane, a, b):
    if a["selection"] != b["selection"]:
        raise ValueError("different sim suites")
    if lane == "histogram":
        x, y = a["summary"], b["summary"]
        if (
            sorted(x["episodes"]) != sorted(y["episodes"])
            or x["terrain_profile"] != y["terrain_profile"]
        ):
            raise ValueError("different episode sets or terrain")
        return {
            "episodes": x["episodes_count"],
            "baseline": x["axes"],
            "candidate": y["axes"],
        }

    def failed(r):
        return sorted(
            (t["race"], t["script"]) for t in r["trajectories"] if not t["passed"]
        )

    x, y = map(failed, (a, b))
    return {
        "trajectories": a["trajectories_run"],
        "baseline_failed": len(x),
        "candidate_failed": len(y),
        "regressions": [k for k in y if k not in x],
        "recoveries": [k for k in x if k not in y],
    }


def sims(lane, snaps, out):
    results = []
    for name, snap in snaps:
        print(time.ctime(), lane, name, snap, flush=True)
        dest = out / name
        result = sim(lane, snap, dest)
        if lane == "macro":
            result.update(read(dest / result["artifacts"]["raw"]))
        results.append(result)
    save(out / "comparison.json", delta(lane, *results))


def make_plan(base, candidate, out, n):
    from loop import plan

    a, b = [read(p / "identity.json") for p in [base, candidate]]
    paths = sorted(
        k
        for k in a.keys() | b.keys()
        if a.get(k) != b.get(k) and not k.endswith(".zip")
    )
    docs = plan(
        candidate,
        ARENA,
        paths,
        n,
        read(HOME / "policy.json"),
        read(HOME / "incidents.json"),
    )
    out.mkdir(parents=True, exist_ok=True)
    breadth(candidate, out)
    (out / "drills.json").replace(out / "shards.json")
    for k, v in docs.items():
        save(out / (k + ".json"), v)
    for lane in ["screen", "confirm", "attack", "defense", "external"]:
        path = out / (lane + ".json")
        rows = read(path)["matches"]
        for r in rows:
            r["p1_mode"] = "source"
        save(path, {"matches": rows})


def chunk(rows, n, size=4):
    start = n * size % len(rows)
    return rows[start : start + size]


def ladder_manifest(lane, plan, n, candidate):
    """Resolve map compatibility once, before either arm plays a game."""
    rows = read(plan / (lane + ".json"))["matches"]
    if lane != "screen":
        rows = chunk(rows, n, 3 if lane in ("attack", "defense") else 4)
    manifest = {"matches": rows}
    if lane not in ("screen", "attack", "external"):
        return manifest

    # A queued job can outlive the installed policy. Only use rules whose
    # content matches the policy hash recorded when the plan was built.
    details = read(plan / "details.json")
    policy = read(HOME / "policy.json")
    if digest(policy) != details["policy"]:
        policy = read(candidate / "tools/eval-loop/policy.json")
        require(digest(policy) == details["policy"], "cannot recover planned policy")
    rules = policy.get("map_replacements", {})
    changes = []
    for position, row in enumerate(rows, 1):
        opponent, original = row["opponent"], row["map"]
        replacement = rules.get(opponent, {}).get(original)
        if replacement is None:
            continue
        require(
            original in details["maps"] and replacement in details["maps"],
            "unknown fixture map",
        )
        require(
            opponent not in policy["confirmation_opponents"]
            and original not in policy["confirmation_maps"]
            and replacement not in policy["confirmation_maps"],
            "cannot substitute a reserved fixture",
        )
        row["map"] = replacement
        changes.append(
            {
                "index": position,
                "opponent": opponent,
                "from": original,
                "to": replacement,
            }
        )
    if changes:
        manifest["map_replacements"] = changes
    return manifest


def arena_pair(lane, snaps, out, n, plan, dry=False):
    base, cand = [s for _, s in snaps]
    drill = lane in ("target", "drill")
    if not dry:
        from compile_snapshot import compile_snapshot

        for s in [base, cand]:
            if not (s / ".ready").exists():
                compile_snapshot(s)
                (s / ".ready").touch()
            elif index(s, s == base) != read(s / "identity.json"):
                raise RuntimeError("snapshot input drift")
    paired = False
    if drill:
        args = ["--ids", plan / "drills.json"] if lane == "target" else ["--shard", n]
        args += [
            "--plan",
            plan / "shards.json",
            "--catalog",
            cand / "tools/arena-scenarios.json",
        ]
        # Both revisions use one frozen harness. Older plans still run as archived.
        runner = cand / "tools/sc2-tactics-arena.py"
        paired = "--duel-seed" in runner.read_text()
        if paired:
            seed = int(digest([lane, n, "sc2-duel"])[:8], 16) or 1
            args += ["--paired-runner", runner, "--duel-seed", seed]
        if dry:
            args += ["--plan-only"]
    else:
        save(out / "fixtures.json", ladder_manifest(lane, plan, n, cand))
        args = [out / "fixtures.json", "--baseline", base]
        if dry:
            args += ["--dry-run"]
    for name, snap in snaps:
        reference = (
            [
                "--paired-reference",
                out / "baseline" / ("arena.json" if drill else "summary.json"),
            ]
            if (not drill or paired) and not dry and name == "candidate"
            else []
        )
        invoke(
            "drill_worker.py" if drill else "ladder_worker.py",
            snap,
            out / name,
            *args,
            *reference,
        )
    if dry:
        return
    a, b = [out / name for name, _ in snaps]
    if drill:
        from tactics import summarize

        save(out / "comparison.json", summarize(b / "arena.json", a / "arena.json"))
        return
    x, y = a / "summary.json", b / "summary.json"
    left, right = read(x), read(y)
    for key in ("asset_pins", "effective_manifest_sha256", "baseline_zip_pins"):
        if left["ladder_worker"][key] != right["ladder_worker"][key]:
            raise ValueError("unmatched " + key)
    save(out / "comparison.json", compare(left, right, read(out / "fixtures.json")))
    try:
        invoke(
            "report.py",
            x,
            y,
            HOME / "inputs/reference.jsonl",
            out / "review",
            "--plan",
            out / "fixtures.json",
        )
        invoke("media.py", out / "review")
    except subprocess.CalledProcessError as exc:
        save(out / "report_error.json", {"error": str(exc)})


if __name__ == "__main__":
    lane, base, candidate, out, n, plan = sys.argv[1:7]
    snaps = [("baseline", Path(base)), ("candidate", Path(candidate))]
    if lane in ("macro", "histogram"):
        sims(lane, snaps, Path(out))
    else:
        arena_pair(lane, snaps, Path(out), int(n), Path(plan), "--dry-run" in sys.argv)
