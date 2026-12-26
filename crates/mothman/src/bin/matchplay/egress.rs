//! Recover ground units stalled on accepted movement near a structure.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    perception::{enemy_visible, ground_range},
    scheduler::Candidate,
    world::{Unit, UnitData, World},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    num::NonZeroU32,
};

const MOVE: u32 = 16;
const ATTACK: u32 = 23;
const ATTACK_ATTACK: u32 = 3674;
const MOVE_MOVE: u32 = 3794;
const STALLED_LOOPS: u32 = 56;
const RETRY_LOOPS: u32 = 56;
const QUERY_INTERVAL: u32 = 8;
const MAX_IDLE_LOOPS: u32 = 224;
pub(super) const SOURCE: u32 = 33;
const LOWERED_DEPOT: u32 = 47;
const EXIT_DISTANCE: f32 = 3.;

type Point = (f32, f32);

#[derive(Default)]
pub(super) struct Egress {
    routes: BTreeMap<u64, Route>,
    trapped: BTreeSet<u64>,
    next_query: u32,
}

struct Route {
    ability: u32,
    goal: Point,
    origin: Point,
    since: u32,
    updated: u32,
    retry: u32,
}

fn point(u: &Unit) -> Point {
    (u.x, u.y)
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn locomotion(ability: u32) -> Option<u32> {
    match ability {
        MOVE | MOVE_MOVE => Some(MOVE),
        ATTACK | ATTACK_ATTACK => Some(ATTACK),
        _ => None,
    }
}

fn mobile(u: &Unit, data: &UnitData) -> bool {
    u.health > 0.
        && !u.flying
        && !u.hallucination
        && data
            .units
            .get(&u.kind)
            .is_some_and(|k| !k.structure && k.movement_speed > 0.)
}

fn exits(u: &Unit, goal: Point) -> [Point; 8] {
    let d = distance(point(u), goal);
    let dx = (goal.0 - u.x) / d * EXIT_DISTANCE;
    let dy = (goal.1 - u.y) / d * EXIT_DISTANCE;
    let diagonal = std::f32::consts::FRAC_1_SQRT_2;
    [
        ((dx - dy) * diagonal, (dy + dx) * diagonal),
        ((dx + dy) * diagonal, (dy - dx) * diagonal),
        (-dy, dx),
        (dy, -dx),
        ((-dx - dy) * diagonal, (-dy + dx) * diagonal),
        ((-dx + dy) * diagonal, (-dy - dx) * diagonal),
        (-dx, -dy),
        (dx, dy),
    ]
    .map(|(x, y)| (u.x + x, u.y + y))
}

impl Egress {
    /// Only acknowledgements establish ownership of the route.
    pub(super) fn accepted(&mut self, world: &World, action: &Action) {
        let Action::UnitCommand {
            ability,
            tags,
            target,
            queue: false,
        } = action
        else {
            return;
        };
        let route = match (locomotion(*ability), *target) {
            (Some(ability), Target::Point { x, y }) if x.is_finite() && y.is_finite() => {
                Some((ability, (x, y)))
            }
            _ => None,
        };
        for &tag in tags {
            let Some(((ability, goal), unit)) = route.zip(world.allies.get(&tag)) else {
                self.routes.remove(&tag);
                self.trapped.remove(&tag);
                continue;
            };
            let remembered = self.routes.entry(tag).or_insert(Route {
                ability,
                goal,
                origin: point(unit),
                since: world.tick,
                updated: world.tick,
                retry: world.tick,
            });
            if remembered.ability != ability || remembered.goal != goal {
                self.trapped.remove(&tag);
                *remembered = Route {
                    ability,
                    goal,
                    origin: point(unit),
                    since: world.tick,
                    updated: world.tick,
                    retry: world.tick,
                };
            }
            remembered.updated = world.tick;
        }
    }

    /// Tags with a current stationary route and no engine path to a nearby exit.
    pub(super) fn trapped(&self) -> impl Iterator<Item = u64> + Clone + '_ {
        self.trapped.iter().copied()
    }

    pub(super) fn propose<E>(
        &mut self,
        world: &World,
        data: &UnitData,
        mut distances: impl FnMut(u64, &[Point]) -> Result<Vec<f32>, E>,
        external: &mut Vec<Candidate>,
    ) -> Result<(), E> {
        self.routes.retain(|tag, route| {
            let Some(u) = world.allies.get(tag) else {
                return false;
            };
            let owns_order = u.orders.first().is_some_and(|order| {
                locomotion(order.ability) == Some(route.ability) && order.point == Some(route.goal)
            });
            if !mobile(u, data)
                || world.dead_units.contains(tag)
                || distance(point(u), route.goal) <= EXIT_DISTANCE
                || (u.orders.is_empty()
                    && world.tick.saturating_sub(route.updated) > MAX_IDLE_LOOPS)
                || (!u.orders.is_empty() && !owns_order)
            {
                return false;
            }
            if distance(point(u), route.origin) >= (u.radius * 0.5).max(0.25) {
                route.origin = point(u);
                route.since = world.tick;
            }
            true
        });
        self.trapped.retain(|tag| {
            self.routes.get(tag).is_some_and(|route| {
                world.tick.saturating_sub(route.since) >= STALLED_LOOPS && world.tick < route.retry
            })
        });
        if world.tick < self.next_query {
            return Ok(());
        }

        let needs_exit = |u: &Unit, route: &Route| {
            world.tick.saturating_sub(route.since) >= STALLED_LOOPS
                && world.tick >= route.retry
                && !external
                    .iter()
                    .any(|c| c.intent != Intent::Routine && c.tags.contains(&u.tag))
                && !world.enemies.values().any(|enemy| {
                    enemy_visible(world, enemy)
                        && data.units.get(&enemy.kind).is_some_and(|kind| {
                            let range = ground_range(enemy, kind);
                            range > 0.
                                && distance(point(u), point(enemy))
                                    <= range + u.radius + enemy.radius + EXIT_DISTANCE
                        })
                })
                && world
                    .allies
                    .values()
                    .chain(world.neutral.values())
                    .any(|blocker| {
                        blocker.kind != LOWERED_DEPOT
                            && !blocker.flying
                            && !world.dead_units.contains(&blocker.tag)
                            && (data.units.get(&blocker.kind).is_some_and(|k| k.structure)
                                || blocker.mineral_contents > 0
                                || blocker.vespene_contents > 0)
                            && distance(point(u), point(blocker))
                                <= u.radius + blocker.radius + EXIT_DISTANCE
                    })
        };
        let Some((&tag, route)) = self
            .routes
            .iter_mut()
            .find(|(tag, route)| needs_exit(&world.allies[*tag], route))
        else {
            return Ok(());
        };
        let mut points = exits(&world.allies[&tag], route.goal).to_vec();
        points.push(route.goal);
        let paths = distances(tag, &points)?;
        self.next_query = world.tick.saturating_add(QUERY_INTERVAL);
        route.retry = world.tick.saturating_add(RETRY_LOOPS);
        let usable = |d: f32| d.is_finite() && d > 0.;
        if let Some((x, y)) = points[..8]
            .iter()
            .copied()
            .zip(paths.iter().copied())
            .find_map(|(p, d)| (usable(d) && d <= 2. * EXIT_DISTANCE).then_some(p))
        {
            external.push(Candidate {
                source: SOURCE,
                intent: Intent::Escape,
                ability: MOVE,
                target: Target::Point { x, y },
                tags: vec![tag],
                value: 1,
                events: NonZeroU32::MIN,
            });
        } else if paths.len() == points.len() && paths.into_iter().all(|d| d == 0.) {
            self.trapped.insert(tag);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    const UNIT: u64 = 1;
    const GOAL: Point = (30., 20.);

    fn scenario() -> (World, UnitData, Action) {
        let mut world = World::default();
        world.allies.insert(
            UNIT,
            Unit {
                tag: UNIT,
                kind: 48,
                x: 20.,
                y: 20.,
                radius: 0.375,
                health: 45.,
                ..Default::default()
            },
        );
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 21,
                x: 22.,
                y: 20.,
                radius: 1.5,
                health: 400.,
                ..Default::default()
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                movement_speed: 3.,
                ..Default::default()
            },
        );
        data.units.insert(
            21,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let order = Action::UnitCommand {
            ability: ATTACK,
            tags: vec![UNIT],
            target: Target::Point {
                x: GOAL.0,
                y: GOAL.1,
            },
            queue: false,
        };
        (world, data, order)
    }

    #[test]
    fn a_stalled_accepted_order_uses_a_validated_local_exit() {
        let (mut world, data, command) = scenario();
        let mut recovery = Egress::default();
        recovery.accepted(&world, &command);
        world.tick = STALLED_LOOPS;
        let mut external = Vec::new();
        recovery
            .propose(
                &world,
                &data,
                |tag, points| {
                    assert_eq!(tag, UNIT);
                    assert_eq!(points[8], GOAL);
                    let mut paths = vec![0.; points.len()];
                    paths[1] = EXIT_DISTANCE;
                    Ok::<_, ()>(paths)
                },
                &mut external,
            )
            .unwrap();
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].ability, MOVE);
        assert_eq!(external[0].intent, Intent::Escape);
        assert_eq!(external[0].tags, [UNIT]);
        assert_eq!(external[0].events, NonZeroU32::MIN);
        assert!(matches!(external[0].target, Target::Point { x, y } if x > 20. && y < 20.));
        assert_eq!(recovery.trapped().next(), None);
    }

    #[test]
    fn motion_and_observed_orders_prevent_stale_rescue() {
        let (mut world, data, command) = scenario();
        let mut recovery = Egress::default();
        recovery.accepted(&world, &command);
        world.tick = STALLED_LOOPS;
        world.allies.get_mut(&UNIT).unwrap().x += 0.5;
        recovery
            .propose::<()>(&world, &data, |_, _| panic!("unit moved"), &mut vec![])
            .unwrap();
        world.tick += STALLED_LOOPS;
        world.allies.get_mut(&UNIT).unwrap().orders.push(Order {
            ability: ATTACK,
            target: 99,
            point: None,
        });
        recovery
            .propose::<()>(
                &world,
                &data,
                |_, _| panic!("unit has a new target"),
                &mut vec![],
            )
            .unwrap();
    }

    #[test]
    fn all_zero_routes_report_a_trapped_unit_until_it_moves() {
        let (mut world, data, command) = scenario();
        let mut recovery = Egress::default();
        recovery.accepted(&world, &command);
        world.tick = STALLED_LOOPS;
        let mut external = Vec::new();
        recovery
            .propose(
                &world,
                &data,
                |_, points| Ok::<_, ()>(vec![0.; points.len()]),
                &mut external,
            )
            .unwrap();
        assert!(external.is_empty());
        assert_eq!(recovery.trapped().collect::<Vec<_>>(), [UNIT]);
        world.tick += 1;
        world.allies.get_mut(&UNIT).unwrap().x += 0.5;
        recovery
            .propose::<()>(&world, &data, |_, _| panic!("unit moved"), &mut external)
            .unwrap();
        assert_eq!(recovery.trapped().next(), None);
    }
}
