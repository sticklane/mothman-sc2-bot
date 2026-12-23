//! One build step shared by the three native opening drills. The scenario
//! owns the build timing and the stop condition. Prices and slots come from
//! the same frame ledger as workers.
use mothman::{
    actions::Action,
    economy::*,
    transport::game::LocalGame,
    world::{Unit, World},
};
use serde::Serialize;
use std::error::Error;

#[derive(Debug, Serialize)]
pub struct FirstSupply {
    pub start_cap: u32,
    due_at: u32,
    provider: u32,
    pub capacity: u32,
    accepted: Option<u32>,
    observed: Option<u32>,
    completed: Option<u32>,
    pub placements_checked: usize,
    pub placement: Option<(f32, f32)>,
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
        let hall = world
            .allies
            .values()
            .find(|u| matches!(u.kind, 18 | 59))
            .ok_or("missing starting hall")?;
        let Some(builder) = supply.producer_tags().min_by(|a, b| {
            let distance = |tag: &ProducerTag| {
                let unit = &world.allies[&tag.0];
                (unit.x - hall.x).hypot(unit.y - hall.y)
            };
            distance(a).total_cmp(&distance(b)).then(a.0.cmp(&b.0))
        }) else {
            return Ok(None);
        };
        let points = home_sites(hall, world);
        let answers = game.placements(supply.ability(), builder.0, &points)?;
        self.placements_checked += points.len();
        let Some(((x, y), _)) = points.into_iter().zip(answers).find(|(_, ok)| *ok) else {
            return Err("no legal first supply site near starting hall".into());
        };
        self.placement = Some((x, y));
        Ok(Some(SupplyTarget::Placement { builder, x, y }))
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
    for dx in -7..=7 {
        for dy in -7..=7 {
            let x = hall.x.round() + dx as f32;
            let y = hall.y.round() + dy as f32;
            let d = (x - hall.x).hypot(y - hall.y);
            if (4.5..=7.).contains(&d) && resources.iter().all(|r| (x - r.x).hypot(y - r.y) > 5.) {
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

/// Scheduler proposal indices also include tactical orders. Resolve a
/// production receipt from the actual producing tag on the wire instead.
pub fn receipts(
    batch: &mothman::scheduler::Batch,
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
    Building(BuildingReservation<'a>),
    Supply(SupplyReservation<'a>),
    Workers(WorkerReservation<'a>),
}

impl PurchasePlan<'_> {
    pub fn commands(&self) -> Vec<(ProductionSlot, Action)> {
        match self {
            Self::Building(r) => vec![(r.slot(), r.action())],
            Self::Supply(r) => vec![(r.slot(), r.action())],
            Self::Workers(r) => r.commands().collect(),
        }
    }

    pub fn settle(self, slots: &[ProductionSlot]) -> Result<(), &'static str> {
        match self {
            Self::Building(r) => {
                if !slots.is_empty() && slots != [r.slot()] {
                    return Err("invalid building receipt");
                }
                r.commit(!slots.is_empty());
            }
            Self::Supply(r) => {
                let admitted = slots == [r.slot()];
                if !admitted && !slots.is_empty() {
                    return Err("invalid supply receipt");
                }
                r.commit(admitted);
            }
            Self::Workers(r) => r.commit(slots).map_err(|_| "invalid worker receipt")?,
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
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
        assert!(!sites.is_empty());
        assert!(
            sites.iter().all(|&(x, y)| x.fract() == 0.
                && y.fract() == 0.
                && (x - 15.5).hypot(y - 10.5) > 5.)
        );
    }
    #[test]
    fn receipts_match_the_producer_with_tactical_commands_in_front() {
        use mothman::{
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
