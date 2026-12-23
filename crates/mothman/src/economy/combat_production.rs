//! Ledger reservations for opening combat units.

use crate::{
    actions::{Action, Target},
    world::{Unit, UnitData, UnitType, World},
};

use super::{
    Claim, ProducerTag, ProductionSlot, Purchase, Reservation, ResourceLedger, Resources,
    WorkerRace,
};

const COMPLETE_PROGRESS: f32 = 1.0;

#[derive(Debug)]
pub struct CombatProduction {
    kind: u32,
    ability: u32,
    price: Resources,
    prerequisites_ready: bool,
    observed_pending: bool,
    completed_tags: Vec<u64>,
    producers: Vec<ProductionSlot>,
    occupied: Vec<ProducerTag>,
}

/// A later batch relaxes only the check for a previous completion.
/// An outstanding order still blocks a second reservation in either mode.
pub fn can_train_batch(repeat: bool, completed: bool, pending: bool, claimed: bool) -> bool {
    !((completed && !repeat) || pending || claimed)
}

/// Save minerals for the gas unit only if it can use an idle lane,
/// the gas is in the bank, and the batch fits under the current cap.
pub fn prefer_advanced(idle: bool, gas: u32, needed: u32, free: u32, supply: u32) -> bool {
    idle && gas >= needed && free >= supply
}

impl CombatProduction {
    /// Reaper from a Barracks, Stalker from a powered Gateway or Roach from Larva.
    pub fn observe_advanced(world: &World, data: &UnitData, race: WorkerRace) -> Option<Self> {
        let (unit, producer) = match race {
            WorkerRace::Terran => (49, 21),
            WorkerRace::Protoss => (74, 62),
            WorkerRace::Zerg => (110, 151),
        };
        Self::observe_unit(world, data, unit, producer, race)
    }

    /// Read the unit's command from match data and the physical producer from
    /// the current observation. This opening path uses one idle lane. Warp
    /// Gate placement and an occupied Reactor's second lane are separate.
    pub fn observe(world: &World, data: &UnitData, race: WorkerRace) -> Option<Self> {
        // SC2 UnitTypeIds for Marine/Barracks, Zealot/Gateway, Zergling/Larva.
        let (kind, producer_kind) = match race {
            WorkerRace::Terran => (48, 21),
            WorkerRace::Protoss => (73, 62),
            WorkerRace::Zerg => (105, 151),
        };
        Self::observe_unit(world, data, kind, producer_kind, race)
    }

