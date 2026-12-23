//! One build step shared by the three native opening drills. The scenario
//! owns the build timing and the stop condition. Prices and slots come from
//! the same frame ledger as workers.
use crate::{
    actions::Action,
    arbitration::Intent,
    economy::*,
    scheduler::Candidate,
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use serde::Serialize;
use std::error::Error;

#[derive(Debug, Serialize)]
pub struct FirstSupply {
    pub start_cap: u32,
    due_at: u32,
    provider: u32,
    pub capacity: u32,
    pub accepted: Option<u32>,
    observed: Option<u32>,
    completed: Option<u32>,
    pub placements_checked: usize,
    pub placement: Option<(f32, f32)>,
}

fn needs_supply(bank: Resources, demand_halves: u32) -> bool {
    bank.supply_halves < demand_halves
}

impl FirstSupply {
    pub fn new(race: WorkerRace, cap: u32, provider: &SupplyProduction) -> Self {
        // First supply entry in each of builds/{zerg,terran,protoss}.
        let due_at = match race {
            WorkerRace::Zerg => 13,
            WorkerRace::Protoss | WorkerRace::Terran => 14,
        };
        Self {
            start_cap: cap,
            due_at,
            provider: provider.kind(),
            capacity: provider.capacity(),
            accepted: None,
            observed: None,
            completed: None,
            placements_checked: 0,
            placement: None,
        }
    }

    // A later provider is due as soon as the committed purchases no
    // longer fit. Initial build timings apply only to the first provider.
    pub fn for_demand(
        race: WorkerRace,
        world: &World,
        provider: &SupplyProduction,
        bank: Resources,
        demand_halves: u32,
    ) -> Option<Self> {
        if !needs_supply(bank, demand_halves) {
            return None;
        }
        let mut next = Self::new(race, world.food_cap, provider);
        next.due_at = world.food_used;
        Some(next)
    }

    fn phase(&self) -> SupplyPhase {
        if self.completed.is_some() {
            SupplyPhase::Finished
        } else if self.observed.is_some() {
            SupplyPhase::Started
        } else if self.accepted.is_some() {
            SupplyPhase::Accepted
        } else {
            SupplyPhase::Planned
        }
    }

    pub fn record(&mut self, event: SupplyEvent, tick: u32) {
        let phase = self.phase();
        let next = phase.advance(event);
        if next == phase {
            return;
        }
        match next {
            SupplyPhase::Accepted => self.accepted = Some(tick),
            SupplyPhase::Started => self.observed = Some(tick),
            SupplyPhase::Finished => self.completed = Some(tick),
            SupplyPhase::Planned => unreachable!(),
        }
    }

    pub fn observe(&mut self, world: &World, ability: u32) {
        if self.accepted.is_none() {
            return;
        }
        // A walking builder is not a foundation. An Overlord in an egg
        // has no Overlord tag yet, so look at the egg's training order.
        if world.allies.values().any(|u| {
            u.health > 0.
                && !u.hallucination
                && ((u.kind == self.provider && u.progress < 1.)
                    || (u.kind == 103 && u.orders.iter().any(|order| order.ability == ability)))
        }) {
            self.record(SupplyEvent::ObservedStart, world.tick);
        }
        if world.food_cap >= self.start_cap + self.capacity {
            self.record(SupplyEvent::CapacityGrew, world.tick);
        }
    }

    pub fn builder_busy(&self, race: WorkerRace) -> bool {
        match race {
            WorkerRace::Terran => self.accepted.is_some() && !self.finished(),
            WorkerRace::Protoss => self.accepted.is_some() && self.observed.is_none(),
            WorkerRace::Zerg => false,
        }
    }

    pub fn finished(&self) -> bool {
        self.completed.is_some()
    }

    pub fn due(&self, world: &World) -> bool {
        self.accepted.is_none() && world.food_used >= self.due_at
    }

    pub fn sheltered_target(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        supply: &SupplyProduction,
    ) -> Result<Option<SupplyTarget>, Box<dyn Error>> {
        use super::building::{SiteChoice, SiteRequest};
        if race == WorkerRace::Zerg {
            return Ok(Some(SupplyTarget::Larva));
        }
        let Some(hall) = super::building::home_hall(world) else {
            return Ok(None);
        };
        let request = SiteRequest {
            sites: home_sites(hall, world),
            half_width: 1.,
            builders: supply.producer_tags().collect(),
            ability: supply.ability(),
        };
        match request.choose(game, world, data, &mut self.placements_checked)? {
            SiteChoice::Unthreatened => self.target(game, world, race, supply),
            SiteChoice::Exposed(site) => Ok(site.map(|BuildingPlacement { builder, x, y }| {
                self.placement = Some((x, y));
                SupplyTarget::Placement { builder, x, y }
            })),
        }
    }

    pub fn target(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        race: WorkerRace,
        supply: &SupplyProduction,
    ) -> Result<Option<SupplyTarget>, Box<dyn Error>> {
        if race == WorkerRace::Zerg {
            return Ok(Some(SupplyTarget::Larva));
        }
        // Share the completed base selection with sheltered placement.
        // Hash iteration can otherwise send identical builds to different bases.
        let Some(hall) = super::building::home_hall(world) else {
            return Ok(None);
        };
        let Some(builder) =
            super::building::nearby_builder(world, (hall.x, hall.y), supply.producer_tags())
        else {
            return Ok(None);
        };
        let points = home_sites(hall, world);
        // Query the original inner ring first, then look farther out when
        // repeated production has filled the starting area. A temporarily
        // blocked base must not terminate a live game.
        for candidates in points.chunks(96) {
            let answers = game.placements(supply.ability(), builder.0, candidates)?;
            self.placements_checked += candidates.len();
            if let Some(BuildingPlacement { builder, x, y }) = super::building::ranked_placement(
                game,
                &world.allies[&builder.0],
                candidates,
                answers,
            )? {
                self.placement = Some((x, y));
                return Ok(Some(SupplyTarget::Placement { builder, x, y }));
            }
        }
        Ok(None)
    }
}

// Both starting structures occupy two tiles per side. Search from the
// hall outward on integer centers away from gathering lanes. SC2 checks
// placement, including buildability, terrain, obstructions and visibility.
fn home_sites(hall: &Unit, world: &World) -> Vec<(f32, f32)> {
    let resources: Vec<_> = world
        .neutral
        .values()
        .filter(|u| u.mineral_contents > 0 || u.vespene_contents > 0)
        .collect();
    let mut sites = vec![];
    let pads: Vec<_> = super::building::factory_pads(world).collect();
    for dx in -14..=14 {
        for dy in -14..=14 {
            let x = hall.x.round() + dx as f32;
            let y = hall.y.round() + dy as f32;
            let d = (x - hall.x).hypot(y - hall.y);
            if (4.5..=14.).contains(&d)
                && super::building::clear_of_pads((x, y), 1., &pads)
                && resources.iter().all(|r| (x - r.x).hypot(y - r.y) > 5.)
            {
                sites.push((x, y));
            }
        }
    }
    sites.sort_by(|a, b| {
        let dist = |(x, y): (f32, f32)| (x - hall.x).hypot(y - hall.y);
        dist(*a).total_cmp(&dist(*b))
    });
    sites
}

/// One producer per reservation slot. Production shares the command
/// scheduler with the local tactical groups and mining recovery.
pub fn proposals(
    plan: Option<&PurchasePlan<'_>>,
) -> Result<(Vec<ProductionSlot>, Vec<Candidate>), &'static str> {
    let mut slots = vec![];
    let mut external = vec![];
    for (slot, action) in plan.into_iter().flat_map(PurchasePlan::commands) {
        let Action::UnitCommand {
            ability,
            tags,
            target,
            queue: false,
        } = action
        else {
            return Err("invalid reservation");
        };
        slots.push(slot);
        external.push(Candidate {
            source: 1,
            intent: Intent::Routine,
            ability,
            tags,
            target,
            value: 1,
            events: std::num::NonZeroU32::MIN,
        });
    }
    Ok((slots, external))
}

