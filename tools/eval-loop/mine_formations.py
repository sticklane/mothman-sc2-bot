"""Export small, oriented formations around a sampled army unit from local pro replays.

Tracker positions are sparse, rounded and not player vision. Each exported
file records one observed geometry. Missing units, visibility, health,
upgrades, cooldown and terrain are unknown. Contacts with sampled unsupported
units, completed armed structures, or nearby worker-credited kills are omitted.
"""

import argparse
import json
import math
import re
from collections import Counter
from pathlib import Path

from clips import WORKERS
from mine_contact_formations import MAX_SIDE as CONTACT_LIMIT
from mine_fights import CONTACT_RADIUS, position_samples
from play_review import NonDuel, exclusion, parse
from replay_archive import OUTPUT, digest, load, paths

CLOSE_RANGE = 6  # Marine range and tracker coordinate rounding.
EARLY_END = 10752  # Eight minutes at Faster.
MAX_SIDE = 5
KILL_WINDOW = 120  # Shared with the casualty-anchored replay miner.

# Unit names and IDs verified against the captured SC2 ResponseData.
GROUND_COMBATANTS = {
    "Marine": 48,
    "Reaper": 49,
    "Ghost": 50,
    "Marauder": 51,
    "Thor": 52,
    "Hellion": 53,
    "SiegeTankSieged": 32,
    "SiegeTank": 33,
    "VikingAssault": 34,
    "HellionTank": 484,
    "WidowMine": 498,
    "WidowMineBurrowed": 500,
    "ThorAP": 691,
    "Cyclone": 692,
}
SUPPORT = {
    "VikingFighter": 35,
    "Medivac": 54,
    "Banshee": 55,
    "Raven": 56,
    "Battlecruiser": 57,
    "Liberator": 689,
    "LiberatorAG": 734,
}
UNIT_IDS = GROUND_COMBATANTS | SUPPORT
PROTOSS_COMBATANTS = {
    "Adept": 311,
    "Archon": 141,
    "Carrier": 79,
    "Colossus": 4,
    "DarkTemplar": 76,
    "Immortal": 83,
    "Oracle": 495,
    "Sentry": 77,
    "Stalker": 74,
    "Tempest": 496,
    "VoidRay": 80,
    "Zealot": 73,
}
ZERG_COMBATANTS = {
    "Baneling": 9,
    "BroodLord": 114,
    "Hydralisk": 107,
    "LurkerMPBurrowed": 503,
    "Mutalisk": 108,
    "Queen": 126,
    "Ravager": 688,
    "Roach": 110,
    "Ultralisk": 109,
    "Zergling": 105,
}
OTHER_SUPPORT = {
    "Corruptor": 112,
    "Disruptor": 694,
    "HighTemplar": 75,
    "Infestor": 111,
    "LurkerMP": 502,
    "Observer": 82,
    "ObserverSiegeMode": 1911,
    "Overlord": 106,
    "OverlordTransport": 893,
    "Overseer": 129,
    "OverseerSiegeMode": 1912,
    "Phoenix": 78,
    "SwarmHostMP": 494,
    "Viper": 499,
    "WarpPrism": 81,
    "WarpPrismPhasing": 136,
}
ALL_UNIT_IDS = UNIT_IDS | PROTOSS_COMBATANTS | ZERG_COMBATANTS | OTHER_SUPPORT
# These aircraft can fire on the Marine. Non-shooting support joins the roster
# but cannot by itself establish the contact.
GROUND_THREATS = GROUND_COMBATANTS.keys() | {"Banshee", "Battlecruiser", "LiberatorAG"}
ARMED_STRUCTURES = {"Bunker", "PlanetaryFortress", "AutoTurret", "MissileTurret"}
ALL_DEFENSES = ARMED_STRUCTURES | {
    "PhotonCannon",
    "PylonOvercharged",
    "ShieldBattery",
    "SpineCrawler",
    "SporeCrawler",
}
ANCHORS = {
    "T": {"Marine"},
    "P": {"Adept", "Stalker", "Zealot"},
    "Z": {"Hydralisk", "Roach", "Zergling"},
}
MATCHUPS = tuple(f"{ours}v{theirs}" for ours in ANCHORS for theirs in ANCHORS)


