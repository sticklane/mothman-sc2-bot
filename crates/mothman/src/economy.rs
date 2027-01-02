//! Frame-local macro spending and physical production claims.

use std::collections::{HashMap, HashSet};
use std::hash::Hash;

mod combat_production;
mod escrow;
mod gas;
mod harvest;
mod larva;
pub mod macro_invariants;
mod production_building;
mod supply;
mod survival;
mod workers;
pub use combat_production::*;
pub use escrow::Escrow;
pub use gas::{GasProduction, GasReservation};
pub use harvest::{
    MiningDisruption, idle_mining_orders, mineral_target, select_best_patch_candidate,
};
pub use larva::*;
pub use macro_invariants::{
    IDEAL_MINERAL_LINE_WORKERS, MINERAL_LINE_HEADROOM, allow_natural, compute_expansion_staffing,
    compute_hire_target, constructing_expansion_worker_headroom, expansion_staff, may_extend,
    should_protect_third_plus_expansion_minerals, should_wait_for_support, urgent_supply_goal,
};
pub use production_building::*;
pub use supply::*;
pub use survival::*;
pub use workers::*;

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Resources {
    pub minerals: u32,
    pub gas: u32,
    /// Supply in half-supply units. A unit that costs 2 supply uses 4 here.
    pub supply_halves: u32,
}

impl Resources {
    /// PlayerCommon reports whole supply. The opening's workers, buildings,
    /// queued batches and Queens use whole points. After a casualty the
    /// surviving combat units can also occupy half of the last point.
    pub fn opening_bank(world: &crate::world::World, combat: Option<&CombatProduction>) -> Self {
        // Count every live 0.5-supply Zerg unit (Zergling 105/119, Baneling 9/115, BanelingCocoon 8)
        // so SC2's truncated integer `food_used` (e.g. 199.5 reported as 199) never tricks the
        // ledger into thinking 1.0 full supply is free when only 0.5 remains (#430).
        let live_half_units = world
            .allies
            .values()
            .filter(|u| {
                u.health > 0.0
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && matches!(u.kind, 8 | 9 | 105 | 115 | 119)
            })
            .count() as u32;
        // Loaded Zerg transports (OverlordTransport 893, NydusNetwork 95, NydusCanal 142) hide
        // embarked Zerglings/Banelings from `world.allies`, which can flip the parity of
        // `live_half_units` and mask a 0.5-supply remainder against ANY `food_cap` (not just 200),
        // triggering NotEnoughFood (13) on Roach (1351) / Zergling (1343) morphs (#445, #735).
        let loaded_zerg_drop = world.allies.values().any(|u| {
            matches!(u.kind, 95 | 142 | 893)
                && u.health > 0.0
                && u.cargo_space_taken > 0
                && !world.dead_units.contains(&u.tag)
        });
        let half_used = if live_half_units > 0 {
            (live_half_units & 1).max(u32::from(loaded_zerg_drop))
        } else if loaded_zerg_drop {
            1
        } else {
            combat.map_or(0, |plan| {
                let per_unit = plan.price().supply_halves / plan.units_per_command();
                (per_unit & 1) * (plan.completed_units() & 1)
            })
        };
        Self {
            minerals: world.minerals,
            gas: world.vespene,
            supply_halves: world
                .food_cap
                .min(200)
                .saturating_sub(world.food_used)
                .saturating_mul(2)
                .saturating_sub(half_used),
        }
    }

    pub(crate) fn affordable_count(self, price: Self, limit: u32) -> u32 {
        limit
            .min(self.minerals.checked_div(price.minerals).unwrap_or(limit))
            .min(self.gas.checked_div(price.gas).unwrap_or(limit))
            .min(
                self.supply_halves
                    .checked_div(price.supply_halves)
                    .unwrap_or(limit),
            )
    }

