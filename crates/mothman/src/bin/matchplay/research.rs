//! Shared research orders. SC2 supplies the command and cost for this patch.
use super::Stats;
use mothman::{
    economy::*,
    local::production::PurchasePlan,
    world::{UnitData, Upgrade, World},
};

pub const STIM: u32 = Upgrade::STIM;
pub const HI_SEC_AUTO_TRACKING: u32 = 5;
pub const TERRAN_BUILDING_ARMOR: u32 = 6;
pub const COMBAT_SHIELD: u32 = 16;
pub const CONCUSSIVE_SHELLS: u32 = 17;
pub const HIGH_CAPACITY_BARRELS: u32 = 19;
pub const BANSHEE_CLOAK: u32 = 20;
pub const PERSONAL_CLOAKING: u32 = 25;
pub const DRILLING_CLAWS: u32 = 122;
pub const LIBERATOR_AG_RANGE: u32 = 140;
pub const TERRAN_INFANTRY_WEAPONS_1: u32 = 7;
pub const TERRAN_INFANTRY_WEAPONS_2: u32 = 8;
pub const TERRAN_INFANTRY_WEAPONS_3: u32 = 9;
pub const TERRAN_INFANTRY_ARMOR_1: u32 = 11;
pub const TERRAN_INFANTRY_ARMOR_2: u32 = 12;
pub const TERRAN_INFANTRY_ARMOR_3: u32 = 13;
pub const TERRAN_VEHICLE_WEAPONS_1: u32 = 30;
pub const TERRAN_VEHICLE_WEAPONS_2: u32 = 31;
pub const TERRAN_VEHICLE_WEAPONS_3: u32 = 32;
pub const TERRAN_SHIP_WEAPONS_1: u32 = 36;
pub const TERRAN_SHIP_WEAPONS_2: u32 = 37;
pub const TERRAN_SHIP_WEAPONS_3: u32 = 38;
pub const TERRAN_VEHICLE_AND_SHIP_ARMORS_1: u32 = 116;
pub const TERRAN_VEHICLE_AND_SHIP_ARMORS_2: u32 = 117;
pub const TERRAN_VEHICLE_AND_SHIP_ARMORS_3: u32 = 118;
pub const WARP_GATE_RESEARCH: u32 = 84;
pub const PROTOSS_GROUND_WEAPONS_1: u32 = 39;
pub const PROTOSS_GROUND_WEAPONS_2: u32 = 40;
pub const PROTOSS_GROUND_WEAPONS_3: u32 = 41;
pub const PROTOSS_GROUND_ARMOR_1: u32 = 42;
pub const PROTOSS_GROUND_ARMOR_2: u32 = 43;
pub const PROTOSS_GROUND_ARMOR_3: u32 = 44;
pub const PROTOSS_SHIELDS_1: u32 = 45;
pub const PROTOSS_SHIELDS_2: u32 = 46;
pub const PROTOSS_SHIELDS_3: u32 = 47;
pub const PROTOSS_AIR_WEAPONS_1: u32 = 78;
pub const PROTOSS_AIR_WEAPONS_2: u32 = 79;
pub const PROTOSS_AIR_WEAPONS_3: u32 = 80;
pub const PROTOSS_AIR_ARMORS_1: u32 = 81;
pub const PROTOSS_AIR_ARMORS_2: u32 = 82;
pub const PROTOSS_AIR_ARMORS_3: u32 = 83;
pub const GRAVITIC_DRIVE: u32 = 49;
pub const EXTENDED_THERMAL_LANCE: u32 = 50;
pub const PSI_STORM: u32 = 52;
pub const CHARGE: u32 = 86;
pub const BLINK: u32 = 87;
pub const PHOENIX_RANGE: u32 = 99;
pub const DARK_TEMPLAR_BLINK: u32 = 141;
pub const TEMPEST_GROUND_ATTACK: u32 = 297;
pub const NEURAL_PARASITE: u32 = 101;
pub const ADRENAL_GLANDS: u32 = 65;
pub const BURROW: u32 = 64;
pub const PNEUMATIZED_CARAPACE: u32 = 62;
pub const METABOLIC_BOOST: u32 = 66;
pub const CENTRIFUGAL_HOOKS: u32 = 75;
pub const GLIAL: u32 = 2;
pub const CHITINOUS_PLATING: u32 = 4;
pub const ANABOLIC_SYNTHESIS: u32 = 88;
pub const ZERG_MELEE_1: u32 = 53;
pub const ZERG_MELEE_2: u32 = 54;
pub const ZERG_MELEE_3: u32 = 55;
pub const ZERG_CARAPACE_1: u32 = 56;
pub const ZERG_CARAPACE_2: u32 = 57;
pub const ZERG_CARAPACE_3: u32 = 58;
pub const ZERG_MISSILE_1: u32 = 59;
pub const ZERG_MISSILE_2: u32 = 60;
pub const ZERG_MISSILE_3: u32 = 61;
pub const ZERG_FLYER_WEAPONS_1: u32 = 68;
pub const ZERG_FLYER_WEAPONS_2: u32 = 69;
pub const ZERG_FLYER_WEAPONS_3: u32 = 70;
pub const ZERG_FLYER_ARMORS_1: u32 = 71;
pub const ZERG_FLYER_ARMORS_2: u32 = 72;
pub const ZERG_FLYER_ARMORS_3: u32 = 73;
pub const LURKER_RANGE: u32 = 127;
pub const ADAPTIVE_TALONS: u32 = 293;
pub const GROOVED_SPINES: u32 = 134;
pub const MUSCULAR_AUGMENTS: u32 = 135;

