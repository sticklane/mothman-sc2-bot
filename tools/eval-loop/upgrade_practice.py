"""Report native ability purchases and casts from a recorded match and replay."""

import argparse
import json
from dataclasses import dataclass
from math import dist
from pathlib import Path

from assault_study import frames
from clips import hallucinated
from native_match_review import RACES
from native_opening import sha256
from play_review import parse


# IDs are from data/proto/ability_id.py and unit_typeid.py. Generic and
# unit-specific commands can appear for the same ability.
@dataclass(frozen=True)
class Ability:
    name: str
    tech: str
    order: int
    producers: tuple[int, ...]
    casts: tuple[int, ...]
    actors: tuple[int, ...]
    upgrade: str | None = None


ABILITIES = {
    "Terran": Ability(
        "Stim",
        "BarracksTechLab",
        730,
        (37,),
        (253, 380, 1683, 1684, 3675),
        (48, 51),
        "Stimpack",
    ),
    "Protoss": Ability(
        "Blink", "TwilightCouncil", 1593, (65,), (1442, 3687), (74,), "BlinkTech"
    ),
    "Zerg": Ability("Corrosive Bile", "RoachWarren", 2330, (110,), (2338,), (688,)),
}

STARTING_HALLS = {
    "Terran": ("CommandCenter", 18),
    "Protoss": ("Nexus", 59),
    "Zerg": ("Hatchery", 86),
}
UNIT_NAMES = {48: "Marine", 51: "Marauder", 74: "Stalker", 110: "Roach", 688: "Ravager"}


class Tracker:
    def __init__(self, side, ability, starting_hall):
        self.side = side
        self.ability = ability
        self.starting_hall = starting_hall
        self.hall = None
        self.units = {}
        self.tech = {}
        self.upgrades = []
        self.cocoons = {}
        self.ravagers = {}

    def observe(self, event):
        tick = event["_gameloop"]
        kind = event["_event"].rsplit(".", 1)[-1]
        if kind == "SUpgradeEvent":
            if (
                event["m_playerId"] == self.side
                and event["m_upgradeTypeName"].decode() == self.ability.upgrade
            ):
                self.upgrades.append(tick)
            return
        if "m_unitTagIndex" not in event:
            return
        tag = (event["m_unitTagIndex"] << 18) | event["m_unitTagRecycle"]
        if kind in ("SUnitInitEvent", "SUnitBornEvent"):
            if event["m_controlPlayerId"] != self.side or hallucinated(event):
                return
            name = event["m_unitTypeName"].decode()
            self.units[tag] = name
            if tick == 0 and name == self.starting_hall:
                self.hall = tag, (event["m_x"], event["m_y"])
            if kind == "SUnitBornEvent":
                self.complete_unit(name, tag, tick)
        elif tag in self.units:
            if kind == "SUnitDoneEvent":
                self.complete_unit(self.units[tag], tag, tick)
            elif kind == "SUnitTypeChangeEvent":
                name = event["m_unitTypeName"].decode()
                self.units[tag] = name
                if name == "RavagerCocoon":
                    self.cocoons[tag] = tick
                self.complete_unit(name, tag, tick)
            elif (
                kind in ("SUnitDiedEvent", "SUnitOwnerChangeEvent")
                and event.get("m_controlPlayerId") != self.side
            ):
                self.units.pop(tag)

    def complete_unit(self, name, tag, tick):
        if name == self.ability.tech:
            self.tech.setdefault(tag, tick)
        if name == "Ravager":
            self.ravagers.setdefault(tag, tick)


def tracker_tag(raw_tag):
    # The replay tracker uses the lower 32 bits of an observation's unit tag.
    return raw_tag & 0xFFFFFFFF


def own_units(frame):
    return {row[0]: row for row in frame["units"] if not row[1] and row[5] > 0}


def record(frame, command, tags, own):
    # Presence of any visible enemy within 16 tiles of an actor is a local
    # observation. It does not establish threat, intent, or the cast's value.
    visible = {tag for tag, cell in frame.get("enemy_cells", ()) if cell == 2}
    enemies = [row for row in frame["units"] if row[0] in visible and row[1]]
    return {
        "loop": frame["tick"],
        "ability": command["ability"],
        "tags": tags,
        "visible_enemy_nearby": any(
            dist(own[tag][3:5], enemy[3:5]) <= 16 for tag in tags for enemy in enemies
        ),
    }