    pub(crate) fn spend(&mut self, price: Self, count: u32) {
        self.minerals -= price.minerals * count;
        self.gas -= price.gas * count;
        self.supply_halves -= price.supply_halves * count;
    }
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub struct ProducerTag(pub u64);

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub struct UpgradeId(pub u32);

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub struct ProductionSlot {
    pub producer: ProducerTag,
    pub index: u8,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Claim {
    /// Use one independent physical slot, for example a Reactor lane.
    Slot,
    /// Use an idle producer and block all its slots, for example for a morph.
    Producer,
}

#[derive(Clone, Copy, Debug)]
pub struct Purchase<'a> {
    /// Price of one command from the current patch. One command can start
    /// several game units through a single slot, such as a Zergling pair.
    pub price: Resources,
    pub count: u32,
    /// Ready, compatible candidates in caller preference order. Requests for
    /// the same physical slot must use the same ID across all action types.
    pub candidates: &'a [ProductionSlot],
    pub claim: Claim,
    /// A research request must have count 1. This ID is global across producers.
    pub upgrade: Option<UpgradeId>,
}

pub type ProductionPair = [ProductionSlot; 2];

#[derive(Clone, Copy, Debug)]
pub struct PairPurchase<'a> {
    /// Patch price for one command consuming both producers.
    pub price: Resources,
    pub count: u32,
    /// Compatible pairs in caller preference order. Selection skips busy,
    /// unavailable, and already claimed producers.
    pub candidates: &'a [ProductionPair],
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ProducerUse {
    Occupied,
    Exclusive,
}

/// The sole owner of the available bank and open slots for an observed frame.
/// Use the same ledger across macro passes. Start the next frame from its
/// observation, accounting for any pending commands before supplying open slots.
#[derive(Debug)]
pub struct ResourceLedger {
    bank: Resources,
    escrow: Escrow,
    slots: HashSet<ProductionSlot>,
    producers: HashMap<ProducerTag, ProducerUse>,
    upgrades: HashSet<UpgradeId>,
    admitted_workers: [u32; 3],
    first_supply_committed: bool,
    opening_buildings_committed: HashSet<u32>,
    opening_combat_committed: HashSet<u32>,
}

impl ResourceLedger {
    /// Open slots already exclude unavailable, unready, or filled lanes.
    /// Occupied producers may still have independent open slots. Their presence
    /// here prevents a whole-producer claim while a live order is running.
    /// Unavailable upgrades include both pending and completed research.
    pub fn new(
        available: Resources,
        open_slots: impl IntoIterator<Item = ProductionSlot>,
        occupied_producers: impl IntoIterator<Item = ProducerTag>,
        unavailable_upgrades: impl IntoIterator<Item = UpgradeId>,
    ) -> Self {
        Self {
            bank: available,
            escrow: Escrow::default(),
            slots: open_slots.into_iter().collect(),
            producers: occupied_producers
                .into_iter()
                .map(|tag| (tag, ProducerUse::Occupied))
                .collect(),
            upgrades: unavailable_upgrades.into_iter().collect(),
            admitted_workers: [0; 3],
            first_supply_committed: false,
            opening_buildings_committed: HashSet::new(),
            opening_combat_committed: HashSet::new(),
        }
    }

    /// Protect higher priorities for the remaining passes of this observation.
    /// A new observation rebuilds the schedule from outstanding goals only.
    pub fn protect(&mut self, cost: Resources) {
        self.escrow = self.escrow.then(cost, 0, 0);
    }

    pub fn available(&self) -> Resources {
        self.escrow.surplus(self.bank)
    }

    /// Drill accounting after settlement. A hold can exceed the cash left.
    /// Purchase decisions must use available() and reserve().
    pub fn mineral_audit(&self) -> (u32, u32) {
        (self.bank.minerals, self.escrow.required().minerals)
    }

    /// Return the largest affordable, compatible prefix of eligible candidates
    /// in caller preference order, skipping unavailable and duplicate slots.
    pub fn preview(&self, purchase: Purchase<'_>) -> Vec<ProductionSlot> {
        self.preview_after(purchase, Resources::default())
    }

    fn preview_after(&self, purchase: Purchase<'_>, keep: Resources) -> Vec<ProductionSlot> {
        self.select(purchase, self.escrow.then(keep, 0, 0).surplus(self.bank))
    }

    /// Is one command feasible if additional minerals become available?
    /// Candidate prerequisites and local safety are supplied by the caller.
    pub fn ready_except_minerals(&self, purchase: Purchase<'_>) -> bool {
        if purchase.count == 0 || (purchase.upgrade.is_some() && purchase.count != 1) {
            return false;
        }
        let first = Purchase {
            count: 1,
            ..purchase
        };
        let resources = Resources {
            minerals: u32::MAX,
            ..self.available()
        };
        !self.select(first, resources).is_empty()
    }

    /// Hold the funded slot selection while the command admission layer decides
    /// which commands to emit. Only one reservation can be open at a time.
    pub fn reserve(&mut self, purchase: Purchase<'_>) -> Option<Reservation<'_>> {
        self.reserve_after(purchase, Resources::default())
    }

    /// Some holds apply only to one request. The next request may be
    /// the very order the caller kept those resources for.
    fn reserve_after(
        &mut self,
        purchase: Purchase<'_>,
        keep: Resources,
    ) -> Option<Reservation<'_>> {
        let slots = self.preview_after(purchase, keep);
        if slots.is_empty() {
            return None;
        }
        Some(Reservation {
            ledger: self,
            slots,
            price: purchase.price,
            claim: purchase.claim,
            upgrade: purchase.upgrade,
        })
    }

