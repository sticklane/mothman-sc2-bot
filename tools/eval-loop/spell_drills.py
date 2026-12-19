"""Generate optional field drills from positions preceding named spell effects."""

import argparse
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

from drill_comparison import (
    EFFECTS,
    HALF,
    OUTPUT,
    RADIUS,
    UPGRADES,
    contacts,
    exclusion,
    load,
    perspective,
    position_samples,
    roster,
    save,
    trades,
    unit,
)
from interactions import indexed_windows
from mine_fights import RACES
from mix_drills import arena_module
from pair_events import tag
from play_review import clean, parse
from tactics import _verdict

CASTERS = {
    "ForceField": "sentry",
    "AdeptPhaseShift": "adept",
    "KD8Charge": "reaper",
    "PurificationNovaTargeted": "disruptor",
    "ParasiticBomb": "viper",
    "BuildAutoTurret": "raven",
    "HallucinationPhoenix": "sentry",
}


def field_units(game, scene, positions, names, upgrades):
    """Recreate both armies without dropping units or adding later research."""
    side = scene["side"]
    x, y = scene["xy"]
    result = {}
    players = (side, 3 - side)
    groups = [
        sorted(
            [unit(n), 1, px - x, py - y]
            for p, n, px, py in positions.values()
            if p == player and math.dist((x, y), (px, py)) <= RADIUS
        )
        for player in players
    ]
    # Reject the entire sample if a unit or defensive building
    # would be removed. Map geometry and health remain standardized.
    if any(name not in names for group in groups for name, *_ in group):
        return None
    if any(
        sorted(n for n, *_ in group) != sorted(army.elements())
        for group, army in zip(groups, (scene["our"], scene["enemy"]))
    ):
        return None
    for i, player in enumerate(players):
        prefix = f"p{i + 1}"
        race = RACES[game["bases"][str(player)][0]]
        result["our_race" if i == 0 else "enemy_race"] = race
        result[prefix + "_units"] = [
            [names[n], count, dx, dy] for n, count, dx, dy in groups[i]
        ]
        result[prefix + "_upgrades"] = sorted(
            u
            for u, spec in upgrades.items()
            if spec[0] == race and UPGRADES.get(u, u) in scene["upgrades"][player - 1]
        )
    return result


def probes(game, key, index, names, upgrades, pairs=None):
    by_tick = position_samples(game)
    for site in contacts(key, game, index, pairs or ()):
        tick = site["loop"]
        x, y = site["xy"]
        for side, ability in sorted(set(site["effects"])):
            if side not in (1, 2) or ability not in CASTERS:
                continue
            scene = perspective(site, side)
            if (
                scene["role"] != "field"
                or not scene["our"][CASTERS[ability]]
                or not scene["enemy"]
            ):
                continue
            # The spell must follow the sample. Do not begin with a
            # post-impact roster and ask the bot to repeat a past cast.
            events = [
                e
                for e in index["events"]
                if e[1:3] == [side, ability]
                and 0 < e[0] - tick < 120
                and math.dist(e[4:], (x, y)) <= RADIUS
            ]
            caster = None
            if pairs is not None:
                # The same spell can be cast simultaneously by several units.
                # Only use one whose exact creator was present at the start.
                caster = next(
                    (
                        e
                        for e in pairs
                        if e["kind"] == "product"
                        and e["target"] == ability
                        and e["side"] == side
                        and 0 < e["loop"] - tick < HALF
                        and e["caster_xy"]
                        and math.dist(e["caster_xy"], (x, y)) <= RADIUS
                        and math.dist(e["xy"], (x, y)) <= RADIUS
                        and unit(e["source"]) == CASTERS[ability]
                    ),
                    None,
                )
                if not caster:
                    continue
                events = [
                    [t, side, name, product, px, py]
                    for t, owner, name, product, px, py in index["events"]
                    if t == caster["loop"]
                    and owner in (0, side)
                    and name == ability
                    and [px, py] == caster["xy"]
                ]
            if not events:
                continue
            armies = field_units(game, scene, by_tick[tick], names, upgrades)
            if not armies:
                continue
            sid = f"sc2-effect-{key[3:15]}-{tick}-{side}-{x}-{y}-{ability.lower()}"
            result = {
                "id": sid,
                "category": "spellcasters",
                "tier": "regression",
                "description": f"{ability} in {game['map']} at loop {events[0][0]}",
                "source": "pro-tracker",
                "expected_abilities": [EFFECTS[ability]],
                "max_loops": 560,
                "fast_core": False,
                "reference": dict(scene, product=events[0], caster=caster),
            }
            yield {**result, **armies}


class SpawnMismatch(ValueError):
    """The requested units did not all spawn together exactly once."""


def check_spawn(row, births):
    """Accept only a unique one-tick spawn of both complete requested armies."""
    want = [Counter() for _ in range(2)]
    for i in range(2):
        for name, n, *_ in row[f"p{i + 1}_units"]:
            want[i][unit(name)] += n
    ticks = [t for t, groups in births.items() if groups == want]
    if len(ticks) != 1:
        raise SpawnMismatch(
            f"{row['id']}: expected one matching spawn, found {len(ticks)}"
        )
    return ticks[0]


