"""Describe pre-command weapon geometry and visible hazards in a player observation."""

from math import ceil, dist, hypot, isfinite, sqrt

from drill_orders import blocked_cell

# The tank falloff and nova radius match the existing defense geometry.
# Catalogue weapons do not supply splash shapes or travel times.
TANK_RINGS = ((0.47, 4), (0.78, 2), (1.25, 1))
PROJECTILES = {
    "DisruptorPhased": 2.2,
    "KD8Charge": 2.0,
    "RavagerCorrosiveBileMissile": None,
    "RavagerWeaponMissile": None,
    "CycloneMissile": None,
    "CycloneMissileLarge": None,
    "CycloneMissileLargeAir": None,
}
DIRECT_ATTACK = (23, 3674)
AREA_EFFECTS = {
    1: "storm",
    7: "nuke_marker",
    8: "liberator_deploying",
    9: "liberator_zone",
    11: "bile_marker",
}


def catalogue(data):
    """Index the matching build's ResponseData, requesting units and effects."""
    if not data.units:
        raise ValueError("missing unit catalogue")
    return {u.unit_id: u for u in data.units}, {e.effect_id: e for e in data.effects}


def xy(point):
    return point.x, point.y


def visible(obs):
    """Reject stale visible-enemy rows on fogged tiles, snapshots and radar blips."""
    if not obs.HasField("raw_data") or not obs.player_common.player_id:
        raise ValueError("need a raw player observation")
    grid = obs.raw_data.map_state.visibility
    width, height = grid.size.x, grid.size.y
    if grid.bits_per_pixel != 8 or not width or len(grid.data) != width * height:
        raise ValueError("need the player visibility grid")
    units = {}
    for u in obs.raw_data.units:
        if u.display_type != 1 or u.is_blip or u.alliance not in (1, 2, 4):
            continue
        if u.alliance == 4:
            if not (0 <= u.pos.x < width and 0 <= u.pos.y < height):
                continue
            x, y = map(int, xy(u.pos))
            if grid.data[y * width + x] != 2 or u.cloak == 1:
                continue
        units[u.tag] = u
    return units


def weapons(units, source, target, *, origin=None, destination=None):
    """Report base catalogue values against a target with observed hulls."""
    kind, victim = units.get(source.unit_type), units.get(target.unit_type)
    if kind is None or victim is None:
        return None
    domain = {2} if target.is_flying else {1}
    if victim.name == "Colossus":
        domain = {1, 2}
    edge = max(
        0.0,
        dist(origin or xy(source.pos), destination or xy(target.pos))
        - source.radius
        - target.radius,
    )
    return [
        {
            "base_range": w.range,
            "range_margin": w.range - edge,
            "base_damage": w.damage,
            "base_bonus": sum(
                b.bonus for b in w.damage_bonus if b.attribute in victim.attributes
            ),
            "attacks": w.attacks,
            "base_period": w.speed,
        }
        for w in kind.weapons
        if w.type in domain | {3}
    ]


def tank_splash(units, target):
    """Estimate quarter hits around the ordered impact center at current positions."""
    result = {"friendly_quarters": 0, "other_hostile_quarters": 0}
    for u in units.values():
        if u.tag == target.tag or u.is_flying or u.is_hallucination or u.health <= 0:
            continue
        gap = dist(xy(target.pos), xy(u.pos)) - u.radius
        key = "other_hostile_quarters" if u.alliance == 4 else "friendly_quarters"
        result[key] += next((q for radius, q in TANK_RINGS if gap <= radius), 0)
    return result


def effect_rows(obs, effects, source, target):
    """Keep marker footprints and zone states distinct from impact estimates."""
    rows = []
    for e in obs.raw_data.effects:
        kind = AREA_EFFECTS.get(e.effect_id)
        if kind is None or (e.effect_id in (8, 9) and e.alliance in (1, 2)):
            continue
        metadata = effects.get(e.effect_id)
        radius = e.radius or (metadata.radius if metadata else 0)
        radius = radius if isfinite(radius) and radius > 0 else None
        for point in e.pos:
            rows.append(
                {
                    "kind": kind,
                    "alliance": e.alliance,
                    "radius": radius,
                    "actor_gap": dist(xy(point), xy(source.pos)) - source.radius,
                    "target_gap": dist(xy(point), xy(target.pos)) - target.radius
                    if target
                    else None,
                }
            )
    return rows


def projectile_rows(current, previous, types, source, target):
    rows = []
    for u in current.values():
        kind = types.get(u.unit_type)
        if kind is None or kind.name not in PROJECTILES:
            continue
        before = previous.get(u.tag)
        rows.append(
            {
                "kind": kind.name,
                "alliance": u.alliance,
                "current_radius_proxy": PROJECTILES[kind.name],
                "actor_gap": dist(xy(u.pos), xy(source.pos)) - source.radius,
                "target_gap": dist(xy(u.pos), xy(target.pos)) - target.radius
                if target
                else None,
                "observed_displacement": dist(xy(u.pos), xy(before.pos))
                if before
                else None,
            }
        )
    return rows


def attack_on(unit, target):
    if not unit.orders:
        return False
    order = unit.orders[0]
    return order.ability_id in DIRECT_ATTACK and order.target_unit_tag == target


