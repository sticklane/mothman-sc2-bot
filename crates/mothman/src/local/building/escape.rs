//! Release a threatened builder without giving up a paid expansion.
use super::{FirstBuilding, HALL_WIDTH, distance};
use crate::{
    actions::{Action, Target},
    economy::{BuildingProgress, ProductionBuilding},
    engagement::{Pressure, exposure},
    perception::{MINERAL_RADIUS, clears, ground_reach, town_hall, worker},
    world::{Unit, UnitData, World},
};

const HALT: u32 = 3660;
const GATHER: u32 = 3666;
// Halt can leave the SCV stationary inside the foundation for several steps.
const HALT_WINDOW: u32 = 48;

impl FirstBuilding {
    pub fn builder_order_accepted(&mut self, tick: u32, action: &Action, escape: bool) {
        if let Some(route) = self.route.as_mut()
            && let Action::UnitCommand { ability, tags, .. } = action
            && tags.contains(&route.placement.builder.0)
        {
            route.halted_at = (escape && *ability == HALT).then_some(tick);
        }
    }

    pub fn builder_escape(
        &self,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
        pressure: &Pressure,
    ) -> Option<(u64, u32, Target)> {
        let route = self.route.as_ref()?;
        let pos = route.placement;
        let tag = pos.builder.0;
        if building.ability() != route.ability {
            return None;
        }
        let BuildingProgress::Started { tag: hall } = building.progress(world, pos) else {
            return None;
        };
        let site = world.allies.get(&hall)?;
        let unit = world.allies.get(&tag)?;
        let recently_halted = route.halted_at.is_some_and(|tick| {
            world
                .tick
                .checked_sub(tick)
                .is_some_and(|elapsed| elapsed <= HALT_WINDOW)
        });
        if !worker(unit)
            || world.dead_units.contains(&tag)
            || if recently_halted {
                distance((unit.x, unit.y), site) > HALL_WIDTH + unit.radius
            } else {
                !unit.overlaps_square((pos.x, pos.y), HALL_WIDTH / 2.)
            }
        {
            return None;
        }
        let constructing = match unit.orders.as_slice() {
            [o] if o.ability == route.ability && o.point == Some((pos.x, pos.y)) => true,
            // SC2 moves the released builder out of the new footprint.
            [] => false,
            [o] if matches!(o.ability, 16 | 3794)
                && o.point
                    .is_some_and(|p| distance(p, site) <= HALL_WIDTH + unit.radius) =>
            {
                false
            }
            _ => return None,
        };
        if !pressure.affects(&[tag])
            && (constructing
                || !recently_halted
                || unit.health + unit.shield >= unit.health_max + unit.shield_max)
        {
            return None;
        }
        let contact = |enemy: &Unit| {
            ground_reach(world, data, enemy).is_some_and(|reach| {
                f64::from(distance((unit.x, unit.y), enemy)) <= reach + f64::from(unit.radius)
            })
        };
        let attackers: Vec<_> = world.enemies.values().filter(|e| contact(e)).collect();
        if attackers.is_empty() {
            return None;
        }
        if constructing {
            if recently_halted {
                return None;
            }
            // Gather queues behind construction even with queue=false. Halt
            // frees the SCV. Mining::recover owns resumption on this site.
            let remaining = data.units.get(&site.kind)?.build_loops * (1. - site.progress);
            if remaining > 0.
                && exposure(&attackers, &[unit], data)
                    .is_some_and(|(life, _)| remaining < life * 16.)
            {
                return None;
            }
            return Some((tag, HALT, Target::None));
        }
        let patch = return_patch(world, data, unit, route.origin)?;
        Some((tag, GATHER, Target::Unit(patch)))
    }
}

