//! First-provider production claims. The opening policy decides when to buy.

use crate::{
    actions::{Action, Target},
    world::{Unit, UnitData, World},
};

use super::{
    Claim, ProducerTag, ProductionSlot, Purchase, Reservation, ResourceLedger, Resources,
    WorkerRace,
};

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum SupplyTarget {
    Larva,
    /// The caller has validated the worker, route and placement for this frame.
    Placement {
        builder: ProducerTag,
        x: f32,
        y: f32,
    },
}

#[derive(Debug)]
pub struct SupplyProduction {
    race: WorkerRace,
    kind: u32,
    ability: u32,
    price: Resources,
    capacity: u32,
    producers: Vec<ProductionSlot>,
    started: u32,
    ordered: bool,
}

impl SupplyProduction {
    pub fn observe(world: &World, data: &UnitData, race: WorkerRace) -> Option<Self> {
        // SC2 unit type IDs, as catalogued in lib/sc2-protobuf-ws.rkt.
        let (kind, producer_kind) = match race {
            WorkerRace::Zerg => (106, 151),  // Overlord / Larva
            WorkerRace::Terran => (19, 45),  // Supply Depot / SCV
            WorkerRace::Protoss => (60, 84), // Pylon / Probe
        };
        let provider = data.units.get(&kind)?;
        if provider.ability == 0 || provider.ability > i32::MAX as u32 || provider.mineral_cost == 0
        {
            return None;
        }
        let capacity = units(f64::from(provider.food_provided)).filter(|&value| value > 0)?;
        let price = Resources {
            minerals: provider.mineral_cost,
            gas: provider.vespene_cost,
            supply_halves: units(f64::from(provider.food_required) * 2.0)?,
        };
        let mut producers = Vec::new();
        let mut started = 0;
        let mut foundations = Vec::new();
        let mut orders = Vec::new();
        for (&tag, unit) in &world.allies {
            if tag == 0
                || unit.tag != tag
                || unit.health <= 0.0
                || !unit.health.is_finite()
                || unit.hallucination
                || world.dead_units.contains(&tag)
            {
                continue;
            }
            let mut supply_orders = unit.orders.iter().filter(|o| o.ability == provider.ability);
            let finished = unit.kind == producer_kind && super::finished_build(world, data, unit);
            if unit.kind == kind && unit.progress < 0.999 {
                started += 1;
                if race != WorkerRace::Zerg {
                    foundations.push(unit);
                }
            } else if race == WorkerRace::Zerg && unit.kind == 103 && supply_orders.next().is_some()
            {
                started += 1;
            } else if unit.kind == producer_kind && !finished {
                orders.extend(supply_orders);
            }
            if unit.kind != producer_kind
                || unit.flying
                || unit.progress < 0.999
                || !unit.progress.is_finite()
            {
                continue;
            }
            let ready = if race == WorkerRace::Zerg {
                unit.orders.is_empty()
            } else {
                free_builder(world, unit) || finished && !super::retreating(world, data, unit)
            };
            if ready {
                producers.push(ProductionSlot {
                    producer: ProducerTag(tag),
                    index: 0,
                });
            }
        }
        // SCVs retain the build order until completion. Only a destination
        // without a matching foundation indicates a builder still in transit.
        let ordered = orders.iter().any(|order| {
            !foundations.iter().any(|site| {
                if order.target != 0 {
                    order.target == site.tag
                } else {
                    order.point == Some((site.x, site.y))
                }
            })
        });
        producers.sort_unstable_by_key(|slot| slot.producer.0);
        Some(Self {
            race,
            kind,
            ability: provider.ability,
            price,
            capacity,
            producers,
            started,
            ordered,
        })
    }

    // Only the accepted approach may reclaim its own worker while walking.
    // A replacement order or even one queued task releases the claim.
    pub fn resume_approach(&mut self, world: &World, builder: ProducerTag, point: (f32, f32)) {
        if self.race == WorkerRace::Zerg || self.ordered {
            return;
        }
        let Some(u) = world.allies.get(&builder.0) else {
            return;
        };
        if u.kind == self.race.worker_type()
            && u.health > 0.
            && u.progress >= 1.
            && !u.hallucination
            && !u.flying
            && !world.dead_units.contains(&u.tag)
            && let [order] = u.orders.as_slice()
            && matches!(order.ability, 16 | 3794)
            && order.point == Some(point)
            && let Err(at) = self
                .producers
                .binary_search_by_key(&builder.0, |s| s.producer.0)
        {
            self.producers.insert(
                at,
                ProductionSlot {
                    producer: builder,
                    index: 0,
                },
            );
        }
    }

    pub fn ability(&self) -> u32 {
        self.ability
    }

    pub fn kind(&self) -> u32 {
        self.kind
    }

    /// Match data cost for building or morphing this provider.
    pub fn price(&self) -> Resources {
        self.price
    }

    /// Supply points granted when a new provider is complete.
    pub fn capacity(&self) -> u32 {
        self.capacity
    }

    pub fn observed_pending(&self) -> bool {
        self.ordered || self.started > 0
    }

    /// Distinct foundations and morphs. A travelling builder has no foundation yet.
    pub fn started_count(&self) -> u32 {
        self.started
    }

    /// A builder in transit can still be headed to the same placement.
    /// Wait for a visible foundation or Egg before authorizing another.
    pub fn can_start(&self, goal: u32) -> bool {
        !self.ordered && self.started < goal
    }

