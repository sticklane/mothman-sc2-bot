"""Export unscaled local drill formations from recorded player-view contacts."""

import argparse
import gzip
import hashlib
import json
import math
from collections import Counter
from pathlib import Path
from typing import NamedTuple

MAX_RADIUS = 12
MAX_SIDE = 64
# Racket telemetry names for which a unique SC2 data name is known.
ALIASES = {"hellbat": "helliontank", "observersiege": "observersiegemode"}
ATTACK = {23, 3674, 3771}
SIEGE = 388


class Kind(NamedTuple):
    id: int
    name: str
    armed: bool


class Unit(NamedTuple):
    tag: int
    name: str
    x: float
    y: float
    order: int
    target: int
    owner: int


def canonical(name):
    return "".join(ch for ch in name.casefold() if ch.isalnum())


def load_catalog(path):
    from s2clientprotocol.sc2api_pb2 import Response

    response = Response.FromString(path.read_bytes())
    if not response.HasField("data"):
        raise ValueError(f"{path} is missing SC2 ResponseData")
    groups = {}
    for unit in response.data.units:
        if unit.unit_id and unit.name:
            groups.setdefault(canonical(unit.name), {})[unit.unit_id] = Kind(
                unit.unit_id,
                unit.name,
                any(w.damage > 0 and w.range > 0 for w in unit.weapons),
            )
    return {
        key: next(iter(values.values()))
        for key, values in groups.items()
        if len(values) == 1
    }


def known_kind(name, catalog):
    key = canonical(name)
    return catalog.get(ALIASES.get(key, key))


def points(snapshot):
    units = {}
    duplicates = 0
    for owner, label in ((1, "ally"), (2, "enemy")):
        for raw in snapshot[label]:
            tag = raw["tag"]
            if (
                tag <= 0
                or raw.get("hp", 0) <= 0
                or not (math.isfinite(raw["x"]) and math.isfinite(raw["y"]))
            ):
                continue
            if tag in units:
                duplicates += 1
                continue
            units[tag] = Unit(
                tag,
                raw["type"],
                raw["x"],
                raw["y"],
                raw.get("order", 0),
                raw.get("target", 0),
                owner,
            )
    return sorted(units.values(), key=lambda u: (u.owner, u.tag)), duplicates