def access(samples, tracker):
    ability = tracker.ability
    order_attempts = []
    orders = []
    cast_attempts = []
    casts = []
    excluded_casts = []
    first_units = {}
    first_eligible = None
    completions = {}
    upgrade = min(tracker.upgrades, default=None)
    for frame in samples:
        if "units" not in frame:
            continue
        tick = frame["tick"]
        own = own_units(frame)
        beneficiaries = (
            ability.actors if ability.upgrade else (*ability.producers, *ability.actors)
        )
        for row in own.values():
            if row[2] in beneficiaries:
                first_units.setdefault(UNIT_NAMES[row[2]], tick)
        tech_live = any(
            tracker.tech.get(tracker_tag(tag), tick + 1) <= tick for tag in own
        )
        if (
            first_eligible is None
            and tech_live
            and any(row[2] in beneficiaries for row in own.values())
        ):
            first_eligible = tick
        for cmd in frame["commands"]:
            if cmd["ability"] not in (ability.order, *ability.casts):
                continue
            is_order = cmd["ability"] == ability.order
            kinds = ability.producers if is_order else ability.actors
            tags = [
                tag
                for tag in dict.fromkeys(cmd["tags"])
                if tag in own and own[tag][2] in kinds
            ]
            detail = record(frame, cmd, tags, own) | {"code": cmd["code"]}
            (order_attempts if is_order else cast_attempts).append(detail)
            if cmd["code"] != 1:
                continue
            if is_order:
                if ability.upgrade:
                    tags = [
                        tag
                        for tag in tags
                        if tracker.tech.get(tracker_tag(tag), tick + 1) <= tick
                    ]
                elif not tech_live:
                    tags = []
                if tags:
                    orders.append(detail | {"tags": tags})
                continue
            if ability.upgrade:
                attributed = upgrade is not None and any(
                    o["loop"] < upgrade for o in orders
                )
                valid = tags if attributed and tick >= upgrade else []
            else:
                valid = []
                for tag in tags:
                    key = tracker_tag(tag)
                    cocoon = tracker.cocoons.get(key, -1)
                    completion = tracker.ravagers.get(key, tick + 1)
                    if cocoon < completion <= tick and any(
                        tag in o["tags"] and o["loop"] < cocoon for o in orders
                    ):
                        valid.append(tag)
            missing = sorted(set(cmd["tags"]) - set(valid))
            if missing or not valid:
                excluded_casts.append(detail | {"tags": missing})
            if valid:
                casts.append(detail | {"tags": valid})
    if ability.upgrade:
        if upgrade is not None:
            order = next((o for o in reversed(orders) if o["loop"] < upgrade), None)
            if order is not None:
                completions[ability.upgrade] = {
                    "loop": upgrade,
                    "order_loop": order["loop"],
                }
    else:
        for tag, tick in tracker.ravagers.items():
            cocoon = tracker.cocoons.get(tag, -1)
            order = next(
                (
                    o
                    for o in reversed(orders)
                    if o["loop"] < cocoon < tick
                    and any(tracker_tag(raw) == tag for raw in o["tags"])
                ),
                None,
            )
            if order is not None:
                completions[str(tag)] = {
                    "loop": tick,
                    "order_loop": order["loop"],
                    "cocoon_loop": cocoon,
                }
    return {
        "ability": ability.name,
        "tech": ability.tech,
        "first_tech_complete_loop": min(tracker.tech.values(), default=None),
        "first_live_units": first_units,
        "first_tech_with_beneficiary_loop": first_eligible,
        "order_attempts": order_attempts,
        "accepted_orders": orders,
        "tracker_upgrade_loops": tracker.upgrades,
        "tracker_ravager_birth_loops": tracker.ravagers,
        "linked_completions": completions,
        "unlinked_tracker_completion": (
            len(tracker.upgrades) > len(completions)
            if ability.upgrade
            else len(tracker.ravagers) > len(completions)
        ),
        "cast_attempts": cast_attempts,
        "accepted_live_casts": casts,
        "unlinked_accepted_casts": excluded_casts,
    }


def review(match, path=None):
    race = match["race"]
    side = match["player_id"]
    if side not in (1, 2) or match["study"]["start"] != 4 or race not in ABILITIES:
        raise ValueError(
            "expected race, player side and native study starting at loop 4"
        )
    samples = frames(match, allow_terminal=True)
    path = Path(path if path is not None else match["replay_path"])
    if sha256(path) != match["replay_sha256"]:
        raise ValueError("replay hash mismatch")
    hall_name, hall_kind = STARTING_HALLS[race]
    tracker = Tracker(side, ABILITIES[race], hall_name)
    game = parse(path, on_tracker_event=tracker.observe)
    if (
        game["end"] != match["end_tick"]
        or RACES[game["bases"][str(side)][0]] != race
        or match["opponent"] not in ("Random", RACES[game["bases"][str(3 - side)][0]])
    ):
        raise ValueError("replay clock or races differ")
    own = {tracker_tag(tag): row for tag, row in own_units(samples[1]).items()}
    if tracker.hall is None:
        raise ValueError("missing starting hall in replay")
    tag, xy = tracker.hall
    if tag not in own or own[tag][2] != hall_kind or dist(own[tag][3:5], xy) >= 1:
        raise ValueError("replay and study starting hall differ")
    return {
        "race": race,
        "side": side,
        "map": match["map"],
        "seed": match["seed"],
        "binary_sha256": match["binary_sha256"],
        "replay_sha256": match["replay_sha256"],
        "result": match["result"],
        "end_loop": match["end_tick"],
        **access(samples, tracker),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("matches", type=Path, nargs="+")
    parser.add_argument(
        "--context",
        choices=("quiet", "contested"),
        default=None,
        help="optional fixture label for this set of matches",
    )
    args = parser.parse_args()
    for path in args.matches:
        try:
            report = review(json.loads(path.read_bytes()))
        except (ValueError, KeyError, OSError) as error:
            parser.exit(1, f"{path}: {error}\n")
        print(
            json.dumps({"match": str(path), "fixture_context": args.context, **report})
        )


if __name__ == "__main__":
    main()
