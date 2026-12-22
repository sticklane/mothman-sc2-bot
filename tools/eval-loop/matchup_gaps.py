"""Compare production, kills and casualties by race matchup in full replays."""

import argparse
import json
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from tempfile import NamedTemporaryFile

from clips import ReplayCueError, _streams, hallucinated
from loss_sources import BUILDINGS, FREE, MORPHS, UNITS, source_type
from play_review import BASE, FPS, HALLS, clean
from production_review import DEFAULT
from pro import _replay_tools
from volley_timing import inventory

PRO = DEFAULT.parent / "eval-loop/runtime/play"
BAND = round(300 * FPS)
PER_MINUTE = round(60 * FPS)
GAME_LIMIT = 5
WINDOW = round(30 * FPS)
UNKNOWN = "?"
ALIASES = {
    "BarracksFlying": "Barracks",
    "FactoryFlying": "Factory",
    "StarportFlying": "Starport",
    "CommandCenterFlying": "CommandCenter",
    "OrbitalCommandFlying": "OrbitalCommand",
    "SupplyDepotLowered": "SupplyDepot",
    "ObserverSiegeMode": "Observer",
    "OverseerSiegeMode": "Overseer",
    "WarpPrismPhasing": "WarpPrism",
    "Viking": "VikingFighter",
    "Lurker": "LurkerMP",
    "RoachBurrowed": "Roach",
}
WORKERS = {"SCV", "Probe", "Drone"}
UNTRACKED = {"Egg", "Larva", "ReaperPlaceholder"}
COST = {**UNITS, **BUILDINGS}


def unit_type(name):
    base = source_type(name)
    return ALIASES.get(base, base)


def category(name):
    if name in WORKERS:
        return "worker"
    if name in BUILDINGS or name.startswith("CreepTumor") or name == "AutoTurret":
        return "building"
    if name == "Interceptor":
        return "product"
    if name in UNITS:
        return "unit"
    if name == UNKNOWN:
        return "unknown attacker"
    return "other"


def cost(raw, name):
    if raw in FREE or name in FREE:
        return 0
    return COST.get(MORPHS.get(raw, raw), COST.get(name, 0))


@dataclass
class Life:
    owner: int
    raw: str
    start: int
    active: bool
    illusion: bool = False
    creator: tuple | None = None


