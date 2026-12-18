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
                starts = (m.get("p1_start_xy"), m.get("p2_start_xy"))
                spawn = (
                    tuple(map(tuple, starts))
                    if all(
                        isinstance(p, list)
                        and len(p) == 2
                        and all(type(x) in (float, int) for x in p)
                        for p in starts
                    )
                    else None
                )
                yield (
                    folder.name,
                    checksum,
                    key,
                    summaries["candidate"].get("repo_commit"),
                    spawn,
                )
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
    for batch, replay, fixture, snapshot, spawn in candidates(runtime):
        entry, enemy, arena, seed = fixture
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
                snapshot=snapshot,
                spawn=spawn,
                opening=opening,
                context=ctx,
                outcome=json.loads(row["outcome"]),
                refs=json.loads(row["refs"] or "[]"),
            )


def summarize(records):
    groups = {}
    visited = set()
    training = defaultdict(set)
    first_opponent = {}
    families = {}
    repeats = {}
    rematches = {}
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
        batches = training[detail]
        depth = len(batches) - int(batch in batches)
        new = depth == 0
        same_enemy = first_opponent.get((detail, enemy), batch) != batch
        unfamiliar = families.get(family, batch) == batch
        if split == "train":
            batches.add(batch)
            first_opponent.setdefault((detail, enemy), batch)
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
        # Keep depth separate from the broad family novelty rate. Seeing a
        # Marine raid for a second time can still mean facing new forces.
        prior = g.setdefault("prior", {})
        counts = prior.setdefault((depth, same_enemy), Counter())
        counts["visits"] += 1
        if role in ("raid", "defend") and ctx["site"] != "fallen base":
            outcome = r["outcome"]
            value = outcome["worker"][1] if role == "raid" else -outcome["worker"][0]
            counts[role] += 1
            counts["lost" if role == "defend" else "killed"] += int(value != 0)
            key = (state, enemy)
            if key not in repeats:
                repeats[key] = [batch, value, batch, value]
            elif repeats[key][2] != batch:
                repeats[key][2:] = [batch, value]
            if r.get("snapshot") and r.get("spawn") and r["seed"] is not None:
                fixture = (state, enemy, r["arena"], r["seed"], r["spawn"])
                point = (batch, r["snapshot"], value, g["link"])
                if fixture not in rematches:
                    rematches[fixture] = [point, point]
                elif rematches[fixture][1][0] != batch:
                    rematches[fixture][1] = point
    for ((label, _, _), _), (start, a, end, b) in repeats.items():
        if start != end:
            groups[label]["better" if b > a else "worse" if b < a else "same"] += 1
    # Keep the first and last observations per start regardless of outcome.
    # Neither endpoint contributes to the intervening exposure count.
    for (state, enemy, arena, seed, _), (first, last) in rematches.items():
        start, old, a, before = first
        end, current, b, after = last
        if old == current:
            continue
        label, build, context = state
        batches = training[label[1:], build, context]
        groups[label].setdefault("rematches", []).append(
            {
                "enemy": enemy,
                "arena": arena,
                "seed": seed,
                "exposures": sum(start < t < end for t in batches),
                "earlier": before,
                "later": after,
                "versions": [old, current],
                "workers": [abs(a), abs(b)],
                "gain": b - a,
            }
        )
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
        row["prior"] = [
            dict(batches=n, same_enemy=same, **counts)
            for (n, same), counts in sorted(values.pop("prior").items())
        ]
        row.update({k: len(v) if isinstance(v, set) else v for k, v in values.items()})
        rows.append(row)
    return {
        "rows": rows,
        "history": [
            dict(split=s, batch=b, games=len(games[s, b]), **t)
            for (s, b), t in sorted(slices.items())
        ],
    }


