//! Keep a local guard while the attacking force is far from a working base.
use super::*;
use mothman::perception::MINERAL_RADIUS;

/// Do not send existing guards away just because a distant force took
/// losses. Once it is gone, let the next attack assemble normally.
pub fn keep_reserve(
    away: bool,
    assembled: bool,
    assigned: bool,
    free: bool,
    capable: bool,
) -> bool {
    free && capable && away && (assigned || assembled)
}

pub(super) fn post(world: &World, map: &MapInfo, base: &Unit) -> Option<Point> {
    let center = xy(base);
    let mut patches: Vec<_> = world
        .neutral
        .values()
        .filter(|u| u.mineral_contents > 0 && distance(center, xy(u)) <= MINERAL_RADIUS as f32)
        .collect();
    patches.sort_by_key(|u| u.tag);
    let (dx, dy) = patches.iter().fold((0., 0.), |(x, y), u| {
        (x + u.x - center.0, y + u.y - center.1)
    });
    let length = dx.hypot(dy);
    if length <= 0. {
        return None;
    }
    let scale = (base.radius + ARRIVAL_RADIUS / 2.) / length;
    approach(map, (center.0 + dx * scale, center.1 + dy * scale), true)
}

pub(super) fn working_bases(world: &World) -> impl Iterator<Item = &Unit> {
    world.allies.values().filter(|u| {
        matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
            && u.progress >= 1.
            && u.health > 0.
            && !u.flying
            && !u.hallucination
            && u.assigned_harvesters > 0
            && !world.dead_units.contains(&u.tag)
    })
}

// A handful of survivors is not an army that can support a reinforcement.
// Leave the normal raid response in control when any mining base is threatened.
pub fn reassemble(front_ready: bool, threatened: bool) -> bool {
    !front_ready && !threatened
}

impl Operations {
    pub(super) fn watch_lines(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        let prior = std::mem::take(&mut self.reserves);
        let mut bases: Vec<_> = working_bases(world).collect();
        bases.sort_by_key(|u| u.tag);
        let threatened = bases.iter().any(|base| {
            visible
                .iter()
                .any(|unit| distance(xy(base), xy(unit)) <= HOME_RADIUS)
        });
        for base in bases {
            let center = xy(base);
            // Active contacts already have a local response. Keep every
            // tag in its tactical group even when omitting it from a march.
            if visible
                .iter()
                .any(|u| distance(xy(u), center) <= HOME_RADIUS)
            {
                continue;
            }
            let forward: f32 = force
                .iter()
                .filter(|u| distance(xy(u), center) > 2. * HOME_RADIUS)
                .map(|u| data.units[&u.kind].food_required)
                .sum();
            if reassemble(forward >= DEPARTURE_SUPPLY, threatened) {
                // Count existing guards before assigning roles. Once enough
                // units are nearby, let the next march use the whole group.
                let nearby: f32 = force
                    .iter()
                    .filter(|u| distance(xy(u), center) <= 2. * HOME_RADIUS)
                    .map(|u| data.units[&u.kind].food_required)
                    .sum();
                if nearby < DEPARTURE_SUPPLY {
                    force.retain(|u| distance(xy(u), center) > HOME_RADIUS);
                }
                continue;
            }
            if forward <= 0. || !force.iter().any(|u| distance(xy(u), center) <= HOME_RADIUS) {
                continue;
            }
            let Some(goal) = post(world, map, base) else {
                continue;
            };
            let mut rally = vec![];
            let mut needed = DEPARTURE_SUPPLY;
            // Keep the same guards first. Only fill free places with idle
            // local units, in the tag order used by the parent planner.
            for existing in [true, false] {
                force.retain(|u| {
                    if needed <= 0.
                        || prior.contains(&u.tag) != existing
                        || distance(xy(u), center) > HOME_RADIUS
                    {
                        return true;
                    }
                    let kind = &data.units[&u.kind];
                    let assigned = existing
                        && self.retreat.owns_route(u)
                        && u.orders[0].point.is_some_and(|p| distance(goal, p) < 0.5);
                    let capable = kind.ground_range > 0.
                        && kind.food_required > 0.
                        && kind.movement_speed > 0.
                        && !u.lifted();
                    if !keep_reserve(
                        forward > 0.,
                        forward >= DEPARTURE_SUPPLY,
                        existing,
                        u.orders.is_empty() || assigned,
                        capable,
                    ) {
                        return true;
                    }
                    if u.orders.is_empty() && distance(xy(u), goal) > ARRIVAL_RADIUS / 2. {
                        rally.push(u.tag);
                    }
                    needed -= kind.food_required;
                    self.reserves.insert(u.tag);
                    false
                });
            }
            attack_route(external, goal, rally);
        }
    }
}
