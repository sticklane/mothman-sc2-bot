"""Publish the replay evidence, engine practice set and offline damage forecast."""

import argparse
import fcntl
import json
import logging
import os
import sqlite3
import time
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path
from statistics import median

from decision_mining import connect, contact_type, credited_losses, ingest
from decision_pairs import attackers, compare, grade
from decision_recovery import publish as publish_recovery
from decision_recovery import training_cases
from decision_risk import train
from decision_walls import publish as publish_walls
from play_library import DRILLS, OFFENSE
from play_review import BASE, FPS, encode, save
from replay_archive import OUTPUT, load
from resource_evidence import scheduled_orders
from situation_exposure import (
    drill_progress,
    encounters,
    ladder_games,
    latest_trial,
    summarize,
)

CATALOG = Path(__file__).resolve().parent.parent / "arena-scenarios.json"
if not CATALOG.exists():
    CATALOG = Path.home() / "repos/mothman-sc2-bot/tools/arena-scenarios.json"


def reference_years(db):
    return dict(
        db.execute("""select sha,year from games join game_builds using(sha)
        where source='pro' and split='train' and error=''""")
    )


def coverage(db):
    """Count a replay once per year and a bot window once per represented year."""
    years = reference_years(db)
    used = defaultdict(set)
    windows = defaultdict(int)
    matchups = defaultdict(
        lambda: {"decisions": 0, "older_only": 0, "reviewed": 0, "changed": 0}
    )
    reviewed = 0
    added, removed = [], []
    total = 0
    for sha, side, seq, refs, role, threat, outcome, gap, build, matchup in db.execute(
        """select sha,side,seq,refs,role,threat,outcome,gap,baseBuild,matchup
        from games join sides using(sha) join pairs using(sha,side)
        join cases using(sha,side,seq) join game_builds using(sha)
        where source='loop' and split!='exclude' and bot and gap is not null
        order by modified desc,sha,side,seq"""
    ):
        total += 1
        represented = set()
        recent = []
        for key, player, _, index in json.loads(refs):
            year = years[key]
            used[year].add(key)
            represented.add(year)
            if year >= 2025:
                recent.append((key, player, index))
        for year in represented:
            windows[year] += 1
        counts = matchups[matchup]
        counts["decisions"] += 1
        if represented == {2024}:
            counts["older_only"] += 1
        if role not in ("defend", "raid") or len(recent) < 3:
            continue
        reviewed += 1
        counts["reviewed"] += 1
        if 2024 not in represented:
            continue
        # Hold the original match set fixed. Only remove older examples.
        peers = []
        for ref in recent:
            context, version, result = db.execute(
                """select context,baseBuild,outcome from cases join game_builds using(sha)
                where sha=? and side=? and seq=?""",
                ref,
            ).fetchone()
            peers.append(
                ({**json.loads(context), "baseBuild": version}, json.loads(result))
            )
        score = grade(role, threat, json.loads(outcome), peers, build)
        if (gap > 0) != (score["gap"] > 0):
            counts["changed"] += 1
            (added if score["gap"] > 0 else removed).append([sha, side, seq])
    return {
        "matchups": dict(sorted(matchups.items())),
        "windows": total,
        "reviewed": reviewed,
        "added": added,
        "removed": removed,
        "years": [
            {
                "year": y,
                "eligible": sum(v == y for v in years.values()),
                "used": len(used[y]),
                "windows": windows[y],
            }
            for y in (2026, 2025, 2024)
        ],
    }


def drill_ids(templates, match, role, threat, phase):
    """Only route the observed side of a fight to a compatible fixture."""
    routes = {"defend": DRILLS, "raid": OFFENSE}.get(role, {})
    for name in routes.get((match, threat), []):
        if name not in templates:
            continue
        if phase == "later" and ("12pool" in name or "wall" in name):
            continue
        if phase == "opening" and name in (
            "sc2-def-rd13-tvz-speedling-runby-defense",
            "sc2-def-rd25-zvz-speedling-mineral-defense",
        ):
            continue
        spec = templates[name]
        if (
            "our_race" in spec
            and match != spec["our_race"][0] + "v" + spec["enemy_race"][0]
        ):
            continue
        yield name


