//! Gas construction and replacement at an observed owned base.

use std::collections::HashSet;

use crate::{
    actions::{Action, Target},
    perception::{LOCAL_WORKER_RADIUS, MINERAL_RADIUS},
    world::{Unit, UnitData, World},
};

use super::{
    Claim, ProducerTag, ProductionSlot, Purchase, Reservation, ResourceLedger, Resources,
    WorkerRace,
};

// Raw unit types for standard Vespene geysers across map tilesets.
const STANDARD_GEYSERS: &[u32] = &[342, 343, 608, 880, 881];
const MATCH_SITE_DISTANCE: f64 = 0.5;

#[derive(Debug)]
pub struct GasProduction {
    kind: u32,
    ability: u32,
    price: Resources,
    pending: bool,
    completed: bool,
    productive: u32,
    slots: Vec<ProductionSlot>,
    geysers: Vec<u64>,
}

impl GasProduction {
    pub fn observe(world: &World, data: &UnitData, race: WorkerRace) -> Option<Self> {
        Self::observe_sites(world, data, race, |_| true)
    }

    /// Filter before choosing a geyser per builder so another safe geyser
    /// at the same base can still receive the purchase.
    pub fn observe_sites(
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        eligible: impl Fn(&Unit) -> bool,
    ) -> Option<Self> {
        Self::observe_goal(world, data, race, 1, eligible)
    }

    /// Only offer another site when no worker or foundation is carrying the order.
    pub fn observe_goal(
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        target: u32,
        eligible: impl Fn(&Unit) -> bool,
    ) -> Option<Self> {
        let (kind, rich, worker, halls): (u32, u32, u32, &[u32]) = match race {
            WorkerRace::Terran => (20, 1943, 45, &[18, 130, 132]),
            WorkerRace::Protoss => (61, 1994, 84, &[59]),
            WorkerRace::Zerg => (88, 1995, 104, &[86, 100, 101]),
        };
        let structure = data.units.get(&kind)?;
        if !structure.structure || structure.ability == 0 || structure.ability > i32::MAX as u32 {
            return None;
        }
        let (minerals, gas) = if race == WorkerRace::Zerg {
            // UnitTypeData includes the consumed Drone in the structure price.
            let drone = data.units.get(&worker)?;
            if drone.mineral_cost == 0 {
                return None;
            }
            (
                structure.mineral_cost.checked_sub(drone.mineral_cost)?,
                structure.vespene_cost.checked_sub(drone.vespene_cost)?,
            )
        } else {
            (structure.mineral_cost, structure.vespene_cost)
        };
        if minerals == 0 && gas == 0 {
            return None;
        }

        let mut plan = Self {
            kind,
            ability: structure.ability,
            price: Resources {
                minerals,
                gas,
                supply_halves: 0,
            },
            pending: false,
            completed: false,
            productive: 0,
            slots: Vec::new(),
            geysers: Vec::new(),
        };
        let living_allies: Vec<_> = world
            .allies
            .iter()
            .filter_map(|(&tag, unit)| (tag == unit.tag && living(world, unit)).then_some(unit))
            .collect();
        let rich_ability = data
            .units
            .get(&rich)
            .map(|ty| ty.ability)
            .filter(|&id| id != 0);
        for &unit in &living_allies {
            if unit.kind == kind || unit.kind == rich {
                plan.completed |= ready(unit);
                plan.productive += u32::from(ready(unit) && unit.vespene_contents > 0);
                plan.pending |= !ready(unit);
            } else if unit.kind == worker {
                plan.pending |= unit.orders.iter().any(|order| {
                    order.ability == plan.ability || rich_ability == Some(order.ability)
                });
            }
        }
        if plan.productive >= target || plan.pending {
            return Some(plan);
        }

        let bases: Vec<_> = living_allies
            .iter()
            .copied()
            .filter(|u| halls.contains(&u.kind) && ready(u))
            .collect();
        let occupied: Vec<_> = world
            .allies
            .values()
            .chain(world.enemies.values())
            .filter(|u| crate::perception::gas_structure(u.kind) && living(world, u))
            .collect();
        let sites: Vec<_> = world
            .neutral
            .iter()
            .filter_map(|(&tag, geyser)| {
                if tag != geyser.tag
                    || geyser.tag == 0
                    || !geyser.x.is_finite()
                    || !geyser.y.is_finite()
                    || world.dead_units.contains(&geyser.tag)
                    || !STANDARD_GEYSERS.contains(&geyser.kind)
                    || geyser.vespene_contents <= 0
                    || !world.visibility(geyser.x, geyser.y).is_none_or(|v| v == 2)
                    || occupied
                        .iter()
                        .any(|u| distance_sq(geyser, u) <= MATCH_SITE_DISTANCE.powi(2))
                {
                    return None;
                }
                let base = nearest_base(geyser, &bases)?;
                let distance = distance_sq(geyser, base);
                // A visible raider can cover the geyser even though no static
                // weapon is known there. Filter before assigning one site per worker.
                (distance <= MINERAL_RADIUS.powi(2)
                    && eligible(geyser)
                    && !world
                        .placement_failures
                        .rejected(plan.ability, (geyser.x, geyser.y))
                    && !world.enemies.values().any(|enemy| {
                        enemy.progress >= 1.
                            && crate::perception::ground_reach(world, data, enemy).is_some_and(
                                |r| {
                                    distance_sq(geyser, enemy)
                                        <= (r + f64::from(geyser.radius)).powi(2)
                                },
                            )
                    }))
                .then_some((geyser, base, distance))
            })
            .collect();

        let mut candidates = Vec::new();
        for &builder in living_allies.iter().filter(|u| {
            u.kind == worker
                && ready(u)
                && (available(world, u)
                    || super::finished_build(world, data, u) && !super::retreating(world, data, u))
        }) {
            let Some(base) = nearest_base(builder, &bases)
                .filter(|base| distance_sq(builder, base) <= LOCAL_WORKER_RADIUS.powi(2))
            else {
                continue;
            };
            for &(geyser, hall, base_distance) in &sites {
                if base.tag == hall.tag {
                    candidates.push((
                        base_distance,
                        distance_sq(builder, geyser),
                        geyser.tag,
                        builder.tag,
                    ));
                }
            }
        }
        candidates.sort_unstable_by(|a, b| {
            a.0.total_cmp(&b.0)
                .then_with(|| a.1.total_cmp(&b.1))
                .then_with(|| a.2.cmp(&b.2))
                .then_with(|| a.3.cmp(&b.3))
        });
        let mut seen = HashSet::new();
        for (_, _, geyser, worker) in candidates {
            if !seen.insert(worker) {
                continue;
            }
            plan.slots.push(ProductionSlot {
                producer: ProducerTag(worker),
                index: 0,
            });
            plan.geysers.push(geyser);
        }
        Some(plan)
    }

