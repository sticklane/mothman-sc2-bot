//! Give an outbound unit a way around uncontested air fire.
//! A single attack-move ends at the bend. The normal planner then takes
//! over, including if the target changes or the unit finds a fight.
use super::flank::clearance;
use super::*;
use mothman::perception::ground_range;

impl Operations {
    pub(super) fn bypass(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        if self.outbound.is_empty() {
            return;
        }
        let mut threats = Vec::new();
        for e in visible {
            if !e.flying || e.progress < 1. || e.lifted() {
                continue;
            }
            let Some(k) = data.units.get(&e.kind) else {
                continue;
            };
            let range = ground_range(e, k);
            if range <= 0. || k.structure {
                continue;
            }
            let covered = world.allies.values().any(|u| {
                u.health > 0.
                    && u.progress >= 1.
                    && !u.hallucination
                    && !u.lifted()
                    && data.units.get(&u.kind).is_some_and(|k| {
                        k.air_range > 0.
                            && distance(xy(u), xy(e)) <= u.radius + e.radius + k.air_range
                    })
            });
            if !covered {
                threats.push((xy(e), range + e.radius, k.movement_speed));
            }
        }
        if threats.is_empty() {
            return;
        }
        // Do not dodge into a different weapon or a visible ground effect.
        let mut avoid: Vec<_> = visible
            .iter()
            .filter_map(|e| {
                let r = ground_range(e, data.units.get(&e.kind)?);
                (e.progress >= 1. && r > 0. && !e.lifted()).then_some((xy(e), r + e.radius))
            })
            .collect();
        for effect in &world.effects {
            if let Some(radius) = effect.ground_hazard_radius() {
                avoid.extend(effect.positions.iter().map(|&p| (p, radius as f32)));
            }
        }
        force.retain(|u| {
            // This table only retains accepted, still matching, unqueued
            // march orders. A diverted unit no longer owns the original order.
            let Some(&goal) = self.outbound.get(&u.tag) else {
                return true;
            };
            let kind = &data.units[&u.kind];
            let speed = kind.movement_speed;
            if u.flying
                || u.lifted()
                || kind.air_range > 0.
                || speed <= 0.
                || in_local_combat(u, data, visible)
            {
                return true;
            }
            if let Some(point) = bend(u, speed, goal, map, &threats, &avoid) {
                attack_route(external, point, vec![u.tag]);
                return false;
            }
            true
        });
    }
}

// Only the first leg is commanded. Check the projected return against
// the air screen, even when the destination itself has ground defenders.
fn bend(
    u: &Unit,
    speed: f32,
    goal: Point,
    map: &MapInfo,
    threats: &[(Point, f32, f32)],
    avoid: &[(Point, f32)],
) -> Option<Point> {
    let here = xy(u);
    let d = distance(here, goal);
    if d <= HOME_RADIUS {
        return None;
    }
    let perp = ((goal.1 - here.1) / d, (here.0 - goal.0) / d);
    threats
        .iter()
        .filter(|&&(p, r, pursuit)| {
            // Keep the direct route if this unit can outrun the attacker.
            speed <= pursuit
                && distance(here, p) <= r + u.radius + ASSEMBLY_RADIUS
                && clearance(here, goal, p) < r + u.radius
        })
        .flat_map(|&(p, r, _)| {
            let offset = r + u.radius + ARRIVAL_RADIUS;
            [-offset, offset].map(|k| (p.0 + perp.0 * k, p.1 + perp.1 * k))
        })
        .filter(|&v| {
            distance(v, goal) < d
                && avoid
                    .iter()
                    .all(|&(p, r)| clearance(here, v, p) > r + u.radius)
                && threats
                    .iter()
                    .all(|&(p, r, _)| clearance(v, goal, p) > r + u.radius)
                && map.walkable((here.0.into(), here.1.into()), (v.0.into(), v.1.into()))
        })
        .min_by(|&a, &b| {
            (distance(here, a) + distance(a, goal))
                .total_cmp(&(distance(here, b) + distance(b, goal)))
        })
}