def frames(path, contains, start, end):
    with gzip.open(path, "rt", encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            if contains in row.get("log", "") and start <= row["open"]["frame"] <= end:
                yield row


def distance_squared(a, b):
    return (a.x - b.x) ** 2 + (a.y - b.y) ** 2


def offset(value):
    return round(float(value), 4) + 0.0


def engaged(anchor, enemies, sent):
    if anchor.order in ATTACK or anchor.tag in sent:
        return "attack_order"
    if anchor.order == SIEGE:
        return "siege_order"
    if any(unit.target == anchor.tag and unit.order in ATTACK for unit in enemies):
        return "visible_enemy_attack_target"
    return None


def stable_key(row, anchor, radius):
    fields = [
        row["log"],
        row["open"]["frame"],
        row["open"]["squad"],
        row["open"]["id"],
        anchor.tag,
        radius,
    ]
    digest = hashlib.sha256(
        json.dumps(fields, separators=(",", ":")).encode()
    ).hexdigest()
    return f"contact-{row['open']['frame']}-{digest[:20]}"


def candidates(
    row, catalog, *, radius, side, patch, matchup, source, data, anchor_kind=None
):
    snapshot = row["open"]
    units, duplicates = points(snapshot)
    kinds = {u.tag: known_kind(u.name, catalog) for u in units}
    sent = {
        tag
        for command in snapshot.get("wire", [])
        if command.get("ability") in ATTACK and command.get("result") == 1
        for tag in command.get("tags", [])
    }
    limit = radius**2
    for anchor in units:
        kind = kinds[anchor.tag]
        if (
            anchor.owner != 1
            or kind is None
            or not kind.armed
            or (anchor_kind is not None and kind.id != anchor_kind)
        ):
            continue
        local = [unit for unit in units if distance_squared(anchor, unit) <= limit]
        enemies = [
            unit for unit in local if unit.owner == 2 and kinds[unit.tag] is not None
        ]
        evidence = engaged(anchor, enemies, sent)
        if not enemies or evidence is None:
            continue
        supported = [u for u in local if kinds[u.tag] is not None]
        counts = Counter(u.owner for u in supported)
        if not all(1 <= counts[owner] <= MAX_SIDE for owner in (1, 2)):
            continue
        sorted_units = sorted(
            supported, key=lambda u: (u.owner, u.tag != anchor.tag, u.tag)
        )
        unknown = Counter(f"{u.owner}:{u.name}" for u in local if kinds[u.tag] is None)
        outside = Counter(u.owner for u in units if distance_squared(anchor, u) > limit)
        format_units = [
            [u.owner, kinds[u.tag].id, offset(u.x - anchor.x), offset(u.y - anchor.y)]
            for u in sorted_units
        ]
        result = {
            "key": stable_key(row, anchor, radius),
            "tick": snapshot["frame"],
            "side": side,
            "patch": patch,
            "matchup": matchup,
            "units": format_units,
            "contact": {
                "provenance": {
                    "contacts": str(source),
                    "data": str(data),
                    "log": row["log"],
                    "squad": snapshot["squad"],
                    "id": snapshot["id"],
                    "window_validation": row.get("validation", "unknown"),
                    "visibility": "player contact open, partial roster",
                },
                "anchor": {
                    "tag": anchor.tag,
                    "unit": kind.name,
                    "type_id": kind.id,
                    "xy": [offset(anchor.x), offset(anchor.y)],
                    "engagement": evidence,
                },
                "radius": radius,
                "dropped": {
                    "outside": [outside[1], outside[2]],
                    "unsupported": dict(sorted(unknown.items())),
                    "duplicate_tags": duplicates,
                    "invalid_rows": len(snapshot["ally"])
                    + len(snapshot["enemy"])
                    - len(units)
                    - duplicates,
                },
            },
        }
        rank = (
            min(counts[1], counts[2]),
            len(supported),
            -sum(unknown.values()),
            -min(distance_squared(anchor, u) for u in enemies),
            -anchor.tag,
        )
        yield rank, result


def select(rows, catalog, radii, limit, **kwargs):
    selected = []
    seen = set()
    ranked = [
        sorted(
            (
                item
                for row in rows
                for item in candidates(row, catalog, radius=radius, **kwargs)
            ),
            key=lambda item: (item[0], item[1]["key"]),
            reverse=True,
        )
        for radius in radii
    ]
    # Round robin over radii before taking a second sample of the same radius.
    cursors = [iter(bucket) for bucket in ranked]
    while len(selected) < limit and cursors:
        remaining = []
        for cursor in cursors:
            for _, result in cursor:
                geometry = tuple(map(tuple, result["units"]))
                if geometry not in seen:
                    selected.append(result)
                    seen.add(geometry)
                    remaining.append(cursor)
                    break
            if len(selected) == limit:
                break
        cursors = remaining
    return selected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("contacts", type=Path)
    parser.add_argument("data", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument(
        "--log-match", required=True, help="substring of the match's recorded log path"
    )
    parser.add_argument("--from-loop", type=int, required=True)
    parser.add_argument("--through-loop", type=int, required=True)
    parser.add_argument("--side", type=int, choices=(1, 2), default=1)
    parser.add_argument("--patch", default="unknown")
    parser.add_argument(
        "--matchup", choices=[f"{a}v{b}" for a in "TPZ" for b in "TPZ"], required=True
    )
    parser.add_argument(
        "--anchor-kind",
        type=int,
        help="require this SC2 unit type as the engaged anchor",
    )
    parser.add_argument(
        "--radius",
        type=float,
        action="append",
        help="local circle in map tiles (default 8, 10)",
    )
    parser.add_argument("--limit", type=int, default=2)
    args = parser.parse_args()
    radii = list(dict.fromkeys(args.radius or [8.0, 10.0]))
    if not (
        0 <= args.from_loop <= args.through_loop
        and args.limit > 0
        and args.patch
        and all(0 < radius <= MAX_RADIUS for radius in radii)
    ):
        parser.error("invalid range, limit, patch, or radius (0 < radius <= 12)")
    source, data = args.contacts.resolve(), args.data.resolve()
    rows = list(frames(source, args.log_match, args.from_loop, args.through_loop))
    fixtures = select(
        rows,
        load_catalog(data),
        radii,
        args.limit,
        side=args.side,
        patch=args.patch,
        matchup=args.matchup,
        source=source,
        data=data,
        anchor_kind=args.anchor_kind,
    )
    if not fixtures:
        parser.exit(1, "no eligible local engagement recorded\n")
    args.out.mkdir(parents=True, exist_ok=True)
    for fixture in fixtures:
        path = args.out / f"{fixture['key']}.json"
        path.write_text(
            json.dumps(fixture, separators=(",", ":"), allow_nan=False) + "\n",
            encoding="utf-8",
        )
        print(path)


if __name__ == "__main__":
    main()