@dataclass
class Entity:
    metrics: dict = field(default_factory=lambda: defaultdict(Counter))
    first: int | None = None

    def enter(self, tick, complete):
        self.metrics[tick // BAND]["starts" if not complete else "entries"] += 1
        if complete and (self.first is None or tick < self.first):
            self.first = tick

    def exposure(self, start, end, active):
        for band in range(start // BAND, (end + BAND - 1) // BAND):
            loops = min(end, (band + 1) * BAND) - max(start, band * BAND)
            if loops > 0:
                self.metrics[band]["alive_loops" if active else "construction_loops"] += loops


def replay_evidence(events, end):
    """Keep tracker tag lifetimes and credit each enemy death to one killer."""
    live, retired = {}, {}
    entities = {1: defaultdict(Entity), 2: defaultdict(Entity)}
    losses = {1: [], 2: []}
    races = {}

    def entity(life):
        return entities[life.owner][unit_type(life.raw)]

    def relevant(life):
        return life.owner in entities and life.raw not in UNTRACKED and not life.illusion

    def enter(life, tick):
        if relevant(life):
            entity(life).enter(tick, life.active)

    def finish(life, tick):
        if relevant(life):
            entity(life).exposure(life.start, tick, life.active)

    for e in events:
        if "m_unitTagIndex" not in e:
            continue
        kind = e["_event"].rsplit(".", 1)[-1]
        tick = e["_gameloop"]
        tag = e["m_unitTagIndex"], e["m_unitTagRecycle"]
        old = live.get(tag)
        if kind in ("SUnitInitEvent", "SUnitBornEvent"):
            raw = clean(e["m_unitTypeName"])
            owner = e["m_controlPlayerId"]
            if not tick and raw in BASE and owner in entities:
                races[owner] = BASE[raw]
            if old:
                finish(old, tick)
            creator = (e.get("m_creatorUnitTagIndex"), e.get("m_creatorUnitTagRecycle"))
            life = Life(owner, raw, tick, kind == "SUnitBornEvent" and raw not in MORPHS,
                        hallucinated(e), creator)
            live[tag] = life
            enter(life, tick)
        elif old and kind == "SUnitDoneEvent" and not old.active:
            finish(old, tick)
            old.start, old.active = tick, True
            enter(old, tick)
        elif old and kind in ("SUnitTypeChangeEvent", "SUnitOwnerChangeEvent"):
            raw = clean(e["m_unitTypeName"]) if kind == "SUnitTypeChangeEvent" else old.raw
            owner = e.get("m_controlPlayerId", old.owner)
            if owner == old.owner and unit_type(old.raw) == unit_type(raw):
                old.raw = raw
                continue
            finish(old, tick)
            active = (old.active or old.raw in MORPHS) and raw not in MORPHS
            life = Life(owner, raw, tick, active, old.illusion, old.creator)
            live[tag] = life
            enter(life, tick)
        elif old and kind == "SUnitDiedEvent":
            del live[tag]
            retired[tag] = old
            finish(old, tick)
            killer = e.get("m_killerPlayerId")
            if not relevant(old) or killer != 3 - old.owner:
                continue
            name = unit_type(old.raw)
            value = cost(old.raw, name)
            taken = entity(old).metrics[tick // BAND]
            taken["losses"] += 1
            taken["loss_value"] += value
            taken["unfinished_losses"] += not old.active
            killer_tag = e.get("m_killerUnitTagIndex"), e.get("m_killerUnitTagRecycle")
            credited = live.get(killer_tag) or retired.get(killer_tag)
            source = unit_type(credited.raw) if credited and not credited.illusion else UNKNOWN
            counts = {"kills": 1, "worker_kills": int(name in WORKERS),
                      "building_kills": int(category(name) == "building"),
                      "hall_kills": int(old.raw in HALLS), "kill_value": value}
            entities[killer][source].metrics[tick // BAND].update(counts)
            carrier = None
            if source == "Interceptor":
                creator = live.get(credited.creator) or retired.get(credited.creator)
                if creator and creator.raw == "Carrier" and creator.owner == killer and not creator.illusion:
                    carrier = creator.raw
                    entities[killer][carrier].metrics[tick // BAND].update(
                        {"product_" + metric: n for metric, n in counts.items()}
                    )
            death = (tick, name, source, value)
            losses[old.owner].append(death + (carrier,) if carrier else death)
    for life in live.values():
        finish(life, end)
    if set(races) != {1, 2}:
        raise ValueError("Missing starting town halls")
    return {
        side: {
            "matchup": races[side] + "v" + races[3 - side],
            "entities": {
                name: {"first": entity.first, "bands": entity.metrics}
                for name, entity in entities[side].items()
            },
            "losses": losses[side],
        }
        for side in (1, 2)
    }


def decode(path):
    try:
        with _streams(path) as (archive, header, protocol):
            stream = archive.read_file("replay.tracker.events")
            end = header["m_elapsedGameLoops"]
            data = replay_evidence(protocol.decode_replay_tracker_events(stream), end)
    except (ModuleNotFoundError, ReplayCueError):
        tools = _replay_tools()
        archive = tools.StdlibMPQArchive(str(path))
        protocol = tools.StdlibS2Protocol
        header = protocol.decode_replay_header(archive.header["user_data_header"]["content"])
        stream = archive.read_file("replay.tracker.events")
        end = header["m_elapsedGameLoops"]
        data = replay_evidence(protocol.decode_replay_tracker_events(stream), end)
    version = header["m_version"]
    patch = ".".join(str(version[k]) for k in ("m_major", "m_minor", "m_revision"))
    return end, patch, data


def jobs(bot, pro):
    published = json.loads((bot / "situations/index.json").read_text())
    local_paths = {}
    for folder in [bot, *sorted(bot.parent.glob(bot.name + "-*"))]:
        for path in folder.glob("[0-9]*.SC2Replay"):
            local_paths.setdefault(path.stem, path)
    grouped = defaultdict(dict)
    for row in published["games"]:
        key = str(row["id"])
        side = int(row["key"].split("-")[-1])
        fields = ("name", "enemy", "version", "outcome", "build_tag", "opening", "map", "time")
        grouped[key][side] = {k: row[k] for k in fields if k in row}
    for key, sides in grouped.items():
        yield "bot", key, local_paths.get(key), sides
    qualified = json.loads((pro / "players.json").read_text())
    grouped.clear()
    for row in qualified["rows"]:
        fields = ("name", "opp", "year", "opening", "map")
        grouped[row["key"][3:]][row["side"]] = {k: row[k] for k in fields}
    for key, _, path in inventory(pro):
        yield "pro", key, path, grouped[key]


def read_game(job):
    cohort, key, path, sides = job
    if path is None:
        return {"cohort": cohort, "key": key, "error": "Replay file unavailable"}
    try:
        end, patch, evidence = decode(path)
    except Exception as exc:
        return {"cohort": cohort, "key": key, "error": f"{type(exc).__name__}: {exc}"}
    return {
        "cohort": cohort, "key": key, "end": end, "patch": patch, "path": str(path),
        "sides": {side: sides[side] | evidence[side] for side in sorted(sides)},
        "opponents": {side: evidence[3 - side]["entities"] for side in sorted(sides)},
        "enemy_losses": {side: evidence[3 - side]["losses"] for side in sorted(sides)},
    }


def scan(args):
    with NamedTemporaryFile(mode="w", dir=args.raw.parent, delete=False) as stream:
        pending = Path(stream.name)
        try:
            with ProcessPoolExecutor(max_workers=args.workers) as pool:
                for i, result in enumerate(pool.map(read_game, jobs(args.bot, args.pro), chunksize=4), 1):
                    stream.write(json.dumps(result, separators=(",", ":")) + "\n")
                    if i % 100 == 0:
                        print(f"Decoded {i} replay files", flush=True)
            stream.close()
            pending.replace(args.raw)
        finally:
            pending.unlink(missing_ok=True)




@dataclass
class Rate:
    total: Counter = field(default_factory=Counter)
    games: set = field(default_factory=set)
    events: set = field(default_factory=set)

    def add(self, key, values, metric):
        self.total.update(values)
        if values.get("alive_loops"):
            self.games.add(key)
        if values.get(metric):
            self.events.add(key)


def compare_rates(strata, metric):
    """Use the same opening and game-phase weights for both populations."""
    cohorts = ("bot", "pro")
    raw = {c: Counter() for c in cohorts}
    played = {c: set() for c in cohorts}
    events = {c: set() for c in cohorts}
    common_games = {c: set() for c in cohorts}
    common_events = {c: set() for c in cohorts}
    common_exposure = Counter()
    common_counts = Counter()
    average = Counter()
    weight = 0
    common = []
    for (opening, band), rates in sorted(strata.items()):
        for cohort, data in rates.items():
            raw[cohort].update(data.total)
            played[cohort].update(data.games)
            events[cohort].update(data.events)
        if opening == "Unknown" or not all(
            c in rates and len(rates[c].games) >= GAME_LIMIT for c in cohorts
        ):
            continue
        loops = {c: rates[c].total["alive_loops"] for c in cohorts}
        counts = {c: rates[c].total[metric] for c in cohorts}
        w = min(loops.values())
        weight += w
        common.append({"opening": opening, "band": band, "counts": counts, "loops": loops})
        for c in cohorts:
            average[c] += w * counts[c] * PER_MINUTE / loops[c]
            common_games[c].update(rates[c].games)
            common_events[c].update(rates[c].events)
            common_exposure[c] += loops[c]
            common_counts[c] += counts[c]
    return {
        c: {
            "count": raw[c][metric],
            "active_minutes": round(raw[c]["alive_loops"] / PER_MINUTE, 2),
            "construction_minutes": round(raw[c]["construction_loops"] / PER_MINUTE, 2),
            "active_games": len(played[c]),
            "event_games": len(events[c]),
            "common_games": len(common_games[c]),
            "common_event_games": len(common_events[c]),
            "common_minutes": round(common_exposure[c] / PER_MINUTE, 2),
            "common_count": common_counts[c],
            "matched_rate": round(average[c] / weight, 4) if weight else None,
        }
        for c in cohorts
    } | {"strata": common}


VIEWS = {
    "offense_workers": ("own", "worker_kills"),
    "offense_buildings": ("own", "building_kills"),
    "offense_halls": ("own", "hall_kills"),
    "offense_value": ("own", "kill_value"),
    "offense_kills": ("own", "kills"),
    "defense_workers": ("enemy", "worker_kills"),
    "defense_buildings": ("enemy", "building_kills"),
    "defense_halls": ("enemy", "hall_kills"),
    "defense_value": ("enemy", "kill_value"),
    "defense_kills": ("enemy", "kills"),
    "asset_losses": ("own", "completed_losses"),
}


def example(game, side, payload, losses, first, last):
    counts = Counter(row[1] for row in losses)
    return {
        "id": game["key"], "side": side, "patch": game["patch"],
        "opening": payload.get("opening", "Unknown"), "replay": game["path"],
        "player": payload["name"], "enemy": payload.get("enemy", payload.get("opp")),
        "first_seconds": round(first / FPS, 1), "last_seconds": round(last / FPS, 1),
        "losses": dict(counts), "estimate": sum(row[3] for row in losses),
    }


def examples(game, side, payload, ours, theirs):
    for direction, losses in (("own", theirs), ("enemy", ours), ("asset", ours)):
        groups = defaultdict(list)
        for row in losses:
            tick, victim, killer, value, *parent = row
            name = victim if direction == "asset" else killer
            groups[name].append(row)
            if direction != "asset" and parent:
                groups[parent[0]].append(row)
        for name, rows in groups.items():
            for mode, predicate in (
                ("worker", lambda r: r[1] in WORKERS),
                ("building", lambda r: category(r[1]) == "building"),
                ("value", lambda r: r[3] > 0),
            ):
                best = []
                score = 0
                end = 0
                selected = list(filter(predicate, rows))
                for start, row in enumerate(selected):
                    while end < len(selected) and selected[end][0] < row[0] + WINDOW:
                        end += 1
                    subset = selected[start:end]
                    this_score = sum(r[3] for r in subset) if mode == "value" else len(subset)
                    if this_score > score:
                        best, score = subset, this_score
                if best:
                    point = example(game, side, payload, best, best[0][0], best[-1][0])
                    yield (direction, name, mode), score, point


def analyze(raw, output, year=None):
    scans = Counter()
    counts = Counter()
    duration = Counter()
    errors = []
    rate_rows = defaultdict(lambda: defaultdict(dict))
    populations = Counter()
    fielded = defaultdict(Counter)
    targets = Counter()
    highlights = defaultdict(list)
    quiet = defaultdict(list)
    cols = ("reached", "fielded")
    with raw.open() as stream:
        for line in stream:
            game = json.loads(line)
            cohort, key = game["cohort"], game["key"]
            if year is not None and cohort == "pro" and "sides" in game:
                if not all((p.get("year") or 0) >= year for p in game["sides"].values()):
                    continue
            scans[cohort] += 1
            if "error" in game:
                errors.append(game)
                continue
            end = game["end"]
            for side, payload in game["sides"].items():
                match = payload["matchup"]
                opening = payload.get("opening", "Unknown")
                counts[cohort, match, game["patch"]] += 1
                duration[cohort, match] += end
                player_key = key
                for cutoff in range(BAND, min(4 * BAND, end) + 1, BAND):
                    populations[match, opening, cohort, cutoff] += 1
                rival = game["opponents"][side]
                for direction, entities in (("own", payload["entities"]), ("enemy", rival)):
                    for name, data in entities.items():
                        if data["first"] is not None:
                            for cutoff in range(BAND, min(4 * BAND, end) + 1, BAND):
                                if data["first"] <= cutoff:
                                    fielded[match, direction, name][opening, cohort, cutoff] += 1
                        if cohort == "bot" and direction == "own" and data["first"] is not None:
                            combined = Counter()
                            for values in data["bands"].values():
                                combined.update(values)
                                for metric, count in values.items():
                                    if metric.startswith("product_"):
                                        combined[metric.removeprefix("product_")] += count
                            for kind, metric in (("worker", "worker_kills"), ("building", "building_kills"),
                                                 ("value", "kill_value")):
                                if combined["alive_loops"] < 2 * PER_MINUTE or combined[metric]:
                                    continue
                                point = example(game, int(side), payload, [], data["first"], end)
                                point["active_minutes"] = round(combined["alive_loops"] / PER_MINUTE, 2)
                                bank = quiet[match, name, kind]
                                bank.append(point)
                                bank.sort(key=lambda row: row["active_minutes"], reverse=True)
                                del bank[3:]
                        for band, values in data["bands"].items():
                            values["completed_losses"] = values.get("losses", 0) - values.get("unfinished_losses", 0)
                            for metric, count in list(values.items()):
                                if metric.startswith("product_"):
                                    values[metric.removeprefix("product_")] = values.get(metric.removeprefix("product_"), 0) + count
                            for view, (role, metric) in VIEWS.items():
                                if role != direction:
                                    continue
                                rates = rate_rows[match, view, name][opening, int(band)]
                                if cohort not in rates:
                                    rates[cohort] = Rate()
                                rates[cohort].add(player_key, values, metric)
                for direction, deaths in (("own", game["enemy_losses"][side]), ("enemy", payload["losses"])):
                    for tick, victim, source, *_ in deaths:
                        band = tick // BAND
                        targets[cohort, match, opening, direction, band, source, victim] += 1
                for group, score, point in examples(
                    game, int(side), payload, payload["losses"], game["enemy_losses"][side]
                ):
                    bank = highlights[cohort, match, *group]
                    if len(bank) < 3 or score > bank[-1][0]:
                        bank.append((score, point))
                        bank.sort(key=lambda row: row[0], reverse=True)
                        del bank[3:]
    report_rows = []
    for (match, view, name), data in sorted(rate_rows.items()):
        direction, metric = VIEWS[view]
        mode = "worker" if view.endswith("workers") else "building" if view.endswith(("buildings", "halls")) else "value"
        if view == "asset_losses":
            direction = "asset"
        row = {"matchup": match, "view": view, "name": name, "category": category(name)}
        row.update(compare_rates(data, metric))
        row["examples"] = {c: [p for _, p in highlights[c, match, direction, name, mode]]
                           for c in ("bot", "pro")}
        if view.startswith("offense"):
            row["bot_zero_outcome_examples"] = quiet[match, name, mode]
        report_rows.append(row)
    opportunities = []
    for (match, direction, name), appearances in sorted(fielded.items()):
        if direction != "own" or category(name) not in ("unit", "building", "worker"):
            continue
        for opening, cutoff in sorted({(opening, cutoff) for opening, _, cutoff in appearances}):
            row = {"matchup": match, "name": name, "opening": opening, "seconds": round(cutoff / FPS)}
            for c in ("bot", "pro"):
                row[c] = dict(zip(cols, (populations[match, opening, c, cutoff],
                                         appearances[opening, c, cutoff])))
            opportunities.append(row)
    report = {
        "method": {
            "rate": "Enemy-attributed outcomes per active entity-minute. Common opening and five-minute phase strata, weighted by the smaller cohort exposure. At least five distinct replay IDs with exposure in each cohort and stratum.",
            "fielding": "Cumulative completion within same opponent opening and clock checkpoint, among perspectives lasting through it. Different own builds, tech plans, patches and opponent strength remain.",
            "groups": "Bot or pro side actual race from starting town hall. Defense measures opposing attacker opportunity. Asset losses are completed own assets killed.",
            "carrier": "Carrier rates include last hits by its tracker-linked Interceptors. Interceptor rates also show those direct kills. Kill-source by victim counts use direct sources only.",
            "examples": "Highest matching 30-second loss bursts. Replay time uses 22.4 loops per second.",
        },
        "earliest_pro_year": year,
        "files": dict(scans), "errors": errors,
        "perspectives": [dict(cohort=c, matchup=m, patch=p, count=n) for (c, m, p), n in sorted(counts.items())],
        "minutes": [dict(cohort=c, matchup=m, minutes=round(t / PER_MINUTE, 2))
                    for (c, m), t in sorted(duration.items())],
        "rates": report_rows, "fielding": opportunities,
        "kills_by_target": [dict(cohort=c, matchup=m, opening=o, direction=d, band=b,
                                 attacker=a, victim=v, count=n)
                            for (c, m, o, d, b, a, v), n in sorted(targets.items())],
    }
    output.mkdir(parents=True, exist_ok=True)
    (output / "matchup-gaps.json").write_text(json.dumps(report, separators=(",", ":")) + "\n")
    (output / "report.md").write_text(render(report))




def priority(rows, view):
    choices = []
    for row in rows:
        if row["view"] != view or row["category"] not in ("unit", "building", "worker"):
            continue
        bot, pro = row["bot"], row["pro"]
        if min(bot["common_games"], pro["common_games"]) < 10:
            continue
        worse, better = (pro, bot) if view.startswith("offense") else (bot, pro)
        if worse["common_count"] < 20 or worse["common_event_games"] < 5:
            continue
        gap = worse["matched_rate"] - better["matched_rate"]
        if gap <= 0 or gap < worse["matched_rate"] * 0.25:
            continue
        choices.append((gap * bot["common_minutes"], row))
    return [row for _, row in sorted(choices, key=lambda pair: pair[0], reverse=True)]


def replay_link(item):
    first = round(item["first_seconds"])
    if item["id"].isdigit():
        return f"game {item['id']}, {first // 60}:{first % 60:02d}, {item['player']}"
    return f"{item['id'][:10]}, {first // 60}:{first % 60:02d}, {item['player']}"


def render(report):
    num = Counter()
    sizes = defaultdict(Counter)
    for row in report["perspectives"]:
        counts = row["count"]
        num[row["cohort"]] += counts
        sizes[row["cohort"]][row["patch"]] += counts
    lines = [
        "# Matchup gaps in production replays",
        "",
        f"The replay scan includes {num['bot']:,} Mothman perspectives and {num['pro']:,} "
        f"pro perspectives from {sum(report['files'].values()):,} replay files. "
        f"{len(report['errors'])} files did not decode.",
        "",
    ]
    if report["earliest_pro_year"] is not None:
        lines.extend([f"Pro cohort starts in {report['earliest_pro_year']}.", ""])
    for side, counts in sizes.items():
        lines.append(f"- {side.capitalize()} patch counts " + ", ".join(f"{p} ({n})" for p, n in counts.items()) + ".")
    lines += [
        "",
        "Rates use active unit or building minutes in shared opponent-opening and five-minute "
        "game-phase groups with a classified opening. Each group needs at least five exposed "
        "replay IDs in both cohorts. "
        "The priority rows need ten shared exposed replay IDs per cohort, five games with the "
        "higher-rate outcome and at least a 25% difference. Last hits miss damage, zoning, healing, "
        "transport, scouting, friendly fire and most non-damaging spells. Bot and pro patch sets do not overlap. Build plans, "
        "opponent skill and patch mechanics can all affect the result. Carrier rates include "
        "its tracker-linked Interceptors. The Interceptor row also displays those direct kills.",
        "",
    ]
    sections = [
        ("Worker offense", "offense_workers", "worker kills"),
        ("Worker defense", "defense_workers", "worker kills by enemy sources"),
        ("Building offense", "offense_buildings", "building kills"),
        ("Building defense", "defense_buildings", "building kills by enemy sources"),
        ("Combat and structure value on offense", "offense_value", "estimated replacement value killed"),
        ("Heavy casualties", "defense_value", "estimated replacement value lost"),
        ("Own units and buildings lost", "asset_losses", "completed assets killed by the enemy"),
    ]
    for title, view, unit in sections:
        lines += [f"## {title}", "",
                  f"Rates use {unit} per active asset-minute. The two sample sizes are exposed replay "
                  "IDs and the next two are matched active asset-minutes.",
                  "",
                  "| Matchup | Asset | Bot rate | Pro rate | Replay IDs | Minutes | Replay example |",
                  "|---|---|---:|---:|---:|---:|---|"]
        found = priority(report["rates"], view)
        for row in found[:7]:
            b, p = row["bot"], row["pro"]
            over = "pro" if view.startswith("offense") else "bot"
            example_set = row["examples"][over]
            if view.startswith("offense") and row.get("bot_zero_outcome_examples"):
                example_set = row["bot_zero_outcome_examples"]
            case = replay_link(example_set[0]) if example_set else ""
            lines.append(
                f"| {row['matchup']} | {row['name']} | {b['matched_rate']:.3f} | {p['matched_rate']:.3f} | "
                f"{b['common_games']}/{p['common_games']} | {b['common_minutes']:.0f}/{p['common_minutes']:.0f} | {case} |"
            )
        if not found:
            lines.append("| | No rows cleared the evidence thresholds | | | | | |")
        lines.append("")
    lines += [
        "## Fielding differences worth checking",
        "",
        "Each row compares completed fielding by a fixed cutoff against the same opponent opening. "
        "Only games lasting through that cutoff count. These are build-selection leads for replay "
        "review. Compare actual technology and choices before calling a capability missing.",
        "",
        "| Matchup | Opponent opening | Time | Asset | Mothman | Pros |",
        "|---|---|---:|---|---:|---:|",
    ]
    candidates = []
    for row in report["fielding"]:
        b, p = row["bot"], row["pro"]
        if min(b["reached"], p["reached"]) < 12 or p["fielded"] < 8 or row["opening"] == "Unknown":
            continue
        difference = p["fielded"] / p["reached"] - b["fielded"] / b["reached"]
        if difference >= 0.3 and row["name"] not in {"Reactor", "TechLab", "AutoTurret"}:
            candidates.append((difference, row))
    seen = set()
    for _, row in sorted(candidates, key=lambda item: item[0], reverse=True):
        key = row["matchup"], row["name"]
        if key in seen:
            continue
        seen.add(key)
        b, p = row["bot"], row["pro"]
        lines.append(
            f"| {row['matchup']} | {row['opening']} | {row['seconds'] // 60}:00 | {row['name']} | "
            f"{b['fielded']}/{b['reached']} | {p['fielded']}/{p['reached']} |"
        )
        if len(seen) == 15:
            break
    lines += ["", "The JSON includes the full rate table, exposure and event counts, fielding "
              "opportunities, kill-source by victim counts, and replay paths.", ""]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bot", type=Path, default=DEFAULT)
    parser.add_argument("--pro", type=Path, default=PRO)
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--year", type=int, help="earliest professional replay year in analysis")
    parser.add_argument("--raw", type=Path, required=True)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--refresh", action="store_true", help="replace the raw replay cache")
    args = parser.parse_args()
    if args.refresh or args.output is None or not args.raw.exists():
        scan(args)
    if args.output is not None:
        analyze(args.raw, args.output, args.year)


if __name__ == "__main__":
    main()