fn return_patch(world: &World, data: &UnitData, unit: &Unit, origin: (f32, f32)) -> Option<u64> {
    let home = world
        .allies
        .values()
        .filter(|h| town_hall(h, world) && h.progress >= 1.)
        .min_by(|a, b| distance(origin, a).total_cmp(&distance(origin, b)))?;
    let xy = |u: &Unit| (f64::from(u.x), f64::from(u.y));
    let safe = |patch: &Unit| {
        // A mineral order can pass through a melee unit already in contact.
        // Do not cross another weapon's range or a ground effect on the way.
        world.enemies.values().all(|e| {
            let Some(range) = ground_reach(world, data, e) else {
                return true;
            };
            let reach = range + f64::from(unit.radius);
            let touching = f64::from(distance((unit.x, unit.y), e)) <= reach;
            (touching
                && range - f64::from(e.radius) <= 1.
                && f64::from(distance((patch.x, patch.y), e)) > reach)
                || clears(xy(unit), xy(patch), xy(e), reach)
        }) && world.effects.iter().all(|effect| {
            effect.ground_hazard_radius().is_none_or(|r| {
                effect.positions.iter().all(|&(x, y)| {
                    clears(
                        xy(unit),
                        xy(patch),
                        (f64::from(x), f64::from(y)),
                        r + f64::from(unit.radius),
                    )
                })
            })
        })
    };
    world
        .neutral
        .values()
        .filter(|p| {
            p.tag != 0
                && p.mineral_contents > 0
                && !world.dead_units.contains(&p.tag)
                && f64::from(distance((home.x, home.y), p)) <= MINERAL_RADIUS
                && safe(p)
        })
        .min_by(|a, b| {
            distance(origin, a)
                .total_cmp(&distance(origin, b))
                .then(a.tag.cmp(&b.tag))
        })
        .map(|p| p.tag)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        economy::{OpeningBuilding, WorkerRace},
        world::{Effect, Order, UnitType, Weapon},
    };

    struct Drill {
        world: World,
        data: UnitData,
        job: FirstBuilding,
        plan: ProductionBuilding,
    }

    impl Drill {
        fn started(race: WorkerRace, ability: u32) -> Self {
            let mut world = World {
                tick: 4,
                ..Default::default()
            };
            let mut data = UnitData::default();
            let build = OpeningBuilding::expansion(race);
            let kind = race.worker_type();
            data.units.insert(kind, UnitType::default());
            data.units.insert(
                build.kind(),
                UnitType {
                    ability,
                    structure: true,
                    mineral_cost: 400,
                    build_loops: 1600.,
                    ..Default::default()
                },
            );
            data.units.insert(
                104,
                UnitType {
                    ground_range: 0.2,
                    weapons: vec![Weapon {
                        target_type: 1,
                        attacks: 1,
                        damage: 5.,
                        speed: 1.5,
                        ..Default::default()
                    }],
                    ..Default::default()
                },
            );
            let unit = |tag, kind, x| Unit {
                tag,
                kind,
                x,
                health: 30.,
                health_max: 40.,
                radius: 0.375,
                progress: 1.,
                ..Default::default()
            };
            world.allies.insert(1, unit(1, kind, 4.));
            world.allies.insert(2, unit(2, build.kind(), 0.));
            world.neutral.insert(
                3,
                Unit {
                    mineral_contents: 1000,
                    ..unit(3, 341, 5.)
                },
            );
            let plan = ProductionBuilding::observe_expansion(&world, &data, race).unwrap();
            let mut job = FirstBuilding::default();
            job.record_expansion_route(
                &world,
                &data,
                &plan,
                &Action::UnitCommand {
                    ability,
                    tags: vec![1],
                    target: Target::Point { x: 30., y: 0. },
                    queue: false,
                },
            );
            let builder = world.allies.get_mut(&1).unwrap();
            builder.x = 28.;
            builder.orders.push(if race == WorkerRace::Terran {
                Order {
                    ability,
                    point: Some((30., 0.)),
                    ..Default::default()
                }
            } else {
                Order {
                    ability: 16,
                    point: Some((34., 0.)),
                    ..Default::default()
                }
            });
            world.allies.insert(
                4,
                Unit {
                    progress: 0.1,
                    ..unit(4, build.kind(), 30.)
                },
            );
            world.enemies.insert(5, unit(5, 104, 27.25));
            Self {
                world,
                data,
                job,
                plan,
            }
        }

        fn response(&self) -> Option<(u64, u32, Target)> {
            let mut before = self.world.clone();
            before.tick = 0;
            before.allies.get_mut(&1).unwrap().health += 5.;
            self.job.builder_escape(
                &self.world,
                &self.data,
                &self.plan,
                &Pressure::between(&before, &self.world),
            )
        }
    }

    #[test]
    fn halt_only_when_builder_is_exposed_longer_than_it_can_survive() {
        let mut d = Drill::started(WorkerRace::Terran, 318);
        assert_eq!(d.response(), Some((1, HALT, Target::None)));
        assert_eq!(
            d.job
                .builder_escape(&d.world, &d.data, &d.plan, &Pressure::default()),
            None
        );
        d.world.allies.get_mut(&4).unwrap().progress = 0.99;
        assert_eq!(d.response(), None);
        d.world.allies.get_mut(&4).unwrap().progress = 1.;
        assert_eq!(d.response(), None);
        d.world.allies.remove(&4);
        assert_eq!(d.response(), None);
    }

    #[test]
    fn preserve_new_jobs_queues_and_unrelated_workers() {
        let mut d = Drill::started(WorkerRace::Terran, 318);
        d.world.allies.get_mut(&1).unwrap().orders[0].point = Some((20., 0.));
        assert_eq!(d.response(), None);
        d.world.allies.get_mut(&1).unwrap().orders[0].point = Some((30., 0.));
        d.world
            .allies
            .get_mut(&1)
            .unwrap()
            .orders
            .push(Order::default());
        assert_eq!(d.response(), None);
        d.world.allies.get_mut(&1).unwrap().orders.clear();
        assert_eq!(d.response(), Some((1, GATHER, Target::Unit(3))));
        d.world.enemies.get_mut(&5).unwrap().hallucination = true;
        assert_eq!(d.response(), None);
        d.world.enemies.get_mut(&5).unwrap().hallucination = false;
        d.world.allies.get_mut(&1).unwrap().x = 20.;
        d.world.enemies.get_mut(&5).unwrap().x = 20.5;
        assert_eq!(d.response(), None);
    }

    #[test]
    fn accepted_halt_can_follow_through_on_a_later_step_with_contact() {
        let mut d = Drill::started(WorkerRace::Terran, 318);
        d.job.builder_order_accepted(
            d.world.tick,
            &Action::UnitCommand {
                ability: HALT,
                tags: vec![1],
                target: Target::None,
                queue: false,
            },
            true,
        );
        d.world.tick += 28;
        let builder = d.world.allies.get_mut(&1).unwrap();
        builder.x = 26.5;
        builder.orders = vec![Order {
            ability: 16,
            point: Some((25., 0.)),
            ..Default::default()
        }];
        d.world.enemies.get_mut(&5).unwrap().x = 26.;
        let response = |d: &Drill| {
            d.job
                .builder_escape(&d.world, &d.data, &d.plan, &Pressure::default())
        };
        assert_eq!(response(&d), Some((1, GATHER, Target::Unit(3))));
        let enemy = d.world.enemies.remove(&5).unwrap();
        assert_eq!(response(&d), None);
        d.world.enemies.insert(5, enemy);
        d.job.builder_order_accepted(
            d.world.tick,
            &Action::UnitCommand {
                ability: 16,
                tags: vec![1],
                target: Target::Point { x: 25., y: 0. },
                queue: false,
            },
            false,
        );
        assert_eq!(response(&d), None);
    }

    #[test]
    fn released_builder_may_cross_contact_but_avoids_new_threats_and_hazards() {
        let mut d = Drill::started(WorkerRace::Protoss, 880);
        assert_eq!(d.response(), Some((1, GATHER, Target::Unit(3))));
        let mut other = d.world.enemies[&5].clone();
        other.tag = 6;
        other.x = 14.;
        d.world.enemies.insert(6, other);
        assert_eq!(d.response(), None);
        d.world.enemies.remove(&6);
        d.world.effects.push(Effect {
            id: 1,
            positions: vec![(15., 0.)],
            ..Default::default()
        });
        assert_eq!(d.response(), None);
        d.world.effects.clear();
        d.world.neutral.get_mut(&3).unwrap().mineral_contents = 0;
        assert_eq!(d.response(), None);
    }
}
