"""Count local candidate encounters separately from optimizer updates."""

import json
import sqlite3
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path

from decision_mining import credited_losses
from decision_pairs import (
    attackers,
    contact_history,
    local_forces,
    sampled_attack,
    signature,
)
from decision_risk import ARENA_BUILD
from ladder_worker import reviewed_pairs
from loop import digest, read, sha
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


def activity(ctx):
    return tuple(bool(n) for n in ctx["parallel"])


def shape(match, tick, ctx):
    """Use only context available through contact, never the outcome or score."""
    overlap = activity(ctx)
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


def windows(db, replay, entry, source):
    rows = db.execute(
        """
        select sha,c.side,seq,tick,matchup,split,baseBuild,context,outcome,refs,gap,role,threat,x,y,result
        from games join game_builds using(sha) join sides using(sha)
        join cases c using(sha,side) left join pairs using(sha,side,seq)
        where sha=? and bot and name=? and games.error='' and source=?
        and split in ('train','validation','trial') and complete and role!='loss'
        order by tick,seq""",
        (replay, entry, source),
    )
    opening = "unknown"
    for row in contact_history(rows):
        ctx = json.loads(row["context"])
        if ctx["role"] == "economy":
            opening = ctx["threat"]
        yield dict(
            row,
            replay=replay,
            entry=entry,
            opening=opening,
            context=ctx,
            outcome=json.loads(row["outcome"]),
            refs=json.loads(row["refs"] or "[]"),
        )


def encounters(db, runtime):
    for batch, replay, fixture, snapshot, spawn in candidates(runtime):
        entry, enemy, arena, seed = fixture
        for row in windows(db, replay, entry, "loop"):
            yield dict(
                row,
                batch=batch,
                enemy=enemy,
                arena=arena,
                seed=seed,
                snapshot=snapshot,
                spawn=spawn,
            )


def ladder_replays(out):
    """Only numbered AI Arena downloads. Historical archives include local games."""
    out = out.resolve()
    catalog = out / "archive.sqlite"
    if not catalog.exists():
        return
    by_id = defaultdict(set)
    with closing(sqlite3.connect(f"file:{catalog}?mode=ro", uri=True)) as archive:
        for path, replay in archive.execute(
            "select path,sha from files where path like '%/replay-review-%'"
        ):
            p = Path(path)
            if (
                p.parent.parent == out.parents[2]
                and p.parent.name.startswith("replay-review-")
                and p.suffix == ".SC2Replay"
                and p.stem.isdecimal()
                and replay
            ):
                by_id[int(p.stem)].add(replay)
    seen = set()
    for mid, keys in sorted(by_id.items(), reverse=True):
        if len(keys) != 1:
            continue
        (replay,) = keys
        if replay in seen:
            continue
        seen.add(replay)
        yield mid, replay


def ladder_games(db, out, limit=100):
    from scorecard import ENTRIES

    counts = Counter()
    for mid, replay in ladder_replays(out):
        bots = db.execute(
            """
            select name from games join sides using(sha)
            where sha=? and source='archive' and split='train' and error='' and bot
        """,
            (replay,),
        ).fetchall()
        if len(bots) != 1 or bots[0][0] not in ENTRIES:
            continue
        entry = bots[0][0]
        if counts[entry] < limit:
            counts[entry] += 1
            for row in windows(db, replay, entry, "archive"):
                yield dict(row, mid=mid)


def identity(r):
    ctx = r["context"]
    role = "scout" if ctx.get("scout") else ctx["role"]
    phase = "opening" if r["tick"] < 240 * FPS else "later"
    family = (
        r["entry"],
        r["matchup"],
        role,
        ctx["threat"],
        ctx["site"],
        phase,
        r["baseBuild"],
    )
    label = (r["split"], *family[:5], any(ctx["parallel"]), phase, r["opening"])
    return family, (label, r["baseBuild"], shape(r["matchup"], r["tick"], ctx))


def trial_visits(db, folder, job):
    """Keep both perspectives of a verified fixture together or omit it."""
    docs = {}
    for arm in ("baseline", "candidate"):
        path = folder / arm / "summary.json"
        if not path.is_file():
            return
        docs[arm] = read(path)
    if any(doc.get("repo_commit") != job[arm] for arm, doc in docs.items()):
        return
    comparison = reviewed_pairs(folder, read(folder / "comparison.json"), docs)
    paths = defaultdict(dict)
    for arm, doc in docs.items():
        for match in doc["matches"]:
            key = tuple(match[k] for k in ("bot1", "bot2", "map", "random_seed"))
            if not match.get("replay_path"):
                continue
            path = Path(match["replay_path"])
            if path.is_file() and path.resolve().is_relative_to(
                (folder / arm).resolve()
            ):
                paths[key][arm] = (path, match.get("raw_result"))
    for pair in comparison.get("pairs", []):
        fixture = tuple(pair["fixture"])
        entry, enemy, _, _ = fixture
        if enemy.startswith("Mothman-") or len(paths[fixture]) != 2:
            continue
        arms = {}
        for arm, (path, outcome) in paths[fixture].items():
            # The runner has an adjudicated result even when the replay
            # metadata records 0 (unknown) for both players.
            result = {"Player1Win": 1, "Player2Win": 2, "Tie": 3}.get(outcome)
            arms[arm] = [
                dict(r, result=result)
                for r in windows(db, sha(path), entry, "trial")
                if result and r["split"] == "trial" and r["side"] == 1
            ]
        if all(arms.values()):
            yield fixture, arms


