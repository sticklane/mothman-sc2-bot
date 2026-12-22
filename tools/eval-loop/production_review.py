"""Review every available finished replay from each participating bot's side."""

import argparse
import hashlib
import json
import math
import re
from bisect import bisect_right
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from operator import itemgetter
from pathlib import Path

import friendly_fire
from clips import WORKERS, _streams
from decision_mining import contact_type, extract
from loss_sources import loss_sources, production
from pro_losses import attacks, references as pro_losses
from play_review import FPS, HALLS, OMIT, encode, parse, profile, save
from production_commands import bursts, review_orders
from situations import RADIUS, STATIC, WINDOW, shade_raids

DEFAULT = Path.home() / "sc2-local-arena/replay-review-867078a6"
PERIOD = 30


def snapshot(stats, t):
    i = bisect_right(stats, t, key=itemgetter(0))
    return stats[i - 1] if i else None


def duration_seconds(row, game):
    # Keep exact 30-second boundaries integral before taking the ceiling.
    return max(row["sec"], math.ceil(game.get("end", 0) * 5 / round(5 * FPS)))


def hall_events(row, game, side):
    """A missing player credit is distinct from an unknown enemy unit ('?')."""
    events = [
        (t, ours, unit, killer, x, y, extra[2] if len(extra) >= 3 else None)
        for t, ours, unit, killer, x, y, *extra in row["deaths"] if unit in HALLS
    ]
    events.extend(
        (tick * 5 / round(5 * FPS), owner == side, unit, None, x, y, idx)
        for tick, owner, unit, x, y, idx in game.get("uncredited_halls", ())
    )
    return sorted(events, key=itemgetter(0))