def supports_defense(outcome, threat, typical):
    # This filters votes for a unit-specific drill only. Keep all attack
    # outcomes for scoring, including losses to follow-up units. Compare
    # confirmed kills to the full pro median, even when some kills are unknown.
    credited = credited_losses(outcome, threat)
    return credited * 2 > outcome["worker"][0] and credited > typical


def attribution(db):
    """Audit broad defense shortfalls in the evaluation loop, before deduplication."""
    report = {}
    rows = db.execute("""select split,sha,side,seq,threat,outcome,gap,context
        from games join sides using(sha) join cases using(sha,side)
        join pairs using(sha,side,seq)
        where source='loop' and split in ('train','validation') and bot and complete
        and role='defend' and gap>0
        and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
        order by gap desc,sha,side,seq""")
    for split, sha, side, seq, threat, outcome, gap, context in rows:
        totals = report.setdefault(split, {"total": 0, "withheld": [], "none": 0})
        totals["total"] += 1
        y = json.loads(outcome)
        lost = y["worker"][0]
        if not supports_defense(y, threat, lost - gap):
            credited = credited_losses(y, threat)
            totals["none"] += credited == 0
            totals["withheld"].append(
                [
                    sha,
                    side,
                    seq,
                    threat,
                    credited,
                    lost,
                    any(json.loads(context)["parallel"]),
                ]
            )
    return report


def pressure(context):
    return tuple(
        k
        for k, n in zip(
            ("defend", "raid", "field"),
            json.loads(context)["parallel"],
            strict=True,
        )
        if n
    )


def attack_peers(db, years, refs, match, role, threat, other=None):
    """Resolve the original pro references without selecting on kill outcomes."""
    peers = {}
    for ref in json.loads(refs):
        key, player, tick, pos = ref
        if key not in years or key in peers:
            continue
        peer = db.execute(
            """select context,outcome from cases join sides using(sha,side)
            where sha=? and side=? and seq=? and tick=? and matchup=? and role=? and threat=?
            and complete""",
            (key, player, pos, tick, match, role, threat),
        ).fetchone()
        if peer and (other is None or pressure(peer[0]) == other):
            peers[key] = (ref, json.loads(peer[1]))
    return list(peers.values())


def raid_kills(outcome, threat):
    """Count known kills by the opening type and leave missing killers unresolved."""
    hits = outcome.get("workerHits", [[], []])[1]
    known = [name for _, name in hits if name and name != "Unknown"]
    return (
        sum(contact_type(name) == threat for name in known),
        outcome["worker"][1] - len(known),
    )


def raid_credit(outcome, threat, peers):
    """A team shortfall alone cannot identify which unit needs practice."""
    confirmed, unknown = raid_kills(outcome, threat)
    typical = (
        median(raid_kills(y, threat)[0] for _, y in peers) if len(peers) >= 3 else None
    )
    # Give the bot every unresolved kill and the pros only confirmed ones.
    # Keep zeroes in the pro sample, including kills by other unit types.
    return {
        "credited": confirmed,
        "unknown": unknown,
        "proCredit": typical,
        "supported": typical is not None and confirmed + unknown < typical,
    }


def raid_attribution(db):
    """Show both measurements for every scored raid against an outside opponent."""
    years = reference_years(db)
    report = {}
    rows = db.execute("""select split,sha,side,seq,matchup,threat,outcome,refs,result,gap
        from games join sides using(sha) join cases using(sha,side)
        join pairs using(sha,side,seq)
        where source='loop' and split in ('train','validation') and bot and complete
        and role='raid' and gap is not null
        and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
        order by gap desc,sha,side,seq""")
    for split, sha, side, seq, match, threat, outcome, refs, result, gap in rows:
        y = json.loads(outcome)
        peers = attack_peers(db, years, refs, match, "raid", threat)
        report.setdefault(split, []).append(
            {
                "decision": [sha, side, seq],
                "match": match,
                "threat": threat,
                "team": y["worker"][1],
                "shortfall": gap > 0,
                "win": result == 1,
                **raid_credit(y, threat, peers),
            }
        )
    return report


