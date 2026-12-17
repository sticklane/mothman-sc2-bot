"""Count local candidate encounters separately from optimizer updates."""

import json
from collections import Counter, defaultdict
from pathlib import Path

from decision_pairs import contact_history, signature
from ladder_worker import reviewed_pairs
from loop import read, sha
from play_review import FPS


def candidates(runtime):
    """One perspective per verified pair. Never count a baseline as fresh play."""
    seen = set()
    for path in sorted((runtime / "runs").glob("*/comparison.json")):
        doc = read(path)
        if not isinstance(doc, dict) or not doc.get("pairs"):
            continue
        folder = path.parent
        summaries = {
            arm: read(folder / arm / "summary.json")
            for arm in ("baseline", "candidate")
        }
        valid = {
            tuple(p["fixture"]) for p in reviewed_pairs(folder, doc, summaries)["pairs"]
        }
        for m in summaries["candidate"]["matches"]:
            key = tuple(m[k] for k in ("bot1", "bot2", "map", "random_seed"))
            if key not in valid or key[1].startswith("Mothman-"):
                continue
            replay = Path(m["replay_path"])
            if not replay.is_file() or not replay.resolve().is_relative_to(
                (folder / "candidate").resolve()
            ):
                continue
            checksum = sha(replay)
            if checksum not in seen:
                yield folder.name, checksum, key
                seen.add(checksum)


def shape(match, tick, ctx):
    """Use only context available through contact, never the outcome or score."""
    overlap = tuple(bool(n) for n in ctx["parallel"])
    base = signature(match, tick, ctx)
    if ctx["role"] == "economy":
        return base, overlap, ctx["workers"]
    # Tracker counts are sparse. Preserve missing samples and distinguish
    # 1, 2-3, 4-7, ... observations of each unit type on each side.
    forces = tuple(
        tuple(sorted((name, n.bit_length()) for name, n in side.items()))
        for side in ctx["sample"]
    )
    return (
        base,
        overlap,
        forces,
        tuple(sorted(ctx["ours"])),
        tuple(sorted(ctx["theirs"])),
        tuple(sorted(ctx["static"])),
    )


def encounters(db, runtime):
    for batch, replay, (entry, enemy, arena, seed) in candidates(runtime):
        rows = db.execute(
            """
        select sha,c.side,seq,tick,matchup,split,baseBuild,context,outcome,refs,gap,role,threat,x,y
        from games join game_builds using(sha) join sides using(sha)
        join cases c using(sha,side) left join pairs using(sha,side,seq)
        where sha=? and bot and name=? and games.error='' and source='loop'
        and split in ('train','validation') and complete and role!='loss'
        order by tick,seq""",
            (replay, entry),
        )
        opening = "unknown"
        for row in contact_history(rows):
            ctx = json.loads(row["context"])
            if ctx["role"] == "economy":
                opening = ctx["threat"]
            yield dict(
                row,
                batch=batch,
                replay=replay,
                entry=entry,
                enemy=enemy,
                arena=arena,
                seed=seed,
                opening=opening,
                context=ctx,
                outcome=json.loads(row["outcome"]),
                refs=json.loads(row["refs"] or "[]"),
            )


def summarize(records):
    groups = {}
    visited = set()
    first_training = {}
    families = {}
    repeats = {}
    slices = defaultdict(Counter)
    games = defaultdict(set)
    for r in records:
        batch, replay, entry, enemy = r["batch"], r["replay"], r["entry"], r["enemy"]
        match, split, build, tick = r["matchup"], r["split"], r["baseBuild"], r["tick"]
        ctx, refs = r["context"], r["refs"]
        role, threat = ctx["role"], ctx["threat"]
        if ctx.get("scout"):
            role = "scout"
        phase = "opening" if tick < 240 * FPS else "later"
        label = (
            split,
            entry,
            match,
            role,
            threat,
            ctx["site"],
            any(ctx["parallel"]),
            phase,
            r["opening"],
        )
        family = (entry, match, role, threat, ctx["site"], phase, build)
        if label not in groups:
            groups[label] = {
                "windows": 0,
                "visits": 0,
                "novel": 0,
                "unfamiliar": 0,
                "supported": 0,
                "scored": 0,
                "fixtures": set(),
                "opponents": set(),
                "games": set(),
                "pros": set(),
                "better": 0,
                "same": 0,
                "worse": 0,
            }
        g = groups[label]
        g["windows"] += 1
        g["fixtures"].add((enemy, r["arena"], r["seed"]))
        g["opponents"].add(enemy)
        g["games"].add(replay)
        g["pros"].update(r[0] for r in refs)

        state = (label, build, shape(match, tick, ctx))
        # One vote per distinct situation per replay. A batch can run
        # concurrently, so its games cannot make each other familiar.
        if (replay, state) in visited:
            continue
        # Validation can query the earlier training history but never change it.
        detail = (label[1:], build, state[2])
        new = first_training.get(detail, batch) == batch
        unfamiliar = families.get(family, batch) == batch
        if split == "train":
            first_training.setdefault(detail, batch)
            families.setdefault(family, batch)
        g["unfamiliar"] += int(unfamiliar)
        visited.add((replay, state))
        g["link"] = [replay, r["side"], r["seq"]]
        g["visits"] += 1
        g["novel"] += int(new)
        g["supported"] += int(len({r[0] for r in refs}) >= 3)
        g["scored"] += int(r["gap"] is not None)
        bucket = (split, batch)
        games[bucket].add(replay)
        slices[bucket]["visits"] += 1
        slices[bucket]["novel"] += int(new)
        slices[bucket]["unfamiliar"] += int(unfamiliar)
        if role in ("raid", "defend") and ctx["site"] != "fallen base":
            outcome = r["outcome"]
            value = outcome["worker"][1] if role == "raid" else -outcome["worker"][0]
            key = (state, enemy)
            if key not in repeats:
                repeats[key] = [batch, value, batch, value]
            elif repeats[key][2] != batch:
                repeats[key][2:] = [batch, value]
    for ((label, _, _), _), (start, a, end, b) in repeats.items():
        if start != end:
            groups[label]["better" if b > a else "worse" if b < a else "same"] += 1
    rows = []
    for label, values in groups.items():
        row = dict(
            zip(
                (
                    "split",
                    "entry",
                    "match",
                    "role",
                    "threat",
                    "site",
                    "parallel",
                    "phase",
                    "opening",
                ),
                label,
                strict=True,
            )
        )
        row.update({k: len(v) if isinstance(v, set) else v for k, v in values.items()})
        rows.append(row)
    return {
        "rows": rows,
        "history": [
            dict(split=s, batch=b, games=len(games[s, b]), **t)
            for (s, b), t in sorted(slices.items())
        ],
    }