    pub fn producer_tags(&self) -> impl Iterator<Item = ProducerTag> + '_ {
        self.open_slots().map(|slot| slot.producer)
    }

    /// Include in the same frame ledger as worker production. Duplicate
    /// Larva slot IDs represent the same physical Larva.
    pub fn open_slots(&self) -> impl Iterator<Item = ProductionSlot> + '_ {
        self.producers.iter().copied()
    }

    /// Hold one provider if none is visibly pending or already admitted in the
    /// frame. The caller accounts for unobserved admissions between frames.
    pub fn reserve<'a>(
        &self,
        ledger: &'a mut ResourceLedger,
        target: SupplyTarget,
    ) -> Option<SupplyReservation<'a>> {
        self.reserve_to(ledger, target, 1)
    }

    /// The plan sets a total in-progress goal. Each frame may commit only one.
    pub fn reserve_to<'a>(
        &self,
        ledger: &'a mut ResourceLedger,
        target: SupplyTarget,
        goal: u32,
    ) -> Option<SupplyReservation<'a>> {
        if !self.can_start(goal) || ledger.first_supply_committed {
            return None;
        }
        let builder_slot;
        let (candidates, target) = match target {
            SupplyTarget::Larva if self.race == WorkerRace::Zerg => {
                (self.producers.as_slice(), Target::None)
            }
            SupplyTarget::Placement { builder, x, y }
                if self.race != WorkerRace::Zerg && x.is_finite() && y.is_finite() =>
            {
                builder_slot = [ProductionSlot {
                    producer: builder,
                    index: 0,
                }];
                if self
                    .producers
                    .binary_search_by_key(&builder.0, |slot| slot.producer.0)
                    .is_err()
                {
                    return None;
                }
                (builder_slot.as_slice(), Target::Point { x, y })
            }
            _ => return None,
        };
        let order = ledger.reserve(Purchase {
            price: self.price,
            count: 1,
            candidates,
            claim: Claim::Producer,
            upgrade: None,
        })?;
        Some(SupplyReservation {
            order,
            ability: self.ability,
            target,
        })
    }
}

/// Reserved first-provider command. Settle with the scheduler's admission
/// result. Only a matching admitted action spends and owns the producer.
#[must_use = "settle the reservation with the provider command's admission result"]
#[derive(Debug)]
pub struct SupplyReservation<'a> {
    order: Reservation<'a>,
    ability: u32,
    target: Target,
}

impl SupplyReservation<'_> {
    pub fn slot(&self) -> ProductionSlot {
        self.order.slots()[0]
    }

    pub fn action(&self) -> Action {
        Action::UnitCommand {
            ability: self.ability,
            target: self.target,
            tags: vec![self.slot().producer.0],
            queue: false,
        }
    }

    pub fn commit(self, admitted: bool) {
        if admitted {
            let slot = self.slot();
            let ledger = self
                .order
                .settle(&[slot])
                .expect("the receipt uses the reserved slot");
            ledger.first_supply_committed = true;
        }
    }
}

fn units(value: f64) -> Option<u32> {
    ((0.0..=f64::from(u32::MAX)).contains(&value) && value.fract() == 0.0).then_some(value as u32)
}

fn free_builder(world: &World, worker: &Unit) -> bool {
    worker.orders.iter().all(|order| match order.ability {
        // Retain workers doing other jobs. Normal gather and return orders can
        // yield to the validated building request.
        295 | 296 | 298 | 299 | 3666 | 3667 => true,
        1 => {
            world
                .neutral
                .get(&order.target)
                .is_some_and(|target| target.mineral_contents > 0)
                || world
                    .allies
                    .get(&order.target)
                    .is_some_and(|target| matches!(target.kind, 18 | 59 | 130 | 132))
        }
        _ => false,
    })
}

/// Progress of one provider in a build order. The caller associates evidence
/// with that order. A cancelled or failed order needs a separate retry.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SupplyPhase {
    Planned,
    Accepted,
    Started,
    Finished,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SupplyEvent {
    AcceptedOrder,
    ObservedStart,
    CapacityGrew,
}

impl SupplyPhase {
    pub fn advance(self, event: SupplyEvent) -> Self {
        match (self, event) {
            (Self::Planned, SupplyEvent::AcceptedOrder) => Self::Accepted,
            (Self::Accepted, SupplyEvent::ObservedStart) => Self::Started,
            (Self::Started, SupplyEvent::CapacityGrew) => Self::Finished,
            _ => self,
        }
    }
}

#[cfg(test)]
mod approach_tests {
    use super::*;
    use crate::world::Order;

    #[test]
    fn reclaim_only_the_specific_workers_single_march() {
        let mut world = World::default();
        let builder = ProducerTag(7);
        let target = (8., 11.);
        let movement = Order {
            ability: 16,
            point: Some(target),
            ..Default::default()
        };
        world.allies.insert(
            7,
            Unit {
                kind: 45,
                tag: 7,
                health: 45.,
                progress: 1.,
                orders: vec![movement.clone()],
                ..Default::default()
            },
        );
        let mut supply = SupplyProduction {
            race: WorkerRace::Terran,
            kind: 19,
            ability: 319,
            capacity: 8,
            price: Default::default(),
            producers: vec![],
            started: 0,
            ordered: false,
        };
        supply.resume_approach(&world, builder, (8., 12.));
        assert_eq!(supply.open_slots().count(), 0);
        world.allies.get_mut(&7).unwrap().orders.push(movement);
        supply.resume_approach(&world, builder, target);
        assert_eq!(supply.open_slots().count(), 0);
        world.allies.get_mut(&7).unwrap().orders.pop();
        supply.resume_approach(&world, builder, target);
        supply.resume_approach(&world, builder, target);
        assert_eq!(supply.producer_tags().collect::<Vec<_>>(), [builder]);
    }
}