def pressure_groups(db, templates):
    """Regrade complete loop attacks against peers with the same other contacts."""
    years = reference_years(db)
    groups = defaultdict(dict)
    eligible = defaultdict(set)
    rows = db.execute("""select sha,side,seq,tick,matchup,role,threat,result,context,outcome,refs
        from games join sides using(sha) join cases using(sha,side) join pairs using(sha,side,seq)
        where source='loop' and split='train' and bot and complete and gap is not null
        and role in ('defend','raid')
        and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
        order by modified desc,sha,tick,seq""")

    for sha, side, seq, t, match, role, threat, result, ctx, outcome, refs in rows:
        other = pressure(ctx)
        if not other:
            continue
        # Include ties and better results here. Removing irrelevant peers
        # can reveal a deficit as well as clear a false alarm.
        peers = attack_peers(db, years, refs, match, role, threat, other)
        if len(peers) < 3:
            continue
        index = int(role == "raid")
        typical = median(y["worker"][index] for _, y in peers)
        y = json.loads(outcome)
        actual = y["worker"][index]
        gap = (typical - actual) if index else (actual - typical)
        phase = "opening" if t < 240 * FPS else "later"
        group = match, role, threat, phase, other
        eligible[group].add(sha)
        if gap <= 0 or (role == "defend" and not supports_defense(y, threat, typical)):
            continue
        if role == "raid":
            credit = raid_credit(y, threat, peers)
            if not credit["supported"]:
                continue
        else:
            credit = {"credited": credited_losses(y, threat)}
        groups[group].setdefault(
            sha,
            {
                "decision": [sha, side, seq],
                "tick": t,
                "win": result == 1,
                "actual": actual,
                "median": typical,
                **credit,
                "refs": [p for p, _ in peers],
            },
        )

    issues = []
    for (match, role, threat, phase, other), games in groups.items():
        if len(games) < 3:
            continue
        refs = {p[0] for row in games.values() for p in row["refs"]}
        examples = sorted(games.values(), key=lambda row: not row["win"])
        issues.append(
            {
                "match": match,
                "role": role,
                "threat": threat,
                "phase": phase,
                "parallel": list(other),
                "eligible": len(eligible[match, role, threat, phase, other]),
                "games": len(games),
                "wins": sum(r["win"] for r in examples),
                "evidence": {
                    "games": len(refs),
                    "recent": sum(years[k] >= 2025 for k in refs),
                },
                "ids": list(drill_ids(templates, match, role, threat, phase)),
                "examples": examples,
            }
        )
    return sorted(
        issues,
        key=lambda q: (
            -q["games"],
            q["match"],
            q["role"],
            q["threat"],
            q["phase"],
            q["parallel"],
        ),
    )


def add_recovery(picks, templates, recoveries):
    """Retain contact evidence separately when a drill covers both decisions."""
    extra = {
        ("TvZ", "Roach"): "sc2-def-rd27-tvz-roach-scv-recovery",
        ("TvT", "SiegeTankSieged"): "sc2-def-rd28-tvt-siege-scv-recovery",
    }
    for (match, killer, phase, other), games in training_cases(recoveries):
        ids = list(drill_ids(templates, match, "defend", killer, phase))
        scenario = extra.get((match, killer))
        if phase == "later" and scenario in templates:
            ids.append(scenario)
        example = games[0]
        for name in ids:
            item = picks.setdefault(
                name,
                {
                    "match": match,
                    "threat": killer,
                    "role": "defend",
                    "phase": phase,
                    "parallel": list(other),
                    "games": len(games),
                    "example": [example["sha"], example["side"], example["hit"]],
                    "refs": [[h, s, t, i] for h, s, i, t, *_ in example["refs"]],
                },
            )
            item.setdefault("recovery", []).append(
                {
                    "parallel": list(other),
                    "games": [
                        [
                            v["sha"],
                            v["side"],
                            v["seq"],
                            v["hit"],
                            v["lost"],
                            v["median"],
                            v["refs"],
                        ]
                        for v in games
                    ],
                }
            )


