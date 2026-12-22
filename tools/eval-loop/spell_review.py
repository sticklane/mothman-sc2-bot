"""Attach each player's ability orders to the matchup review exactly once per replay."""

import argparse
import json
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from loss_sources import source_type
from play_review import encode, save
from spell_timeline import ability_catalog, cached
from volley_timing import inventory


def perspectives(data):
    """Compact only for the dashboard. Keep tags and exact selections in the cache."""
    sides = {
        side: {"commands": data["commands"], "events": [], "build": data.get("build")}
        for side in (1, 2)
    }
    catalog = ability_catalog(data.get("build") or 0)
    for event in data["events"]:
        side = event["side"]
        # A standalone tracker product or mode change may be one of many
        # effects of a group order. It is not an additional player command.
        if side not in sides or event.get("code") is None:
            continue
        target = event.get("target_side")
        relation = {0: "neutral", side: "ally", 3 - side: "enemy"}.get(target)
        x, y = event.get("point") or (None, None)
        casters = {source_type(c) for c in event.get("casters", {})}
        inferred = False
        # Pro selections can be lost after a partial control-group update.
        # Resolve the type only when this build and command admit a single
        # canonical issuer. Never invent a unit tag or a selection count.
        if not casters and (spec := catalog.get(tuple(event["code"]))):
            possible = {source_type(c) for c in spec.casters}
            if len(possible) == 1 and event["ability"] == spec.name:
                casters = possible
                inferred = True
        caster = next(iter(casters)) if len(casters) == 1 else "Unknown"
        sides[side]["events"].append([
            event["loop"], event["ability"], caster, event["target_kind"],
            event.get("target_type"), relation, x, y, event["evidence"],
            *(["ability"] if inferred else []),
        ])
    return sides


def read_job(job):
    key, path, cache, sha = job
    try:
        data = cached(path, cache, sha)
        return key, perspectives(data), data.get("error")
    except Exception as exc:
        return key, None, f"{type(exc).__name__} {exc}"


def attach(index, files, play, cache, workers=4):
    cache.mkdir(parents=True, exist_ok=True)
    references = {}
    if (play / "players.json").exists() and (play / "archive.sqlite").exists():
        references = {sha: path for sha, _, path in inventory(play) if path}
    groups = defaultdict(list)
    for row in index["games"]:
        groups[("bot", str(row["id"]))].append((row, int(row["key"].rsplit("-", 1)[1])))
    for row in index["pro"]["games"]:
        groups[("pro", row["key"])].append((row, row["side"]))
    coverage = {kind: {"total": 0, "decoded": 0} for kind in ("bot", "pro")}
    errors, jobs = [], []
    for key, rows in groups.items():
        kind, ident = key
        for row, _ in rows:
            # The previous index can supply a cached summary even if this decode failed.
            row.pop("spells", None)
            row.pop("enemy_spells", None)
        coverage[kind]["total"] += 1
        path = (references if kind == "pro" else files).get(ident)
        if path:
            jobs.append((key, path, cache, ident if kind == "pro" else None))
        else:
            errors.append([kind, ident, "Replay unavailable"])
    with ProcessPoolExecutor(max_workers=workers) as pool:
        for key, sides, error in pool.map(read_job, jobs, chunksize=4):
            kind, ident = key
            if not sides or not sides[1]["commands"] or error:
                errors.append([kind, ident, error or "No command stream"])
            if not sides:
                continue
            coverage[kind]["decoded"] += int(sides[1]["commands"])
            for row, side in groups[key]:
                row["spells"] = sides[side]
                row["enemy_spells"] = sides[3 - side]
    index["spell_coverage"] = {**coverage, "errors": errors}
    print("Ability command streams", coverage, flush=True)


def backfill(root, output, workers):
    """Recompute only spell evidence against an existing situation review."""
    data = json.loads((root / "situations/index.json").read_text())
    files = {}
    for folder in [root, *sorted(root.parent.glob(root.name + "-*"))]:
        for path in folder.glob("[0-9]*.SC2Replay"):
            files.setdefault(path.stem, path)
    attach(data, files, root.parent / "eval-loop/runtime/play", root / "spell-cache", workers)
    output.mkdir(parents=True, exist_ok=True)
    save(output / "index.json", encode(data))
    template = Path(__file__).with_name("production_review.html").read_text()
    save(output / "index.html", template.replace("/*DATA*/", encode(data)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--workers", type=int, default=4)
    args = parser.parse_args()
    backfill(args.root, args.output, args.workers)