/// Scheduler proposal indices also include tactical orders. Resolve a
/// production receipt from the actual producing tag on the wire instead.
pub fn receipts(
    batch: &crate::scheduler::Batch,
    slots: &[ProductionSlot],
) -> Result<Vec<ProductionSlot>, &'static str> {
    let mut admitted = vec![];
    for (action, origin) in batch.actions().iter().zip(batch.origins()) {
        if !origin.is_some_and(|o| o.source == 1) {
            continue;
        }
        let Action::UnitCommand { tags, .. } = action else {
            return Err("unexpected production action");
        };
        for &tag in tags {
            let mut matches = slots.iter().filter(|s| s.producer.0 == tag);
            let slot = *matches.next().ok_or("unreserved producer")?;
            if matches.next().is_some() || admitted.contains(&slot) {
                return Err("ambiguous production receipt");
            }
            admitted.push(slot);
        }
    }
    Ok(admitted)
}

pub enum PurchasePlan<'a> {
    Research(Reservation<'a>, crate::world::Upgrade),
    Orbital(Reservation<'a>, u32),
    Building(OpeningBuilding, BuildingReservation<'a>),
    Gas(GasReservation<'a>),
    Army(CombatReservation<'a>),
    Supply(SupplyReservation<'a>),
    Workers(WorkerReservation<'a>),
}

#[derive(Debug, PartialEq, Eq)]
pub enum Admission {
    Research(UpgradeId),
    Orbital(ProducerTag),
    Workers(u32),
    Supply(ProducerTag),
    Building(OpeningBuilding),
    Gas { builder: ProducerTag, geyser: u64 },
    Army { producer: ProducerTag, kind: u32 },
}

impl PurchasePlan<'_> {
    pub fn commands(&self) -> Vec<(ProductionSlot, Action)> {
        match self {
            Self::Research(r, crate::world::Upgrade { ability, .. })
            | Self::Orbital(r, ability) => {
                let slot = r.slots()[0];
                vec![(
                    slot,
                    Action::UnitCommand {
                        ability: *ability,
                        tags: vec![slot.producer.0],
                        target: crate::actions::Target::None,
                        queue: false,
                    },
                )]
            }
            Self::Army(r) => vec![(r.slot(), r.action())],
            Self::Gas(r) => vec![(r.slot(), r.action())],
            Self::Building(_, r) => vec![(r.slot(), r.action())],
            Self::Supply(r) => vec![(r.slot(), r.action())],
            Self::Workers(r) => r.commands().collect(),
        }
    }

    pub fn settle(self, slots: &[ProductionSlot]) -> Result<Option<Admission>, &'static str> {
        // Validate the scheduler receipt before updating the drill milestones.
        let single = |slot| match slots {
            [] => Ok(false),
            [only] if *only == slot => Ok(true),
            _ => Err("invalid production receipt"),
        };
        match self {
            Self::Research(r, upgrade) => {
                let accepted = single(r.slots()[0])?;
                r.commit(slots).map_err(|_| "invalid research receipt")?;
                Ok(accepted.then_some(Admission::Research(UpgradeId(upgrade.id))))
            }
            Self::Orbital(r, _) => {
                let slot = r.slots()[0];
                let accepted = single(slot)?;
                r.commit(slots).map_err(|_| "invalid Orbital receipt")?;
                Ok(accepted.then_some(Admission::Orbital(slot.producer)))
            }
            Self::Workers(r) => {
                r.commit(slots).map_err(|_| "invalid worker receipt")?;
                Ok((!slots.is_empty()).then_some(Admission::Workers(slots.len() as u32)))
            }
            Self::Army(r) => {
                let slot = r.slot();
                let accepted = single(slot)?;
                let kind = r.kind();
                r.commit(accepted);
                Ok(accepted.then_some(Admission::Army {
                    producer: slot.producer,
                    kind,
                }))
            }
            Self::Gas(r) => {
                let slot = r.slot();
                let accepted = single(slot)?;
                let geyser = r.geyser();
                r.commit(accepted);
                Ok(accepted.then_some(Admission::Gas {
                    builder: slot.producer,
                    geyser,
                }))
            }
            Self::Building(kind, r) => {
                let accepted = single(r.slot())?;
                r.commit(accepted);
                Ok(accepted.then_some(Admission::Building(kind)))
            }
            Self::Supply(r) => {
                let slot = r.slot();
                let accepted = single(slot)?;
                r.commit(accepted);
                Ok(accepted.then_some(Admission::Supply(slot.producer)))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn supply_placement_uses_a_stable_completed_hall_after_expanding() {
        for order in [[1, 2, 3, 4], [4, 3, 2, 1]] {
            let mut w = World::default();
            for tag in order {
                w.allies.insert(
                    tag,
                    Unit {
                        tag,
                        kind: 59,
                        progress: if tag == 1 { 0.5 } else { 1. },
                        health: 1000.,
                        x: tag as f32,
                        y: 9.,
                        ..Default::default()
                    },
                );
            }
            w.dead_units.push(2);
            assert_eq!(super::super::building::home_hall(&w).unwrap().tag, 3);
            w.dead_units.push(3);
            assert_eq!(super::super::building::home_hall(&w).unwrap().tag, 4);
        }
    }
    #[test]
    fn research_receipts_require_the_selected_producer_and_charge_once() {
        let pool = ProductionSlot {
            producer: ProducerTag(7),
            index: 0,
        };
        let upgrade = crate::world::Upgrade {
            id: 66,
            minerals: 100,
            gas: 100,
            ability: 1253,
        };
        let cost = Resources {
            minerals: 100,
            gas: 100,
            supply_halves: 0,
        };
        let mut ledger = ResourceLedger::new(cost, [pool], [], []);
        let purchase = Purchase {
            price: cost,
            count: 1,
            candidates: &[pool],
            claim: Claim::Producer,
            upgrade: Some(UpgradeId(66)),
        };
        for receipt in [
            vec![],
            vec![ProductionSlot {
                producer: ProducerTag(8),
                index: 0,
            }],
            vec![pool],
        ] {
            let plan = PurchasePlan::Research(ledger.reserve(purchase).unwrap(), upgrade);
            let (slots, orders) = proposals(Some(&plan)).unwrap();
            assert_eq!(slots, [pool]);
            assert_eq!(orders[0].ability, 1253);
            assert_eq!(orders[0].tags, [7]);
            let settled = plan.settle(&receipt);
            if receipt.is_empty() {
                assert_eq!(settled, Ok(None));
            } else if receipt[0] != pool {
                assert!(settled.is_err());
            } else {
                assert_eq!(settled, Ok(Some(Admission::Research(UpgradeId(66)))));
            }
        }
        assert_eq!(ledger.available(), Resources::default());
    }

    #[test]
    fn depot_does_not_take_the_factories_future_lab_site() {
        let hall = Unit {
            x: 33.5,
            y: 138.5,
            ..Default::default()
        };
        let mut world = World::default();
        let conflict = (36., 132.);
        assert!(home_sites(&hall, &world).contains(&conflict));
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 27,
                x: 33.5,
                y: 131.5,
                progress: 0.8,
                health: 500.,
                ..Default::default()
            },
        );
        let sites = home_sites(&hall, &world);
        assert!(!sites.contains(&conflict));
        assert!(sites.contains(&(36., 133.)));
    }

    #[test]
    fn sites_avoid_the_mineral_line_and_stay_on_grid() {
        let mut w = World::default();
        w.neutral.insert(
            1,
            Unit {
                x: 15.5,
                y: 10.5,
                mineral_contents: 1500,
                ..Default::default()
            },
        );
        let sites = home_sites(
            &Unit {
                x: 10.5,
                y: 10.5,
                ..Default::default()
            },
            &w,
        );
        assert!(sites.iter().any(|&(x, y)| (x - 10.5).hypot(y - 10.5) > 7.));
        assert!(sites.windows(2).all(|pair| {
            let distance = |(x, y): (f32, f32)| (x - 10.5).hypot(y - 10.5);
            distance(pair[0]) <= distance(pair[1])
        }));
        assert!(
            sites.iter().all(|&(x, y)| x.fract() == 0.
                && y.fract() == 0.
                && (x - 15.5).hypot(y - 10.5) > 5.)
        );
    }
    #[test]
    fn receipts_match_the_producer_with_tactical_commands_in_front() {
        use crate::{
            actions::Target,
            arbitration::Intent,
            scheduler::{Candidate, Caps, Scheduler},
        };
        let mut engine = Scheduler::new(Caps {
            apm: 100.,
            epm: 100.,
            burst_apm: 100.,
        })
        .unwrap();
        let candidate = |source, tag| Candidate {
            source,
            intent: Intent::Routine,
            tags: vec![tag],
            ability: 16,
            target: Target::Point { x: 1., y: 2. },
            value: 1,
            events: std::num::NonZeroU32::MIN,
        };
        let batch = engine
            .schedule(
                4,
                &[candidate(2, 9), candidate(1, 7)],
                &[7, 9].into(),
                &Default::default(),
                None,
            )
            .unwrap();
        let slot = ProductionSlot {
            producer: ProducerTag(7),
            index: 0,
        };
        assert_eq!(receipts(&batch, &[slot]).unwrap(), vec![slot]);
        assert!(receipts(&batch, &[]).is_err());
        assert!(receipts(&batch, &[slot, slot]).is_err());
    }
}

#[cfg(test)]
mod admission_tests {
    use super::*;
    use crate::world::{UnitData, UnitType};

    #[test]
    fn combat_requires_the_exact_reserved_producer_and_refunds_omissions() {
        let mut world = World::default();
        world.allies.insert(
            7,
            Unit {
                tag: 7,
                kind: 21,
                progress: 1.,
                health: 100.,
                ..Default::default()
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ability: 560,
                mineral_cost: 50,
                food_required: 1.,
                ..Default::default()
            },
        );
        let plan = CombatProduction::observe(&world, &data, WorkerRace::Terran).unwrap();
        let price = plan.price();
        let mut ledger = ResourceLedger::new(price, plan.open_slots(), [], []);
        let expected = ProductionSlot {
            producer: ProducerTag(7),
            index: 0,
        };
        let wrong = ProductionSlot {
            producer: ProducerTag(8),
            ..expected
        };
        for invalid in [&[wrong][..], &[expected, expected][..]] {
            let r = PurchasePlan::Army(plan.reserve(&mut ledger).unwrap());
            assert!(r.settle(invalid).is_err());
            assert_eq!(ledger.available(), price);
        }
        let r = PurchasePlan::Army(plan.reserve(&mut ledger).unwrap());
        assert_eq!(r.settle(&[]), Ok(None));
        assert_eq!(ledger.available(), price);
        let r = PurchasePlan::Army(plan.reserve(&mut ledger).unwrap());
        assert_eq!(
            r.settle(&[expected]),
            Ok(Some(Admission::Army {
                producer: expected.producer,
                kind: 48
            }))
        );
        assert_eq!(ledger.available(), Resources::default());
    }
}

#[test]
fn supply_uses_the_combined_remaining_cost_in_half_units() {
    let free = |supply_halves| Resources {
        supply_halves,
        ..Default::default()
    };
    assert!(needs_supply(free(0), 4));
    assert!(needs_supply(free(1), 2));
    assert!(!needs_supply(free(2), 2));
    assert!(needs_supply(free(4), 5));
    assert!(!needs_supply(free(4), 4));
    assert!(!needs_supply(free(6), 5));
}
