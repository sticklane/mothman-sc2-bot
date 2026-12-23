//! Stop an outbound attack before unprotected ground units cross a
//! Defender Zone. SC2 can take a very different path from the attack line.
use super::*;
use mothman::defense::ESCAPE_STRIDE;

const STOP: u32 = 4;

/// Only pause units on a course into the circle. The extra stride after
/// stopping lets a collision or a tactical escape push us clear without
/// immediately restarting the same attack.
fn approaching(here: Point, center: Point, radius: f32, direction: Point, holding: bool) -> bool {
    let gap = distance(here, center);
    if holding {
        return gap <= radius + 2. * ESCAPE_STRIDE;
    }
    if gap < radius {
        return true;
    }
    if gap > radius + ESCAPE_STRIDE {
        return false;
    }
    let toward = (center.0 - here.0, center.1 - here.1);
    let dot = direction.0 * toward.0 + direction.1 * toward.1;
    let cross = direction.0 * toward.1 - direction.1 * toward.0;
    dot > 0. && cross.abs() <= radius * direction.0.hypot(direction.1)
}

// A tactical escape outranks this operation even if the unit has not
// yet acknowledged its first Move.
pub fn may_stop(blocked: bool, owned: bool, exposed: bool) -> bool {
    blocked && owned && !exposed
}

#[derive(Default)]
pub(super) struct Zones {
    tracks: BTreeMap<u64, (Point, Option<Point>)>,
}

impl Zones {
    pub(super) fn screen(
        &mut self,
        world: &World,
        data: &UnitData,
        retreat: &retreat::Retreat,
        force: &mut Vec<&Unit>,
        goal: Point,
        external: &mut Vec<Candidate>,
    ) {
        let mut previous = std::mem::take(&mut self.tracks);
        if !world
            .effects
            .iter()
            .any(|e| e.enemy_liberator_radius().is_some())
        {
            return;
        }
        let mut stop = Vec::new();
        force.retain(|u| {
            if u.flying || data.units[&u.kind].air_range > 0. {
                return true;
            }
            let here = xy(u);
            let prior = previous.remove(&u.tag);
            let owned = retreat.owns_route(u);
            let direction = if owned {
                prior.map_or((0., 0.), |(last, _)| (here.0 - last.0, here.1 - last.1))
            } else {
                (goal.0 - here.0, goal.1 - here.1)
            };
            let blocked = world.effects.iter().find_map(|effect| {
                let radius = effect.enemy_liberator_radius()? + u.radius;
                effect.positions.iter().copied().find(|&center| {
                    let holding = prior.is_some_and(|(_, old)| old == Some(center));
                    approaching(here, center, radius, direction, holding)
                })
            });
            self.tracks.insert(u.tag, (here, blocked));
            if may_stop(blocked.is_some(), owned, world.in_defender_zone(u)) {
                stop.push(u.tag);
            }
            blocked.is_none()
        });
        if !stop.is_empty() {
            external.push(Candidate {
                source: ARMY,
                intent: Intent::Routine,
                ability: STOP,
                target: Target::None,
                tags: stop,
                value: 1,
                events: NonZeroU32::MIN,
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Effect, Order, UnitType};

    #[test]
    fn tests_course_and_release_margin() {
        let p = (0., 0.);
        let zone = (7., 0.);
        assert!(approaching(p, zone, 5., (1., 0.), false));
        assert!(!approaching(p, zone, 5., (0., 1.), false));
        assert!(!approaching(p, zone, 5., (-1., 0.), false));
        assert!(!approaching(p, (9., 0.), 5., (1., 0.), false));
        assert!(approaching(p, (9., 0.), 5., (-1., 0.), true));
        assert!(!approaching(p, (11., 0.), 5., (1., 0.), true));
        assert!(!may_stop(true, true, true));
        assert!(!may_stop(true, false, false));
    }

    #[test]
    fn pauses_only_owned_ground_approaches_and_releases_when_effect_ends() {
        let mut zones = Zones::default();
        let mut data = UnitData::default();
        data.units.insert(33, UnitType::default());
        data.units.insert(
            48,
            UnitType {
                air_range: 5.,
                ..Default::default()
            },
        );
        let mut world = World::default();
        world.effects.push(Effect {
            id: 8,
            alliance: 4,
            positions: vec![(8., 0.)],
            ..Default::default()
        });
        let mut retreat = retreat::Retreat::default();
        let mut units: Vec<_> = (1..=7)
            .map(|tag| {
                retreat.record(tag, tag != 6);
                Unit {
                    tag,
                    kind: 33,
                    orders: vec![Order {
                        ability: ATTACK,
                        point: Some((0., 90.)),
                        target: 0,
                    }],
                    ..Default::default()
                }
            })
            .collect();
        units[1].kind = 48;
        units[2].flying = true;
        units[3].y = 50.;
        units[4].orders.push(Order::default());
        units[6].orders[0].ability = 16;
        let mut orders = Vec::new();
        let mut run = |units: &[Unit], world: &World, orders: &mut Vec<Candidate>| {
            let mut force: Vec<_> = units.iter().collect();
            zones.screen(world, &data, &retreat, &mut force, (0., 90.), orders);
            force.iter().map(|u| u.tag).collect::<Vec<_>>()
        };
        assert_eq!(run(&units, &world, &mut orders).len(), 7);
        for u in &mut units {
            u.x = 1.;
        }
        assert_eq!(run(&units, &world, &mut orders), [2, 3, 4, 5, 6, 7]);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [1]);
        assert_eq!(orders[0].ability, STOP);
        units[0].orders.clear();
        world.effects[0].id = 9;
        assert!(!run(&units, &world, &mut orders).contains(&1));
        world.effects[0].alliance = 1;
        assert_eq!(run(&units, &world, &mut orders).len(), 7);
        assert_eq!(orders.len(), 1);
    }
}
