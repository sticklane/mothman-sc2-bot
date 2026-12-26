//! Do not let an idle unit stuck behind buildings consume every available order.
use super::*;

#[derive(Default)]
pub(crate) struct Routes {
    attempts: BTreeMap<u64, Attempt>,
    opened: BTreeSet<u64>,
}

// Retry at least once every ten game seconds. Discard old evidence.
const MAX_DELAY: u32 = 224;

struct Attempt {
    origin: Point,
    goal: Point,
    tick: u32,
    delay: u32,
}

impl Attempt {
    fn same(&self, unit: &Unit, goal: Point) -> bool {
        distance(self.origin, xy(unit)) < unit.radius && distance(self.goal, goal) < unit.radius
    }
}

impl Routes {
    pub(crate) fn filter(&mut self, world: &World, orders: &mut Vec<Candidate>) {
        self.opened
            .retain(|tag| world.allies.contains_key(tag) && !world.dead_units.contains(tag));
        self.attempts.retain(|tag, state| {
            world.allies.get(tag).is_some_and(|u| {
                world.tick.saturating_sub(state.tick) <= 2 * MAX_DELAY
                    && !world.dead_units.contains(tag)
                    && state.same(u, state.goal)
            })
        });
        orders.retain_mut(|order| {
            if order.source != ARMY || order.ability != ATTACK || order.intent != Intent::Routine {
                return true;
            }
            let Target::Point { x, y } = order.target else {
                return true;
            };
            order.tags.retain(|tag| {
                let Some(state) = self.attempts.get(tag) else {
                    return true;
                };
                let unit = &world.allies[tag];
                !unit.orders.is_empty()
                    || !state.same(unit, (x, y))
                    || world.tick.saturating_sub(state.tick) >= state.delay
            });
            !order.tags.is_empty()
        });
    }

    pub(crate) fn accepted(&mut self, world: &World, action: &Action, army: bool) {
        let Action::UnitCommand {
            ability,
            target,
            tags,
            queue,
        } = action
        else {
            return;
        };
        for tag in tags {
            match *ability {
                LOWER => {
                    self.opened.insert(*tag);
                }
                RAISE => {
                    self.opened.remove(tag);
                }
                _ => {}
            }
            let old = self.attempts.remove(tag);
            if army
                && !queue
                && *ability == ATTACK
                && let Target::Point { x, y } = target
                && let Some(unit) = world.allies.get(tag)
                && unit.orders.is_empty()
            {
                let goal = (*x, *y);
                if unit.flying || distance(xy(unit), goal) <= ARRIVAL_RADIUS {
                    continue;
                }
                let mut attempt = old.filter(|a| a.same(unit, goal)).unwrap_or(Attempt {
                    origin: xy(unit),
                    goal,
                    tick: world.tick,
                    delay: 0,
                });
                if world.tick > attempt.tick {
                    attempt.delay = attempt
                        .delay
                        .max(world.tick - attempt.tick)
                        .saturating_mul(2)
                        .min(MAX_DELAY);
                }
                attempt.tick = world.tick;
                self.attempts.insert(*tag, attempt);
            }
        }
    }
}

const DEPOT: u32 = 19;
const LOWERED: u32 = 47;
const LOWER: u32 = 556;
const RAISE: u32 = 558;

impl Routes {
    pub(crate) fn near_exit(&self, world: &World, producer: &Unit) -> bool {
        self.opened.iter().any(|tag| {
            world.allies.get(tag).is_some_and(|depot| {
                depot.kind == LOWERED && distance(xy(depot), xy(producer)) <= HOME_RADIUS
            })
        })
    }

