"""Export Nexus contact geometry for repeated live native formation drills."""

import argparse
import json
import math
from pathlib import Path
from typing import NamedTuple

from study_formations import sha, write_json

NEXUS = 59
ZEALOT = 73
STALKER = 74
PROBE = 84
ZERGLING = 105
ADEPT = 311
CONTACT_RADIUS = 4.5
LOOPS = (3320, 3420)


class Unit(NamedTuple):
    tag: int
    enemy: bool
    kind: int
    x: float
    y: float
    health_shield: float
    cooldown: float
    order_target: int | None

    def distance(self, other):
        return math.hypot(self.x - other.x, self.y - other.y)

    def placement(self, anchor):
        return [2 if self.enemy else 1, self.kind, self.x - anchor.x, self.y - anchor.y]

    def observed(self):
        return {
            "source_tag": self.tag,
            "source_xy": [self.x, self.y],
            "observed_health_shield": self.health_shield,
            "observed_cooldown": self.cooldown,
            "observed_order_target": self.order_target,
        }


def contact(frame):
    units = [Unit(*row) for row in frame["units"]]
    if len({unit.tag for unit in units}) != len(units):
        raise ValueError(f"duplicate observed tag at loop {frame['tick']}")
    contacts = []
    for nexus in units:
        if not (nexus.enemy and nexus.kind == NEXUS and nexus.health_shield > 0):
            continue
        local = [
            unit
            for unit in units
            if unit.health_shield > 0 and unit.distance(nexus) <= CONTACT_RADIUS
        ]
        lings = sorted(
            (unit for unit in local if not unit.enemy and unit.kind == ZERGLING),
            key=lambda unit: unit.tag,
        )
        zealots = sorted(
            (unit for unit in local if unit.enemy and unit.kind == ZEALOT),
            key=lambda unit: (unit.distance(nexus), unit.tag),
        )
        if zealots and any(unit.order_target == nexus.tag for unit in lings):
            contacts.append((nexus, lings, zealots))
    if len(contacts) != 1:
        raise ValueError(
            f"expected one targeted, defended Nexus at loop {frame['tick']}"
        )
    return contacts[0]


def formations(capture, provenance, patch):
    host, guest = capture["host"], capture["guest"]
    if (host["race"], guest["race"]) != ("Zerg", "Protoss"):
        raise ValueError("expected Zerg host and Protoss guest")
    frames = {frame["tick"]: frame for frame in host["study"]["frames"]}
    for tick in LOOPS:
        nexus, lings, zealots = contact(frames[tick])
        placements = [(unit.placement(nexus), unit.observed()) for unit in lings]
        placements.append((nexus.placement(nexus), nexus.observed()))
        defenders = [(unit.placement(nexus), unit.observed()) for unit in zealots]
        variants = [("fortified", defenders)]
        if tick == LOOPS[-1]:
            variants.extend([("one-zealot", defenders[:1]), ("exposed", [])])
            replaced = zealots[-1]
            _, _, dx, dy = replaced.placement(nexus)
            for name, kind in (("stalker", STALKER), ("adept", ADEPT)):
                variants.append(
                    (
                        f"zealot-{name}",
                        defenders[:-1]
                        + [([2, kind, dx, dy], {"replaces_source_tag": replaced.tag})],
                    )
                )
            variants.append(("probe-route", defenders + [([2, PROBE, 5.0, -2.0], {})]))

        for name, selected in variants:
            units, roster = zip(*(placements + selected), strict=True)
            retained_tags = {unit.get("source_tag") for unit in roster}
            yield {
                "key": f"fortified-nexus-{tick}-{name}",
                "tick": tick,
                "side": host["player_id"],
                "patch": patch,
                "matchup": "ZvP",
                "units": list(units),
                "contact": {
                    "provenance": provenance,
                    "variant": name,
                    "geometry": "Nexus-relative offsets translated to open terrain",
                    "live_setup": "Fresh spawns at each lane with default health, cooldowns, upgrades and orders",
                    "anchor": {
                        "tag": nexus.tag,
                        "type_id": NEXUS,
                        "xy": [nexus.x, nexus.y],
                    },
                    "radius": CONTACT_RADIUS,
                    "roster": list(roster),
                    "omitted_defender_tags": [
                        unit.tag for unit in zealots if unit.tag not in retained_tags
                    ],
                },
            }


def finish_fixture(fixture):
    return {
        **fixture,
        "key": fixture["key"] + "-finish",
        "structure_vitals": [2, 1],
        "contact": {
            **fixture["contact"],
            "variant": "finish",
            "live_setup": "Enemy Nexus set to 2 life and 1 shield. Other units spawn fresh.",
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--patch", default="4.10.0", help="source observation patch")
    parser.add_argument(
        "--finish", action="store_true", help="also test a nearly destroyed Nexus"
    )
    args = parser.parse_args()
    source = args.capture.resolve()
    try:
        capture = json.loads(source.read_text())
        provenance = {
            "capture": str(source),
            "capture_sha256": sha(source),
            "replay_sha256": capture["replay_sha256"],
            "map": capture["map"],
            "seed": capture["seed"],
            "visibility": "host player observation",
        }
        fixtures = list(formations(capture, provenance, args.patch))
        if args.finish:
            fixtures.extend(
                finish_fixture(f)
                for f in fixtures.copy()
                if f["contact"]["variant"] == "fortified"
            )
        args.output.mkdir(parents=True, exist_ok=True)
        for fixture in fixtures:
            write_json(args.output / f"{fixture['key']}.json", fixture)
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))
    print(f"Wrote {len(fixtures)} formations to {args.output}")


if __name__ == "__main__":
    main()
