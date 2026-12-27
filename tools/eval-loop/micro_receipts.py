"""Collect local action labels from accepted Rust duel requests and prior observations."""

import hashlib
import json
import math
from pathlib import Path

from recipient_weapons import visible

ATTACK = {23, 3674}
MOVE = {16, 3794}
BLINK = {1442, 3687}
RACE = {"terran": "T", "protoss": "P", "zerg": "Z", "t": "T", "p": "P", "z": "Z"}


def load(path):
    return json.loads(path.read_bytes())


def basename(name):
    return (
        isinstance(name, str)
        and name not in ("", ".", "..")
        and Path(name).name == name
    )


def capture_games(folder):
    report = folder / "arena.json"
    if not report.is_file():
        return
    data = load(report)
    replays = folder / "replays"
    used = set()
    for row in data.get("scenarios", []):
        name = row.get("duel_inputs")
        if not name:
            continue
        if not basename(name) or ".inputs-" not in name:
            raise ValueError(f"Invalid duel capture path in {report}")
        capture = replays / name
        replay = replays / (name.split(".inputs-", 1)[0] + ".SC2Replay")
        if not (capture / "contacts.json").is_file() or not replay.is_file():
            continue
        (game,) = load(capture / "contacts.json")["games"]
        with replay.open("rb") as stream:
            sha = hashlib.file_digest(stream, "sha256").hexdigest()
        if (game["sha"], game["mid"], game["name"], game["start"], game["side"]) != (
            sha,
            sha + "-1",
            row["id"],
            row["start_loop"],
            1,
        ) or game["source"] != "duel-proxy":
            raise ValueError(f"Duel capture does not match {row['id']} in {report}")
        if sha in used:
            continue
        used.add(sha)
        yield data.get("map"), row, game, capture / game["mid"]