    /// Queens train individually at an idle Zerg town hall after a Spawning Pool.
    pub fn observe_queen(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, 126, 86, WorkerRace::Zerg)
    }

    fn observe_unit(
        world: &World,
        data: &UnitData,
        kind: u32,
        producer_kind: u32,
        race: WorkerRace,
    ) -> Option<Self> {
        let target = data.units.get(&kind)?;
        if target.structure || target.ability == 0 || target.ability > i32::MAX as u32 {
            return None;
        }
        let price = command_price(kind == 105, target)?;
        let tech_kind = match kind {
            74 => 72,  // Cybernetics Core
            110 => 97, // Roach Warren
            _ if race == WorkerRace::Zerg => 89,
            _ => producer_kind,
        };
        let mut prerequisites_ready = false;
        let mut observed_pending = false;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            let completed = unit.progress >= COMPLETE_PROGRESS && unit.progress.is_finite();
            if unit.kind == kind {
                if completed {
                    completed_tags.push(tag);
                } else {
                    observed_pending = true;
                }
            }
            if unit.kind == tech_kind && completed && !unit.flying {
                prerequisites_ready |= race != WorkerRace::Protoss || unit.powered;
            }

            let is_producer = if kind == 126 {
                matches!(unit.kind, 86 | 100 | 101)
            } else {
                unit.kind == producer_kind
            };
            let is_egg = matches!(kind, 105 | 110) && unit.kind == 103;
            if !is_producer && !is_egg {
                continue;
            }
            observed_pending |= unit
                .orders
                .iter()
                .any(|order| order.ability == target.ability);
            if !is_producer {
                continue;
            }
            let producer = ProducerTag(tag);
            if !unit.orders.is_empty() {
                occupied.push(producer);
            } else if completed && !unit.flying && (race != WorkerRace::Protoss || unit.powered) {
                producers.push(ProductionSlot { producer, index: 0 });
            }
        }
        if !prerequisites_ready {
            producers.clear();
        }
        completed_tags.sort_unstable();
        producers.sort_unstable_by_key(|slot| slot.producer.0);
        occupied.sort_unstable_by_key(|tag| tag.0);
        Some(Self {
            kind,
            ability: target.ability,
            price,
            prerequisites_ready,
            observed_pending,
            completed_tags,
            producers,
            occupied,
        })
    }

    pub fn kind(&self) -> u32 {
        self.kind
    }

    pub fn ability(&self) -> u32 {
        self.ability
    }

    /// Cost per raw train command. A Zergling pair spends one Larva.
    pub fn price(&self) -> Resources {
        self.price
    }

    pub fn units_per_command(&self) -> u32 {
        if self.kind == 105 { 2 } else { 1 }
    }

    pub fn prerequisites_ready(&self) -> bool {
        self.prerequisites_ready
    }

    pub fn observed_pending(&self) -> bool {
        self.observed_pending
    }

    pub fn completed_units(&self) -> u32 {
        self.completed_tags.len() as u32
    }

    /// Sorted tags of the live, owned, completed units of this type.
    pub fn completed_tags(&self) -> &[u64] {
        &self.completed_tags
    }

    /// For the shared ledger. Zerg uses the same physical slots as Drones and
    /// Overlords.
    pub fn open_slots(&self) -> impl Iterator<Item = ProductionSlot> + '_ {
        self.producers.iter().copied()
    }

    pub fn occupied_producers(&self) -> impl Iterator<Item = ProducerTag> + '_ {
        self.occupied.iter().copied()
    }

    /// Reserve this first train command unless it is already pending or
    /// complete. Between observations the caller accounts for accepted
    /// commands that have not appeared in the world yet.
    pub fn reserve<'a>(&self, ledger: &'a mut ResourceLedger) -> Option<CombatReservation<'a>> {
        self.reserve_batch(ledger, false, self.observed_pending)
    }

    /// Reserve another train command with the same pending and admission
    /// protections as the first command.
    pub fn reserve_next<'a>(
        &self,
        ledger: &'a mut ResourceLedger,
    ) -> Option<CombatReservation<'a>> {
        self.reserve_batch(ledger, true, self.observed_pending)
    }

    /// Train on an idle producer even when another producer is training
    /// this unit. The ledger still admits at most one command of this type
    /// per frame. Keep accepted orders protected until they are observable.
    pub fn reserve_idle<'a>(
        &self,
        ledger: &'a mut ResourceLedger,
    ) -> Option<CombatReservation<'a>> {
        self.reserve_batch(ledger, true, false)
    }

    fn reserve_batch<'a>(
        &self,
        ledger: &'a mut ResourceLedger,
        repeat: bool,
        pending_blocks: bool,
    ) -> Option<CombatReservation<'a>> {
        if !can_train_batch(
            repeat,
            !self.completed_tags.is_empty(),
            pending_blocks,
            ledger.opening_combat_committed.contains(&self.kind),
        ) {
            return None;
        }
        let order = ledger.reserve(Purchase {
            price: self.price,
            count: 1,
            candidates: &self.producers,
            claim: Claim::Producer,
            upgrade: None,
        })?;
        Some(CombatReservation {
            order,
            kind: self.kind,
            ability: self.ability,
        })
    }
}

#[derive(Debug)]
#[must_use = "settle with the combat train command's admission result"]
pub struct CombatReservation<'a> {
    order: Reservation<'a>,
    kind: u32,
    ability: u32,
}

impl CombatReservation<'_> {
    pub fn kind(&self) -> u32 {
        self.kind
    }

    pub fn slot(&self) -> ProductionSlot {
        self.order.slots()[0]
    }

    pub fn action(&self) -> Action {
        Action::UnitCommand {
            ability: self.ability,
            target: Target::None,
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
                .expect("the receipt uses the reserved producer");
            ledger.opening_combat_committed.insert(self.kind);
        }
    }
}

fn command_price(zergling_pair: bool, target: &UnitType) -> Option<Resources> {
    // Base75689 describes one Zergling as 25M and 0.5 supply. Match Racket's
    // pair normalization and also accept a catalog already priced per pair.
    let multiplier = match (zergling_pair, target.food_required) {
        (true, 0.5) => 2,
        (true, 1.0) | (false, _) => 1,
        _ => return None,
    };
    let supply_halves = f64::from(target.food_required) * 2.0 * f64::from(multiplier);
    let minerals = target.mineral_cost.checked_mul(multiplier)?;
    let gas = target.vespene_cost.checked_mul(multiplier)?;
    if (minerals == 0 && gas == 0)
        || !(1.0..=f64::from(u32::MAX)).contains(&supply_halves)
        || supply_halves.fract() != 0.0
    {
        return None;
    }
    Some(Resources {
        minerals,
        gas,
        supply_halves: supply_halves as u32,
    })
}

fn alive(world: &World, tag: u64, unit: &Unit) -> bool {
    tag != 0
        && tag == unit.tag
        && unit.health.is_finite()
        && unit.health > 0.0
        && !unit.hallucination
        && !world.dead_units.contains(&tag)
}

