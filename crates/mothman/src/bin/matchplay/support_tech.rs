//! Optional second production line. The spending plan chooses a single
//! purchase and the normal ledger and scheduler still arbitrate it.
use mothman::{
    economy::*,
    local::building::FirstBuilding,
    transport::game::LocalGame,
    world::{UnitData, World},
};
use serde::Serialize;
use std::error::Error;

pub(super) struct Plan {
    kind: OpeningBuilding,
    pub building: ProductionBuilding,
    lab: Option<CombatProduction>,
    pub unit: CombatProduction,
    factory_blocked_by_reactor: bool,
}

pub fn save_for_support(basic: bool, advanced: bool, threatened: bool) -> bool {
    basic && advanced && !threatened
}

// Once the Factory is underway, losing the opening Reapers must not
// let their replacements consume the next Tank's gas. Base defense wins.
pub fn reserve_tank_gas(factory: bool, committed: bool, threatened: bool) -> bool {
    factory && committed && !threatened
}

pub(super) enum Decision<'a> {
    Build(OpeningBuilding, BuildingPlacement),
    Train(&'a CombatProduction),
    Save,
    Continue { gas_floor: u32 },
}

impl Plan {
    /// One airborne attacker can reach a building over impassable terrain.
    /// Use the normal production line, including its physical prerequisites.
    pub fn fighter(world: &World, data: &UnitData, race: WorkerRace) -> Option<Self> {
        let (unit, kind) = match race {
            WorkerRace::Zerg => return Self::observe(world, data, race),
            WorkerRace::Protoss => (78, OpeningBuilding::Stargate), // Phoenix
            WorkerRace::Terran => (35, OpeningBuilding::Starport),  // Viking
        };
        let product = CombatProduction::observe_unit(world, data, unit, kind.kind(), race)?;
        let site = ProductionBuilding::observe(world, data, kind)?;
        let (kind, building) = if race == WorkerRace::Terran
            && !site.prerequisites_ready()
            && !site.observed_pending()
            && !site.goal_already_complete()
        {
            let factory = OpeningBuilding::Factory;
            (factory, ProductionBuilding::observe(world, data, factory)?)
        } else {
            (kind, site)
        };
        Some(Self {
            kind,
            building,
            lab: None,
            unit: product,
            factory_blocked_by_reactor: false,
        })
    }

    pub fn observe(world: &World, data: &UnitData, race: WorkerRace) -> Option<Self> {
        let (kind, lab) = match race {
            WorkerRace::Terran => (
                OpeningBuilding::Factory,
                Some(CombatProduction::observe_factory_lab(world, data)?),
            ),
            WorkerRace::Protoss => (OpeningBuilding::RoboticsFacility, None),
            WorkerRace::Zerg => (OpeningBuilding::Spire, None),
        };
        let unit = CombatProduction::observe_support(world, data, race)?;
        // Scale Factory / Robotics Facility to 2 sites when banking heavy mid/late-game surplus,
        // avoiding concurrent placement collisions while another worker is en route to place.
        let worker_placing = world.allies.values().any(|u| {
            u.kind == race.worker_type()
                && u.health > 0.
                && !world.dead_units.contains(&u.tag)
                && u.orders.iter().any(|o| {
                    o.point_xy().is_some()
                        && data
                            .units
                            .values()
                            .any(|ty| ty.structure && ty.ability == o.ability)
                })
        });
        let has_robo_bay = race == WorkerRace::Protoss
            && world.allies.values().any(|u| {
                u.kind == 70
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            });
        // If Terran's sole Factory already carries a Reactor (e.g., Reactor Hellions in TvZ)
        // and no FactoryTechLab exists or is in progress, expand to 2 Factories so Siege Tanks
        // are never permanently locked out by Factory #1's Reactor.
        let factory_blocked_by_reactor = race == WorkerRace::Terran && {
            let mut factories = 0usize;
            let mut factories_with_other_addon = 0usize;
            let mut has_or_building_factory_techlab = false;
            for u in world.allies.values() {
                if u.health <= 0. || u.hallucination || world.dead_units.contains(&u.tag) {
                    continue;
                }
                if u.kind == 39 {
                    has_or_building_factory_techlab = true;
                } else if u.kind == 27 {
                    factories += 1;
                    if u.orders.iter().any(|o| o.ability == 454) {
                        has_or_building_factory_techlab = true;
                    } else if (u.add_on_tag != 0
                        && world
                            .allies
                            .get(&u.add_on_tag)
                            .is_some_and(|a| a.kind != 39))
                        || u.orders.iter().any(|o| o.ability == 455)
                    {
                        factories_with_other_addon += 1;
                    }
                }
            }
            factories >= 1
                && factories == factories_with_other_addon
                && !has_or_building_factory_techlab
        };
        let goal = if factory_blocked_by_reactor {
            // Unblock FactoryTechLab / Siege Tanks unconditionally whenever Factory #1
            // carries a Reactor, regardless of concurrent SCV placements or momentary
            // < 100g dips, so Factory #2 stays active for gas escrow (#619/#620).
            2
        } else if matches!(race, WorkerRace::Terran | WorkerRace::Protoss)
            && !worker_placing
            && ((unit.completed_units() >= 2 && world.minerals >= 1000 && world.vespene >= 350)
                || (has_robo_bay && world.minerals >= 600 && world.vespene >= 250))
        {
            2
        } else {
            1
        };
        let building = if goal > 1 {
            ProductionBuilding::observe_goal(world, data, kind, goal)?
        } else {
            ProductionBuilding::observe(world, data, kind)?
        };
        Some(Self {
            kind,
            lab,
            building,
            unit,
            factory_blocked_by_reactor,
        })
    }