def escape_steps(source, target, current, types, pathing):
    """Probe one body length directly back and at +/-45 degrees.

    This is a static estimate from visible hulls and initial terrain. Cooldown,
    line of sight, future moves and actual pathfinding can change the outcome.
    """
    kind = types.get(source.unit_type)
    if (
        target is None
        or source.radius <= 0
        or (kind and kind.HasField("movement_speed") and not kind.movement_speed)
    ):
        return []
    x, y = xy(source.pos)
    dx, dy = x - target.pos.x, y - target.pos.y
    length = hypot(dx, dy)
    if not length:
        return []
    distance = source.radius * 2
    count = ceil(distance * 4)
    rows = []
    for side in (-1, 0, 1):
        scale = distance / (length * sqrt(1 + side * side))
        a, b = (dx - side * dy) * scale, (dy + side * dx) * scale
        end = (x + a, y + b)
        blockers = 0
        threats = 0
        for other in current.values():
            if other.tag == source.tag or other.health <= 0:
                continue
            if other.alliance == 4 and not other.is_hallucination:
                options = weapons(types, other, source, destination=end)
                threats += any(o["range_margin"] >= 0 for o in options or ())
            if other.is_flying != source.is_flying:
                continue
            # Closest approach along the segment, excluding units we move away from.
            ox, oy = other.pos.x - x, other.pos.y - y
            t = min(1, (ox * a + oy * b) / (distance * distance))
            if t > 0 and hypot(ox - t * a, oy - t * b) < source.radius + other.radius:
                blockers += 1
        samples = [
            blocked_cell(pathing, x + a * n / count, y + b * n / count)
            for n in range(1, count + 1)
        ]
        terrain = None
        if source.is_flying:
            terrain = False
        elif True in samples:
            terrain = True
        elif None not in samples:
            terrain = False
        options = weapons(types, source, target, origin=end)
        rows.append(
            {
                "side": side,
                "distance": distance,
                "visible_blockers": blockers,
                "terrain_blocked": terrain,
                "enemies_in_base_reach": threats,
                "target_in_base_reach": any(o["range_margin"] >= 0 for o in options)
                if options is not None
                else None,
            }
        )
    return rows


def features(obs, data, omitted, *, previous=None, pathing=None):
    """Use raw observations from one player, plus an observed {actor: target} map.

    Tags identify recipient evidence for validation before feature pooling.
    Cooldown and engagement are sampled for our shooters only. Neither a
    cooldown rise nor a visible projectile identifies damage or its victim.
    """
    types, effects = data
    current = visible(obs)
    if previous is not None and (
        previous.game_loop >= obs.game_loop
        or previous.player_common.player_id != obs.player_common.player_id
    ):
        raise ValueError("history must precede the decision in the same player view")
    history = visible(previous) if previous is not None else {}
    actors = []
    for tag, target_tag in sorted(omitted.items()):
        source = current.get(tag)
        target = current.get(target_tag)
        if source is None or source.alliance != 1:
            raise ValueError("recipient is missing from own units")
        if target is not None and target.alliance != 4:
            raise ValueError("recipient target is not an opponent")
        before = history.get(tag)
        if before is not None and before.unit_type != source.unit_type:
            before = None
        kind = types.get(source.unit_type)
        incoming = [
            weapons(types, enemy, source)
            for enemy in current.values()
            if enemy.alliance == 4 and enemy.health > 0 and not enemy.is_hallucination
        ]
        actors.append(
            {
                "actor": tag,
                "target": target_tag,
                "actor_type": kind.name if kind else None,
                "target_visible": target is not None,
                "attack": weapons(types, source, target) if target else None,
                "steps": escape_steps(source, target, current, types, pathing),
                "return_weapon": weapons(types, target, source) if target else None,
                "visible_enemies_in_base_reach": sum(
                    any(w["range_margin"] >= 0 for w in arsenal or ())
                    for arsenal in incoming
                ),
                "visible_enemies_missing_weapon_data": incoming.count(None),
                "own_cooldown": source.weapon_cooldown
                if source.HasField("weapon_cooldown")
                else None,
                "own_cooldown_rose": (
                    source.weapon_cooldown > before.weapon_cooldown
                    if before is not None
                    and before.HasField("weapon_cooldown")
                    and source.HasField("weapon_cooldown")
                    else None
                ),
                "own_engaged_on_target": (
                    source.engaged_target_tag == target_tag
                    if source.HasField("engaged_target_tag")
                    else None
                ),
                "own_direct_target_persisted": (
                    attack_on(before, target_tag) and attack_on(source, target_tag)
                    if before is not None
                    else None
                ),
                "tank_splash": (
                    tank_splash(current, target)
                    if target
                    and kind
                    and kind.name == "SiegeTankSieged"
                    and not target.is_flying
                    else None
                ),
                "area_effects": effect_rows(obs, effects, source, target),
                "visible_projectiles": projectile_rows(
                    current, history, types, source, target
                ),
            }
        )
    return {
        "tick": obs.game_loop,
        "previous_tick": previous.game_loop if previous is not None else None,
        "actors": actors,
    }