    /// Select disjoint, affordable pairs in caller preference order.
    pub fn preview_pairs(&self, purchase: PairPurchase<'_>) -> Vec<ProductionPair> {
        let limit = self
            .available()
            .affordable_count(purchase.price, purchase.count) as usize;
        if limit == 0 {
            return Vec::new();
        }
        let mut pairs = Vec::new();
        let mut selected = HashSet::new();
        for &pair in purchase.candidates {
            if pair[0].producer == pair[1].producer
                || pair.iter().any(|slot| {
                    !self.slots.contains(slot)
                        || self.producers.contains_key(&slot.producer)
                        || selected.contains(&slot.producer)
                })
            {
                continue;
            }
            selected.extend(pair.map(|slot| slot.producer));
            pairs.push(pair);
            if pairs.len() == limit {
                break;
            }
        }
        pairs
    }

    pub fn reserve_pairs(&mut self, purchase: PairPurchase<'_>) -> Option<PairReservation<'_>> {
        let pairs = self.preview_pairs(purchase);
        if pairs.is_empty() {
            return None;
        }
        Some(PairReservation {
            ledger: self,
            pairs,
            price: purchase.price,
        })
    }

    fn select(&self, purchase: Purchase<'_>, available: Resources) -> Vec<ProductionSlot> {
        if let Some(upgrade) = purchase.upgrade
            && (purchase.count != 1 || self.upgrades.contains(&upgrade))
        {
            return Vec::new();
        }
        let limit = available.affordable_count(purchase.price, purchase.count) as usize;
        if limit == 0 {
            return Vec::new();
        }
        let mut slots = Vec::new();
        let mut seen_slots = HashSet::new();
        let mut seen_producers = HashSet::new();
        for &slot in purchase.candidates {
            if !self.slots.contains(&slot) || !seen_slots.insert(slot) {
                continue;
            }
            let producer_use = self.producers.get(&slot.producer);
            let eligible = match purchase.claim {
                Claim::Slot => producer_use != Some(&ProducerUse::Exclusive),
                Claim::Producer => producer_use.is_none() && seen_producers.insert(slot.producer),
            };
            if eligible {
                slots.push(slot);
                if slots.len() == limit {
                    break;
                }
            }
        }
        slots
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InvalidReceipt {
    UnreservedSlot(ProductionSlot),
    RepeatedSlot(ProductionSlot),
}

/// Dropping a reservation before settlement leaves the bank and slots intact.
#[must_use = "settle the reservation with the commands admitted for emission"]
#[derive(Debug)]
pub struct Reservation<'a> {
    ledger: &'a mut ResourceLedger,
    slots: Vec<ProductionSlot>,
    price: Resources,
    claim: Claim,
    upgrade: Option<UpgradeId>,
}

impl<'a> Reservation<'a> {
    pub fn slots(&self) -> &[ProductionSlot] {
        &self.slots
    }

    /// Spend and claim exactly the slots admitted for emission. An empty
    /// receipt releases everything. A malformed receipt changes no state.
    pub fn commit(self, admitted: &[ProductionSlot]) -> Result<(), InvalidReceipt> {
        self.settle(admitted).map(|_| ())
    }

    /// Infallibly commit every slot held by this reservation.
    /// Because all slots were already validated at reservation time, no receipt
    /// error is representable.
    pub fn commit_all(self) {
        let _ = self.settle_all();
    }

    pub(crate) fn settle_all(self) -> &'a mut ResourceLedger {
        let count = self.slots.len() as u32;
        self.ledger
            .spend_admitted(self.price, self.claim, self.upgrade, count, self.slots);
        self.ledger
    }

    fn settle(self, admitted: &[ProductionSlot]) -> Result<&'a mut ResourceLedger, InvalidReceipt> {
        validate_receipt(
            self.slots,
            admitted,
            InvalidReceipt::UnreservedSlot,
            InvalidReceipt::RepeatedSlot,
        )?;
        self.ledger.spend_admitted(
            self.price,
            self.claim,
            self.upgrade,
            admitted.len() as u32,
            admitted.iter().copied(),
        );
        Ok(self.ledger)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InvalidPairReceipt {
    UnreservedPair(ProductionPair),
    RepeatedPair(ProductionPair),
}

/// Each admitted pair consumes both producers and pays for one command.
#[must_use = "settle the reservation with the pairs admitted for emission"]
#[derive(Debug)]
pub struct PairReservation<'a> {
    ledger: &'a mut ResourceLedger,
    pairs: Vec<ProductionPair>,
    price: Resources,
}

impl PairReservation<'_> {
    pub fn pairs(&self) -> &[ProductionPair] {
        &self.pairs
    }

    /// Report the admitted pairs exactly as returned by the reservation.
    /// Unreported pairs are released. An invalid receipt changes no state.
    pub fn commit(self, admitted: &[ProductionPair]) -> Result<(), InvalidPairReceipt> {
        validate_receipt(
            self.pairs,
            admitted,
            InvalidPairReceipt::UnreservedPair,
            InvalidPairReceipt::RepeatedPair,
        )?;
        self.ledger.spend_admitted(
            self.price,
            Claim::Producer,
            None,
            admitted.len() as u32,
            admitted.iter().copied().flatten(),
        );
        Ok(())
    }

