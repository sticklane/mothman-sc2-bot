use crate::world::{MapInfo, Unit, UnitData, World};

const MOVE: u32 = 16;
const STALKER: u32 = 74;
const ADEPT: u32 = 311;
const IMMORTAL: u32 = 83;
const SHIELD_BATTERY: u32 = 1910;

const READY_COOLDOWN: f32 = 5.5;
const RELOAD_STRIDE: f64 = 2.2;
const BATTERY_RANGE: f64 = 6.0;
const ROUTE_SCAN: f64 = 6.0 + RELOAD_STRIDE;
const CONTACT_SCAN: f64 = 28.0;
const HAZARD_SCAN: f64 = 16.0;

/// Keep an observed short move into Battery range while a home-defense guard reloads.
///
/// Call this when considering a home-defense attack. A new movement proposal keeps
/// its normal priority. The local scans are centered on the guard because this
/// predicate has no squad assignment or viewport state.
pub fn recovering(world: &World, data: &UnitData, map: &MapInfo, unit: &Unit) -> bool {
    if !matches!(unit.kind, STALKER | ADEPT | IMMORTAL)
        || unit.cooldown <= READY_COOLDOWN
        || unit.shield >= unit.shield_max
    {
        return false;
    }

    let Some((tx, ty)) = unit
        .orders
        .first()
        .filter(|order| order.ability == MOVE)
        .and_then(|order| order.point)
    else {
        return false;
    };
    let (dx, dy) = delta(unit, tx, ty);
    let distance = squared(dx, dy);
    if !(distance > 0.0 && distance < RELOAD_STRIDE.powi(2)) {
        return false;
    }

    let Some(guard) = data.units.get(&unit.kind) else {
        return false;
    };
    let range = guard.ground_range.max(guard.air_range);
    if !world.enemies.values().any(|enemy| {
        !enemy.hallucination
            && enemy.cloak != 1
            && distance_sq(unit, enemy.x, enemy.y) <= CONTACT_SCAN.powi(2)
            && data
                .units
                .get(&enemy.kind)
                .is_some_and(|kind| !kind.structure && kind.ground_range > range)
    }) {
        return false;
    }

    let in_beam = world.allies.values().any(|battery| {
        if battery.kind != SHIELD_BATTERY
            || battery.hallucination
            || battery.progress < 0.999
            || !battery.powered
            || battery.energy <= 0.0
        {
            return false;
        }
        let endpoint = distance_sq(battery, tx, ty);
        endpoint <= (BATTERY_RANGE + f64::from(unit.radius)).powi(2)
            && endpoint < distance_sq(battery, unit.x, unit.y)
    });
    // A live Battery itself satisfies frame-perception's static-defense gate.
    in_beam && !has_hazard(world, unit) && clear_route(world, data, map, unit, dx, dy)
}

/// Check whether the remaining members of a recovery-filtered attack
/// already have the proposed target in their active orders.
pub fn already_attacking(world: &World, tags: &[u64], target: u64) -> bool {
    target != 0
        && !tags.is_empty()
        && tags.iter().all(|tag| {
            world
                .allies
                .get(tag)
                .and_then(|unit| unit.orders.first())
                .is_some_and(|order| matches!(order.ability, 23 | 3674) && order.target == target)
        })
}

fn clear_route(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    dx: f64,
    dy: f64,
) -> bool {
    let samples = (2.0 * dx.abs().max(dy.abs())).ceil().max(1.0) as u32;
    (1..=samples).all(|i| {
        let t = f64::from(i) / f64::from(samples);
        let x = (f64::from(unit.x) + t * dx).floor() as f32;
        let y = (f64::from(unit.y) + t * dy).floor() as f32;
        map.pathable(x, y)
    }) && !world.enemies.values().any(|enemy| {
        let (ex, ey) = delta(unit, enemy.x, enemy.y);
        !enemy.hallucination
            && squared(ex, ey) <= ROUTE_SCAN.powi(2)
            && ex * dx + ey * dy > 0.0
            && data
                .units
                .get(&enemy.kind)
                .is_some_and(|kind| kind.ground_range > 0.0)
    })
}

fn has_hazard(world: &World, unit: &Unit) -> bool {
    world.effects.iter().any(|effect| {
        let friendly = matches!(effect.alliance, 1 | 2);
        let default_radius = match effect.id {
            1 => 2.0,                    // Psionic Storm
            7 => 8.0,                    // Tactical Nuke
            8 | 9 if !friendly => 5.0,   // Liberator Defender Zone
            10 | 12 if !friendly => 2.0, // Blinding Cloud or Lurker Spines
            11 => 1.5,                   // Corrosive Bile
            _ => return false,
        };
        let radius = if effect.radius > 0.0 {
            f64::from(effect.radius).max(1.2)
        } else {
            default_radius
        };
        effect
            .positions
            .iter()
            .any(|&(x, y)| near_hazard(unit, x, y, radius))
    }) || world
        .enemies
        .values()
        .any(|enemy| matches!(enemy.kind, 830 | 2588) && near_hazard(unit, enemy.x, enemy.y, 2.0))
        || world
            .allies
            .values()
            .chain(world.enemies.values())
            .any(|u| {
                match u.kind {
                    733 => near_hazard(unit, u.x, u.y, 2.2), // Disruptor Nova
                    824 => near_hazard(unit, u.x, u.y, 3.0), // Parasitic Bomb dummy
                    _ => u.flying && u.buffs.contains(&132) && near_hazard(unit, u.x, u.y, 3.0),
                }
            })
}

fn near_hazard(unit: &Unit, x: f32, y: f32, radius: f64) -> bool {
    let (dx, dy) = delta(unit, x, y);
    squared(dx, dy) <= HAZARD_SCAN.powi(2) || dx.abs().max(dy.abs()) <= radius + 4.0
}

fn distance_sq(unit: &Unit, x: f32, y: f32) -> f64 {
    let (dx, dy) = delta(unit, x, y);
    squared(dx, dy)
}

fn delta(unit: &Unit, x: f32, y: f32) -> (f64, f64) {
    (
        f64::from(x) - f64::from(unit.x),
        f64::from(y) - f64::from(unit.y),
    )
}

fn squared(x: f64, y: f64) -> f64 {
    x * x + y * y
}