def latest_trial(db, runtime):
    """Freeze the exposure history before the first job with these snapshots."""
    jobs = []
    for path in (runtime / "release/trials/runs").glob("*/job.json"):
        if (path.parent / "comparison.json").is_file():
            job = read(path)
            jobs.append((job["start"], path.parent, job))
    if not jobs:
        return None
    jobs.sort()
    snapshots = {k: jobs[-1][2][k] for k in ("baseline", "candidate")}
    jobs = [j for j in jobs if all(j[2][k] == v for k, v in snapshots.items())]
    start = jobs[0][0]
    earlier = {
        p.parent.name
        for p in (runtime / "runs").glob("*/comparison.json")
        if p.stat().st_mtime < start
    }
    games = {}
    visits = {arm: [] for arm in snapshots}
    for _, folder, job in jobs:
        for fixture, arms in trial_visits(db, folder, job):
            if fixture in games:
                continue
            mid = len(games) + 1
            games[fixture] = mid
            for arm, rows in arms.items():
                visits[arm].extend(dict(r, mid=mid) for r in rows)
    return {
        "snapshots": snapshots,
        "start": start,
        "earlier": earlier,
        "opponents": {mid: fixture[1] for fixture, mid in games.items()},
        "visits": visits,
    }


def trial_profile(visits, history):
    """One decision per distinct situation per game, including wins."""
    seen = set()
    for r in visits:
        family, state = identity(r)
        key = r["replay"], state
        if key in seen or r["split"] != "trial":
            continue
        seen.add(key)
        label, build, detail = state
        entry, match, role, threat, site, phase, _ = family
        context = (family, r["opening"], activity(r["context"]))
        matches = history.get((label[1:], build, detail), {})
        level = (
            "detail"
            if matches
            else "context"
            if context in history
            else "type"
            if family in history
            else "missing"
        )
        prior = history.get(context, {})
        yield {
            "mid": r["mid"],
            "entry": entry,
            "match": match,
            "role": role,
            "threat": threat,
            "site": site,
            "phase": phase,
            "opening": r["opening"],
            "parallel": any(r["context"]["parallel"]),
            "level": level,
            "tick": r["tick"],
            "win": r["result"] == 1,
            "outcome": {1: "win", 2: "loss", 3: "draw"}[r["result"]],
            "lost": r["outcome"]["worker"][0]
            if role == "defend" and site != "fallen base"
            else None,
            "link": [r["replay"], r["side"], r["seq"]],
            "context_games": len(prior),
            "games": len(matches),
            "opponents": len({enemy for enemy, _ in matches.values()}),
            "example": next((ref for _, ref in matches.values()), None),
        }


def force_key(context, detail, ctx):
    # Keep the contact signature (including static defenses), without
    # count bands. A scout or absent attacker cannot confirm a fight.
    if not ctx.get("scout") and sampled_attack(ctx) and ctx["threat"] in attackers(ctx):
        return context, detail[0]


def coverage(ladder, families, contexts, training, samples):
    """Replay local coverage growth against one fixed sample of ladder visits."""
    rows = {}
    seen = set()
    for r in ladder:
        if r["split"] != "train":
            continue
        family, state = identity(r)
        key = (r["replay"], state)
        if key in seen:
            continue
        seen.add(key)
        label, build, detail = state
        entry, match, role, threat, site, phase, _ = family
        context = (family, r["opening"], activity(r["context"]))
        batches = training.get((label[1:], build, detail))
        if batches:
            level = "detail"
        elif context in contexts:
            level = "context"
        elif family in families:
            level = "type"
        else:
            level = "missing"
        parallel = any(r["context"]["parallel"])
        group = (family, parallel, level)
        if group not in rows:
            rows[group] = {
                "entry": entry,
                "match": match,
                "role": role,
                "threat": threat,
                "site": site,
                "phase": phase,
                "build": build,
                "parallel": parallel,
                "level": level,
                "games": {},
                "damage": set(),
                "wins": set(),
                "visits": 0,
                "first": {},
                "sampled": 0,
                "similar": 0,
            }
        row = rows[group]
        # Audit sensitivity to count bands separately. Missing attackers
        # cannot establish that similar forces were actually present.
        ctx = r["context"]
        key = force_key(context, detail, ctx)
        if key is not None:
            row["sampled"] += 1
            row["similar"] += int(
                any(
                    local_forces(ctx, other) is not None
                    for other in samples.get(key, ())
                )
            )
        # A visit can reach several milestones in one batch. Repeated windows
        # or parallel games in that batch cannot earn a second batch.
        milestones = {}
        if family in families:
            milestones["type"] = families[family]
        if context in contexts:
            milestones["context"] = contexts[context]
        if batches:
            ordered = sorted(batches)
            milestones["detail"] = ordered[0]
            if len(ordered) > 1:
                milestones["repeat"] = ordered[1]
        for milestone, batch in milestones.items():
            row["first"].setdefault(batch, Counter())[milestone] += 1
        mid = r["mid"]
        row["visits"] += 1
        hurt = (
            role == "defend" and site != "fallen base" and r["outcome"]["worker"][0] > 0
        )
        if mid not in row["games"] or (hurt and mid not in row["damage"]):
            row["games"][mid] = [r["replay"], r["side"], r["seq"]]
        if hurt:
            row["damage"].add(mid)
            if r["result"] == 1:
                row["wins"].add(mid)
    return [
        dict(
            row,
            damage=sorted(row["damage"]),
            wins=sorted(row["wins"]),
        )
        for row in rows.values()
    ]