def practice(db, folder, catalog, recoveries=(), *, runtime=None):
    # One vote per game. Holdouts, self-play and incomplete windows cannot vote.
    rows = db.execute("""select sha,side,seq,tick,matchup,role,threat,result,gap,refs,outcome
       from pairs join cases using(sha,side,seq) join sides using(sha,side)
       join games using(sha) where gap>0 and split='train' and bot and complete
       and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
       and (role in ('defend','raid') or role='field' and gap>=3 or role='economy' and gap>=2)
       order by modified desc,seq""")
    groups = defaultdict(dict)
    years = reference_years(db)
    for sha, side, seq, t, match, role, threat, result, gap, refs, outcome in rows:
        if role == "raid":
            peers = attack_peers(db, years, refs, match, role, threat)
            if not raid_credit(json.loads(outcome), threat, peers)["supported"]:
                continue
            refs = encode([p for p, _ in peers])
        if role == "defend":
            y = json.loads(outcome)
            if not supports_defense(y, threat, y["worker"][0] - gap):
                continue
        phase = "opening" if t < 240 * FPS else "later"
        groups[match, role, threat, phase].setdefault(
            sha, (sha, side, t, seq, result, gap, refs)
        )
    queue = []
    picks = {}
    templates = {s["id"]: s for s in json.loads(catalog.read_text())["scenarios"]}
    concurrent = pressure_groups(db, templates)
    for issue in concurrent:
        first = issue["examples"][0]
        for name in issue["ids"]:
            picks.setdefault(
                name,
                {
                    **issue,
                    "example": [*first["decision"][:2], first["tick"]],
                    "refs": first["refs"],
                },
            )
    save(folder / "parallel.json", encode(concurrent))
    add_recovery(picks, templates, recoveries)
    for (match, role, threat, phase), games in sorted(
        groups.items(), key=lambda x: -len(x[1])
    ):
        if len(games) < 3:
            continue
        ids = []
        examples = []
        distinct = {ref[0] for v in games.values() for ref in json.loads(v[6])}
        evidence = {
            "games": len(distinct),
            "recent": sum(years[k] >= 2025 for k in distinct),
        }
        for win in (True, False):
            case = next((v for v in games.values() if (v[4] == 1) == win), None)
            if case:
                examples.append([*case[:6], json.loads(case[6])])
        for name in drill_ids(templates, match, role, threat, phase):
            ids.append(name)
            picks.setdefault(
                name,
                {
                    "games": len(games),
                    "match": match,
                    "role": role,
                    "threat": threat,
                    "phase": phase,
                    "example": examples[0][:3],
                    "refs": examples[0][-1],
                    "evidence": evidence,
                },
            )
        queue.append(
            {
                "match": match,
                "role": role,
                "threat": threat,
                "phase": phase,
                "games": len(games),
                "wins": sum(v[4] == 1 for v in games.values()),
                "examples": examples,
                "evidence": evidence,
                "ids": ids,
            }
        )
    if runtime is not None:
        for name, history in drill_progress(runtime, templates, picks).items():
            picks[name]["practice_history"] = history
    save(folder / "practice.json", encode(picks))
    save(
        folder / "arena.json",
        encode(
            {
                "schema_version": 3,
                "notes": "Existing tactical fixtures selected by recurring matched deficits.",
                "scenarios": [templates[k] for k in picks],
            }
        ),
    )
    return queue


ORDERS = {"P": "nexus", "Z": "hatchery", "T": "command-center"}


def expansion_delays(game, lines):
    """Pair repeated schedule entries with the next foundation, never infer a cause."""
    order = ORDERS[game["bases"]["1"][0]]
    plans = sorted({t for t, actions in scheduled_orders(lines) if order in actions})
    starts = [r[0] for r in game["buildings"] if r[0] and r[1] == 1 and r[2] in BASE]
    previous = 0
    for i, start in enumerate([*sorted(starts), None], 2):
        times = [t for t in plans if previous < t <= (start or game["end"])]
        if times:
            yield [i, times[0], start, len(times)]
        previous = start


def diagnostics(out, db):
    rows = {}
    root = out.parent / "runs"
    with closing(
        sqlite3.connect(f"file:{out / 'archive.sqlite'}?mode=ro", uri=True)
    ) as archive:
        for summary in sorted(root.glob("*/*/summary.json")):
            for m in json.loads(summary.read_text()).get("matches", []):
                if not m.get("our_log_path") or not m.get("replay_path"):
                    continue
                log = Path(m["our_log_path"]).resolve()
                if (
                    not log.is_relative_to(summary.parent.resolve())
                    or not log.is_file()
                ):
                    continue
                key = archive.execute(
                    "select sha from files where path=?", (m["replay_path"],)
                ).fetchone()
                if (
                    not key
                    or not db.execute(
                        """select 1 from games join sides using(sha)
                       where sha=? and side=1 and name=? and bot and split='train'""",
                        (key[0], m["bot1"]),
                    ).fetchone()
                ):
                    continue
                with log.open(errors="replace") as f:
                    delays = list(expansion_delays(load(out, key[0]), f))
                if delays:
                    rows[key[0]] = delays
    return rows


