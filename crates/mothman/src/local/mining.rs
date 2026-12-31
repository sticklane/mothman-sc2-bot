//! Measure mining gaps and route idle worker proposals through the scheduler.
use crate::{
    actions::{Action, ActionAck, Target},
    arbitration::Intent,
    economy::{ProductionSlot, WorkerRace, idle_mining_orders},
    scheduler::{Batch, Candidate},
    world::{Unit, UnitData, World},
};
use serde::Serialize;
use std::{collections::HashSet, num::NonZeroU32};

mod expansion;
pub use expansion::BaseOccupancy;
mod gas;
mod recovery;
pub use gas::GasOccupancy;

const MINING: u32 = u32::MAX;
const EXPANSION_MINING: u32 = u32::MAX - 1;
#[derive(Default, Serialize)]
pub struct Mining {
    pub builder: Option<u64>,
    pub builder_resumed: Option<u32>,
    pub accepted: Vec<(u32, u64, u64)>,
    pub idle_worker_intervals: u32,
    pub idle_at_end: u32,
    #[serde(skip)]
    pub holds_builder: bool,
    #[serde(skip)]
    gas: Option<gas::GasMining>,
    #[serde(skip)]
    expansion: expansion::Expansion,
}

// A visible ground threat near either end of the job can catch a miner
// on the return trip. Ignore harmless spotters and hallucinations.
fn exposed(world: &World, data: &UnitData, from: &Unit, to: &Unit) -> bool {
    world.enemies.values().any(|e| {
        crate::perception::ground_reach(world, data, e).is_some()
            && [from, to].iter().any(|end| {
                f64::from((e.x - end.x).hypot(e.y - end.y)) <= crate::perception::MINERAL_RADIUS
            })
    })
}

impl Mining {
    pub fn observe(&mut self, world: &World, worker: u32) {
        self.idle_worker_intervals += self.idle_at_end;
        self.idle_at_end = world
            .allies
            .values()
            .filter(|u| {
                u.kind == worker && u.health > 0. && u.progress >= 1. && u.orders.is_empty()
            })
            .count() as u32;
        if !self.holds_builder
            && let Some(u) = self.builder.and_then(|t| world.allies.get(&t))
            && u.orders.first().is_some_and(|o| {
                matches!(o.ability, 1 | 295 | 298 | 3666)
                    && o.target_tag()
                        .and_then(|t| world.neutral.get(&t))
                        .is_some_and(|m| m.mineral_contents > 0)
            })
        {
            self.builder_resumed.get_or_insert(world.tick);
        }
    }

    pub fn propose(
        &self,
        world: &World,
        race: WorkerRace,
        reserved: &[ProductionSlot],
        orders: &mut Vec<Candidate>,
    ) {
        if world.tick == 0 {
            return;
        }
        self.minerals(world, race, &self.excluded(reserved, orders), orders);
    }

    /// An SCV or Probe can start gathering automatically at completion.
    pub fn expect_gas_builder(&mut self, tag: u64, geyser: &crate::world::Unit) {
        self.gas.get_or_insert_with(gas::GasMining::default).builder =
            Some((tag, geyser.tag, geyser.x, geyser.y));
    }

    pub fn observe_gas(&mut self, world: &World, race: WorkerRace) {
        self.gas
            .get_or_insert_with(gas::GasMining::default)
            .observe(world, race);
    }

    pub fn gas_occupancy(&self, world: &World) -> GasOccupancy {
        self.gas
            .as_ref()
            .map_or_else(GasOccupancy::default, |gas| gas.occupancy(world))
    }

    pub fn propose_with_gas(
        &mut self,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        reserved: &[ProductionSlot],
        orders: &mut Vec<Candidate>,
    ) {
        self.propose_with_gas_pull(world, data, race, reserved, orders, 0);
    }