#[derive(Clone, Copy, PartialEq)]
pub enum Site {
    Structure(OpeningBuilding),
    BarracksLab,
    FactoryLab,
    StarportLab,
    ZergHall,
    ZergSpire,
}

impl Site {
    fn kind(self) -> u32 {
        match self {
            Self::Structure(building) => building.kind(),
            Self::BarracksLab => BARRACKS_TECH_LAB,
            Self::FactoryLab => 39,
            Self::StarportLab => STARPORT_TECH_LAB,
            Self::ZergHall => OpeningBuilding::Hatchery.kind(),
            Self::ZergSpire => OpeningBuilding::Spire.kind(),
        }
    }

    fn matches_unit(self, kind: u32) -> bool {
        match self {
            Self::ZergHall => matches!(kind, 86 | 100 | 101),
            Self::ZergSpire => matches!(kind, 92 | 102),
            _ => kind == self.kind(),
        }
    }
}

fn attached_to_factory(world: &World, lab: u64) -> bool {
    lab != 0
        && world.allies.values().any(|u| {
            u.kind == OpeningBuilding::Factory.kind()
                && u.add_on_tag == lab
                && u.health > 0.
                && u.progress >= 1.
                && !u.flying
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
        })
}

fn attached_to_starport(world: &World, lab: u64) -> bool {
    lab != 0
        && world.allies.values().any(|u| {
            u.kind == OpeningBuilding::Starport.kind()
                && u.add_on_tag == lab
                && u.health > 0.
                && u.progress >= 1.
                && !u.flying
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
        })
}

/// Select the live research facility for `LiberatorAGRangeUpgrade` (ID 140):
/// Patch 4.10.0 (Base75689) exposes ability 805 on `StarportTechLab`, whereas
/// Patch 4.11+/5.0+ exposes ability 1533 on `FusionCore`.
pub const fn liberator_ag_range_site(ability: u32) -> Site {
    if ability == 1533 {
        Site::Structure(OpeningBuilding::FusionCore)
    } else {
        Site::StarportLab
    }
}