def ladder_drills(ladder, training, templates):
    """Isolate ungraded ladder losses. These are practice leads, never pro grades."""
    scenarios = defaultdict(list)
    for name, spec in templates.items():
        if (
            "ladder-defense" not in spec.get("patterns", ())
            or spec["scoring_mode"] != "mineral-defense"
        ):
            continue
        match = spec["our_race"][0] + "v" + spec["enemy_race"][0]
        forces = []
        for side in ("p1_units", "p2_units"):
            units = Counter()
            for unit, n, *_ in spec[side]:
                if unit not in ("scv", "probe", "drone"):
                    units[unit.replace("-", "").lower()] += n
            forces.append(units)
        scenarios[match].append((name, forces))
    games = defaultdict(set)
    matches = defaultdict(dict)
    for r in ladder:
        ctx = r["context"]
        if (
            r["matchup"] not in scenarios
            or r["split"] != "train"
            or r["baseBuild"] != ARENA_BUILD
            or r["gap"] is not None
            or ctx["role"] != "defend"
            or ctx["site"] == "fallen base"
            or ctx.get("scout")
        ):
            continue
        kills = credited_losses(r["outcome"], ctx["threat"])
        if not kills:
            continue
        family, (label, build, detail) = identity(r)
        if training.get((label[1:], build, detail)):
            continue
        # Recurrence is per matchup, phase and threat. A scenario must also
        # match both sampled armies and completed static defenses in one visit.
        group = (r["matchup"], family[5], ctx["threat"])
        games[group].add(r["replay"])
        sample = [
            Counter({k.lower(): v for k, v in side.items()}) for side in ctx["sample"]
        ]
        sample[0].update(k.lower() for k in ctx["static"])
        for name, forces in scenarios[r["matchup"]]:
            if forces == sample:
                matches[name, group].setdefault(r["replay"], (r, kills))
    picks = {}
    for (name, group), examples in matches.items():
        if len(games[group]) < 3:
            continue
        r, kills = next(iter(examples.values()))
        match, phase, threat = group
        item = {
            "match": match,
            "phase": phase,
            "threat": threat,
            "games": len(games[group]),
            "matching_games": len(examples),
            "entry": r["entry"],
            "mid": r["mid"],
            "example": [r["replay"], r["side"], r["seq"]],
            "tick": r["tick"],
            "site": r["context"]["site"],
            "parallel": r["context"]["parallel"],
            "opening": r["opening"],
            "credited": kills,
            "sample": r["context"]["sample"],
            "scenario": digest(templates[name]),
        }
        if name not in picks or len(examples) > picks[name]["matching_games"]:
            picks[name] = item
    return picks


def summarize(records, ladder=(), trial=None, *, templates=None):
    pretrial = defaultdict(dict)
    groups = {}
    visited = set()
    training = defaultdict(set)
    first_opponent = {}
    families = {}
    contexts = {}
    samples = defaultdict(list)
    repeats = {}
    rematches = {}
    slices = defaultdict(Counter)
    games = defaultdict(set)
    for r in records:
        batch, replay, enemy = r["batch"], r["replay"], r["enemy"]
        split, build = r["split"], r["baseBuild"]
        ctx, refs = r["context"], r["refs"]
        family, state = identity(r)
        label = state[0]
        role = family[2]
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
            context = (family, r["opening"], activity(ctx))
            contexts.setdefault(context, batch)
            force = force_key(context, state[2], ctx)
            if force is not None:
                samples[force].append(ctx)
            if trial and batch in trial["earlier"]:
                for key in (family, context, detail):
                    pretrial[key].setdefault(
                        replay, (enemy, [replay, r["side"], r["seq"]])
                    )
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
    if templates:
        ladder = list(ladder)
    return {
        "rows": rows,
        "diagnostics": ladder_drills(ladder, training, templates) if templates else {},
        "ladder": coverage(ladder, families, contexts, training, samples),
        "trial": trial
        and {
            "snapshots": trial["snapshots"],
            "start": trial["start"],
            "opponents": trial["opponents"],
            **{
                arm: list(trial_profile(visits, pretrial))
                for arm, visits in trial["visits"].items()
            },
        },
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
        report["opponent_mode"] not in ("dummy", "self")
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