def timeline(row, game, side, decisions):
    """Keep tracker context and subsequent outcomes distinct, even after minute ten."""
    periods = []
    duration = duration_seconds(row, game)
    for start in range(0, max(1, duration), PERIOD):
        end = min(start + PERIOD, duration)
        periods.append(
            {
                "start": start,
                "end": end,
                "before": [snapshot(row[k], start) for k in ("us", "them")],
                "after": [snapshot(row[k], end) for k in ("us", "them")],
                "contacts": [],
                "losses": [Counter(), Counter()],
                "workers": [Counter(), Counter()],
                "bases": [[], []],
                "upgrades": [[], []],
                "starts": [[], []],
            }
        )

    def window(t):
        return periods[min(len(periods) - 1, int(t // PERIOD))]

    for t, ours, victim, killer, x, y, *_ in row["deaths"]:
        p = window(t)
        idx = int(not ours)
        p["losses"][idx][victim] += 1
        if victim in WORKERS:
            p["workers"][idx][killer] += 1
    for t, ours, unit, killer, x, y, _ in hall_events(row, game, side):
        window(t)["bases"][int(not ours)].append([t, unit, killer, x, y])
    for tick, owner, unit, *_ in game["buildings"]:
        if tick and not unit.startswith("CreepTumor"):
            window(tick / FPS)["starts"][int(owner != side)].append(unit)
    for tick, owner, upgrade in game["upgrades"]:
        if tick and not upgrade.startswith("Spray"):
            window(tick / FPS)["upgrades"][int(owner != side)].append(upgrade)
    for owner, tick, x, y, context, outcome in decisions:
        if owner == side:
            window(tick / FPS)["contacts"].append(
                {"tick": tick, "x": x, "y": y, "context": context, "outcome": outcome}
            )
    for p in periods:
        p["contacts"].sort(key=lambda c: c["tick"])
        p["production"] = production_window(row, p["start"], p["end"])
    return periods


def turning_points(row, periods):
    """Rank measurable swings. These signals do not assign causality."""

    def gap(pair):
        return pair[0][2] - pair[1][2]

    def swing(p):
        return gap(p["after"]) - gap(p["before"])

    measured = [p for p in periods if all(p["before"]) and all(p["after"])]
    points = []
    for label, sign in (("Army setback", -1), ("Army gain", 1)):
        best = max(measured, key=lambda p: sign * swing(p), default=None)
        if best and sign * swing(best) > 0:
            points.append({"kind": label, "time": best["start"], "change": swing(best)})
    for ours, label in ((True, "Worker losses"), (False, "Worker raid")):
        deaths = [
            (t, src)
            for t, owner, victim, src, *_ in row["deaths"]
            if owner == ours and victim in WORKERS
        ]
        first = next(
            bursts([(round(t * FPS), i) for i, (t, _) in enumerate(deaths)]), None
        )
        if first:
            _, _, victims = first
            sources = Counter(deaths[i][1] for i in victims)
            points.append(
                {"kind": label, "time": deaths[min(victims)][0], "sources": sources}
            )
    return sorted(points, key=lambda point: point["time"])


def verify_periods(periods, duration):
    """Require one economy sample at every boundary, even in quiet games."""
    starts = range(0, max(1, duration), PERIOD)
    if len(periods) != len(starts):
        raise ValueError("Incomplete timeline")
    for start, p in zip(starts, periods, strict=True):
        if p["start"] != start or p["end"] != min(start + PERIOD, duration):
            raise ValueError(f"Timeline gap at {start}s")
        samples = [
            c["tick"] for c in p["contacts"] if c["context"]["role"] == "economy"
        ]
        if samples != [round(start * FPS)]:
            raise ValueError(f"Expected one economy sample at {start}s")


def situation_index(periods):
    """Group within one perspective so a long fight counts once in match results."""
    groups = defaultdict(list)
    for period in periods:
        for i, contact in enumerate(period["contacts"]):
            ctx = contact["context"]
            key = ctx["role"], ctx["site"], ctx["threat"]
            groups[key].append([period["start"], i, contact["tick"]])
    return [
        {"role": role, "site": site, "threat": threat, "visits": visits}
        for (role, site, threat), visits in groups.items()
    ]


def army_change(before, after):
    """SC2 tracks current army and active forces separately. Use like scores."""
    if not all(s and len(s) > 8 for s in (*before, *after)):
        return None
    changes = []
    for a, b in zip(before, after, strict=True):
        lost = b[8]["lost"] - a[8]["lost"]
        changes.append(
            {
                "investment": b[8]["current"] - a[8]["current"] + lost,
                "lost": lost,
                "workers": b[1] - a[1],
                "training": b[8]["training"],
                "rate": b[8]["rate"],
            }
        )
    return changes


def production_window(row, start, end):
    """Use the last known scores at each boundary and samples in (start, end]."""
    streams = [row[key] for key in ("us", "them")]
    # SC2's opening scores are recorded on loop one. Use them only as
    # the baseline of a retrospective comparison, never as prior vision.
    if start == 0 and all(stats and stats[0][0] == 1 / FPS for stats in streams):
        start = 1 / FPS
    before = [snapshot(stats, start) for stats in streams]
    after = [snapshot(stats, end) for stats in streams]
    changes = army_change(before, after)
    if not changes:
        return None
    for stats, a, b, change in zip(streams, before, after, changes, strict=True):
        left = bisect_right(stats, start, key=itemgetter(0))
        right = bisect_right(stats, end, key=itemgetter(0))
        samples = stats[left:right]
        if not samples:
            return None
        # A unit completing from an earlier queue is not a new commitment.
        change.update(
            committed=change["investment"] + b[8]["training"] - a[8]["training"],
            economy=b[8]["economy"] - a[8]["economy"],
            technology=b[8]["technology"] - a[8]["technology"],
            bank_change=b[3] + b[4] - a[3] - a[4],
            samples=len(samples),
            income=round(sum(s[8]["rate"] for s in samples) / len(samples)),
            minerals=round(sum(s[3] for s in samples) / len(samples)),
            gas=round(sum(s[4] for s in samples) / len(samples)),
            empty=sum(s[8]["training"] == 0 for s in samples),
            capped=sum(0 < s[6] < 200 and s[5] >= s[6] for s in samples),
        )
    return changes


def army_gaps(periods, n, offsets=(4, 2, 1, 0)):
    """Compare the same pre-interval snapshots for contacts and whole-map losses."""
    gaps = {}
    for offset in offsets:
        if n >= offset:
            ours, theirs = periods[n - offset]["before"]
            if ours and theirs:
                gaps[offset * PERIOD] = ours[2] - theirs[2]
    return gaps


def worst_worker_interval(periods):
    """Find the earliest interval with the most workers lost to the enemy."""
    losses = [sum(p["workers"][0].values()) for p in periods]
    if not any(losses):
        return None
    n = losses.index(max(losses))
    return {
        "start": periods[n]["start"],
        "end": periods[n]["end"],
        "lost": losses[n],
        "prior_bases": sum(len(p["bases"][0]) for p in periods[:n]),
        "gaps": army_gaps(periods, n, (16, 12, 8, 4, 2, 1, 0)),
    }


def defense_context(periods, row):
    """Compare army value before the first costly defense at each site type."""
    first = {}
    for n, period in enumerate(periods):
        for i, contact in enumerate(period["contacts"]):
            ctx = contact["context"]
            site = ctx["site"]
            if ctx["role"] != "defend" or site in first:
                continue
            initial = ctx.get("hit", 0)
            lost = contact["outcome"]["worker"][0]
            if initial + lost < 5:
                continue
            # A single blast can qualify the defense. Only subsequent deaths
            # measure how much more damage followed that first signal.
            opening = Counter(ctx.get("initialWorkerKillers", [{}, {}])[0])
            if opening.total() > initial:
                raise ValueError(f"Excess initial worker kill records at loop {contact['tick']}")
            if opening.total() < initial:
                opening["Unknown"] += initial - opening.total()
            hits = contact["outcome"].get("workerHits", [[], []])[0]
            if len(hits) > lost:
                raise ValueError(f"Excess worker kill records at loop {contact['tick']}")
            killers = Counter(name or "Unknown" for _, name in hits)
            if len(hits) < lost:
                killers["Unknown"] += lost - len(hits)
            credited = sum(
                count
                for name, count in killers.items()
                if name != "Unknown" and contact_type(name) == ctx["threat"]
            )
            first[site] = {
                "start": period["start"],
                "index": i,
                "tick": contact["tick"],
                "threat": ctx["threat"],
                "initial": initial,
                "initial_killers": opening,
                "total": initial + lost,
                "lost": lost,
                "killers": killers,
                "credited": credited,
                "gaps": army_gaps(periods, n),
                "change": production_window(
                    row, periods[n - 4]["start"], period["start"]
                )
                if n >= 4
                else None,
            }
    return first


def hall_losses(row, game, side):
    """Review every destroyed hall on both sides, even when no workers died."""
    buildings = game["buildings"]
    # Indices can be recycled and Terran bases can move before dying.
    ended = {(b[7], b[6]): b for b in buildings if len(b) > 7 and b[6] is not None}
    workers = [(round(t * FPS), ours, x, y)
               for t, ours, victim, _, x, y, *_ in row["deaths"] if victim in WORKERS]
    events = hall_events(row, game, side)
    if "uncredited_halls" in game:
        completed = Counter(
            (b[6], b[7]) for b in buildings
            if b[2] in HALLS and b[5] is not None and b[6] is not None
        )
        actual = Counter(
            (round(t * FPS), idx) for t, _, _, killer, _, _, idx in events
            if killer is None or (round(t * FPS), idx) in completed
        )
        verify_evidence("Completed town hall", completed, actual)
    for t, ours, unit, killer, x, y, idx in events:
        tick = round(t * FPS)
        hall = ended.get((idx, tick))
        phase = "unknown"
        if hall:
            phase = "unfinished" if hall[5] is None else "main" if not hall[0] else "expansion"
        start = tick - WINDOW
        owner = side if ours else 3 - side
        nearby = Counter(
            b[2] for b in buildings
            if b[1] == owner and (b[2] in STATIC or b[2] == "Pylon")
            and b[5] is not None and b[5] <= start
            and (b[6] is None or b[6] > start)
            and (b[3] - x) ** 2 + (b[4] - y) ** 2 <= RADIUS**2
        )
        local = [0, 0]
        for when, ally, wx, wy in workers:
            if (ally == ours and start <= when < tick + WINDOW
                    and (wx - x) ** 2 + (wy - y) ** 2 <= RADIUS**2):
                local[int(when >= tick)] += 1
        us, them = (snapshot(row[key], start / FPS) for key in ("us", "them"))
        yield {
            "tick": tick, "ours": ours, "unit": unit, "killer": killer,
            "at": [x, y], "phase": phase, "workers": local,
            "nearby": nearby if start >= 0 else None,
            "gap": [us[i] - them[i] for i in (1, 2)] if us and them else None,
        }


def record_income(event, streams):
    """Keep the mineral split from the same tracker pass as combat."""
    if not event["_event"].endswith("SPlayerStatsEvent"):
        return
    scores = event["m_stats"]
    streams[event["m_playerId"]].append((
        event["_gameloop"] * 5 / 112,
        scores["m_scoreValueWorkersActiveCount"],
        scores["m_scoreValueMineralsCollectionRate"],
        scores["m_scoreValueVespeneCollectionRate"],
    ))


def low_income_runs(row, game, side, *, mineral_samples=None):
    """Flag sustained low collection, including runs across period boundaries."""
    run = []
    halls = [b for b in game["buildings"] if b[1] == side and b[2] in HALLS]

    minerals = mineral_samples is not None

    def summarize():
        if not run or run[-1][0] - run[0][0] < PERIOD:
            return
        start, end = run[0][0], run[-1][0]
        first, last = round(start * FPS), round(end * FPS)
        live = [b for b in halls if b[0] <= first and (b[6] is None or first < b[6])]
        ready = sum(b[5] is not None and b[5] <= first for b in live)
        casualties = Counter(
            victim
            for t, ours, victim, *_ in row["deaths"]
            if ours and start <= t <= end
        )
        yield {
            "start": start,
            "end": end,
            "samples": len(run),
            "zero_samples": sum(s[2] == 0 for s in run),
            "workers": [run[0][1], run[-1][1]],
            "ready": ready,
            "pending": len(live) - ready,
            "completed": sorted(b[5] / FPS for b in halls if b[5] is not None and first < b[5] <= last),
            "rate": round(sum(s[2] for s in run) / sum(s[1] for s in run), 1),
            **({
                "minerals": round(sum(s[2] for s in run) / len(run)),
                "gas": round(sum(s[3] for s in run) / len(run)),
            } if minerals else {}),
            "lost": sum(casualties[k] for k in WORKERS),
            "bases": sum(casualties[k] for k in HALLS) + sum(
                owner == side and first <= tick <= last
                for tick, owner, *_ in game.get("uncredited_halls", ())
            ),
        }

    if minerals:
        # The final tracker record can repeat the last regular sample.
        samples = list(dict.fromkeys(mineral_samples))
    else:
        samples = ((s[0], s[1], s[8].get("rate", -1) if len(s) > 8 else -1) for s in row["us"])
    for sample in samples:
        # Regular tracker samples are 160 loops apart. A missing observation
        # breaks the run even if the two surrounding scores are low.
        # An evacuation can leave a small surviving group with no income.
        # Keep the workforce floor for partial slowdowns during expansion.
        _, workers, rate = sample[:3]
        if minerals:
            # Only 12 of 1,439 pro checkpoints fell below 24 minerals per
            # worker (reference.jsonl, minutes 4/6/8/10, 24+ workers, 60s left).
            low = workers >= 24 and 0 <= rate < 24 * workers
        else:
            low = (rate == 0 and workers > 0) or (workers >= 24 and 0 < rate < 32 * workers)
        if run and (not low or round((sample[0] - run[-1][0]) * FPS) > 160):
            yield from summarize()
            run.clear()
        if low:
            run.append(sample)
    yield from summarize()


def verify_losses(row, game, side):
    """Reconcile both players' combat evidence across the two tracker decoders."""
    expected = Counter(
        (round(t * FPS), ours, unit, x, y, killer if killer != "?" else "")
        for t, ours, unit, killer, x, y, *_ in row["deaths"]
        if unit not in OMIT
    )
    actual = Counter(
        (tick, player == side, unit, x, y, killer)
        for tick, player, unit, x, y, killer, _ in game["kills"]
    )
    return verify_evidence("Combat evidence", expected, actual)


def verify_evidence(label, expected, actual):
    if actual != expected:
        missing, extra = expected - actual, actual - expected
        first = min(key[0] for key in (*missing, *extra))
        raise ValueError(
            f"{label} mismatch from loop {first}, "
            f"{missing.total()} missing and {extra.total()} unexpected"
        )
    return expected.total()


def verify_worker_contacts(periods, game, side):
    """Account for each worker death once, at contact or strictly afterward."""
    expected = Counter(
        (tick, player == side, killer or "Unknown")
        for tick, player, unit, _, _, killer, _ in game["kills"]
        if unit in WORKERS
    )
    actual = Counter()
    for period in periods:
        for contact in period["contacts"]:
            ctx = contact["context"]
            if ctx["role"] == "economy":
                continue
            tick, outcome = contact["tick"], contact["outcome"]
            opening = ctx.get("initialWorkerKillers", [{}, {}])
            later = outcome.get("workerHits", [[], []])
            if ctx["role"] == "defend" and sum(opening[0].values()) != ctx["hit"]:
                raise ValueError(f"Initial worker count mismatch at loop {tick}")
            for i in (0, 1):
                for killer, count in opening[i].items():
                    actual[tick, i == 0, killer] += count
                if len(later[i]) != outcome["worker"][i]:
                    raise ValueError(f"Later worker count mismatch at loop {tick}")
                for offset, killer in later[i]:
                    if not 0 < offset < WINDOW:
                        raise ValueError(f"Invalid worker loss offset at loop {tick}")
                    actual[tick + offset, i == 0, killer] += 1
    return verify_evidence("Worker attribution", expected, actual)


def verify_combat_contacts(periods, game, side):
    """Require one local encounter for each combat death, even simultaneous trades."""
    expected = Counter(
        (tick, p == side, name, x, y, killer)
        for tick, p, name, x, y, killer, _ in game["kills"]
    )
    actual = Counter()
    for period in periods:
        for contact in period["contacts"]:
            start = contact["tick"]
            for part in ("context", "outcome"):
                for i, losses in enumerate(contact[part].get("losses", [])):
                    for tick, name, x, y, killer in losses:
                        if not (tick == start if part == "context" else start < tick < start + WINDOW):
                            raise ValueError(f"Misplaced combat loss at loop {tick}")
                        actual[tick, i == 0, name, x, y, killer] += 1
    return verify_evidence("Combat attribution", expected, actual)


TRANSPORTS = {"Medivac", "WarpPrism", "WarpPrismPhasing", "OverlordTransport"}


def transport_losses(game, side, periods):
    """Match tracker evidence on one side without claiming to see passengers."""
    ships = []
    by_site = Counter()
    for tick, owner, name, x, y, killer, _ in game["kills"]:
        if owner == side and name in TRANSPORTS:
            by_site[tick, x, y] += 1
            ships.append((tick, name, x, y, killer))

    nearby = defaultdict(Counter)
    for tick, owner, name, x, y in game.get("untagged_losses", ()):
        if owner == side and name not in TRANSPORTS and by_site[tick, x, y] == 1:
            nearby[tick, x, y][name] += 1

    # A unit that got out can die moments later. Associate it with the
    # most recent ship on that tile for review, never as cargo evidence.
    times = defaultdict(list)
    for tick, x, y in sorted(by_site):
        times[x, y].append(tick)
    after = defaultdict(list)
    for tick, owner, unit, x, y, killer, building in game["kills"]:
        if owner != side or building or unit in TRANSPORTS or (x, y) not in times:
            continue
        ticks = times[x, y]
        i = bisect_right(ticks, tick)
        if i and 0 < tick - ticks[i - 1] <= 2 * FPS:
            site = (ticks[i - 1], x, y)
            if by_site[site] == 1:
                after[site].append(dict(tick=tick, unit=unit, killer=killer))

    losses = []
    for tick, name, x, y, killer in ships:
        index = min(int(tick // (FPS * PERIOD)), len(periods) - 1)
        losses.append(dict(tick=tick, period=periods[index]["start"], unit=name, x=x, y=y,
                           killer=killer, possible=nearby.get((tick, x, y), {}),
                           subsequent=after.get((tick, x, y), [])))
    return losses


def replay_build_tags(path, setup):
    """Attribute recorded build tags by replay user, never by bot name or date."""
    users = dict(setup)
    if len(users) != 2 or len(setup) != 2 or set(users.values()) != {1, 2}:
        return {}
    tags = defaultdict(set)
    try:
        with _streams(path) as (archive, _, protocol):
            messages = archive.read_file("replay.message.events")
            if not messages:
                return {}
            for event in protocol.decode_replay_message_events(messages):
                if event.get("_event") != "NNet.Game.SChatMessage":
                    continue
                uid = (event.get("_userid") or {}).get("m_userId")
                if type(uid) is not int or uid not in users:
                    continue
                # Match make-bot-build-tag-chat-action. Never retain general chat.
                text = event.get("m_string")
                if isinstance(text, bytes):
                    tag = re.fullmatch(rb"Tag:(v_[A-Za-z0-9._-]{1,32})", text)
                    if tag:
                        tags[users[uid]].add(tag[1].decode("ascii"))
    except Exception:  # Optional metadata cannot invalidate otherwise usable game evidence.
        return {}
    return {side: next(iter(values)) for side, values in tags.items() if len(values) == 1}


def analyze(row, game, decisions, *, income=None):
    side = game["names"].index(row["name"]) + 1
    verified_losses = verify_losses(row, game, side)
    periods = timeline(row, game, side, decisions)
    verify_periods(periods, duration_seconds(row, game))
    verify_worker_contacts(periods, game, side)
    verify_combat_contacts(periods, game, side)
    hits = Counter()
    roles = Counter()
    for p in periods:
        hits.update(p["workers"][0])
        roles.update(c["context"]["role"] for c in p["contacts"])
    summary = {
        k: row[k]
        for k in (
            "id",
            "name",
            "version",
            "outcome",
            "matchup",
            "enemy",
            "delta",
            "sec",
            "time",
        )
    }
    summary.update(
        build_tag=game.get("build_tags", {}).get(side),
        enemy_build_tag=game.get("build_tags", {}).get(3 - side),
        sec=periods[-1]["end"],
        map=game["map"],
        opening=profile(game, side)["opening"],
        roles=roles,
        verified_losses=verified_losses,
        points=turning_points(row, periods),
        worst_workers=worst_worker_interval(periods),
        losses=sum(hits.values()),
        killers=hits,
        raids=sum(sum(p["workers"][1].values()) for p in periods),
        bases=sum(len(p["bases"][0]) for p in periods),
    )
    runs = list(low_income_runs(row, game, side))
    summary["low_income"] = len(runs)
    mineral_runs = []
    if income is not None:
        samples = income[side]
        for (t, workers, minerals, gas), s in zip(samples, row["us"], strict=True):
            if (t, workers, minerals + gas) != (s[0], s[1], s[8]["rate"]):
                raise ValueError(f"Tracker income mismatch for player {side} at {t}s")
        mineral_runs = list(low_income_runs(row, game, side, mineral_samples=samples))
    summary["low_minerals"] = len(mineral_runs)
    halls = list(hall_losses(row, game, side))
    summary["threats"] = loss_sources(row["deaths"], halls)
    summary["attacks"] = attacks(row)
    summary["seen"] = production(row.get("births", []), ours=False)
    summary["end"] = game.get("end", round(summary["sec"] * FPS))
    summary["halls_destroyed"] = sum(not h["ours"] and h["killer"] is not None for h in halls)
    summary["uncredited_halls"] = [
        sum(h["ours"] == ours and h["killer"] is None for h in halls)
        for ours in (True, False)
    ]
    transports = transport_losses(game, side, periods)
    summary["transport_losses"] = len(transports)
    summary["subsequent_losses"] = sum(len(s["subsequent"]) for s in transports)
    summary["possible_cargo"] = sum(bool(s["possible"]) for s in transports)
    summary["turret_losses"] = sum(s["killer"] == "MissileTurret" for s in transports)
    summary["quiet_losses"] = sum(h["ours"] and not any(h["workers"]) for h in halls)
    return {
        "summary": summary,
        "hall_losses": halls,
        "transports": transports,
        "periods": periods,
        "shades": shade_raids(game, side),
        "low_income": runs,
        "low_minerals": mineral_runs,
    }


def attach_splash(data, side, report, multikills=()):
    """Attribute friendly losses separately. A caster can kill several units at once."""
    periods = data["periods"]
    for period in periods:
        period["friendly"] = [Counter(), Counter()]
    victims = set()
    groups = {}
    workers = 0
    for tick, owner, name, x, y, weapon, source, tag, enemy in report[2]:
        if tag in victims:
            raise ValueError(f"Duplicate friendly casualty {tag}")
        victims.add(tag)
        period = periods[min(tick // round(PERIOD * FPS), len(periods) - 1)]
        period["friendly"][int(owner != side)][name] += 1
        if owner != side:
            continue
        workers += name in WORKERS
        group = groups.setdefault((tick, source), dict(
            tick=tick, start=period["start"], source=source, weapon=weapon,
            enemy=enemy, casualties=[],
        ))
        group["casualties"].append([name, tag, x, y])
    data["splash"] = list(groups.values())
    # These casualties are already included in verified combat losses.
    # Keep them separate even when the same source also hit friendly units.
    data["combat_splash"] = []
    worker_counts = Counter()
    for group in multikills:
        ours = group["killer"] == side
        period = periods[min(group["tick"] // round(PERIOD * FPS), len(periods) - 1)]
        data["combat_splash"].append(dict(group, start=period["start"], ours=ours))
        for name, tag, *_ in group["casualties"]:
            if tag in victims:
                raise ValueError(f"Duplicate combat casualty {tag}")
            victims.add(tag)
            worker_counts[ours] += name in WORKERS
    data["summary"].update(
        splash_sources=report[side - 1],
        friendly_losses=sum(len(g["casualties"]) for g in groups.values()),
        friendly_workers=workers,
        multikill_workers_lost=worker_counts[False],
        multikill_workers_killed=worker_counts[True],
    )


def attach_orders(data, game, side, bursts):
    halls = [
        b
        for b in game["buildings"]
        if b[1] == side and b[2] in HALLS and b[5] is not None
    ]
    shared = 0
    move_losses = earlier = 0
    for burst in bursts:
        losses = burst.get("move_losses", [])
        if losses:
            remaining = max(0, game["end"] - burst["end"])
            burst["remaining"] = int(remaining / FPS)
            move_losses += len(losses)
            if remaining >= 60 * FPS:
                earlier += len(losses)
        for order in burst["orders"]:
            tick = order["tick"]
            order["halls"] = sum(
                b[5] <= tick and (b[6] is None or b[6] > tick) for b in halls
            )
        # Count a burst once even when the same group received multiple orders.
        shared += any(
            o["ability"] == "Move" and o["victims"] >= 5 and o["halls"]
            for o in burst["orders"]
        )
    data["worker_orders"] = bursts
    data["summary"].update(
        bursts=len(bursts), shared_moves=shared,
        move_losses=move_losses, move_losses_minute_left=earlier,
    )


def reconcile(expected, reviewed, listing_regressions=()):
    actual = Counter((r["id"], r["name"]) for r in reviewed)
    wanted = Counter(tuple(key) for key in expected)
    return [
        {"id": mid, "name": name, "status": status}
        for status, diff in (
            ("missing", wanted - actual),
            ("unexpected", actual - wanted),
        )
        for mid, name in sorted(diff.elements())
    ] + [
        {**row, "status": "Previously finished, now " + row["status"] + " in feed"}
        for row in listing_regressions
    ]


def cached_reports(folder, template, stamp, players, cached):
    """Require intact evidence for every side. HTML can be rebuilt from that evidence."""
    if Counter(r["name"] for r in cached) != Counter(players.keys()):
        return False
    for r in cached:
        if r.get("stamp") != stamp or r.get("command_error"):
            return False
        path = folder / (r["key"] + ".json")
        if not path.is_file():
            return False
        payload = path.read_bytes()
        if hashlib.sha256(payload).hexdigest() != r.get("report_sha"):
            return False
        html = path.with_suffix(".html")
        rendered = template.replace("/*DATA*/", payload.decode())
        if not html.is_file() or html.read_bytes() != rendered.encode():
            save(html, rendered)
    return True


def review_match(job):
    match, path, players, stamp, folder, template = job
    reviewed, errors = [], []
    try:
        tracker = friendly_fire.Tracker()
        income = defaultdict(list)
        setup = set()

        def observe(event):
            if event["_event"].endswith(".SPlayerSetupEvent"):
                uid, side = event.get("m_userId"), event.get("m_playerId")
                if type(uid) is int and side in (1, 2):
                    setup.add((uid, side))
            tracker.observe(event)
            record_income(event, income)

        game = parse(path, include_uncredited_halls=True, on_tracker_event=observe)
        game["build_tags"] = replay_build_tags(path, setup)
        splash = friendly_fire.report(tracker.result())
        multikills = tracker.multikills()
        del tracker
        decisions = list(extract(game, full_game=True))
    except Exception as exc:  # noqa: BLE001 - isolate a malformed recording
        return [], [{"id": match, "name": name, "error": str(exc)} for name in players]
    for row in players.values():
        try:
            data = analyze(row, game, decisions, income=income)
            side = game["names"].index(row["name"]) + 1
            attach_splash(data, side, splash, multikills)
            key = f"{int(match)}-{side}"
            try:
                expected_ticks = [
                    round(t * FPS)
                    for t, ours, unit, *_ in row["deaths"]
                    if ours and unit in WORKERS
                ]
                evidence = review_orders(path, side, expected_ticks, game["positions"])
            except Exception as exc:  # noqa: BLE001 - keep tracker review and retry the decoder
                data["summary"]["command_error"] = type(exc).__name__
            else:
                attach_orders(data, game, side, evidence.worker_orders)
                data.update(
                    obstacle_attacks=evidence.obstacle_attacks,
                    bunker_retries=evidence.bunker_retries,
                    repairs=evidence.repairs,
                    air_focus=evidence.air_focus,
                    brood_morphs=evidence.brood_morphs,
                    combat_morphs=evidence.combat_morphs,
                    worker_moves=evidence.worker_moves,
                    trains=evidence.trains,
                    larva_starts=evidence.larva_starts,
                    reversals=evidence.reversals,
                )
                data["summary"].update(
                    repair_peak=max((r["peak"] for r in evidence.repairs), default=0),
                    reversals=len(evidence.reversals),
                    opposed=sum(r.get("sample", {}).get("opposed", False) for r in evidence.reversals),
                    train_commands=len(evidence.trains),
                    larva_starts=sum(len(r["tags"]) for r in evidence.larva_starts),
                    grouped_trains=sum(len(t["tags"]) > 1 for t in evidence.trains),
                    shared_redirects=sum(
                        any(len(d["tags"]) >= 2 for d in burst["redirects"])
                        for burst in evidence.worker_orders
                    ),
                    obstacle_attacks=len(evidence.obstacle_attacks),
                    bunker_retries=sum(
                        len(site["attempts"]) for site in evidence.bunker_retries
                    ),
                    air_focus=len(evidence.air_focus),
                    delayed_workers=sum(len(m["waiting"]) for m in evidence.worker_moves),
                    morph_starts=len(evidence.combat_morphs),
                    morph_deaths=sum(
                        m["outcome"] == "Killed by enemy" for m in evidence.combat_morphs
                    ),
                    contested_morphs=sum(
                        len(m["tags"]) for m in evidence.brood_morphs if m["enemy"]
                    ),
                )
            payload = encode(data)
            save(folder / (key + ".json"), payload)
            save(folder / (key + ".html"), template.replace("/*DATA*/", payload))
            reviewed.append(
                dict(
                    data["summary"],
                    key=key,
                    stamp=stamp,
                    report_sha=hashlib.sha256(payload.encode()).hexdigest(),
                    situations=situation_index(data["periods"]),
                    defenses=defense_context(data["periods"], row),
                )
            )
        except Exception as exc:  # noqa: BLE001 - report individual replay failures and continue
            errors.append({"id": match, "name": row["name"], "error": str(exc)})
    return reviewed, errors


def publish(root):
    rows = json.loads((root / "all-events.json").read_text())
    coverage = json.loads((root / "coverage.json").read_text())
    files = {}
    for source in [root, *sorted(root.parent.glob(root.name + "-*"))]:
        for path in source.glob("[0-9]*.SC2Replay"):
            files.setdefault(path.stem, path)
    folder = root / "situations"
    folder.mkdir(exist_ok=True)
    groups = defaultdict(dict)
    for row in rows:
        groups[row["id"]][row["name"]] = row
    reviewed, errors = [], []
    template = Path(__file__).with_suffix(".html").read_text()
    # Invalidate on extractor edits as well as replay replacements and rating corrections.
    code = hashlib.sha256()
    code.update(
        (Path(__file__).resolve().parents[1] / "replay_commands.py").read_bytes()
    )
    for module in (
        "production_review",
        "production_commands",
        "loss_sources",
        "pro_losses",
        "friendly_fire",
        "decision_mining",
        "situations",
        "play_review",
        "clips",
    ):
        code.update(Path(__file__).with_name(module + ".py").read_bytes())
    previous = folder / "index.json"
    cached = {r["id"]: [] for r in rows}
    if previous.exists():
        try:
            prior = json.loads(previous.read_text())["games"]
        except (ValueError, KeyError, TypeError):
            prior = []
        for r in prior:
            if r["id"] in cached:
                cached[r["id"]].append(r)
    jobs = []
    for match, players in groups.items():
        try:
            path = files[str(match)]
            digest = code.copy()
            digest.update(path.read_bytes())
            digest.update(encode(players).encode())
            stamp = digest.hexdigest()
            if cached_reports(folder, template, stamp, players, cached[match]):
                reviewed.extend(cached[match])
            else:
                jobs.append((match, path, players, stamp, folder, template))
        except OSError as exc:
            errors.extend(
                {"id": match, "name": name, "error": str(exc)} for name in players
            )
    # Keep both sides of each replay together. Use a bounded pool for backfills
    # and avoid starting workers for an ordinary poll with one new match.
    if len(jobs) > 1:
        with ProcessPoolExecutor(max_workers=min(4, len(jobs))) as pool:
            results = list(pool.map(review_match, jobs))
    else:
        results = map(review_match, jobs)
    for reports, failures in results:
        reviewed.extend(reports)
        errors.extend(failures)
    reviewed.sort(key=lambda r: r["time"] or "", reverse=True)
    gaps = reconcile(
        coverage["expected"], reviewed, coverage.get("listing_regressions", ())
    )
    incomplete = sum(bool(r.get("command_error")) for r in reviewed)
    verified = {r["id"]: r["verified_losses"] for r in reviewed}
    reference = pro_losses(root.parent / "eval-loop/runtime/play", root / "pro-loss-cache")
    index = {"pro": reference, "games": reviewed, "errors": errors, "coverage": coverage, "gaps": gaps}
    from spell_review import attach
    attach(index, files, root.parent / "eval-loop/runtime/play", root / "spell-cache")
    save(folder / "index.json", encode(index))
    save(folder / "index.html", template.replace("/*DATA*/", encode(index)))
    print(
        f"Reviewed {len(reviewed)} perspectives in {len(groups)} matches, "
        f"{sum(verified.values())} verified combat losses, "
        f"{len(errors)} analysis errors, {incomplete} command errors, "
        f"{len(gaps)} coverage gaps"
    )
    return int(
        bool(errors or gaps or incomplete) or len(reviewed) != coverage["perspectives"]
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT)
    raise SystemExit(publish(parser.parse_args().root))