    pub(crate) fn exits(
        &self,
        world: &World,
        blocked_home: Option<Point>,
        orders: &mut Vec<Candidate>,
    ) {
        // A finished unit without space to spawn has no tag yet, so it
        // cannot trigger the movement retries below.
        let waiting: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                matches!(u.kind, 21 | 27)
                    && u.health > 0.
                    && !u.flying
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && !u.orders.is_empty()
                    && u.order_progress >= 1.
            })
            .collect();
        let mut lower = Vec::new();
        let mut raise = Vec::new();
        for depot in world.allies.values().filter(|u| {
            matches!(u.kind, DEPOT | LOWERED)
                && u.progress >= 1.
                && u.orders.is_empty()
                && u.health > 0.
        }) {
            let under_attack = world.enemies.values().any(|enemy| {
                !enemy.flying
                    && enemy_visible(world, enemy)
                    && distance(xy(enemy), xy(depot)) <= HOME_RADIUS
            });
            if under_attack && depot.kind == LOWERED && self.opened.contains(&depot.tag) {
                raise.push(depot.tag);
            } else if !under_attack
                && depot.kind == DEPOT
                && (blocked_home.is_some_and(|home| distance(home, xy(depot)) <= HOME_RADIUS)
                    || waiting.iter().any(|site| {
                        distance(xy(site), xy(depot)) <= site.radius + depot.radius + 1.
                    })
                    || self.attempts.iter().any(|(tag, a)| {
                        a.delay > 0
                            && world.allies.get(tag).is_some_and(|u| {
                                !u.flying
                                    && u.orders.is_empty()
                                    && distance(xy(u), xy(depot))
                                        <= depot.radius + 2. * u.radius + 1.
                            })
                    }))
            {
                lower.push(depot.tag);
            }
        }
        for (ability, mut tags) in [(RAISE, raise), (LOWER, lower)] {
            if !tags.is_empty() {
                tags.sort_unstable();
                orders.push(Candidate {
                    ability,
                    source: 3,
                    tags,
                    target: Target::None,
                    intent: Intent::Routine,
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOAL: Target = Target::Point { x: 20., y: 25. };

    fn order() -> Candidate {
        Candidate {
            source: ARMY,
            ability: ATTACK,
            tags: vec![1],
            intent: Intent::Routine,
            target: GOAL,
            value: 1,
            events: NonZeroU32::MIN,
        }
    }

    fn stuck() -> (World, Routes) {
        let mut w = World::default();
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                radius: 0.5,
                health: 40.,
                ..Unit::default()
            },
        );
        let mut r = Routes::default();
        let attack = Action::UnitCommand {
            ability: ATTACK,
            target: GOAL,
            tags: vec![1],
            queue: false,
        };
        for t in [4, 8] {
            w.tick = t;
            r.accepted(&w, &attack, true);
        }
        w.tick = 12;
        (w, r)
    }

    #[test]
    fn suppress_only_identical_idle_retries_and_allow_new_tasks() {
        let (mut w, mut r) = stuck();
        let mut orders = vec![
            order(),
            Candidate {
                tags: vec![1, 2],
                ..order()
            },
            Candidate {
                target: Target::Unit(8),
                ..order()
            },
            Candidate {
                intent: Intent::Escape,
                ..order()
            },
            Candidate {
                target: Target::Point { x: 2., y: 8. },
                ..order()
            },
            Candidate {
                source: GUARDS,
                ..order()
            },
            Candidate {
                intent: Intent::Queue,
                ..order()
            },
        ];
        r.filter(&w, &mut orders);
        assert_eq!(orders.len(), 6);
        assert_eq!(orders[0].tags, vec![2]);
        assert!(orders[1..].iter().all(|o| o.tags == [1]));
        w.tick = 16;
        let mut retry = vec![order()];
        r.filter(&w, &mut retry);
        assert_eq!(retry.len(), 1);
    }

    #[test]
    fn progress_expiry_death_or_reassignment_forget_the_failed_route() {
        for case in 0..4 {
            let (mut w, mut r) = stuck();
            match case {
                0 => w.allies.get_mut(&1).unwrap().x = 1.,
                1 => w.tick += 2 * MAX_DELAY,
                2 => {
                    w.allies.remove(&1);
                }
                _ => r.accepted(
                    &w,
                    &Action::UnitCommand {
                        ability: 16,
                        target: GOAL,
                        tags: vec![1],
                        queue: false,
                    },
                    false,
                ),
            }
            r.filter(&w, &mut vec![]);
            assert!(r.attempts.is_empty());
        }
    }

    #[test]
    fn blocked_expansion_only_opens_completed_local_depots_away_from_ground_contact() {
        let mut world = World::default();
        let routes = Routes::default();
        for (tag, x, progress) in [(1, 8., 1.), (2, 60., 1.), (3, 3., 0.5)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    x,
                    progress,
                    kind: DEPOT,
                    health: 400.,
                    ..Default::default()
                },
            );
        }
        let mut orders = Vec::new();
        routes.exits(&world, None, &mut orders);
        assert!(orders.is_empty());
        routes.exits(&world, Some((0., 0.)), &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, LOWER);
        assert_eq!(orders[0].tags, [1]);
        orders.clear();
        world.enemies.insert(
            4,
            Unit {
                tag: 4,
                health: 40.,
                ..Default::default()
            },
        );
        routes.exits(&world, Some((0., 0.)), &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn lower_only_adjacent_safe_depots_for_a_finished_unit_still_in_the_queue() {
        let mut world = World::default();
        let routes = Routes::default();
        let mut orders = Vec::new();
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 27,
                health: 500.,
                radius: 1.8125,
                progress: 1.,
                order_progress: 0.99,
                orders: vec![mothman::world::Order {
                    ability: 591,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        for (tag, x) in [(2, 2.5), (3, 6.)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: DEPOT,
                    x,
                    progress: 1.,
                    health: 400.,
                    radius: 1.25,
                    ..Default::default()
                },
            );
        }
        routes.exits(&world, None, &mut orders);
        assert!(orders.is_empty());
        world.allies.get_mut(&1).unwrap().order_progress = 1.;
        world.enemies.insert(
            4,
            Unit {
                tag: 4,
                health: 40.,
                ..Default::default()
            },
        );
        routes.exits(&world, None, &mut orders);
        assert!(orders.is_empty());
        world.enemies.clear();
        routes.exits(&world, None, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, LOWER);
        assert_eq!(orders[0].tags, [2]);
        orders.clear();
        world.allies.get_mut(&1).unwrap().orders.clear();
        routes.exits(&world, None, &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn open_only_a_safe_nearby_exit_and_close_it_on_ground_contact() {
        let (mut w, mut r) = stuck();
        let depot = |tag, x| Unit {
            tag,
            x,
            kind: DEPOT,
            radius: 1.,
            progress: 1.,
            health: 400.,
            ..Unit::default()
        };
        w.allies.insert(2, depot(2, 1.5));
        w.allies.insert(3, depot(3, 9.));
        w.enemies.insert(
            4,
            Unit {
                tag: 4,
                health: 30.,
                ..Unit::default()
            },
        );
        let mut orders = vec![];
        r.exits(&w, None, &mut orders);
        assert!(orders.is_empty());
        w.enemies.get_mut(&4).unwrap().flying = true;
        r.exits(&w, None, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, LOWER);
        assert_eq!(orders[0].tags, [2]);
        orders.clear();
        w.allies.get_mut(&2).unwrap().kind = LOWERED;
        w.enemies.get_mut(&4).unwrap().flying = false;
        r.exits(&w, None, &mut orders);
        assert!(orders.is_empty());
        r.accepted(
            &w,
            &Action::UnitCommand {
                ability: LOWER,
                target: Target::None,
                tags: vec![2],
                queue: false,
            },
            false,
        );
        r.exits(&w, None, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, RAISE);
        assert_eq!(orders[0].tags, [2]);
    }
}
