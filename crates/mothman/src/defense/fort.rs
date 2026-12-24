//! Find a walkable exit from a losing fight under an armed building.
use super::*;
use crate::engagement::exposure;

pub struct Withdrawal {
    pub tags: Vec<u64>,
    pub point: (f32, f32),
    pub supply: f32,
}

pub fn active(gun: &Unit, data: &UnitData) -> bool {
    const PHOTON_CANNON: u32 = 66;
    !gun.flying
        && gun.progress >= 1.
        && (gun.kind != PHOTON_CANNON || gun.powered)
        && data
            .units
            .get(&gun.kind)
            .is_some_and(|k| k.structure && k.ground_range > 0.)
}

/// The operation supplies live combatants and visible enemies. Estimate
/// sustained fire locally, including the stationary gun only in its range.
/// Ordinary mobile encounters still use the mobile exchange model.
pub fn regroup(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    force: &[&Unit],
    enemies: &[&Unit],
    gun: &Unit,
) -> Option<Withdrawal> {
    if !active(gun, data) {
        return None;
    }
    let k = &data.units[&gun.kind];
    let center = xy(gun);
    let radius = f64::from(k.ground_range + gun.radius);
    let distance = |u: &Unit| distance_sq(center, xy(u)).sqrt() - f64::from(u.radius);
    let squad: Vec<_> = force
        .iter()
        .copied()
        .filter(|u| !u.flying && !u.lifted() && distance(u) <= radius + STRIDE)
        .collect();
    let lead = squad
        .iter()
        .min_by(|a, b| distance(a).total_cmp(&distance(b)))?;
    if distance(lead) > radius
        || squad.iter().any(|u| {
            let kind = &data.units[&u.kind];
            kind.ground_range >= k.ground_range
                || kind.ground_range <= 2.
                || kind.movement_speed <= 0.
        })
    {
        return None;
    }
    let defenders: Vec<_> = enemies
        .iter()
        .copied()
        .filter(|e| {
            !e.flying
                && !e.lifted()
                && e.progress >= 1.
                && distance(e) <= radius
                && (!data.units.get(&e.kind).is_some_and(|k| k.structure) || active(e, data))
                && data.units.get(&e.kind).is_some_and(|k| k.ground_range > 0.)
                && !crate::perception::worker(e)
        })
        .collect();
    // Do not commit to a retreat on missing weapon data.
    let (_, ours) = exposure(&defenders, &squad, data)?;
    let (_, theirs) = exposure(&squad, &defenders, data)?;
    if ours >= theirs {
        return None;
    }
    let from = xy(lead);
    let angle = (from.1 - center.1).atan2(from.0 - center.0);
    let goal = step(center, angle, radius + 2. * STRIDE);
    let hazards = hazards(world);
    let tags: Vec<_> = squad
        .iter()
        .filter(|u| {
            u.orders
                .first()
                .is_none_or(|o| matches!(o.ability, ATTACK | 3674))
                && spacing::available(u, false)
                && map.walkable(xy(u), goal)
                && enemies.iter().filter(|g| active(g, data)).all(|g| {
                    let reach = data.units[&g.kind].ground_range + g.radius + u.radius;
                    crate::perception::clears(xy(u), goal, xy(g), reach.into())
                })
                && opens_hazards(xy(u), goal, u, &hazards)
                && !overlapping(u, &hazards)
        })
        .map(|u| u.tag)
        .collect();
    (!tags.is_empty()).then(|| Withdrawal {
        tags,
        point: (goal.0 as f32, goal.1 as f32),
        supply: squad
            .iter()
            .map(|u| data.units[&u.kind].food_required)
            .sum(),
    })
}