    /// Infallibly commit every pair held by this reservation.
    pub fn commit_all(self) {
        let count = self.pairs.len() as u32;
        self.ledger.spend_admitted(
            self.price,
            Claim::Producer,
            None,
            count,
            self.pairs.into_iter().flatten(),
        );
    }
}

fn validate_receipt<T: Copy + Eq + Hash, E>(
    reserved: Vec<T>,
    admitted: &[T],
    unreserved: impl FnOnce(T) -> E,
    repeated: impl FnOnce(T) -> E,
) -> Result<(), E> {
    let reserved: HashSet<_> = reserved.into_iter().collect();
    let mut emitted = HashSet::with_capacity(admitted.len());
    for &command in admitted {
        if !reserved.contains(&command) {
            return Err(unreserved(command));
        }
        if !emitted.insert(command) {
            return Err(repeated(command));
        }
    }
    Ok(())
}

impl ResourceLedger {
    fn spend_admitted(
        &mut self,
        price: Resources,
        claim: Claim,
        upgrade: Option<UpgradeId>,
        command_count: u32,
        admitted_slots: impl IntoIterator<Item = ProductionSlot>,
    ) {
        if command_count == 0 {
            return;
        }

        // A validated receipt contains at most the funded u32 command count.
        self.bank.spend(price, command_count);
        let producer_use = match claim {
            Claim::Slot => ProducerUse::Occupied,
            Claim::Producer => ProducerUse::Exclusive,
        };
        for slot in admitted_slots {
            self.slots.remove(&slot);
            self.producers.insert(slot.producer, producer_use);
        }
        if let Some(upgrade) = upgrade {
            self.upgrades.insert(upgrade);
        }
    }
}

#[cfg(test)]
mod opening_bank_tests {
    use super::*;
    use crate::world::{Unit, World};

    fn zerg_unit(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            health: 30.0,
            health_max: 35.0,
            progress: 1.0,
            ..Default::default()
        }
    }

    #[test]
    fn opening_bank_counts_banelings_and_burrowed_lings_for_half_supply_and_caps_200() {
        let mut world = World {
            minerals: 500,
            vespene: 200,
            food_used: 199,
            food_cap: 208,
            ..Default::default()
        };
        // Odd count of 0.5-supply Baneling (9) => 199.5 used, only 0.5 (1 half) free.
        world.allies.insert(1, zerg_unit(1, 9));
        let bank = Resources::opening_bank(&world, None);
        assert_eq!(bank.supply_halves, 1);

        // Adding a Burrowed Zergling (119) makes 2 half-supply units => 199.0 used, 1.0 (2 halves) free.
        world.allies.insert(2, zerg_unit(2, 119));
        assert_eq!(Resources::opening_bank(&world, None).supply_halves, 2);

        // Adding a BanelingCocoon (8) makes 3 half-supply units => 199.5 used, 0.5 (1 half) free.
        world.allies.insert(3, zerg_unit(3, 8));
        assert_eq!(Resources::opening_bank(&world, None).supply_halves, 1);
    }

    #[test]
    fn opening_bank_reserves_half_supply_for_loaded_zerg_transport_at_any_cap() {
        // Reproduces end#06 (#735): food_used=164/166 (actually 164.5/166 with 1 Zergling loaded
        // inside OverlordTransport 893) -> even ground half-units must NOT overestimate 4 halves
        // (2.0 supply) and trigger Roach (1351/13) or Zergling (1343/13) NotEnoughFood rejects.
        let mut world = World {
            minerals: 1770,
            vespene: 57,
            food_used: 164,
            food_cap: 166,
            ..Default::default()
        };
        world.allies.insert(1, zerg_unit(1, 105));
        world.allies.insert(2, zerg_unit(2, 105));
        let mut dropper = zerg_unit(10, 893);
        dropper.cargo_space_taken = 1;
        world.allies.insert(10, dropper);
        // Must report 3 halves (1.5 supply) so a 2-supply Roach (4 halves) is NOT admitted.
        assert_eq!(Resources::opening_bank(&world, None).supply_halves, 3);

        // At 165/166 (actually 165.5/166), must report 1 half so a 1-supply Zergling pair (2 halves) is NOT admitted.
        world.food_used = 165;
        assert_eq!(Resources::opening_bank(&world, None).supply_halves, 1);

        // Empty OverlordTransport (cargo_space_taken == 0) reserves zero extra half-supply.
        world.allies.get_mut(&10).unwrap().cargo_space_taken = 0;
        assert_eq!(Resources::opening_bank(&world, None).supply_halves, 2);
    }
}
