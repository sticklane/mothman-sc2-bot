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
                    o.target == 0
                        && o.point.is_some()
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
        let goal = if matches!(race, WorkerRace::Terran | WorkerRace::Protoss)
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
        })
    }

    pub fn observe_medivac(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Starport,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Starport)?,
            unit: CombatProduction::observe_medivac(world, data)?,
        })
    }

    pub fn observe_hydralisk(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::HydraliskDen,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::HydraliskDen)?,
            unit: CombatProduction::observe_hydralisk(world, data)?,
        })
    }

    pub fn observe_colossus(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::RoboticsBay,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::RoboticsBay)?,
            unit: CombatProduction::observe_colossus(world, data)?,
        })
    }

    pub fn observe_lurker(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::LurkerDen,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::LurkerDen)?,
            unit: CombatProduction::observe_lurker_morph(world, data)?,
        })
    }

    pub fn observe_ghost(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::GhostAcademy,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::GhostAcademy)?,
            unit: CombatProduction::observe_ghost(world, data)?,
        })
    }

    pub fn observe_viking(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Starport,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Starport)?,
            unit: CombatProduction::observe_viking(world, data)?,
        })
    }

    pub fn observe_widow_mine(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Factory,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Factory)?,
            unit: CombatProduction::observe_widow_mine(world, data)?,
        })
    }

    pub fn observe_liberator(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Starport,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Starport)?,
            unit: CombatProduction::observe_liberator(world, data)?,
        })
    }

    pub fn observe_raven(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Starport,
            lab: CombatProduction::observe_starport_lab(world, data),
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Starport)?,
            unit: CombatProduction::observe_raven(world, data)?,
        })
    }

    pub fn observe_battlecruiser(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::FusionCore,
            lab: CombatProduction::observe_starport_lab(world, data),
            building: ProductionBuilding::observe(world, data, OpeningBuilding::FusionCore)?,
            unit: CombatProduction::observe_battlecruiser(world, data)?,
        })
    }

    pub fn observe_high_templar(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::TemplarArchive,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::TemplarArchive)?,
            unit: CombatProduction::observe_high_templar(world, data)?,
        })
    }

    pub fn observe_dark_templar(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::DarkShrine,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::DarkShrine)?,
            unit: CombatProduction::observe_dark_templar(world, data)?,
        })
    }

    pub fn observe_sentry(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::CyberneticsCore,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::CyberneticsCore)?,
            unit: CombatProduction::observe_sentry(world, data)?,
        })
    }

    pub fn observe_oracle(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Stargate,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Stargate)?,
            unit: CombatProduction::observe_oracle(world, data)?,
        })
    }

    pub fn observe_disruptor(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::RoboticsBay,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::RoboticsBay)?,
            unit: CombatProduction::observe_disruptor(world, data)?,
        })
    }

    pub fn observe_tempest(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::FleetBeacon,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::FleetBeacon)?,
            unit: CombatProduction::observe_tempest(world, data)?,
        })
    }

    pub fn observe_carrier(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::FleetBeacon,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::FleetBeacon)?,
            unit: CombatProduction::observe_carrier(world, data)?,
        })
    }

    pub fn observe_overlord_transport(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Hatchery,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Hatchery)?,
            unit: CombatProduction::observe_overlord_transport(world, data)?,
        })
    }

    pub fn observe_warp_prism(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::RoboticsFacility,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::RoboticsFacility)?,
            unit: CombatProduction::observe_warp_prism(world, data)?,
        })
    }

    pub fn observe_baneling(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::BanelingNest,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::BanelingNest)?,
            unit: CombatProduction::observe_baneling_morph(world, data)?,
        })
    }

    pub fn observe_corruptor(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Spire,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Spire)?,
            unit: CombatProduction::observe_corruptor(world, data)?,
        })
    }

    pub fn observe_ultralisk(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::UltraliskCavern,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::UltraliskCavern)?,
            unit: CombatProduction::observe_ultralisk(world, data)?,
        })
    }

    pub fn observe_viper(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::InfestationPit,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::InfestationPit)?,
            unit: CombatProduction::observe_viper(world, data)?,
        })
    }

    pub fn observe_infestor(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::InfestationPit,
            lab: None,
            building: ProductionBuilding::observe(world, data, OpeningBuilding::InfestationPit)?,
            unit: CombatProduction::observe_infestor(world, data)?,
        })
    }

    pub fn observe_brood_lord(world: &World, data: &UnitData) -> Option<Self> {
        Some(Self {
            kind: OpeningBuilding::Spire,
            lab: CombatProduction::observe_greater_spire_morph(world, data),
            building: ProductionBuilding::observe(world, data, OpeningBuilding::Spire)?,
            unit: CombatProduction::observe_brood_lord_morph(world, data)?,
        })
    }

    pub fn kind(&self) -> OpeningBuilding {
        self.kind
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