    pub fn kind(&self) -> u32 {
        self.kind
    }

    pub fn ability(&self) -> u32 {
        self.ability
    }

    pub fn price(&self) -> Resources {
        self.price
    }

    pub fn observed_pending(&self) -> bool {
        self.pending
    }

    pub fn completed(&self) -> bool {
        self.completed
    }

    /// A depleted structure still satisfies tech and occupies its site.
    pub fn productive(&self) -> bool {
        self.productive > 0
    }

    pub const WORKERS_PER_SITE: u32 = 3;

    pub fn worker_target(&self) -> u32 {
        self.productive * Self::WORKERS_PER_SITE
    }

    pub fn open_slots(&self) -> impl Iterator<Item = ProductionSlot> + '_ {
        self.slots.iter().copied()
    }

    /// The caller keeps accepted commands protected between receipt and
    /// their first visible builder order or foundation.
    pub fn reserve<'a>(&self, ledger: &'a mut ResourceLedger) -> Option<GasReservation<'a>> {
        if ledger.opening_buildings_committed.contains(&self.kind) {
            return None;
        }
        let reservation = ledger.reserve(Purchase {
            price: self.price,
            count: 1,
            candidates: &self.slots,
            claim: Claim::Producer,
            upgrade: None,
        })?;
        let selected = reservation.slots()[0];
        let index = self.slots.iter().position(|&slot| slot == selected)?;
        Some(GasReservation {
            reservation,
            kind: self.kind,
            ability: self.ability,
            geyser: self.geysers[index],
        })
    }
}

#[must_use = "settle with the gas command's admission result"]
#[derive(Debug)]
pub struct GasReservation<'a> {
    reservation: Reservation<'a>,
    kind: u32,
    ability: u32,
    geyser: u64,
}