    fn plain(
        kind: OpeningBuilding,
        lab: Option<CombatProduction>,
        building: ProductionBuilding,
        unit: CombatProduction,
    ) -> Self {
        Self {
            kind,
            lab,
            building,
            unit,
            factory_blocked_by_reactor: false,
        }
    }

    pub fn observe_medivac(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Starport,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Starport)?,
            CombatProduction::observe_medivac(world, data)?,
        ))
    }

    pub fn observe_hydralisk(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::HydraliskDen,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::HydraliskDen)?,
            CombatProduction::observe_hydralisk(world, data)?,
        ))
    }

    pub fn observe_colossus(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::RoboticsBay,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::RoboticsBay)?,
            CombatProduction::observe_colossus(world, data)?,
        ))
    }

    pub fn observe_lurker(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::LurkerDen,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::LurkerDen)?,
            CombatProduction::observe_lurker_morph(world, data)?,
        ))
    }

    pub fn observe_ghost(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::GhostAcademy,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::GhostAcademy)?,
            CombatProduction::observe_ghost(world, data)?,
        ))
    }

    pub fn observe_viking(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Starport,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Starport)?,
            CombatProduction::observe_viking(world, data)?,
        ))
    }

    pub fn observe_widow_mine(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Factory,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Factory)?,
            CombatProduction::observe_widow_mine(world, data)?,
        ))
    }

    pub fn observe_hellion(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Factory,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Factory)?,
            CombatProduction::observe_hellion(world, data)?,
        ))
    }

    pub fn observe_cyclone(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Factory,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Factory)?,
            CombatProduction::observe_cyclone(world, data)?,
        ))
    }

    pub fn observe_liberator(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Starport,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Starport)?,
            CombatProduction::observe_liberator(world, data)?,
        ))
    }

    pub fn observe_raven(world: &World, data: &UnitData) -> Option<Self> {
        let starport_lab = CombatProduction::observe_starport_lab(world, data)
            .filter(|lab| lab.completed_units() == 0 && !lab.observed_pending());
        // If Terran's sole Starport carries a Reactor (Medivac production) and no
        // StarportTechLab exists or is building, expand to 2 Starports so Ravens are
        // never permanently locked out by Starport #1's Reactor (#605 Target #5).
        let starport_blocked_by_reactor = {
            let mut starports = 0usize;
            let mut starports_with_other_addon = 0usize;
            let mut has_or_building_starport_techlab = false;
            for u in world.allies.values() {
                if u.health <= 0. || u.hallucination || world.dead_units.contains(&u.tag) {
                    continue;
                }
                if u.kind == STARPORT_TECH_LAB {
                    has_or_building_starport_techlab = true;
                } else if u.kind == 28 {
                    starports += 1;
                    if u.orders.iter().any(|o| o.ability == 487) {
                        has_or_building_starport_techlab = true;
                    } else if (u.add_on_tag != 0
                        && world
                            .allies
                            .get(&u.add_on_tag)
                            .is_some_and(|a| a.kind != STARPORT_TECH_LAB))
                        || u.orders.iter().any(|o| o.ability == 488)
                    {
                        starports_with_other_addon += 1;
                    }
                }
            }
            starports >= 1
                && starports == starports_with_other_addon
                && !has_or_building_starport_techlab
        };
        let building = if starport_blocked_by_reactor {
            ProductionBuilding::observe_goal(world, data, OpeningBuilding::Starport, 2)?
        } else {
            ProductionBuilding::observe(world, data, OpeningBuilding::Starport)?
        };
        Some(Self::plain(
            OpeningBuilding::Starport,
            starport_lab,
            building,
            CombatProduction::observe_raven(world, data)?,
        ))
    }

    pub fn observe_battlecruiser(world: &World, data: &UnitData) -> Option<Self> {
        let starport_lab = CombatProduction::observe_starport_lab(world, data)
            .filter(|lab| lab.completed_units() == 0 && !lab.observed_pending());
        Some(Self::plain(
            OpeningBuilding::FusionCore,
            starport_lab,
            ProductionBuilding::observe(world, data, OpeningBuilding::FusionCore)?,
            CombatProduction::observe_battlecruiser(world, data)?,
        ))
    }

    pub fn observe_high_templar(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::TemplarArchive,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::TemplarArchive)?,
            CombatProduction::observe_high_templar(world, data)?,
        ))
    }

    pub fn observe_dark_templar(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::DarkShrine,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::DarkShrine)?,
            CombatProduction::observe_dark_templar(world, data)?,
        ))
    }

    pub fn observe_sentry(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::CyberneticsCore,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::CyberneticsCore)?,
            CombatProduction::observe_sentry(world, data)?,
        ))
    }

    pub fn observe_oracle(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Stargate,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Stargate)?,
            CombatProduction::observe_oracle(world, data)?,
        ))
    }

    pub fn observe_phoenix(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Stargate,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Stargate)?,
            CombatProduction::observe_phoenix(world, data)?,
        ))
    }

    pub fn observe_disruptor(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::RoboticsBay,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::RoboticsBay)?,
            CombatProduction::observe_disruptor(world, data)?,
        ))
    }

    pub fn observe_tempest(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::FleetBeacon,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::FleetBeacon)?,
            CombatProduction::observe_tempest(world, data)?,
        ))
    }

    pub fn observe_carrier(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::FleetBeacon,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::FleetBeacon)?,
            CombatProduction::observe_carrier(world, data)?,
        ))
    }

    pub fn observe_overlord_transport(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Hatchery,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Hatchery)?,
            CombatProduction::observe_overlord_transport(world, data)?,
        ))
    }

    pub fn observe_warp_prism(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::RoboticsFacility,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::RoboticsFacility)?,
            CombatProduction::observe_warp_prism(world, data)?,
        ))
    }

    pub fn observe_baneling(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::BanelingNest,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::BanelingNest)?,
            CombatProduction::observe_baneling_morph(world, data)?,
        ))
    }

    pub fn observe_corruptor(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Spire,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::Spire)?,
            CombatProduction::observe_corruptor(world, data)?,
        ))
    }

    pub fn observe_ultralisk(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::UltraliskCavern,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::UltraliskCavern)?,
            CombatProduction::observe_ultralisk(world, data)?,
        ))
    }

    pub fn observe_viper(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::InfestationPit,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::InfestationPit)?,
            CombatProduction::observe_viper(world, data)?,
        ))
    }

    pub fn observe_infestor(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::InfestationPit,
            None,
            ProductionBuilding::observe(world, data, OpeningBuilding::InfestationPit)?,
            CombatProduction::observe_infestor(world, data)?,
        ))
    }

    pub fn observe_brood_lord(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self::plain(
            OpeningBuilding::Spire,
            CombatProduction::observe_greater_spire_morph(world, data),
            ProductionBuilding::observe(world, data, OpeningBuilding::Spire)?,
            CombatProduction::observe_brood_lord_morph(world, data)?,
        ))
    }

    pub fn kind(&self) -> OpeningBuilding {
        self.kind
    }

    /// True when Terran's Factory #1 carries a Reactor and no FactoryTechLab exists yet,
    /// so Factory #2 is required to unblock Siege Tanks (#619/#620).
    pub fn needs_unblocking_factory(&self) -> bool {
        self.factory_blocked_by_reactor
            && !self.building.goal_already_complete()
            && !self.building.observed_pending()
    }

    pub fn committed(&self) -> bool {
        self.unit.observed_pending() || self.unit.completed_units() > 0
    }

    pub fn gas_floor(&self, requested: u32, threatened: bool) -> u32 {
        let committed = self.building.observed_pending() || self.building.goal_already_complete();
        if reserve_tank_gas(self.kind == OpeningBuilding::Factory, committed, threatened) {
            requested.max(self.unit.price().gas)
        } else {
            requested
        }
    }

    pub fn products(&self) -> impl Iterator<Item = &CombatProduction> {
        self.lab.iter().chain([&self.unit])
    }

    // Protect gas while a facility is busy. Never idle a production line
    // to save minerals if we're short on gas or defending a threatened base.
    pub fn decide(
        &self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        bank: Resources,
        safe: bool,
        sheltered: bool,
    ) -> Result<Decision<'_>, Box<dyn Error>> {
        use Decision::*;
        let product = self.products().find(|p| p.open_slots().next().is_some());
        let building = &self.building;
        if product.is_none() && (building.goal_already_complete() || building.observed_pending()) {
            return Ok(Continue {
                gas_floor: if safe { self.unit.price().gas } else { 0 },
            });
        }
        if product.is_none()
            && !(safe && building.prerequisites_ready() && building.open_slots().next().is_some())
        {
            return Ok(Continue { gas_floor: 0 });
        }
        let cost = product.map_or_else(|| building.price(), CombatProduction::price);
        if bank.gas < cost.gas || bank.supply_halves < cost.supply_halves {
            return Ok(Continue {
                gas_floor: if safe { cost.gas } else { 0 },
            });
        }
        if bank.minerals < cost.minerals {
            return Ok(if safe {
                Save
            } else {
                Continue { gas_floor: 0 }
            });
        }
        if let Some(p) = product {
            return Ok(Train(p));
        }
        let mut builder = FirstBuilding::default();
        let site = if sheltered {
            builder.find_sheltered(game, world, data, building)?
        } else {
            builder.find_placement(game, world, data, building, false)?
        };
        // Blocked placement must leave workers and basic production running.
        Ok(site.map_or(Continue { gas_floor: 0 }, |site| Build(self.kind, site)))
    }
}