def formations(
    key, game, *, through_loop=EARLY_END, matchup="TvT", max_side=MAX_SIDE, actors=None
):
    """Yield anchor tag and formation. Identical rosters share one anchor per tick."""
    if not 1 <= max_side <= CONTACT_LIMIT:
        raise ValueError(f"max_side must be between 1 and {CONTACT_LIMIT}")
    default = matchup == "TvT"
    unit_ids = UNIT_IDS if default else ALL_UNIT_IDS
    defenses = ARMED_STRUCTURES if default else ALL_DEFENSES
    threats = (
        GROUND_THREATS
        if default
        else (GROUND_THREATS | PROTOSS_COMBATANTS.keys() | ZERG_COMBATANTS.keys())
    )
    anchors = ANCHORS[matchup[0]]
    own_sides = {
        int(side) for side, base in game["bases"].items() if base[0] == matchup[0]
    }
    structures = [
        (x, y, ready, dead)
        for _, _, name, x, y, ready, dead, *_ in game["buildings"]
        if name in defenses and ready is not None
    ]
    worker_kills = [
        (tick, x, y)
        for tick, _, _, x, y, killer, _ in game["kills"]
        if killer in WORKERS
    ]
    for tick, raw in sorted(position_samples(game).items()):
        if tick > through_loop:
            break
        if actors is not None and tick not in actors:
            continue
        sample = sorted((tag, unit) for tag, unit in raw.items() if unit[1] in unit_ids)
        unsupported = [
            (x, y)
            for _, name, x, y in raw.values()
            if name not in unit_ids and not name.startswith("Beacon")
        ]
        unsupported.extend(
            (x, y)
            for x, y, ready, dead in structures
            if ready <= tick and (dead is None or tick < dead)
        )
        unsupported.extend(
            (x, y) for when, x, y in worker_kills if abs(tick - when) <= KILL_WINDOW
        )
        seen = set()
        for anchor, (side, kind, x, y) in sample:
            # Filter before roster deduplication so the observed actor anchors the drill.
            if actors is not None and (side, anchor) not in actors[tick]:
                continue
            if (
                side not in own_sides
                or kind not in anchors
                or not any(
                    owner != side
                    and name in threats
                    and math.hypot(tx - x, ty - y) <= CLOSE_RANGE
                    for _, (owner, name, tx, ty) in sample
                )
            ):
                continue
            local = [
                (tag, owner, name, tx - x, ty - y)
                for tag, (owner, name, tx, ty) in sample
                if math.hypot(tx - x, ty - y) <= CONTACT_RADIUS
            ]
            if any(
                math.hypot(tx - x, ty - y) <= CONTACT_RADIUS for tx, ty in unsupported
            ):
                continue
            friendly = sum(owner == side for _, owner, *_ in local)
            if not (
                1 <= friendly <= max_side and 1 <= len(local) - friendly <= max_side
            ):
                continue
            roster = side, tuple(tag for tag, *_ in local)
            if roster in seen:
                continue
            seen.add(roster)
            local.sort(key=lambda u: (u[1] != side, u[0] != anchor, u[0]))
            row = {
                "key": key,
                "tick": tick,
                "side": side,
                "patch": game["patch"],
                "units": [
                    [1 if owner == side else 2, unit_ids[name], dx, dy]
                    for _, owner, name, dx, dy in local
                ],
            }
            if max(friendly, len(local) - friendly) > MAX_SIDE:
                row["contact"] = {
                    "source": "tracker",
                    "radius": CONTACT_RADIUS,
                    "anchor": anchor,
                }
            if not default:
                row["matchup"] = matchup
            yield anchor, row


def reviewed_keys(folder, key_prefix, matchup):
    index = json.loads((folder / "players.json").read_bytes())
    return {
        row["key"]
        for row in index["rows"]
        if row["match"] == matchup
        and row["key"].startswith(key_prefix)
        and re.fullmatch(r"pro[0-9a-f]{64}", row["key"])
    }