impl GasReservation<'_> {
    pub fn slot(&self) -> ProductionSlot {
        self.reservation.slots()[0]
    }

    pub fn geyser(&self) -> u64 {
        self.geyser
    }

    pub fn action(&self) -> Action {
        Action::UnitCommand {
            ability: self.ability,
            target: Target::Unit(self.geyser),
            tags: vec![self.slot().producer.0],
            queue: false,
        }
    }

    pub fn commit(self, admitted: bool) {
        if admitted {
            let slot = self.slot();
            let ledger = self
                .reservation
                .settle(&[slot])
                .expect("the receipt uses the reserved builder");
            ledger.opening_buildings_committed.insert(self.kind);
        }
    }
}

fn living(world: &World, unit: &Unit) -> bool {
    unit.tag != 0
        && unit.health.is_finite()
        && unit.health > 0.0
        && unit.x.is_finite()
        && unit.y.is_finite()
        && !unit.hallucination
        && !world.dead_units.contains(&unit.tag)
}

fn ready(unit: &Unit) -> bool {
    unit.progress.is_finite() && unit.progress >= 1.0 && !unit.flying
}

fn available(world: &World, worker: &Unit) -> bool {
    match worker.orders.as_slice() {
        [] => true,
        [order] => match order.ability {
            295 | 296 | 298 | 299 | 1183 | 1184 | 3666 | 3667 => true,
            1 => world
                .neutral
                .get(&order.target)
                .is_some_and(|u| u.mineral_contents > 0),
            _ => false,
        },
        _ => false,
    }
}

fn nearest_base<'a>(unit: &Unit, bases: &[&'a Unit]) -> Option<&'a Unit> {
    bases.iter().copied().min_by(|a, b| {
        distance_sq(unit, a)
            .total_cmp(&distance_sq(unit, b))
            .then_with(|| a.tag.cmp(&b.tag))
    })
}