def paired_drills(job, expected):
    """Use completed practice arms only. Recompute scores from the pinned reports."""
    from tactics import POINTS
    from tactics import summarize as score

    left, right = (job / arm / "arena.json" for arm in ("baseline", "candidate"))
    pins = [read(p.with_name("manifest.json")) for p in (left, right)]
    if any(p["status"] != "complete" for p in pins):
        return
    if pins[1]["paired_reference_sha256"] != pins[0]["report_sha256"]:
        return
    report = read(right)
    if (
        report["opponent_mode"] != "dummy"
        or not report["engine"]
        or not report["runner_sha256"]
    ):
        return
    specs = {s["id"]: s for s in report["scenarios"]}
    for row in score(right, left):
        key = row["id"]
        if key not in expected or row["delta"] is None:
            continue
        if any(
            row[k]["sha256"] != p["report_sha256"]
            for k, p in zip(("baseline_provenance", "provenance"), pins)
        ):
            continue
        spec = specs[key]
        seed = spec.get("duel_seed")
        if (
            type(seed) is not int
            or seed <= 0
            or spec.get("scenario_sha256") != expected[key]
        ):
            continue
        metric = {
            "mineral-defense": "workers_lost",
            "worker-runby": "enemy_workers_killed",
        }.get(row["scoring_mode"], "points")
        if metric == "points":
            values = [POINTS[row[k]] for k in ("result", "baseline_result")]
        else:
            values = [row[k].get(metric) for k in ("metrics", "baseline_metrics")]
            if any(type(n) is not int or n < 0 for n in values):
                continue
        yield (
            key,
            seed,
            {
                "job": job.name,
                "engine": report["engine"],
                "runner": report["runner_sha256"],
                "metric": metric,
                "won": row["result"] == "win",
                "value": values[0],
                "control": values[1],
            },
        )


def practice_window(starts):
    """Newest distinct seeds first. Changes are descriptive, never promotion evidence."""
    rows = list(starts.values())[:6]
    recent = rows[:3]
    metric = rows[0]["metric"]
    lost = metric == "workers_lost"
    now = [r["value"] for r in recent]
    before = [r["value"] for r in rows[3:]]
    control = [r["control"] for r in recent]
    wins = sum(r["won"] for r in recent)
    if len(now) < 3:
        status = "Few starts"
    elif (sum(now) - sum(control)) * (-1 if lost else 1) < 0:
        status = "Behind baseline"
    elif wins < 2:
        status = "Repeated misses"
    elif lost and all(now):
        status = "Worker losses"
    elif len(before) == 3 and (sum(now) - sum(before)) * (-1 if lost else 1) < 0:
        status = "Below earlier runs"
    else:
        status = "Mixed" if wins < 3 else "Passing"
    return {
        "status": status,
        "retest": status not in {"Passing", "Mixed", "Few starts"},
        "metric": metric,
        "latest": now,
        "previous": before,
        "baseline": control,
        "wins": wins,
        "starts": len(starts),
        "runners": len({r["runner"] for r in rows}),
        "last": rows[0]["job"],
    }


def drill_progress(runtime, templates, picks):
    """Filter to the current map, image, step and scenario and latest observed engine."""
    from drill_worker import DEFAULT_IMAGE, DEFAULT_MAP, scenario_digest

    maps = {}
    expected = {}
    for key in picks.keys() & templates.keys():
        spec = templates[key]
        name = spec.get("map") or DEFAULT_MAP
        if name not in maps:
            try:
                maps[name] = sha(runtime.parent.parent / "maps" / name)
            except OSError:
                continue
        expected[key] = scenario_digest(
            {"map_sha256": maps, "image": DEFAULT_IMAGE, "step_size": 4}, spec
        )
    history = defaultdict(dict)
    for path in sorted((runtime / "runs").glob("*/comparison.json"), reverse=True):
        job = path.parent
        if not job.name.endswith(("-drill", "-target")):
            continue
        try:
            batch = list(paired_drills(job, expected))
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            # A missing arm or malformed report cannot contribute practice evidence.
            continue
        for key, seed, sample in batch:
            seen = history[key]
            if seen and any(
                sample[k] != next(iter(seen.values()))[k] for k in ("engine", "metric")
            ):
                continue
            seen.setdefault(seed, sample)
    return {key: practice_window(starts) for key, starts in history.items()}