def reviewed_games(folder, key_prefix, matchup="TvT"):
    for key in sorted(reviewed_keys(folder, key_prefix, matchup)):
        yield key, load(folder, key)


def pack_games(folder, key_prefix, matchup="TvT", *, review=OUTPUT):
    # A raw replay is professional only if its bytes match a reviewed entry.
    authorized = reviewed_keys(review, key_prefix, matchup)
    seen = set()
    for replay in sorted(paths([folder])):
        key = f"pro{digest(replay)}"
        if key in seen or key not in authorized:
            continue
        seen.add(key)
        try:
            yield key, parse(replay)
        except NonDuel:
            continue
        except (OSError, ValueError, KeyError) as exc:
            raise ValueError(f"cannot read local replay {replay}") from exc


def export(
    games, output, *, through_loop, matchup="TvT", max_side=MAX_SIDE, enemy_unit=None
):
    output.mkdir(parents=True, exist_ok=True)
    eligible = "eligible_tvt" if matchup == "TvT" else "eligible_matchup"
    counts = Counter({"games": 0, eligible: 0, "exported": 0})
    races = sorted(matchup[::2])
    for key, game in games:
        counts["games"] += 1
        if (
            exclusion(game)
            or sorted(base[0] for base in game["bases"].values()) != races
        ):
            continue
        counts[eligible] += 1
        for anchor, row in formations(
            key, game, through_loop=through_loop, matchup=matchup, max_side=max_side
        ):
            if enemy_unit and not any(
                owner == 2 and kind == ALL_UNIT_IDS[enemy_unit]
                for owner, kind, *_ in row["units"]
            ):
                continue
            destination = output / f"{key}-{row['tick']}-{row['side']}-{anchor}.json"
            destination.write_text(json.dumps(row, separators=(",", ":")) + "\n")
            counts["exported"] += 1
    return counts


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument(
        "output", type=Path, help="directory for individual formation JSON files"
    )
    source = cli.add_mutually_exclusive_group()
    source.add_argument(
        "--review", type=Path, default=OUTPUT, help="local reviewed tracker cache"
    )
    source.add_argument(
        "--pack",
        type=Path,
        help="local SC2Replay files checked against the default reviewed cache",
    )
    cli.add_argument(
        "--matchup", choices=MATCHUPS, default="TvT", help="anchor side first"
    )
    cli.add_argument(
        "--key", default="", help="only keys with this prefix, including 'pro'"
    )
    cli.add_argument(
        "--through-loop",
        type=int,
        default=EARLY_END,
        help="last tracker loop, inclusive",
    )
    cli.add_argument(
        "--max-side",
        type=int,
        default=MAX_SIDE,
        help=f"maximum units per side (1 to {CONTACT_LIMIT}, default {MAX_SIDE}), larger groups use the native contact format",
    )
    cli.add_argument(
        "--enemy-unit",
        choices=sorted(ALL_UNIT_IDS),
        help="require this enemy in the local formation, retaining both complete groups",
    )
    args = cli.parse_args()
    if not 1 <= args.max_side <= CONTACT_LIMIT:
        cli.error(f"--max-side must be between 1 and {CONTACT_LIMIT}")
    if args.through_loop < 0:
        cli.error("--through-loop must be nonnegative")
    folder = args.pack if args.pack is not None else args.review
    if not folder.is_dir():
        cli.error(f"input directory does not exist: {folder}")
    games = (
        pack_games(folder, args.key, args.matchup)
        if args.pack is not None
        else reviewed_games(folder, args.key, args.matchup)
    )
    print(
        json.dumps(
            export(
                games,
                args.output,
                through_loop=args.through_loop,
                matchup=args.matchup,
                max_side=args.max_side,
                enemy_unit=args.enemy_unit,
            ),
            sort_keys=True,
        )
    )


if __name__ == "__main__":
    main()
