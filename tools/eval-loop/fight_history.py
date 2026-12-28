"""Import archived tactical drills into the tracker benchmark.

Use python fight_history.py RUNS > history.jsonl with the replay dependencies
available. Coverage goes to stderr. Never infer starting health, position or
energy from later combat events. Death labels include only starting tags.
"""

import argparse
import hashlib
import json
import math
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from pathlib import Path

from clips import _streams

HORIZON = 179  # Eight seconds at 22.4 game loops per second.
CASTERS = {
    "viper",
    "sentry",
    "ghost",
    "infestor",
    "infestor-burrowed",
    "queen",
    "raven",
    "high-templar",
    "shield-battery",
}
ALIASES = {"helliontank": "hellbat", "swarmhostmp": "swarmhost"}
# Arena ignores these temporary units when reporting the roster.
IGNORE = {
    "broodling",
    "broodlingescort",
    "larva",
    "invisibletargetdummy",
    "interceptor",
    "kd8charge",
    "forcefield",
}
WINNERS = {"Mothman": "win", "MicroDummy": "loss", "Draw": "draw"}
BASES = {"hatchery": "Zerg", "commandcenter": "Terran", "nexus": "Protoss"}
MODES = [
    {"siegetank", "siegetanksieged"},
    {"vikingfighter", "vikingassault"},
    {"hellbat", "hellion"},
    {"thor", "thorap"},
    {"liberator", "liberatorag"},
    {"supplydepot", "supplydepotlowered"},
    {"warpprism", "warpprismphasing"},
    {"observer", "observersiegemode"},
    {"overseer", "overseersiegemode"},
]


def canonical(s):
    key = s.lower().replace("-", "")
    return ALIASES.get(key, key)


@dataclass
class Replay:
    path: Path
    end: int
    engine: str
    bases: dict = field(default_factory=dict)
    births: dict = field(default_factory=dict)
    deaths: dict = field(default_factory=dict)
    changes: list = field(default_factory=list)
    transfers: list = field(default_factory=list)
    killers: dict = field(default_factory=dict)


def read_replay(path):
    with _streams(path) as (archive, header, protocol):
        build = header["m_version"]["m_baseBuild"]
        game = Replay(path, header["m_elapsedGameLoops"], f"SC2_x64_Base{build}")
        for e in protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        ):
            if "m_unitTagIndex" not in e:
                continue
            tag = protocol.unit_tag(e["m_unitTagIndex"], e["m_unitTagRecycle"])
            t = e["_gameloop"]
            kind = e["_event"].split(".")[-1]
            if kind in ("SUnitBornEvent", "SUnitInitEvent"):
                player = e["m_controlPlayerId"]
                name = canonical(e["m_unitTypeName"].decode())
                x, y = e["m_x"], e["m_y"]
                if player not in (1, 2):
                    continue
                if not t and name in BASES:
                    game.bases[player] = (BASES[name], x, y)
                if t:
                    game.births[tag] = (t, player, name, x, y)
            elif kind == "SUnitDiedEvent":
                game.deaths[tag] = t
                if (
                    e.get("m_killerUnitTagIndex") is not None
                    and e.get("m_killerUnitTagRecycle") is not None
                ):
                    game.killers[tag] = protocol.unit_tag(
                        e["m_killerUnitTagIndex"], e["m_killerUnitTagRecycle"]
                    )
            elif kind == "SUnitTypeChangeEvent":
                game.changes.append((t, tag, canonical(e["m_unitTypeName"].decode())))
            elif kind == "SUnitOwnerChangeEvent":
                game.transfers.append((t, tag))
    return game


def energy(name, side, spec):
    # The arena applies a scalar or per-type override only to the first army.
    default = 140 if name == "viper" else 120
    setting = spec.get("p1_energy") if side == "p1" else None
    if isinstance(setting, dict):
        setting = setting.get(name, setting.get("default"))
    value = default if setting is None else float(setting)
    if not 0 <= value <= 200:
        raise ValueError("bad energy")
    return min(100 if name == "shield-battery" else 200, value)