def ungraded_losses(db):
    """Keep major losses visible without turning missing peers into labels."""
    seen = set()
    rows = db.execute("""select sha,side,seq,tick,result,context,outcome,n
        from games join sides using(sha) join cases using(sha,side)
        left join pairs using(sha,side,seq)
        where source='loop' and split='train' and bot and complete
          and role='defend' and gap is null and json_extract(outcome,'$.worker[0]')>0
          and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
        order by json_extract(outcome,'$.worker[0]') desc,sha,seq""")
    for sha, side, seq, tick, result, ctx, outcome, n in rows:
        if sha in seen:
            continue
        seen.add(sha)
        c = json.loads(ctx)
        yield [
            sha,
            side,
            seq,
            tick,
            result,
            c["threat"],
            sum(attackers(c).values()),
            n or 0,
            json.loads(outcome)["worker"][0],
        ]


def costly_wins(db):
    """Audit every large loss in wins, including unscored and held-out windows.

    Five workers is a display filter only. Never feed these outcomes back into
    matching, model inputs or the practice queue.
    """
    rows = db.execute("""select sha,side,seq,tick,split,matchup,threat,context,outcome,n,gap
        from games join sides using(sha) join cases using(sha,side)
        left join pairs using(sha,side,seq)
        where source='loop' and split in ('train','validation') and bot and result=1
          and complete and role='defend' and json_extract(outcome,'$.worker[0]')>=5
          and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
        order by json_extract(outcome,'$.worker[0]') desc,sha,tick,seq""")
    for sha, side, seq, tick, split, match, threat, ctx, outcome, n, gap in rows:
        y = json.loads(outcome)
        lost = y["worker"][0]
        hits = y.get("workerHits", [[], []])[0]
        killers = Counter(name or "Unknown" for _, name in hits)
        if len(hits) < lost:
            killers["Unknown"] += lost - len(hits)
        yield {
            "decision": [sha, side, seq],
            "tick": tick,
            "split": split,
            "match": match,
            "threat": threat,
            "parallel": list(pressure(ctx)),
            "lost": lost,
            "killers": killers.most_common(),
            "peers": n or 0,
            "median": None if gap is None else lost - gap,
        }


def report(db):
    stats = dict(
        db.execute("""select case when error!='' then 'unreadable' else source end k,count(*)
        from games group by k""")
    )
    stats["references"] = db.execute(
        "select count(*) from games where source='pro' and split='train' and error=''"
    ).fetchone()[0]
    stats["losses"] = db.execute(
        "select count(*) from cases where role='loss'"
    ).fetchone()[0]
    stats["windows"] = (
        db.execute("select count(*) from cases").fetchone()[0] - stats["losses"]
    )
    stats["scored"] = db.execute("select count(gap) from pairs").fetchone()[0]
    stats["coverage"] = coverage(db)
    stats["attribution"] = attribution(db)
    stats["raids"] = raid_attribution(db)
    stats["ungraded"] = list(ungraded_losses(db))
    stats["costlyWins"] = list(costly_wins(db))
    stats["simultaneous"] = (
        db.execute("""select count(distinct sha) from cases where role='defend'
           and json_extract(context,'$.parallel[0]')>0""").fetchone()[0]
    )
    featured = db.execute("""select sha,side,seq from pairs join cases using(sha,side,seq)
        join games using(sha) join sides using(sha,side)
        where gap>=3 and result=1 and bot and split='train' and source='loop'
        and role='defend' and json_extract(context,'$.parallel[0]')>0
        and not exists (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)
        order by modified desc,gap desc,seq limit 1""").fetchone()
    stats["featured"] = list(featured) if featured else None
    return stats


def index_page(folder):
    template = Path(__file__).with_name("decision_review.html").read_text()
    if (folder / "vision.html").is_file():
        return template.replace(
            "</nav>", ' · <a href="vision.html">Bases under attack</a></nav>', 1
        )
    return template