/// The receipt, order visibility, and completed population of one opening
/// train command are different observations.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArmyPhase {
    Planned,
    Accepted,
    Observed,
    Complete,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArmyEvent {
    /// SC2 accepted the particular reserved train command.
    Receipt,
    /// The caller already checked the observation belongs to this unit type.
    Observation { pending: bool, completed: u32 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArmyTransitionError {
    InvalidExpected,
    DuplicateReceipt,
    ExcessCompletion,
    WithoutReceipt,
    UnobservedOrder,
}

impl ArmyTransitionError {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::InvalidExpected => "invalid first army unit count",
            Self::DuplicateReceipt => "duplicate combat receipt",
            Self::ExcessCompletion => "unexpected combat production",
            Self::WithoutReceipt => "army production without receipt",
            Self::UnobservedOrder => "unobserved combat order",
        }
    }
}

/// One Marine, one Zealot, or a pair of Zerglings may complete. Even a partial
/// hatch requires order evidence. Once complete, later casualties do not
/// retract the completion, but an excess count still signals another order.
pub fn advance_army(
    phase: ArmyPhase,
    event: ArmyEvent,
    expected: u32,
) -> Result<ArmyPhase, ArmyTransitionError> {
    use ArmyEvent::{Observation, Receipt};
    use ArmyPhase::{Accepted, Complete, Observed, Planned};
    use ArmyTransitionError as Error;

    if !(1..=2).contains(&expected) {
        return Err(Error::InvalidExpected);
    }
    match event {
        Receipt if phase == Planned => Ok(Accepted),
        Receipt => Err(Error::DuplicateReceipt),
        Observation { completed, .. } if completed > expected => Err(Error::ExcessCompletion),
        Observation {
            pending: false,
            completed: 0,
        } if phase == Planned => Ok(Planned),
        Observation { .. } if phase == Planned => Err(Error::WithoutReceipt),
        Observation {
            pending: false,
            completed: 0,
        } if phase == Accepted => Ok(Accepted),
        Observation { pending: false, .. } if phase == Accepted => Err(Error::UnobservedOrder),
        Observation { completed, .. } if completed == expected || phase == Complete => Ok(Complete),
        Observation { .. } => Ok(Observed),
    }
}

#[cfg(test)]
mod queen_tests {
    use super::*;
    use crate::world::Order;

    fn unit(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            health: 40.0,
            progress: 1.0,
            ..Unit::default()
        }
    }

    #[test]
    fn queen_is_single_hall_train_with_pool_and_pending_order_checks() {
        let data = UnitData {
            units: [(
                126,
                UnitType {
                    ability: 1632,
                    mineral_cost: 150,
                    food_required: 2.0,
                    ..UnitType::default()
                },
            )]
            .into(),
        };
        let mut world = World::default();
        world.allies.extend(
            [unit(1, 151), unit(2, 86), unit(3, 100), unit(4, 101)]
                .into_iter()
                .map(|u| (u.tag, u)),
        );
        world.allies.get_mut(&2).unwrap().orders.push(Order {
            ability: 1216,
            ..Order::default()
        });
        let observe = |world: &World| CombatProduction::observe_queen(world, &data).unwrap();
        let missing_pool = observe(&world);
        assert!(!missing_pool.prerequisites_ready());
        assert_eq!(missing_pool.open_slots().count(), 0);
        world.allies.insert(5, unit(5, 89));
        let ready = observe(&world);
        assert_eq!(ready.units_per_command(), 1);
        let price = Resources {
            minerals: 150,
            gas: 0,
            supply_halves: 4,
        };
        assert_eq!(ready.price(), price);
        assert_eq!(
            ready.open_slots().map(|s| s.producer.0).collect::<Vec<_>>(),
            [3, 4]
        );
        let mut ledger =
            ResourceLedger::new(price, ready.open_slots(), ready.occupied_producers(), []);
        let reservation = ready.reserve(&mut ledger).unwrap();
        assert_eq!(
            reservation.action(),
            Action::UnitCommand {
                ability: 1632,
                target: Target::None,
                tags: vec![3],
                queue: false,
            }
        );
        reservation.commit(true);
        assert_eq!(ledger.available(), Resources::default());
        world.allies.get_mut(&3).unwrap().orders.push(Order {
            ability: 1632,
            ..Order::default()
        });
        let pending = observe(&world);
        assert!(pending.observed_pending());
        let mut ledger = ResourceLedger::new(
            price,
            pending.open_slots(),
            pending.occupied_producers(),
            [],
        );
        assert!(pending.reserve_next(&mut ledger).is_none());
        world.allies.get_mut(&3).unwrap().orders.clear();
        world.allies.insert(6, unit(6, 126));
        let completed = observe(&world);
        assert_eq!(completed.completed_tags(), &[6]);
        let mut ledger = ResourceLedger::new(
            price,
            completed.open_slots(),
            completed.occupied_producers(),
            [],
        );
        assert!(completed.reserve(&mut ledger).is_none());
        assert!(completed.reserve_next(&mut ledger).is_some());
    }
}