def eligible(row, spec):
    if row["opponent_mode"] != "dummy" or row["scoring_mode"] != "combat":
        return "not combat dummy"
    if row.get("allow_macro") or spec.get("allow_macro"):
        return "macro"
    if spec.get("p1_loaded_transports") or spec.get("p2_loaded_transports"):
        return "cargo"
    if row["winner"] not in WINNERS:
        return "missing winner"
    if (row["race"], row["enemy_race"]) != (spec["our_race"], spec["enemy_race"]):
        return "foreign matchup"
    length = row["end_loop"] - row["start_loop"]
    if (
        row["start_loop"] < 0
        or length <= 0
        or length < HORIZON
        and row["win_type"] != "ko"
    ):
        return "short"
    for side in ("p1", "p2"):
        if (
            not row[side + "_start_cnt"]
            or sum(row[side + "_start_types"].values()) != row[side + "_start_cnt"]
        ):
            return "missing roster"
        if len(row["applied_" + side + "_upgrade_ids"]) != len(row[side + "_upgrades"]):
            return "unconfirmed upgrades"


def check_opening(game, start):
    # Killing Zerg structures during setup can spawn unlisted attackers.
    # Check the tracker because the setup filter can hide them from a bot.
    for tag, (born, _, kind, _, _) in game.births.items():
        if kind == "broodling" and born <= start < game.deaths.get(tag, math.inf):
            raise ValueError("setup Broodling alive at release")


def reconstruct(game, row, spec, estimate):
    start = row["start_loop"]
    stop = min(start + HORIZON, row["end_loop"])
    if game.end < row["end_loop"]:
        raise ValueError("truncated replay")
    check_opening(game, start)
    if tuple(game.bases.get(z, (None,))[0] for z in (1, 2)) != (
        row["race"],
        row["enemy_race"],
    ):
        raise ValueError("foreign replay")
    if (
        row.get("p1_start_xy")
        and math.dist(game.bases[1][1:], row["p1_start_xy"]) > 1.5
    ):
        raise ValueError("wrong spawn")
    # A mode change preserves the tag. Use only the mode at the start.
    current = {tag: ty for t, tag, ty in game.changes if t <= start}
    roster = {}
    for tag, (born, z, ty, x, y) in game.births.items():
        if born > start or game.deaths.get(tag, math.inf) <= start:
            continue
        name = current.get(tag, ty)
        if name not in IGNORE:
            roster[tag] = (z, name, x, y)
    units = {"p1": [], "p2": []}
    used = False
    for z, side in enumerate(units, 1):
        need = row[side + "_start_types"]
        names = {canonical(n): n for n in need}
        for tag, (owner, name, x, y) in roster.items():
            if owner != z:
                continue
            if name not in names:
                raise ValueError("roster mismatch")
            name = names[name]
            unit = {"id": tag, "type": name, "x": x, "y": y}
            if estimate and name in CASTERS:
                unit["energy"] = energy(name, side, spec)
                used = True
            units[side].append(unit)
        if Counter(u["type"] for u in units[side]) != need:
            raise ValueError("roster mismatch")
    # Reject changes that a fixed starting-tag death label cannot represent.
    if any(tag in roster and t <= stop for t, tag in game.transfers):
        raise ValueError("owner change")
    if any(
        start < t <= stop and ty == "archon" for t, _, ty, _, _ in game.births.values()
    ):
        raise ValueError("merge")
    for t, tag, new in game.changes:
        if tag not in roster or not start < t <= stop:
            continue
        old = roster[tag][1]
        if old.removesuffix("burrowed") != new.removesuffix("burrowed") and not any(
            {old, new} <= g for g in MODES
        ):
            raise ValueError("morph")
    result = dict(
        id=row["id"],
        category=row["category"],
        terrain=row["terrain"],
        matchup=row["race"][0] + "v" + row["enemy_race"][0],
        start_loop=start,
        loops=stop - start,
        winner=WINNERS[row["winner"]],
        engine=game.engine,
        replay=str(game.path),
        energy_estimated=used,
        **units,
    )
    for side, army in units.items():
        dead = [u["id"] for u in army if game.deaths.get(u["id"], math.inf) <= stop]
        if (
            stop == row["end_loop"]
            and len(army) - len(dead) != row[side + "_alive_cnt"]
        ):
            raise ValueError("incomplete KO")
        result[side + "_dead"] = dead
        result[side + "_upgrades"] = row[side + "_upgrades"]
    return result


def validated(path, sha):
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != sha:
        raise ValueError("bad checksum")
    return json.loads(data)