def observations(row, folder, play=OUTPUT):
    # A single local scenario per replay keeps the ownership and outcome
    # unambiguous. Never credit a command without the named tracker product.
    rec = json.loads((folder / "stream.jsonl").read_text())
    verdict, _ = _verdict({"opponent_mode": "dummy"}, rec)
    if rec["id"] != row["id"] or verdict not in ("win", "loss", "draw"):
        raise ValueError(f"{folder}: {verdict} or wrong drill")
    (replay,) = (folder / "replays").glob("*.SC2Replay")
    births = defaultdict(lambda: [Counter(), Counter()])
    effects = []
    caster_births = {}
    ref = row["reference"]
    ability = ref["product"][2]

    def record(e):
        if not e["_event"].endswith(".SUnitBornEvent"):
            return
        player, t = e["m_controlPlayerId"], e["_gameloop"]
        if clean(e.get("m_creatorAbilityName") or b"") == ability:
            effects.append((t, tag(e, "m_creatorUnit")))
        if player not in (1, 2) or t <= 0:
            return
        births[t][player - 1][unit(clean(e["m_unitTypeName"]))] += 1
        if (
            player == 1
            and unit(clean(e["m_unitTypeName"])) == CASTERS[ability]
            and tag(e) is not None
        ):
            caster_births[tag(e)] = t

    game = parse(replay, on_tracker_event=record)
    if game["names"] != [rec["bot"], rec["p2_bot"]]:
        raise ValueError(f"{folder}: player mismatch")
    spawn = check_spawn(row, births)
    times = [
        t - spawn for t, i in effects if t >= spawn and caster_births.get(i) == spawn
    ]
    pro = load(play, ref["key"])
    # Use the same window for each side even when a drill ends early.
    # Check the full pro window separately for omitted support.
    span = min(HALF, rec["loops_simulated"])

    def pro_trades(length):
        return trades(
            (
                (owner, victim, killer)
                for t, owner, victim, x, y, killer, _ in pro["kills"]
                if 0 <= t - ref["loop"] < length
                and math.dist((x, y), ref["xy"]) <= RADIUS
            ),
            ref["armies"],
        )

    local = trades(
        (
            (owner, victim, killer)
            for t, owner, victim, x, y, killer, _ in game["kills"]
            if 0 <= t - spawn < span
        ),
        [roster(row, p) for p in ("p1", "p2")],
    )
    order = (ref["side"] - 1, 2 - ref["side"])
    full = pro_trades(HALF)
    matched = pro_trades(span)
    return {
        "span": span,
        "contact": rec.get("player_contact"),
        "pro_losses": [matched["losses"][i] for i in order],
        "local_losses": local["losses"],
        "missing_actors": [full["absent"][i] for i in order],
        "id": row["id"],
        "revision": rec["rev_id"],
        "local_build": game["build"],
        "result": verdict,
        "end": rec["end_reason"],
        "duration": rec["loops_simulated"],
        "verified": rec.get("spell_verified"),
        "spawn": spawn,
        "effect": ability,
        "local_offsets": times,
        "pro_offset": ref["product"][0] - ref["loop"],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "folder", type=Path, help="output directory from drill_comparison.py"
    )
    parser.add_argument("--play", type=Path, default=OUTPUT)
    parser.add_argument("--since", type=int, choices=[2024, 2025, 2026], default=2025)
    parser.add_argument(
        "--results", type=Path, help="prior runs, one subfolder per drill ID"
    )
    args = parser.parse_args()
    if args.results:
        catalog = json.loads((args.folder / "spell-drills.json").read_text())
        rows = []
        excluded = []
        for row in catalog["scenarios"]:
            try:
                rows.append(observations(row, args.results / row["id"], args.play))
            except SpawnMismatch as error:
                excluded.append({"id": row["id"], "reason": str(error)})
        save(args.folder / "spell-exclusions.json", json.dumps(excluded, indent=2))
        print(len(excluded), "excluded for spawn mismatch")
        save(args.folder / "spell-results.json", json.dumps(rows, indent=2))
        print(
            len(rows),
            "verified rosters,",
            sum(bool(r["local_offsets"]) for r in rows),
            "with the expected product",
        )
        return
    idx = json.loads((args.folder / "effects.json").read_text())
    keys = {
        r["key"]
        for r in json.loads((args.play / "players.json").read_text())["rows"]
        if r["year"] >= args.since
    }
    arena = arena_module()
    names = {unit(n): n for n in arena.UNIT_IDS}
    rows = []
    for key in sorted(keys):
        game = load(args.play, key)
        if exclusion(game) or key not in idx:
            continue
        pairs, _ = indexed_windows(args.folder / "pairs", key, game, RADIUS)
        rows.extend(probes(game, key, idx[key], names, arena.UPGRADE_SPECS, pairs))
    if not rows:
        raise SystemExit("No eligible spell situations")
    out = args.folder / "spell-drills.json"
    save(out, json.dumps({"schema_version": 3, "scenarios": rows}, indent=2))
    errors = arena.validate_scenarios(arena.load_scenarios(str(out)))
    if errors:
        raise ValueError(errors)
    print(len(rows), "drills", out)


if __name__ == "__main__":
    main()