def sync(out=OUTPUT, force=False, *, folder=None):
    # A full reindex can be built and verified before replacing a live report.
    if folder is None:
        folder = out / "decisions"
    folder.mkdir(parents=True, exist_ok=True)
    with (folder / "sync.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        refresh_locked(out, folder, force)


def refresh_locked(out, folder, force=False):
    """Refresh a decision index while its caller holds the writer lock."""
    db = connect(folder)
    try:
        dirty = folder / "pending"
        retry = dirty.exists()
        dirty.touch()
        updates = ingest(db, out)
        matches = compare(db, folder)
        inputs = folder / "inputs.json"
        stamp = encode(
            [
                CATALOG.stat().st_mtime_ns,
                [
                    [str(p.relative_to(out.parent)), p.stat().st_mtime_ns]
                    for pattern in (
                        "*/*/summary.json",
                        "*/comparison.json",
                        "*/*/command-checks.json",
                    )
                    for root in (
                        out.parent / "runs",
                        out.parent / "release/trials/runs",
                    )
                    for p in sorted(root.glob(pattern))
                ],
            ]
        )
        if (
            force
            or not inputs.exists()
            or inputs.read_text() != stamp
            or retry
            or updates
            or matches
            or not (folder / "review.js").exists()
            or not (folder / "exposure.js").exists()
            or (folder / "exposure.js").stat().st_mtime_ns
            < Path(__file__).with_name("situation_exposure.py").stat().st_mtime_ns
            or not (folder / "walls.html").exists()
            or not (folder / "walls.json").exists()
            or any(
                (folder / "walls.html").stat().st_mtime_ns
                < Path(__file__).with_name(name).stat().st_mtime_ns
                for name in ("decision_walls.py", "decision_walls.html")
            )
            or not (folder / "recovery.js").exists()
            or not (folder / "recovery.html").exists()
            or any(
                (folder / "recovery.js").stat().st_mtime_ns
                < Path(__file__).with_name(name).stat().st_mtime_ns
                for name in ("decision_recovery.py", "decision_recovery.html")
            )
            or (folder / "review.js").stat().st_mtime_ns
            < Path(__file__).stat().st_mtime_ns
            or (folder / "review.js").stat().st_mtime_ns
            < Path(__file__).with_name("decision_risk.py").stat().st_mtime_ns
        ):
            publish_walls(db, out, folder)
            recoveries = publish_recovery(db, out, folder)
            queue = practice(db, folder, CATALOG, recoveries, runtime=out.parent)
            logs = diagnostics(out, db)
            stats = report(db)
            try:
                risk = train(db, folder)
            except ModuleNotFoundError as exc:
                if exc.name != "torch":
                    raise
                logging.getLogger(__name__).warning(
                    "Install PyTorch for offline forecasts"
                )
                risk = {}
            save(
                folder / "review.js",
                "const REVIEW="
                + encode(
                    {
                        "queue": queue,
                        "logs": logs,
                        "stats": stats,
                        "risk": risk,
                        "parallel": json.loads((folder / "parallel.json").read_text()),
                    }
                ),
            )
            templates = {
                s["id"]: s for s in json.loads(CATALOG.read_text())["scenarios"]
            }
            exposure = summarize(
                encounters(db, out.parent),
                ladder_games(db, out),
                latest_trial(db, out.parent),
                templates=templates,
            )
            leads = exposure["diagnostics"]
            save(folder / "ladder-drills.json", encode(leads))
            exposure["drills"] = {
                name: pick["practice_history"]
                for name, pick in json.loads(
                    (folder / "practice.json").read_text()
                ).items()
                if "practice_history" in pick
            }
            if leads:
                exposure["drills"].update(drill_progress(out.parent, templates, leads))
            save(
                folder / "exposure.js",
                "const EXPOSURE=" + encode(exposure),
            )
            save(inputs, stamp)
            print(stats, risk.get("validation"), flush=True)
        save(folder / "index.html", index_page(folder))
        dirty.unlink()
    finally:
        db.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--watch", action="store_true")
    args = parser.parse_args()
    os.nice(10)
    while True:
        try:
            sync(force=not args.watch)
        except Exception:
            if not args.watch:
                raise
            logging.getLogger(__name__).exception("Decision review failed")
        if not args.watch:
            break
        time.sleep(120)