def setup_record(game_map, row, visible_at_start):
    """Key repeated layouts by their initial units and positions, independent of replay tags."""
    formation = (row.get("fight_snapshots") or {}).get("start") or {}
    lineups = []
    for side in ("p1", "p2"):
        roster = [
            [u.get(k) for k in ("type", "x", "y", "hp", "shield", "energy")]
            for u in formation.get(side, [])
        ]
        if not roster:
            alliance = 1 if side == "p1" else 4
            roster = [
                [
                    u.unit_type,
                    round(u.pos.x, 3),
                    round(u.pos.y, 3),
                    u.health,
                    u.shield,
                    u.energy,
                ]
                for u in visible_at_start.values()
                if u.alliance == alliance
            ]
        lineups.append(
            sorted(roster, key=lambda unit: json.dumps(unit, separators=(",", ":")))
        )
    setup = {
        "scenario": row["id"],
        "origin_match_id": row.get("origin_match_id"),
        "map": game_map,
        "start_loop": row["start_loop"],
        "start_point": row.get("p1_start_xy"),
        "starting_actor_tags": sorted(
            row.get("p1_start_tags")
            or [u.tag for u in visible_at_start.values() if u.alliance == 1]
        ),
        "starting_locations": lineups,
        "starting_upgrade_ids": [
            row.get("applied_p1_upgrade_ids"),
            row.get("applied_p2_upgrade_ids"),
        ],
        "seed": row.get("duel_seed"),
    }
    layout = {
        k: v
        for k, v in setup.items()
        if k not in ("starting_actor_tags", "start_loop", "seed")
    }
    signature = hashlib.sha256(
        json.dumps(layout, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()
    return setup, signature


def observation(path, tick):
    from s2clientprotocol import sc2api_pb2

    response = sc2api_pb2.Response()
    response.ParseFromString(path.read_bytes())
    frame = response.observation.observation
    if (
        not response.HasField("observation")
        or frame.game_loop != tick
        or frame.player_common.player_id != 1
    ):
        raise ValueError(f"Expected player-one observation at loop {tick}: {path}")
    return frame


def unit_sample(unit):
    fields = (
        "health",
        "health_max",
        "shield",
        "shield_max",
        "energy",
        "weapon_cooldown",
    )
    return {
        "tag": unit.tag,
        "kind": unit.unit_type,
        "point": [unit.pos.x, unit.pos.y],
        "buff_ids": list(unit.buff_ids),
        **{key: getattr(unit, key) if unit.HasField(key) else None for key in fields},
    }


def command_kind(order, enemies):
    ability, target = order["ability"], order.get("target") or 0
    point = order.get("x", 0), order.get("y", 0)
    point = point if all(math.isfinite(x) for x in point) and any(point) else None
    if ability in ATTACK:
        if target:
            return ("target" if target in enemies else None), None
        return ("attack" if point else None), point
    if ability in MOVE and not target and point:
        return "move", point
    if ability in BLINK and not target and point:
        return "blink", point
    if ability == 18 and not target:
        return "hold", None
    return None, None


def game_receipts(game_map, row, game, frames, kinds):
    from micro_imitation import (
        ACTIONS,
        NONCOMBAT,
        PREVIOUS,
        RADIUS,
        WINDOW,
        direction,
        geometry,
    )

    own = RACE.get(row.get("race", "").lower())
    other = RACE.get(row.get("enemy_race", "").lower())
    if not own or not other or not (frames / "sent.json").is_file():
        return
    start = game["start"]
    stop = row["end_loop"]
    sent = load(frames / "sent.json")
    at_start = observation(frames / f"{start}.pb", start)
    setup, signature = setup_record(game_map, row, visible(at_start))
    outcome = {
        name: row.get(name)
        for name in ("winner", "end_loop", "p1_lost_val", "p2_lost_val", "workers_lost")
    }
    past = {}
    for tick in sorted(map(int, sent)):
        if not start <= tick < stop:
            continue
        frame = at_start if tick == start else observation(frames / f"{tick}.pb", tick)
        units = {
            tag: u
            for tag, u in visible(frame).items()
            if not u.is_hallucination and (not u.HasField("health") or u.health > 0)
        }
        friends = {tag: u for tag, u in units.items() if u.alliance == 1}
        enemies = {tag: u for tag, u in units.items() if u.alliance == 4}
        friendly_points = [
            (tag, u.unit_type, u.pos.x, u.pos.y)
            for tag, u in friends.items()
            if u.unit_type in kinds
        ]
        enemy_points = [
            (tag, u.unit_type, u.pos.x, u.pos.y)
            for tag, u in enemies.items()
            if u.unit_type in kinds
        ]
        seen_this_tick = set()
        latest = {}
        for index, order in enumerate(sent[str(tick)]):
            if (
                type(order.get("result")) is not int
                or order["result"] != 1
                or order.get("queued")
            ):
                continue
            action, point = command_kind(order, enemies)
            identity = order["ability"], order.get("target") or 0, point
            samples = []
            for tag in sorted(set(order["units"])):
                actor = friends.get(tag)
                if actor is None:
                    continue
                prior_tick, prior_action, prior_identity = past.get(
                    tag, (-WINDOW - 1, None, None)
                )
                latest[tag] = (tick, action, identity)
                if (tag, identity) in seen_this_tick or (
                    identity == prior_identity and tick - prior_tick <= WINDOW
                ):
                    continue
                seen_this_tick.add((tag, identity))
                if (
                    action is None
                    or actor.unit_type not in kinds
                    or actor.unit_type in NONCOMBAT
                ):
                    continue
                origin = actor.pos.x, actor.pos.y
                info = geometry(
                    origin,
                    (part[1:] for part in friendly_points if part[0] != tag),
                    enemy_points,
                )
                if info is None:
                    continue
                foe, features, axis = info
                label = direction(point, origin, axis) if action == "move" else action
                if label is None:
                    continue
                previous = (
                    prior_action
                    if tick - prior_tick <= WINDOW and prior_action in PREVIOUS
                    else "unknown"
                )
                samples.append(
                    {
                        "inputs": [
                            actor.unit_type,
                            foe,
                            PREVIOUS.index(previous),
                            features,
                        ],
                        "label": label,
                        "label_id": ACTIONS.index(label),
                        "sha": game["sha"],
                        "matchup": f"{own}v{other}",
                        "side": 1,
                        "tick": tick,
                        "event_key": f"{game['sha']}:1:{tick}:{index}",
                        "actor_tag": tag,
                        "actor_point": list(origin),
                        "ability_id": order["ability"],
                        "target_tag": order.get("target") or None,
                        "target_point": list(point) if point else None,
                        "setup_signature": signature,
                        "origin_match_id": setup["origin_match_id"],
                        "drill_outcome": outcome,
                        "setup": setup,
                        "observation": {
                            "owned_upgrade_ids": list(frame.raw_data.player.upgrade_ids)
                            if frame.raw_data.HasField("player")
                            else None,
                            "actor": unit_sample(actor),
                            "allies": [
                                unit_sample(u)
                                for k, u in sorted(friends.items())
                                if k != tag
                                and math.dist(origin, (u.pos.x, u.pos.y)) <= RADIUS
                            ],
                            "enemies": [
                                unit_sample(u)
                                for _, u in sorted(enemies.items())
                                if math.dist(origin, (u.pos.x, u.pos.y)) <= RADIUS
                            ],
                        },
                    }
                )
            for sample in samples:
                yield sample | {"weight": 1 / len(samples)}
        past.update(latest)


def receipts(folder):
    """Yield JSON-ready actor records with imitation inputs and audit-only raw state."""
    from micro_imitation import vocabulary

    for game_map, row, game, frames in capture_games(Path(folder)):
        yield from game_receipts(
            game_map, row, game, frames, set(vocabulary().values())
        )