def report(folder):
    manifest = json.loads((folder / "manifest.json").read_bytes())
    job = json.loads((folder.parent / "job.json").read_bytes())
    raw = json.loads((folder / "arena.raw.json").read_bytes())
    final = validated(folder / "arena.json", manifest["report_sha256"])
    catalog = validated(folder / "catalog.json", manifest["catalog_sha256"])[
        "scenarios"
    ]
    if (
        manifest["status"] != "complete"
        or manifest["runner_returncode"] != 0
        or manifest["missing_scenarios"]
        or manifest["fault_scenarios"]
        or raw["mode"] != "duel"
        or raw["opponent_mode"] != "dummy"
    ):
        raise ValueError("incomplete report")
    revision = job[folder.name]
    if (
        raw["rev_id"] != revision
        or manifest["snapshot_revision"]["rev_id"] != revision
        or final["rev_id"] != revision
    ):
        raise ValueError("foreign revision")
    scenarios = raw["scenarios"]
    if len(scenarios) != len(final["scenarios"]) or len(
        {r["id"] for r in scenarios}
    ) != len(scenarios):
        raise ValueError("ambiguous report")
    for r, f in zip(scenarios, final["scenarios"]):
        if any(f.get(key) != value for key, value in r.items()):
            raise ValueError("changed report")
    specs = {s["id"]: s for s in catalog}
    if len(specs) != len(catalog):
        raise ValueError("ambiguous catalog")
    return raw, specs


def collect(folder, stats, estimate):
    raw, catalog = report(folder)
    groups = defaultdict(list)
    for row in raw["scenarios"]:
        stats["rows"] += 1
        reason = eligible(row, catalog[row["id"]])
        if reason:
            stats[reason] += 1
        else:
            groups[row["race"], row["enemy_race"]].append(row)
    for (race, enemy), rows in groups.items():
        games = []
        for f in sorted(
            (folder / "replays").glob(f"arena_dummy_*{race}_vs_{enemy}_*.SC2Replay")
        ):
            try:
                game = read_replay(f)
            except ImportError:
                raise
            except Exception:  # noqa: BLE001 - third-party tracker decoders vary by build
                stats["unreadable replays"] += 1
                continue
            if game.engine == raw["engine"]:
                games.append(game)
        # Older archives can have several sequential drills per replay.
        # Never use the same part of one replay for two different drills.
        matched = defaultdict(list)
        for row in rows:
            matches = []
            errors = []
            for game in games:
                if game.end < row["end_loop"]:
                    continue
                try:
                    matches.append(reconstruct(game, row, catalog[row["id"]], estimate))
                except ValueError as exc:
                    errors.append(str(exc))
            if len(matches) != 1:
                stats[
                    "ambiguous"
                    if matches
                    else (errors[0] if errors else "missing replay")
                ] += 1
                continue
            match = matches[0]
            matched[match["replay"]].append((row["start_loop"], row["end_loop"], match))
        by_id = {}
        for group in matched.values():
            for start, end, sample in group:
                if any(
                    start < b and a < end and other is not sample
                    for a, b, other in group
                ):
                    stats["overlap"] += 1
                    continue
                by_id[sample["id"]] = sample
        for row in rows:
            if row["id"] in by_id:
                stats["accepted"] += 1
                yield dict(
                    run=folder.parent.name,
                    arm=folder.name,
                    revision=raw["rev_id"],
                    **by_id[row["id"]],
                )


def history(root, stats, estimate=False):
    for path in sorted(root.glob("*/*/arena.raw.json")):
        if path.parent.name not in ("baseline", "candidate"):
            continue
        counts = Counter()
        try:
            batch = list(collect(path.parent, counts, estimate))
        except (OSError, KeyError, ValueError, TypeError) as exc:
            stats["reports rejected"] += 1
            print(path, exc, file=sys.stderr)
            continue
        stats.update(counts)
        yield from batch


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runs", type=Path)
    parser.add_argument("--estimate-energy", action="store_true")
    args = parser.parse_args()
    stats = Counter()
    for sample in history(args.runs, stats, args.estimate_energy):
        print(json.dumps(sample, allow_nan=False, separators=(",", ":")))
    print(json.dumps(stats, sort_keys=True), file=sys.stderr)
