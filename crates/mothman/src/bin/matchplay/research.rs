//! Shared research orders. SC2 supplies the command and cost for this patch.
use super::Stats;
use mothman::{
    economy::*,
    local::production::PurchasePlan,
    world::{UnitData, Upgrade, World},
};

pub const CHARGE: u32 = 86;
pub const METABOLIC_BOOST: u32 = 66;

#[derive(Clone, Copy)]
pub struct Goal {
    pub facility: OpeningBuilding,
    pub upgrade: Upgrade,
}
impl Goal {
    pub fn slot(self, world: &World) -> Option<ProductionSlot> {
        world
            .allies
            .values()
            .filter(|u| {
                u.kind == self.facility.kind()
                    && u.health > 0.
                    && u.progress >= 1.
                    && u.orders.is_empty()
                    && !u.lifted()
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && (self.facility != OpeningBuilding::TwilightCouncil || u.powered)
            })
            .map(|u| u.tag)
            .min()
            .map(|tag| ProductionSlot {
                producer: ProducerTag(tag),
                index: 0,
            })
    }
    pub fn reserve(
        self,
        slot: ProductionSlot,
        ledger: &mut ResourceLedger,
    ) -> Option<PurchasePlan<'_>> {
        let price = Resources {
            minerals: self.upgrade.minerals,
            gas: self.upgrade.gas,
            supply_halves: 0,
        };
        ledger
            .reserve(Purchase {
                price,
                count: 1,
                candidates: &[slot],
                claim: Claim::Producer,
                upgrade: Some(UpgradeId(self.upgrade.id)),
            })
            .map(|r| PurchasePlan::Research(r, self.upgrade))
    }
}

/// Only expose a real producer or a legal prerequisite to the frame ledger.
pub enum Step {
    Build(OpeningBuilding, ProductionBuilding),
    Study(Goal, ProductionSlot),
}

impl Step {
    pub fn observe(
        goal: Goal,
        world: &World,
        data: &UnitData,
        melee: &CombatProduction,
    ) -> Option<Self> {
        let slot = goal.slot(world);
        if goal.facility == OpeningBuilding::SpawningPool {
            // The opening owns its own pool timing.
            return slot.map(|s| Self::Study(goal, s));
        }
        // Compare the remaining mineral investment with existing beneficiaries.
        // A completed Council is a sunk cost. Still require a live Zealot.
        let investment = melee
            .completed_units()
            .saturating_mul(melee.price().minerals);
        if investment < goal.upgrade.minerals {
            return None;
        }
        if let Some(slot) = slot {
            return Some(Self::Study(goal, slot));
        }
        let lab = ProductionBuilding::observe(world, data, goal.facility)?;
        (investment >= lab.price().minerals.saturating_add(goal.upgrade.minerals)
            && !lab.goal_already_complete()
            && !lab.observed_pending()
            && lab.prerequisites_ready()
            && lab.open_slots().next().is_some())
        .then_some(Self::Build(goal.facility, lab))
    }

    pub fn slots(&self) -> impl Iterator<Item = ProductionSlot> + '_ {
        let (slot, lab) = match self {
            Self::Study(_, slot) => (Some(*slot), None),
            Self::Build(_, lab) => (None, Some(lab)),
        };
        slot.into_iter()
            .chain(lab.into_iter().flat_map(ProductionBuilding::open_slots))
    }

    pub fn funded(&self, bank: Resources) -> bool {
        let (minerals, gas) = match self {
            Self::Build(_, lab) => (lab.price().minerals, lab.price().gas),
            Self::Study(goal, _) => (goal.upgrade.minerals, goal.upgrade.gas),
        };
        bank.minerals >= minerals && bank.gas >= gas
    }
}

// A receipt covers the delay before observation. It cannot complete a goal.
pub struct Project {
    pub goal: Goal,
    pending: Option<(u64, u32)>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Status {
    Available,
    Pending,
    Started,
    Complete,
}

impl Project {
    pub fn new(facility: OpeningBuilding, upgrade: Upgrade) -> Self {
        Self {
            goal: Goal { facility, upgrade },
            pending: None,
        }
    }

    pub fn research_accepted(&mut self, producer: u64, tick: u32) {
        self.pending = Some((producer, tick));
    }

    pub fn observe(&mut self, w: &World, stats: &mut Stats) -> Status {
        if w.upgrades.contains(&self.goal.upgrade.id) {
            match self.goal.upgrade.id {
                CHARGE => stats.charge_complete.get_or_insert(w.tick),
                _ => stats.speed_complete.get_or_insert(w.tick),
            };
            self.pending = None;
            return Status::Complete;
        }
        let researching = w.allies.values().any(|u| {
            u.kind == self.goal.facility.kind()
                && u.orders
                    .iter()
                    .any(|o| o.ability == self.goal.upgrade.ability)
        });
        // Hold a receipt until the next observation catches up. A destroyed facility,
        // interrupted research or an explicit failure must allow another attempt.
        if let Some((tag, tick)) = self.pending
            && (w.tick > tick.saturating_add(4)
                || w.dead_units.contains(&tag)
                || w.action_errors.iter().any(|e| {
                    e.unit_tag == Some(tag) && e.ability == Some(self.goal.upgrade.ability.into())
                }))
        {
            self.pending = None;
        }
        if researching {
            self.pending = None;
            Status::Started
        } else if self.pending.is_some() {
            Status::Pending
        } else {
            Status::Available
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, Unit};

    #[test]
    fn charge_needs_power_and_completes_only_on_the_observed_upgrade() {
        let mut project = Project::new(
            OpeningBuilding::TwilightCouncil,
            Upgrade {
                id: CHARGE,
                ability: 1592,
                minerals: 100,
                gas: 100,
            },
        );
        let mut w = World {
            tick: 48,
            ..Default::default()
        };
        let mut stats = Stats::default();
        w.allies.insert(
            7,
            Unit {
                tag: 7,
                kind: 65,
                progress: 1.,
                health: 50.,
                ..Default::default()
            },
        );
        assert!(project.goal.slot(&w).is_none());
        w.allies.get_mut(&7).unwrap().powered = true;
        let slot = project.goal.slot(&w).unwrap();
        assert_eq!(slot.producer.0, 7);
        project.research_accepted(7, 48);
        assert_eq!(project.observe(&w, &mut stats), Status::Pending);
        w.tick = 52;
        w.allies.get_mut(&7).unwrap().orders.push(Order {
            ability: 1592,
            ..Default::default()
        });
        assert!(project.goal.slot(&w).is_none());
        assert_eq!(project.observe(&w, &mut stats), Status::Started);
        w.tick = 56;
        w.allies.get_mut(&7).unwrap().orders.clear();
        w.dead_units.push(7);
        assert_eq!(project.observe(&w, &mut stats), Status::Available);
        assert!(project.goal.slot(&w).is_none());
        assert_eq!(stats.charge_complete, None);
        w.upgrades.push(CHARGE);
        assert_eq!(project.observe(&w, &mut stats), Status::Complete);
        assert_eq!(stats.charge_complete, Some(56));
        assert_eq!(stats.speed_complete, None);
    }
}