#[derive(Default, Serialize)]
pub(super) struct Stats {
    facility_complete: Option<u32>,
    lab_complete: Option<u32>,
    first_unit: Option<u32>,
    peak_units: u32,
    pub transitions: u32,
}

impl Stats {
    pub fn observe(&mut self, tick: u32, plan: &Plan) {
        if plan.building.goal_already_complete() {
            self.facility_complete.get_or_insert(tick);
        }
        if plan
            .lab
            .as_ref()
            .is_some_and(|lab| lab.completed_units() > 0)
        {
            self.lab_complete.get_or_insert(tick);
        }
        let count = plan.unit.completed_units();
        if count > 0 {
            self.first_unit.get_or_insert(tick);
        }
        self.peak_units = self.peak_units.max(count);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, Unit, UnitType};

    fn unit(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            health: 100.0,
            progress: 1.0,
            ..Default::default()
        }
    }

    fn terran_starport_data() -> UnitData {
        let mut data = UnitData::default();
        for (kind, ab, m, g, food, structure) in [
            (28, 329, 150, 100, 0.0, true),  // Starport
            (41, 518, 50, 25, 0.0, true),    // StarportTechLab
            (56, 622, 100, 200, 2.0, false), // Raven
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability: ab,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    structure,
                    ..Default::default()
                },
            );
        }
        data
    }

    #[test]
    fn observe_raven_stops_requesting_starport_lab_once_one_exists_or_is_pending() {
        let data = terran_starport_data();
        let mut w = World::default();
        w.allies.insert(1, unit(1, 28)); // naked Starport #1
        w.allies.insert(2, unit(2, 28)); // naked Starport #2

        // 1. With 0 StarportTechLabs, observe_raven requests attaching 1 StarportTechLab.
        let p0 = Plan::observe_raven(&w, &data).unwrap();
        assert!(p0.lab.is_some());
        assert_eq!(p0.products().next().unwrap().kind(), STARPORT_TECH_LAB);

        // 2. While Starport #1 is attaching StarportTechLab (ability 518), do NOT request another lab on Starport #2.
        w.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: 518,
            ..Default::default()
        });
        let p_pending = Plan::observe_raven(&w, &data).unwrap();
        assert!(
            p_pending.lab.is_none(),
            "pending StarportTechLab must not queue a second lab on naked Starport #2"
        );

        // 3. Once Starport #1 has a completed StarportTechLab, observe_raven trains Raven (56), never another lab.
        w.allies.get_mut(&1).unwrap().orders.clear();
        w.allies.get_mut(&1).unwrap().add_on_tag = 10;
        w.allies.insert(10, unit(10, STARPORT_TECH_LAB));
        let p_ready = Plan::observe_raven(&w, &data).unwrap();
        assert!(p_ready.lab.is_none());
        let first = p_ready
            .products()
            .find(|p| p.open_slots().next().is_some())
            .unwrap();
        assert_eq!(first.kind(), RAVEN);
    }

    #[test]
    fn terran_factory_with_reactor_expands_to_second_factory_for_techlab() {
        let mut data = terran_starport_data();
        for (kind, ab, m, g, food, structure) in [
            (21, 318, 150, 0, 0.0, true),    // Barracks (prereq for Factory)
            (27, 328, 150, 100, 0.0, true),  // Factory
            (39, 454, 50, 25, 0.0, true),    // FactoryTechLab
            (40, 455, 50, 50, 0.0, true),    // FactoryReactor
            (33, 591, 150, 125, 3.0, false), // SiegeTank
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability: ab,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            minerals: 250,
            vespene: 150,
            ..World::default()
        };
        w.allies.insert(1, unit(1, 21));
        let mut fac = unit(2, 27);
        fac.add_on_tag = 3;
        w.allies.insert(2, fac);
        w.allies.insert(3, unit(3, 40)); // FactoryReactor blocks Factory #1

        let plan = Plan::observe(&w, &data, WorkerRace::Terran).unwrap();
        assert!(
            !plan.building.goal_already_complete(),
            "Factory #1 with a Reactor must expand Factory goal to 2 so TechLab/Tanks are never deadlocked"
        );
        assert!(plan.needs_unblocking_factory());

        // Regression test (#619/#620): even while another SCV is actively en route to place
        // a Supply Depot (`worker_placing == true`) AND bank is momentarily below 150m/100g,
        // Factory #2 must remain active (`goal = 2`) so gas escrow protects 100g and starts it.
        data.units.insert(
            19,
            UnitType {
                ability: 319,
                mineral_cost: 100,
                structure: true,
                ..Default::default()
            },
        );
        let mut scv_placing = unit(4, 45);
        scv_placing.orders.push(Order::point(319, 25.0, 25.0));
        w.allies.insert(4, scv_placing);
        w.minerals = 110;
        w.vespene = 65;

        let plan_busy = Plan::observe(&w, &data, WorkerRace::Terran).unwrap();
        assert!(
            !plan_busy.building.goal_already_complete() && plan_busy.needs_unblocking_factory(),
            "Factory #2 must not cancel when another SCV is placing a building or gas < 100"
        );
    }

    #[test]
    fn observe_raven_expands_to_second_starport_when_first_carries_reactor() {
        let mut data = terran_starport_data();
        data.units.insert(
            42,
            UnitType {
                ability: 488,
                mineral_cost: 50,
                vespene_cost: 50,
                structure: true,
                ..Default::default()
            },
        );
        let mut w = World {
            minerals: 250,
            vespene: 150,
            ..World::default()
        };
        w.allies.insert(1, unit(1, 27)); // Factory prereq for Starport
        let mut sp = unit(2, 28);
        sp.add_on_tag = 3;
        w.allies.insert(2, sp);
        w.allies.insert(3, unit(3, 42)); // StarportReactor blocks Starport #1

        let plan = Plan::observe_raven(&w, &data).expect("raven plan");
        assert!(
            !plan.building.goal_already_complete(),
            "Starport #1 with Reactor must expand Starport goal to 2 so Ravens can build TechLab"
        );
    }
}