    pub fn propose_with_gas_pull(
        &mut self,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        reserved: &[ProductionSlot],
        orders: &mut Vec<Candidate>,
        gas_pull_count: u32,
    ) {
        if world.tick == 0 {
            return;
        }
        let mut excluded = self.excluded(reserved, orders);
        self.observe_gas(world, race);
        if let Some(state) = &mut self.gas {
            for (worker, target) in state.propose(world, data, race, &mut excluded, gas_pull_count)
            {
                orders.push(Candidate {
                    source: MINING,
                    intent: Intent::Routine,
                    ability: gas::GATHER,
                    tags: vec![worker],
                    target: Target::Unit(target),
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
        self.minerals(world, race, &excluded, orders);
    }

    pub fn propose_expansion(
        &mut self,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        reserved: &[ProductionSlot],
        orders: &mut Vec<Candidate>,
        path: impl FnOnce(u64, (f32, f32)) -> Result<f32, Box<dyn std::error::Error>>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        if world.tick == 0 {
            return Ok(());
        }
        let mut excluded = self.transfer_exclusions(world, reserved, orders);
        let mut propose = |worker, patch, intent| {
            orders.push(Candidate {
                source: EXPANSION_MINING,
                intent,
                ability: gas::GATHER,
                tags: vec![worker],
                target: Target::Unit(patch),
                value: 1,
                events: NonZeroU32::MIN,
            });
        };
        for (worker, patch) in self.expansion.divert(world, data, race, &excluded) {
            excluded.insert(worker);
            propose(worker, patch, Intent::Escape);
        }
        if let Some((worker, patch)) = self.expansion.transfer(world, race, &excluded, path)? {
            propose(worker, patch, Intent::Routine);
        }
        Ok(())
    }

    pub fn vacancies(&self, world: &World, race: WorkerRace) -> Vec<(u64, u32)> {
        self.base_occupancy(world, race)
            .into_iter()
            .map(|line| {
                (
                    line.base,
                    line.ideal.saturating_sub(line.assigned + line.idle_nearby),
                )
            })
            .collect()
    }

    pub fn base_occupancy(&self, world: &World, race: WorkerRace) -> Vec<BaseOccupancy> {
        self.expansion.occupancy(world, race)
    }

    // Leave newly accepted mining transfers alone until they are visible.
    fn transfer_exclusions(
        &self,
        world: &World,
        reserved: &[ProductionSlot],
        orders: &[Candidate],
    ) -> HashSet<u64> {
        let mut excluded = self.excluded(reserved, orders);
        excluded.extend(self.gas.as_ref().and_then(|gas| gas.builder.map(|b| b.0)));
        excluded.extend(
            self.accepted
                .iter()
                .rev()
                .take_while(|(tick, _, _)| world.tick.saturating_sub(*tick) < 8)
                .map(|&(_, worker, _)| worker),
        );
        excluded
    }

    fn excluded(&self, reserved: &[ProductionSlot], orders: &[Candidate]) -> HashSet<u64> {
        let mut excluded: HashSet<_> = reserved.iter().map(|s| s.producer.0).collect();
        excluded.extend(orders.iter().flat_map(|order| order.tags.iter().copied()));
        excluded.extend(self.expansion.pending_workers());
        if self.holds_builder {
            excluded.extend(self.builder);
        }
        excluded
    }

    fn minerals(
        &self,
        world: &World,
        race: WorkerRace,
        excluded: &HashSet<u64>,
        orders: &mut Vec<Candidate>,
    ) {
        for action in idle_mining_orders(world, race, excluded) {
            if let Action::UnitCommand {
                ability,
                tags,
                target,
                queue: false,
            } = action
            {
                orders.push(Candidate {
                    source: MINING,
                    intent: Intent::Routine,
                    ability,
                    tags,
                    target,
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
    }

    pub fn record(&mut self, tick: u32, batch: &Batch) {
        self.record_where(tick, batch, |_| true);
    }

    /// Credit only actions confirmed by a request-matched SC2 response.
    pub fn record_accepted(&mut self, tick: u32, batch: &Batch, ack: &ActionAck) {
        if ack.results.len() == batch.actions().len() {
            self.record_where(tick, batch, |index| ack.results[index].accepted());
        }
    }

    fn record_where(&mut self, tick: u32, batch: &Batch, accepted: impl Fn(usize) -> bool) {
        for (index, (action, origin)) in batch.actions().iter().zip(batch.origins()).enumerate() {
            if origin.is_some_and(|o| matches!(o.source, MINING | EXPANSION_MINING))
                && accepted(index)
                && let Action::UnitCommand {
                    tags,
                    target: Target::Unit(patch),
                    ..
                } = action
            {
                for &tag in tags {
                    self.accepted.push((tick, tag, *patch));
                    if origin.is_some_and(|o| o.source == EXPANSION_MINING) {
                        self.expansion.record(tick, tag, *patch);
                    }
                    if let Some(gas) = &mut self.gas {
                        gas.record(tick, tag, *patch);
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod gas_tests {
    use super::*;
    use crate::{
        economy::ProducerTag,
        world::{Order, Unit},
    };

    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            health: 50.,
            progress: 1.,
            ..Unit::default()
        }
    }

    fn fixture() -> World {
        let mut world = World {
            tick: 40,
            ..World::default()
        };
        world.allies.extend([
            (30, unit(30, 86, 5.)),
            (
                21,
                Unit {
                    vespene_contents: 1000,
                    ..unit(21, 88, 5.)
                },
            ),
            (
                22,
                Unit {
                    vespene_contents: 1000,
                    progress: 0.8,
                    ..unit(22, 88, 5.)
                },
            ),
        ]);
        world.neutral.insert(
            40,
            Unit {
                mineral_contents: 1000,
                ..unit(40, 341, 6.)
            },
        );
        world
    }

    fn worker(tag: u64, x: f32, target: Option<u64>) -> Unit {
        Unit {
            orders: target
                .map(|target| Order::unit(gas::GATHER, target))
                .into_iter()
                .collect(),
            ..unit(tag, 104, x)
        }
    }

    #[test]
    fn suspend_new_gas_assignments_when_either_end_is_exposed() {
        let mut world = fixture();
        let mut state = gas::GasMining::default();
        let mut data = UnitData::default();
        let race = WorkerRace::Zerg;
        data.units.insert(
            105,
            crate::world::UnitType {
                ground_range: 1.,
                ..Default::default()
            },
        );
        world.allies.insert(1, worker(1, 12., Some(40)));
        world.allies.insert(2, worker(2, 5., Some(21)));
        for x in [-4., 21.] {
            world.enemies.insert(99, unit(99, 105, x));
            world.tick += 4;
            state.observe(&world, race);
            assert!(
                state
                    .propose(&world, &data, race, &mut HashSet::new(), 0)
                    .is_empty()
            );
        }
        world.enemies.clear();
        world.tick += 4;
        state.observe(&world, race);
        assert_eq!(
            state.propose(&world, &data, race, &mut HashSet::new(), 0),
            [(1, 21)]
        );
    }

    #[test]
    fn resume_only_confirmed_idle_gas_carriers_once() {
        let race = WorkerRace::Zerg;
        let mut w = fixture();
        let mut state = gas::GasMining::default();
        w.allies.insert(1, worker(1, 5., Some(21)));
        state.observe(&w, race);
        let u = w.allies.get_mut(&1).unwrap();
        u.buffs.push(275);
        u.orders[0].ability = 1184;
        u.orders[0].target = crate::world::OrderTarget::from_unit_raw(30);
        w.tick += 4;
        state.observe(&w, race);
        assert!(
            state
                .propose(&w, &UnitData::default(), race, &mut HashSet::new(), 0)
                .is_empty()
        );
        w.allies.get_mut(&1).unwrap().orders.clear();
        w.tick += 4;
        state.observe(&w, race);
        assert!(
            state
                .propose(&w, &UnitData::default(), race, &mut HashSet::from([1]), 0)
                .is_empty()
        );
        assert_eq!(
            state.propose(&w, &UnitData::default(), race, &mut HashSet::new(), 0),
            [(1, 21)]
        );
        state.record(w.tick, 1, 21);
        w.tick += 4;
        state.observe(&w, race);
        assert!(
            state
                .propose(&w, &UnitData::default(), race, &mut HashSet::new(), 0)
                .is_empty()
        );
        w.dead_units.push(21);
        w.tick += 8;
        state.observe(&w, race);
        assert!(
            state
                .propose(&w, &UnitData::default(), race, &mut HashSet::new(), 0)
                .is_empty()
        );
    }

    #[test]
    fn builder_can_enter_gas_before_a_gather_order_appears() {
        for (race, field, kind) in [(WorkerRace::Protoss, 61, 84), (WorkerRace::Terran, 20, 45)] {
            let mut world = fixture();
            let mut mining = Mining::default();
            mining.expect_gas_builder(1, &unit(77, 342, 5.));
            world.allies.get_mut(&21).unwrap().kind = field;
            for t in 2..=5 {
                world.allies.insert(t, unit(t, kind, 6.));
            }
            if race == WorkerRace::Terran {
                let mut scv = unit(1, kind, 5.);
                scv.orders.push(Order::unit(320, 77));
                world.allies.insert(1, scv);
            }
            let mut orders = vec![];
            mining.propose_with_gas(&world, &UnitData::default(), race, &[], &mut orders);
            assert_eq!(
                orders
                    .iter()
                    .filter(|c| c.target == Target::Unit(21))
                    .count(),
                2
            );
            assert_eq!(mining.gas_occupancy(&world).assigned, 1);
            world.tick += 4;
            world.dead_units.push(1);
            mining.observe_gas(&world, race);
            assert_eq!(mining.gas_occupancy(&world).assigned, 0);
        }
    }

    #[test]
    fn gas_counts_orders_pending_and_temporarily_unobserved_workers() {
        let mut world = fixture();
        world.allies.extend([
            (1, worker(1, 5., Some(21))),
            (2, worker(2, 5.5, None)),
            (3, worker(3, 6., None)),
            (4, worker(4, 6.5, None)),
        ]);
        let mut state = gas::GasMining::default();
        state.observe(&world, WorkerRace::Zerg);
        assert_eq!(
            state.occupancy(&world),
            GasOccupancy {
                assigned: 1,
                hidden: 0
            }
        );
        state.record(world.tick, 2, 21);
        world.tick += 4;
        world.allies.remove(&1);
        state.observe(&world, WorkerRace::Zerg);
        assert_eq!(
            state.occupancy(&world),
            GasOccupancy {
                assigned: 2,
                hidden: 1
            }
        );
        let mut excluded = HashSet::new();
        assert_eq!(
            state.propose(
                &world,
                &UnitData::default(),
                WorkerRace::Zerg,
                &mut excluded,
                0
            ),
            [(3, 21)]
        );
        assert!(excluded.contains(&2));
        world.dead_units.push(1);
        world.tick += 8;
        state.observe(&world, WorkerRace::Zerg);
        assert_eq!(state.occupancy(&world), GasOccupancy::default());
        world.allies.get_mut(&21).unwrap().vespene_contents = 0;
        assert!(
            state
                .propose(
                    &world,
                    &UnitData::default(),
                    WorkerRace::Zerg,
                    &mut HashSet::new(),
                    0
                )
                .is_empty()
        );
    }

    #[test]
    fn gas_prefers_idle_workers_and_reassigns_at_most_one_safe_miner() {
        let mut world = fixture();
        world.allies.extend([
            (1, worker(1, 5.1, Some(40))),
            (2, worker(2, 5.7, Some(40))),
            (3, worker(3, 5.9, None)),
            (4, worker(4, 6., None)),
            (5, worker(5, 5.2, Some(40))),
            (6, worker(6, 5.3, Some(40))),
            (7, worker(7, 5.4, Some(40))),
            (8, worker(8, 5.5, Some(40))),
        ]);
        world.allies.get_mut(&1).unwrap().buffs.push(271);
        let queue = world.allies[&5].orders[0];
        world.allies.get_mut(&5).unwrap().orders.push(queue);
        world.allies.get_mut(&6).unwrap().orders[0].ability = 23;
        let mut mining = Mining {
            holds_builder: true,
            builder: Some(4),
            ..Mining::default()
        };
        let reserved = [ProductionSlot {
            producer: ProducerTag(7),
            index: 0,
        }];
        let mut orders = vec![Candidate {
            source: 10,
            intent: Intent::Routine,
            ability: 23,
            tags: vec![8],
            target: Target::None,
            value: 1,
            events: NonZeroU32::MIN,
        }];
        mining.propose_with_gas(
            &world,
            &UnitData::default(),
            WorkerRace::Zerg,
            &reserved,
            &mut orders,
        );
        let candidates: Vec<_> = orders
            .iter()
            .filter(|o| o.source == MINING)
            .map(|o| (o.tags[0], o.target))
            .collect();
        assert_eq!(candidates, [(3, Target::Unit(21)), (2, Target::Unit(21))]);
        let mut legacy = Vec::new();
        Mining::default().propose(&world, WorkerRace::Zerg, &[], &mut legacy);
        assert!(legacy.iter().all(|o| o.target == Target::Unit(40)));
    }
    #[test]
    fn only_acknowledged_gather_actions_credit_all_selected_workers() {
        use crate::{
            actions::ActionResult,
            scheduler::{Caps, Scheduler},
        };
        let command = |tags: Vec<u64>, target, value| Candidate {
            source: MINING,
            intent: Intent::Routine,
            ability: gas::GATHER,
            tags,
            target: Target::Unit(target),
            value,
            events: NonZeroU32::MIN,
        };
        let batch = Scheduler::new(Caps {
            apm: 300.,
            epm: 300.,
            burst_apm: 300.,
        })
        .unwrap()
        .schedule(
            40,
            &[command(vec![1, 2], 21, 2), command(vec![3], 40, 1)],
            &HashSet::from([1, 2, 3]),
            &HashSet::new(),
            None,
        )
        .unwrap();
        let mut mining = Mining::default();
        let statuses = ActionAck {
            id: None,
            status: None,
            results: vec![ActionResult(1)],
        };
        mining.record_accepted(40, &batch, &statuses);
        assert!(mining.accepted.is_empty());
        let statuses = ActionAck {
            results: vec![ActionResult(1), ActionResult(2)],
            ..statuses
        };
        mining.record_accepted(40, &batch, &statuses);
        assert_eq!(mining.accepted, [(40, 1, 21), (40, 2, 21)]);
    }

    #[test]
    fn zerg_pull_off_gas_pulls_excess_non_carrying_drones_and_caps_resaturation() {
        let mut world = fixture();
        // 3 Drones mining Extractor (tag 21): Drone 1 carries gas cargo (buff 275),
        // Drones 2 & 3 do not; Drone 4 is idle near the mineral line.
        let mut carrier = worker(1, 5.0, Some(21));
        carrier.buffs.push(275);
        world.allies.extend([
            (1, carrier),
            (2, worker(2, 5.2, Some(21))),
            (3, worker(3, 5.4, Some(21))),
            (4, worker(4, 6.2, None)),
        ]);
        let mut mining = Mining::default();
        let mut orders = Vec::new();
        mining.propose_with_gas_pull(
            &world,
            &UnitData::default(),
            WorkerRace::Zerg,
            &[],
            &mut orders,
            2,
        );
        let pulled: Vec<u64> = orders
            .iter()
            .filter(|c| c.target == Target::Unit(40))
            .flat_map(|c| c.tags.iter().copied())
            .collect();
        assert!(
            pulled.contains(&2) && pulled.contains(&3),
            "pull_off_gas=2 must pull the 2 non-carrying Drones (2,3) to mineral patch 40: {orders:?}"
        );
        assert!(
            !pulled.contains(&1),
            "Drone 1 carrying gas cargo must finish returning gas before pulling: {orders:?}"
        );
        assert!(
            !orders.iter().any(|c| c.target == Target::Unit(21)),
            "idle Drone 4 must not refill Extractor 21 while pull_off_gas=2 caps it at 1: {orders:?}"
        );

        // Once `resaturate_gas` clears pull_off_gas -> 0, idle Drone 4 refills Extractor 21.
        world.tick += 4;
        world.allies.get_mut(&2).unwrap().orders = vec![Order::unit(gas::GATHER, 40)];
        world.allies.get_mut(&3).unwrap().orders = vec![Order::unit(gas::GATHER, 40)];
        orders.clear();
        mining.propose_with_gas_pull(
            &world,
            &UnitData::default(),
            WorkerRace::Zerg,
            &[],
            &mut orders,
            0,
        );
        assert!(
            orders
                .iter()
                .any(|c| c.tags == vec![4] && c.target == Target::Unit(21)),
            "clearing pull_off_gas to 0 must resume gas saturation: {orders:?}"
        );
    }

    #[test]
    fn w21_protoss_pull_off_gas_pulls_excess_probes_to_minerals() {
        let mut world = World {
            tick: 2_800,
            ..Default::default()
        };
        world.neutral.insert(
            40,
            Unit {
                tag: 40,
                kind: 341,
                x: 4.0,
                y: 0.0,
                mineral_contents: 900,
                health: 100.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let probe = |tag, x, target: Option<u64>| Unit {
            tag,
            kind: 84,
            x,
            y: 0.0,
            health: 20.0,
            progress: 1.0,
            orders: target
                .into_iter()
                .map(|t| Order::unit(gas::GATHER, t))
                .collect(),
            ..Default::default()
        };
        world.allies.extend([
            (
                10,
                Unit {
                    tag: 10,
                    kind: 59,
                    health: 1000.0,
                    progress: 1.0,
                    ..Default::default()
                },
            ),
            (
                21,
                Unit {
                    tag: 21,
                    kind: 61,
                    x: 5.0,
                    vespene_contents: 2000,
                    health: 300.0,
                    progress: 1.0,
                    ..Default::default()
                },
            ),
            (1, probe(1, 5.1, Some(21))),
            (2, probe(2, 5.2, Some(21))),
            (3, probe(3, 5.3, Some(21))),
        ]);
        let mut mining = Mining::default();
        let mut orders = Vec::new();
        mining.propose_with_gas_pull(
            &world,
            &UnitData::default(),
            WorkerRace::Protoss,
            &[],
            &mut orders,
            3,
        );
        let pulled: Vec<u64> = orders
            .iter()
            .filter(|c| c.target == Target::Unit(40))
            .flat_map(|c| c.tags.iter().copied())
            .collect();
        assert_eq!(
            pulled.len(),
            3,
            "Protoss gas_pull_count=3 must pull all 3 Probes off Gas #2 onto minerals: {orders:?}"
        );
    }
}