fn distance_sq(a: &Unit, b: &Unit) -> f64 {
    (f64::from(a.x) - f64::from(b.x)).powi(2) + (f64::from(a.y) - f64::from(b.y)).powi(2)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::{Order, UnitType};

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            progress: 1.0,
            health: 100.0,
            ..Unit::default()
        }
    }

    fn geyser(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            health: 0.0,
            vespene_contents: 2250,
            ..unit(tag, kind, x, y)
        }
    }

    fn catalog() -> UnitData {
        let units = [(20, 320, 75), (61, 882, 75), (88, 1154, 75)]
            .into_iter()
            .map(|(id, ability, mineral_cost)| {
                (
                    id,
                    UnitType {
                        ability,
                        mineral_cost,
                        structure: true,
                        ..UnitType::default()
                    },
                )
            })
            .chain([(
                104,
                UnitType {
                    mineral_cost: 50,
                    ..UnitType::default()
                },
            )])
            .collect();
        UnitData { units }
    }

    #[test]
    fn reserves_standard_gas_at_owned_bases_with_patch_prices_and_no_supply_credit() {
        let data = catalog();
        for (race, hall, worker, kind, ability, price) in [
            (WorkerRace::Terran, 18, 45, 20, 320, 75),
            (WorkerRace::Protoss, 59, 84, 61, 882, 75),
            (WorkerRace::Zerg, 86, 104, 88, 1154, 25),
        ] {
            let mut world = World {
                allies: [
                    (1, unit(1, hall, 10., 10.)),
                    (2, unit(2, worker, 12., 10.)),
                    (3, unit(3, worker, 14., 10.)),
                    (4, unit(4, worker, 50., 50.)),
                ]
                .into(),
                neutral: [
                    (10, geyser(10, 344, 11., 10.)), // Rich.
                    (11, geyser(11, 343, 15., 10.)),
                    (12, geyser(12, 342, 50., 50.)), // No owned base.
                ]
                .into(),
                ..World::default()
            };
            let plan = GasProduction::observe(&world, &data, race).unwrap();
            assert_eq!(plan.kind(), kind);
            assert_eq!(plan.price().minerals, price);
            let funds = Resources {
                minerals: 2 * price,
                gas: 10,
                supply_halves: 0,
            };
            let mut ledger = ResourceLedger::new(funds, plan.open_slots(), [], []);
            let reservation = plan.reserve(&mut ledger).unwrap();
            assert_eq!(reservation.geyser(), 11);
            assert_eq!(
                reservation.action(),
                Action::UnitCommand {
                    ability,
                    tags: vec![3],
                    target: Target::Unit(11),
                    queue: false
                }
            );
            reservation.commit(false);
            assert_eq!(ledger.available(), funds);
            plan.reserve(&mut ledger).unwrap().commit(true);
            assert_eq!(
                ledger.available(),
                Resources {
                    minerals: price,
                    ..funds
                }
            );
            assert!(plan.reserve(&mut ledger).is_none());

            let mut ledger = ResourceLedger::new(funds, plan.open_slots(), [ProducerTag(3)], []);
            assert_eq!(
                plan.reserve(&mut ledger).unwrap().slot().producer,
                ProducerTag(2)
            );
            world.allies.get_mut(&1).unwrap().progress = 0.9;
            let plan = GasProduction::observe(&world, &data, race).unwrap();
            assert_eq!(plan.open_slots().count(), 0);
        }
    }

    #[test]
    fn a_visible_raider_or_a_refused_site_changes_the_geyser_before_builder_selection() {
        let mut data = catalog();
        data.units.insert(
            53,
            UnitType {
                ground_range: 5.,
                ..Default::default()
            },
        );
        for (race, hall, worker, ability) in [
            (WorkerRace::Terran, 18, 45, 320),
            (WorkerRace::Protoss, 59, 84, 882),
            (WorkerRace::Zerg, 86, 104, 1154),
        ] {
            let mut w = World::default();
            w.allies.insert(1, unit(1, hall, 10., 10.));
            w.allies.insert(2, unit(2, worker, 11., 10.));
            w.neutral.insert(10, geyser(10, 342, 16., 10.));
            w.neutral.insert(11, geyser(11, 342, 3., 10.));
            let sites = |world: &World| GasProduction::observe(world, &data, race).unwrap().geysers;
            assert_eq!(sites(&w), [10]);
            w.enemies.insert(3, unit(3, 53, 18., 10.));
            assert_eq!(sites(&w), [11]);
            w.enemies.clear();
            assert_eq!(sites(&w), [10]);
            let p = w.placement_point(Target::Unit(10)).unwrap();
            w.placement_failures
                .record(4, ability, p, crate::actions::ActionResult(44));
            assert_eq!(sites(&w), [11]);
            w.neutral.remove(&11);
            assert!(sites(&w).is_empty());
            w.placement_failures.advance(&World {
                tick: 228,
                ..Default::default()
            });
            assert_eq!(sites(&w), [10]);
            assert!(w.placement_failures.record_deferred(
                232,
                ability,
                p,
                crate::actions::ActionResult(44)
            ));
            assert!(sites(&w).is_empty());
        }
    }

    #[test]
    fn gas_avoids_a_known_weapon_until_its_death() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 59, 10., 10.));
        world.allies.insert(2, unit(2, 84, 11., 10.));
        world.neutral.insert(10, geyser(10, 342, 16., 10.));
        world.neutral.insert(11, geyser(11, 342, 3., 10.));
        let mut data = catalog();
        data.units.insert(
            66,
            UnitType {
                structure: true,
                ground_range: 7.,
                ..Default::default()
            },
        );
        let mut gun = unit(3, 66, 24., 10.);
        gun.radius = 1.;
        world.enemies.insert(3, gun);
        let mut history = crate::owm::EnemyStructureHistory::default();
        let mut sites = |w: &World| {
            history.observe(w, &data);
            GasProduction::observe_sites(w, &data, WorkerRace::Protoss, |site| {
                !history.under_fire(&data, site)
            })
            .unwrap()
            .geysers
        };
        assert_eq!(sites(&world), [11]);
        world.tick += 4;
        world.enemies.clear();
        assert_eq!(sites(&world), [11]);
        world.tick += 4;
        world.dead_units.push(3);
        assert_eq!(sites(&world), [10]);
    }

    #[test]
    fn depletion_reopens_one_purchase_without_resetting_tech() {
        let data = catalog();
        for (race, hall, worker, gas) in [
            (WorkerRace::Terran, 18, 45, 20),
            (WorkerRace::Protoss, 59, 84, 61),
            (WorkerRace::Zerg, 86, 104, 88),
        ] {
            let mut world = World {
                allies: [
                    (1, unit(1, hall, 10., 10.)),
                    (2, unit(2, worker, 12., 10.)),
                    (3, unit(3, gas, 13., 10.)),
                ]
                .into(),
                neutral: [
                    (10, geyser(10, 342, 13., 10.)),
                    (11, geyser(11, 342, 16., 10.)),
                ]
                .into(),
                ..World::default()
            };
            let observe = |w: &World| GasProduction::observe(w, &data, race).unwrap();
            let plan = observe(&world);
            assert!(plan.completed() && !plan.productive());
            let mut ledger = ResourceLedger::new(plan.price(), plan.open_slots(), [], []);
            let order = plan.reserve(&mut ledger).unwrap();
            assert_eq!(order.geyser(), 11);
            order.commit(true);
            assert!(plan.reserve(&mut ledger).is_none());

            let mut next = unit(4, gas, 16., 10.);
            next.progress = 0.5;
            next.vespene_contents = 2250;
            world.allies.insert(4, next);
            world.neutral.insert(12, geyser(12, 342, 10., 15.));
            let pending = observe(&world);
            assert!(pending.completed() && pending.observed_pending() && !pending.productive());
            assert_eq!(pending.open_slots().count(), 0);
            world.allies.get_mut(&4).unwrap().progress = 1.;
            let active = observe(&world);
            assert!(active.productive() && !active.observed_pending());
            assert_eq!(active.open_slots().count(), 0);
            assert_eq!(active.worker_target(), 3);

            let scale =
                |w: &World| GasProduction::observe_goal(w, &data, race, 2, |_| true).unwrap();
            let expansion = scale(&world);
            assert_eq!(expansion.geysers, [12]);
            let mut next = unit(5, gas, 10., 15.);
            next.vespene_contents = 2250;
            next.progress = 0.5;
            world.allies.insert(5, next);
            world.neutral.insert(13, geyser(13, 342, 10., 16.));
            assert!(scale(&world).observed_pending());
            assert_eq!(scale(&world).open_slots().count(), 0);
            world.allies.get_mut(&5).unwrap().progress = 1.;
            assert_eq!(scale(&world).worker_target(), 6);
            assert_eq!(scale(&world).open_slots().count(), 0);
            world.allies.get_mut(&4).unwrap().vespene_contents = 0;
            assert_eq!(scale(&world).worker_target(), 3);
            assert_eq!(scale(&world).geysers, [13]);
        }
    }

    #[test]
    fn observes_builder_orders_foundations_and_completed_gas_without_duplicates() {
        let data = catalog();
        let mut world = World {
            allies: [(1, unit(1, 59, 10., 10.)), (2, unit(2, 84, 11., 10.))].into(),
            neutral: [(10, geyser(10, 342, 16., 10.))].into(),
            enemies: [(20, unit(20, 20, 16., 10.))].into(),
            ..World::default()
        };
        let observe =
            |world: &World| GasProduction::observe(world, &data, WorkerRace::Protoss).unwrap();
        assert_eq!(observe(&world).open_slots().count(), 0);
        world.enemies.clear();
        world.allies.get_mut(&2).unwrap().orders.push(Order {
            ability: 882,
            target: 10,
            point: None,
        });
        assert!(observe(&world).observed_pending());
        world.allies.get_mut(&2).unwrap().orders.clear();
        let mut building = unit(20, 61, 16., 10.);
        building.progress = 0.25;
        world.allies.insert(20, building);
        assert!(observe(&world).observed_pending());
        world.allies.get_mut(&20).unwrap().progress = 1.0;
        let complete = observe(&world);
        assert!(complete.completed());
        assert!(!complete.observed_pending());
        assert_eq!(complete.open_slots().count(), 0);
    }

    #[test]
    #[ignore = "requires a captured SC2 catalog at MOTHMAN_WORKER_GAME_DATA"]
    fn captured_catalog_prices_match_gas_commands() {
        let path =
            std::env::var_os("MOTHMAN_WORKER_GAME_DATA").expect("set MOTHMAN_WORKER_GAME_DATA");
        let data = UnitData::decode(&std::fs::read(path).unwrap()).unwrap();
        for (race, ability, minerals) in [
            (WorkerRace::Terran, 320, 75),
            (WorkerRace::Protoss, 882, 75),
            (WorkerRace::Zerg, 1154, 25),
        ] {
            let plan = GasProduction::observe(&World::default(), &data, race).unwrap();
            assert_eq!(plan.ability(), ability);
            assert_eq!(plan.price().minerals, minerals);
        }
    }
}