#[derive(Clone, Copy)]
pub struct Goal {
    pub facility: Site,
    pub upgrade: Upgrade,
}
impl Goal {
    pub fn slot(self, world: &World) -> Option<ProductionSlot> {
        world
            .allies
            .values()
            .filter(|u| {
                self.facility.matches_unit(u.kind)
                    && u.health > 0.
                    && u.progress >= 1.
                    && u.orders.is_empty()
                    && !u.lifted()
                    && !u.contaminated()
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && match self.facility {
                        Site::Structure(
                            OpeningBuilding::TwilightCouncil
                            | OpeningBuilding::CyberneticsCore
                            | OpeningBuilding::Forge
                            | OpeningBuilding::RoboticsBay
                            | OpeningBuilding::FleetBeacon
                            | OpeningBuilding::TemplarArchive
                            | OpeningBuilding::DarkShrine,
                        ) => u.powered,
                        Site::BarracksLab => attached_to_barracks(world, u.tag),
                        Site::FactoryLab => attached_to_factory(world, u.tag),
                        Site::StarportLab => attached_to_starport(world, u.tag),
                        _ => true,
                    }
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

/// A quiet two-base force may spend surplus on an upgrade for its existing
/// Stalkers. Keep enough resources for a replacement, and cover the research
/// cost in the bank before adding a council solely for Blink.
pub fn blink_step(
    goal: Goal,
    world: &World,
    data: &UnitData,
    stalkers: &CombatProduction,
) -> Option<(Step, Resources)> {
    // Compare the research gas with the surviving force beyond one replacement.
    let investment = stalkers
        .completed_units()
        .saturating_sub(1)
        .saturating_mul(stalkers.price().gas);
    if stalkers.kind() != 74 || investment < goal.upgrade.gas {
        return None;
    }
    let mut halls = world.allies.values().filter(|hall| {
        hall.kind == OpeningBuilding::Nexus.kind()
            && hall.health > 0.
            && hall.progress >= 1.
            && !world.dead_units.contains(&hall.tag)
    });
    halls.nth(1)?;
    let step = Step::observe(goal, world, data, stalkers)?;
    let replacement = stalkers.price();
    let preserve = match &step {
        Step::Build(_, _) => Resources {
            minerals: replacement.minerals.saturating_add(goal.upgrade.minerals),
            gas: replacement.gas.saturating_add(goal.upgrade.gas),
            ..Resources::default()
        },
        _ => replacement,
    };
    Some((step, preserve))
}

pub fn surplus(bank: Resources, preserve: Resources) -> Option<Resources> {
    Some(Resources {
        minerals: bank.minerals.checked_sub(preserve.minerals)?,
        gas: bank.gas.checked_sub(preserve.gas)?,
        ..bank
    })
}

/// Only expose a real producer or a legal prerequisite to the frame ledger.
pub enum Step {
    Build(OpeningBuilding, ProductionBuilding),
    Study(Goal, ProductionSlot),
    Attach(CombatProduction),
}

impl Step {
    pub fn observe(
        goal: Goal,
        world: &World,
        data: &UnitData,
        beneficiaries: &CombatProduction,
    ) -> Option<Self> {
        let slot = goal.slot(world);
        if goal.facility == Site::Structure(OpeningBuilding::SpawningPool) {
            // The opening owns its own pool timing.
            return slot.map(|s| Self::Study(goal, s));
        }
        // Compare the remaining mineral investment with existing beneficiaries.
        let investment = beneficiaries
            .completed_units()
            .saturating_mul(beneficiaries.price().minerals);
        Self::observe_investment(goal, world, data, investment)
    }

    /// General upgrade observer using total mineral investment across a mixed army.
    pub fn observe_investment(
        goal: Goal,
        world: &World,
        data: &UnitData,
        investment: u32,
    ) -> Option<Self> {
        let slot = goal.slot(world);
        if goal.facility == Site::Structure(OpeningBuilding::SpawningPool) {
            return slot.map(|s| Self::Study(goal, s));
        }
        if investment < goal.upgrade.minerals {
            return None;
        }
        if let Some(slot) = slot {
            return Some(Self::Study(goal, slot));
        }
        let Site::Structure(building) = goal.facility else {
            if matches!(
                goal.facility,
                Site::FactoryLab | Site::StarportLab | Site::ZergHall | Site::ZergSpire
            ) {
                return None;
            }
            let lab = CombatProduction::observe_barracks_lab(world, data)?;
            return (investment >= lab.price().minerals.saturating_add(goal.upgrade.minerals)
                && !lab.observed_pending()
                && !lab
                    .completed_tags()
                    .iter()
                    .any(|&tag| attached_to_barracks(world, tag))
                && lab.open_slots().next().is_some())
            .then_some(Self::Attach(lab));
        };
        let lab = ProductionBuilding::observe(world, data, building)?;
        (investment >= lab.price().minerals.saturating_add(goal.upgrade.minerals)
            && !lab.goal_already_complete()
            && !lab.observed_pending()
            && lab.prerequisites_ready()
            && lab.open_slots().next().is_some())
        .then_some(Self::Build(building, lab))
    }

    /// Research on an ALREADY-COMPLETED idle upgrade building (Armory, Spire/GreaterSpire,
    /// CyberCore) without ever constructing a new facility solely for upgrades (#791).
    pub fn observe_ready_facility(goal: Goal, world: &World, investment: u32) -> Option<Self> {
        if investment < goal.upgrade.minerals {
            return None;
        }
        goal.slot(world).map(|slot| Self::Study(goal, slot))
    }

    /// Construct a prerequisite/extra upgrade structure (e.g. Armory for Terran +2/+3,
    /// or a 2nd Engineering Bay on 3+ bases) when not yet built or in flight.
    pub fn build_only(
        building: OpeningBuilding,
        world: &World,
        data: &UnitData,
        goal_count: u32,
    ) -> Option<Self> {
        let site = ProductionBuilding::observe_goal(world, data, building, goal_count)?;
        (!site.goal_already_complete()
            && !site.observed_pending()
            && site.prerequisites_ready()
            && site.open_slots().next().is_some())
        .then_some(Self::Build(building, site))
    }

    pub fn slots(&self) -> impl Iterator<Item = ProductionSlot> + '_ {
        let (slot, lab) = match self {
            Self::Study(_, slot) => (Some(*slot), None),
            Self::Build(_, lab) => (None, Some(lab)),
            // Shares the same Barracks slots as Marine production.
            Self::Attach(_) => (None, None),
        };
        slot.into_iter()
            .chain(lab.into_iter().flat_map(ProductionBuilding::open_slots))
    }

    pub fn funded(&self, bank: Resources) -> bool {
        let (minerals, gas) = match self {
            Self::Attach(lab) => (lab.price().minerals, lab.price().gas),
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
    pub fn new(facility: Site, mut upgrade: Upgrade) -> Self {
        // SC2 Base75689 ResponseData.upgrades maps TerranVehicleAndShipArmors 1-3 (116..118)
        // to HotS Swarm abilities 2297..2299, which LotV Armory rejects with Error (2);
        // remap to the live LotV Armory abilities 864..866 (#791).
        upgrade.ability = match upgrade.ability {
            2297 => 864,
            2298 => 865,
            2299 => 866,
            other => other,
        };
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
                STIM => {
                    stats.stim_complete.get_or_insert(w.tick);
                }
                CHARGE => {
                    stats.charge_complete.get_or_insert(w.tick);
                }
                BLINK => {
                    stats.blink_complete.get_or_insert(w.tick);
                }
                GLIAL => {
                    stats.glial_complete.get_or_insert(w.tick);
                }
                METABOLIC_BOOST => {
                    stats.speed_complete.get_or_insert(w.tick);
                }
                _ => {}
            }
            self.pending = None;
            return Status::Complete;
        }
        let researching = w.allies.values().any(|u| {
            self.goal.facility.matches_unit(u.kind)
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
    fn lab_competes_with_marines_and_only_researches_while_attached() {
        use mothman::world::UnitType;
        let mut w = World::default();
        let mut data = UnitData::default();
        for (kind, ability, gas, supply, structure) in
            [(48, 560, 0, 1., false), (37, 421, 25, 0., true)]
        {
            data.units.insert(
                kind,
                UnitType {
                    ability,
                    structure,
                    mineral_cost: 50,
                    vespene_cost: gas,
                    food_required: supply,
                    ..Default::default()
                },
            );
        }
        let unit = |tag, kind| Unit {
            tag,
            kind,
            health: 40.,
            progress: 1.,
            ..Default::default()
        };
        w.allies.insert(1, unit(1, 21));
        let mut project = Project::new(
            Site::BarracksLab,
            Upgrade {
                id: STIM,
                ability: 730,
                minerals: 100,
                gas: 100,
            },
        );
        let observe = |w: &World| CombatProduction::observe(w, &data, WorkerRace::Terran).unwrap();
        let first = |w: &World| Step::observe(project.goal, w, &data, &observe(w));
        // Two Marines do not yet cover both the lab and the research.
        for tag in 2..=3 {
            w.allies.insert(tag, unit(tag, 48));
        }
        assert!(first(&w).is_none());
        w.allies.insert(4, unit(4, 48));
        let Some(Step::Attach(lab)) = first(&w) else {
            panic!("expected a lab")
        };
        let marines = observe(&w);
        let bank = Resources {
            minerals: 150,
            gas: 125,
            supply_halves: 4,
        };
        let mut ledger = ResourceLedger::new(bank, marines.open_slots(), [], []);
        lab.reserve_idle(&mut ledger).unwrap().commit(true);
        assert_eq!(ledger.available().gas, 100);
        assert!(marines.reserve_idle(&mut ledger).is_none());

        w.allies.insert(5, unit(5, BARRACKS_TECH_LAB));
        assert!(project.goal.slot(&w).is_none());
        w.allies.get_mut(&1).unwrap().add_on_tag = 5;
        w.allies.get_mut(&5).unwrap().progress = 0.5;
        assert!(first(&w).is_none());
        w.allies.get_mut(&5).unwrap().progress = 1.;
        w.allies.get_mut(&5).unwrap().buffs.push(36);
        assert!(first(&w).is_none());
        w.allies.get_mut(&5).unwrap().buffs.clear();
        let Some(Step::Study(_, slot)) = first(&w) else {
            panic!("expected research")
        };
        assert_eq!(slot.producer, ProducerTag(5));
        w.allies.get_mut(&1).unwrap().flying = true;
        assert!(first(&w).is_none());
        w.allies.get_mut(&1).unwrap().flying = false;
        w.allies.get_mut(&5).unwrap().orders.push(Order {
            ability: 730,
            ..Default::default()
        });
        assert!(first(&w).is_none());
        let mut stats = Stats::default();
        assert_eq!(project.observe(&w, &mut stats), Status::Started);
        w.allies.remove(&5);
        assert_eq!(project.observe(&w, &mut stats), Status::Available);
        w.upgrades.push(STIM);
        assert_eq!(project.observe(&w, &mut stats), Status::Complete);
        assert_eq!(stats.stim_complete, Some(w.tick));
        assert_eq!(stats.speed_complete, None);
    }

    #[test]
    fn blink_requires_two_finished_bases_four_stalkers_and_replacement_money() {
        use mothman::world::UnitType;
        let data = UnitData {
            units: [(
                74,
                UnitType {
                    ability: 917,
                    mineral_cost: 125,
                    vespene_cost: 50,
                    food_required: 2.,
                    ..Default::default()
                },
            )]
            .into(),
            ..UnitData::default()
        };
        let goal = Goal {
            facility: Site::Structure(OpeningBuilding::TwilightCouncil),
            upgrade: Upgrade {
                id: BLINK,
                ability: 1593,
                minerals: 150,
                gas: 150,
            },
        };
        let unit = |tag, kind| Unit {
            tag,
            kind,
            health: 50.,
            progress: 1.,
            powered: true,
            ..Default::default()
        };
        let mut world = World::default();
        world
            .allies
            .extend([(1, unit(1, 59)), (2, unit(2, 59)), (3, unit(3, 65))]);
        for tag in 4..=7 {
            world.allies.insert(tag, unit(tag, 74));
        }
        let bank = Resources {
            minerals: 275,
            gas: 200,
            ..Resources::default()
        };
        let offer = |w: &World, bank| {
            let stalkers =
                CombatProduction::observe_advanced(w, &data, WorkerRace::Protoss).unwrap();
            let (step, keep) = blink_step(goal, w, &data, &stalkers)?;
            step.funded(surplus(bank, keep)?).then_some(step)
        };
        let Some(Step::Study(candidate, slot)) = offer(&world, bank) else {
            panic!("expected the idle Twilight Council");
        };
        let mut ledger = ResourceLedger::new(bank, [slot], [], []);
        candidate
            .reserve(slot, &mut ledger)
            .unwrap()
            .settle(&[slot])
            .unwrap();
        assert_eq!(ledger.available().minerals, 125);
        assert_eq!(ledger.available().gas, 50);
        assert!(offer(&world, Resources { gas: 199, ..bank }).is_none());
        world.allies.get_mut(&2).unwrap().progress = 0.99;
        assert!(offer(&world, bank).is_none());
        world.allies.get_mut(&2).unwrap().progress = 1.;
        world.allies.remove(&7);
        assert!(offer(&world, bank).is_none());
    }

    #[test]
    fn charge_needs_power_and_completes_only_on_the_observed_upgrade() {
        let mut project = Project::new(
            Site::Structure(OpeningBuilding::TwilightCouncil),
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

    #[test]
    fn w32_zerg_spire_site_matches_spire_and_greater_spire_and_ready_facility_never_builds() {
        let mut w = World::default();
        let goal = Goal {
            facility: Site::ZergSpire,
            upgrade: Upgrade {
                id: ZERG_FLYER_WEAPONS_1,
                ability: 1312,
                minerals: 100,
                gas: 100,
            },
        };
        // No Spire built -> observe_ready_facility returns None (never builds a Spire).
        assert!(Step::observe_ready_facility(goal, &w, 500).is_none());

        // Completed Spire (92) unlocks study once investment >= upgrade cost.
        w.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 92,
                health: 850.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(Step::observe_ready_facility(goal, &w, 50).is_none());
        let Some(Step::Study(_, slot)) = Step::observe_ready_facility(goal, &w, 300) else {
            panic!("expected Spire study slot");
        };
        assert_eq!(slot.producer.0, 10);

        // Morphed Greater Spire (102) also matches Site::ZergSpire cleanly.
        w.allies.get_mut(&10).unwrap().kind = 102;
        let Some(Step::Study(_, gs_slot)) = Step::observe_ready_facility(goal, &w, 300) else {
            panic!("expected GreaterSpire study slot");
        };
        assert_eq!(gs_slot.producer.0, 10);

        // LotV Armory VehicleAndShipArmors 1-3 remap HotS 2297..2299 -> live LotV 864..866.
        for (id, swarm_ab, lotv_ab) in [
            (TERRAN_VEHICLE_AND_SHIP_ARMORS_1, 2297, 864),
            (TERRAN_VEHICLE_AND_SHIP_ARMORS_2, 2298, 865),
            (TERRAN_VEHICLE_AND_SHIP_ARMORS_3, 2299, 866),
        ] {
            let p = Project::new(
                Site::Structure(OpeningBuilding::Armory),
                Upgrade {
                    id,
                    ability: swarm_ab,
                    minerals: 100,
                    gas: 100,
                },
            );
            assert_eq!(p.goal.upgrade.ability, lotv_ab);
        }
    }

    #[test]
    fn w35_fleet_beacon_power_liberator_site_and_ready_facility_upgrades() {
        // LiberatorAGRangeUpgrade (140) resolves StarportLab on 4.10.0 (805) and FusionCore on 4.11+/5.0+ (1533).
        assert!(liberator_ag_range_site(805) == Site::StarportLab);
        assert!(liberator_ag_range_site(1533) == Site::Structure(OpeningBuilding::FusionCore));

        // FleetBeacon upgrades require powered FleetBeacon and never emit Step::Build.
        let mut w = World::default();
        let phoenix_goal = Goal {
            facility: Site::Structure(OpeningBuilding::FleetBeacon),
            upgrade: Upgrade {
                id: PHOENIX_RANGE,
                ability: 46,
                minerals: 150,
                gas: 150,
            },
        };
        let tempest_goal = Goal {
            facility: Site::Structure(OpeningBuilding::FleetBeacon),
            upgrade: Upgrade {
                id: TEMPEST_GROUND_ATTACK,
                ability: 49,
                minerals: 150,
                gas: 150,
            },
        };
        assert!(Step::observe_ready_facility(phoenix_goal, &w, 300).is_none());
        w.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: OpeningBuilding::FleetBeacon.kind(),
                health: 500.0,
                progress: 1.0,
                powered: false,
                ..Default::default()
            },
        );
        assert!(
            Step::observe_ready_facility(phoenix_goal, &w, 300).is_none(),
            "unpowered FleetBeacon must not offer PhoenixRange"
        );
        assert!(
            Step::observe_ready_facility(tempest_goal, &w, 300).is_none(),
            "unpowered FleetBeacon must not offer TempestGroundAttack"
        );
        w.allies.get_mut(&20).unwrap().powered = true;
        assert!(matches!(
            Step::observe_ready_facility(phoenix_goal, &w, 300),
            Some(Step::Study(_, s)) if s.producer.0 == 20
        ));
        assert!(matches!(
            Step::observe_ready_facility(tempest_goal, &w, 300),
            Some(Step::Study(_, s)) if s.producer.0 == 20
        ));

        // NeuralParasite (101) on InfestationPit (94), GraviticDrive (49) on powered RoboBay (70),
        // DarkTemplarBlink (141) on powered DarkShrine (69), BansheeCloak (20) on attached StarportLab,
        // HighCapacityBarrels (19) on attached FactoryLab, HiSec (5)/BldgArmor (6) on EngBay (22).
        let neural_goal = Goal {
            facility: Site::Structure(OpeningBuilding::InfestationPit),
            upgrade: Upgrade {
                id: NEURAL_PARASITE,
                ability: 1455,
                minerals: 150,
                gas: 150,
            },
        };
        assert!(Step::observe_ready_facility(neural_goal, &w, 300).is_none());
        w.allies.insert(
            21,
            Unit {
                tag: 21,
                kind: OpeningBuilding::InfestationPit.kind(),
                health: 850.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(matches!(
            Step::observe_ready_facility(neural_goal, &w, 300),
            Some(Step::Study(_, s)) if s.producer.0 == 21
        ));

        let banshee_goal = Goal {
            facility: Site::StarportLab,
            upgrade: Upgrade {
                id: BANSHEE_CLOAK,
                ability: 790,
                minerals: 100,
                gas: 100,
            },
        };
        w.allies.insert(
            30,
            Unit {
                tag: 30,
                kind: STARPORT_TECH_LAB,
                health: 400.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(
            Step::observe_ready_facility(banshee_goal, &w, 300).is_none(),
            "detached StarportTechLab must not offer BansheeCloak"
        );
        w.allies.insert(
            31,
            Unit {
                tag: 31,
                kind: OpeningBuilding::Starport.kind(),
                add_on_tag: 30,
                health: 1300.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(matches!(
            Step::observe_ready_facility(banshee_goal, &w, 300),
            Some(Step::Study(_, s)) if s.producer.0 == 30
        ));
    }
}
