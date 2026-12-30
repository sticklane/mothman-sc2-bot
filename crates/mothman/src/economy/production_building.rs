//! First production structures in builds/{terran,protoss,zerg}.

use crate::{
    actions::{Action, Target},
    world::{Unit, UnitData, World},
};

use super::{
    Claim, ProducerTag, ProductionSlot, Purchase, Reservation, ResourceLedger, Resources,
    WorkerRace,
};

const COMPLETE_PROGRESS: f32 = 1.0;
// A build order and its foundation use the validated placement center. The
// tolerance also accepts terrain snapping to an adjacent half-cell.
const SITE_TOLERANCE: f32 = 0.5;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpeningBuilding {
    Barracks,
    Factory,
    Starport,
    EngineeringBay,
    Armory,
    GhostAcademy,
    FusionCore,
    Bunker,
    MissileTurret,
    SensorTower,
    Gateway,
    Forge,
    Stargate,
    FleetBeacon,
    RoboticsBay,
    TemplarArchive,
    DarkShrine,
    PhotonCannon,
    Hatchery,
    EvolutionChamber,
    BanelingNest,
    SpawningPool,
    CyberneticsCore,
    RoboticsFacility,
    TwilightCouncil,
    ShieldBattery,
    RoachWarren,
    HydraliskDen,
    LurkerDen,
    InfestationPit,
    UltraliskCavern,
    Spire,
    SpineCrawler,
    SporeCrawler,
    CommandCenter,
    Nexus,
}

impl OpeningBuilding {
    pub fn first(race: WorkerRace) -> Self {
        match race {
            WorkerRace::Terran => Self::Barracks,
            WorkerRace::Protoss => Self::Gateway,
            WorkerRace::Zerg => Self::Hatchery,
        }
    }

    pub fn expansion(race: WorkerRace) -> Self {
        match race {
            WorkerRace::Terran => Self::CommandCenter,
            WorkerRace::Protoss => Self::Nexus,
            WorkerRace::Zerg => Self::Hatchery,
        }
    }

    pub fn is_expansion(self) -> bool {
        matches!(self, Self::CommandCenter | Self::Nexus | Self::Hatchery)
    }

    pub fn trigger_supply(self) -> u32 {
        // All nine standard macro recipes use 16 for the first building.
        // The three Zerg recipes give the later pool a 17-supply trigger.
        match self {
            Self::SpawningPool => 17,
            _ => 16,
        }
    }

    pub fn kind(self) -> u32 {
        match self {
            Self::Barracks => 21,
            Self::Factory => 27,
            Self::Starport => 28,
            Self::EngineeringBay => 22,
            Self::Armory => 29,
            Self::GhostAcademy => 26,
            Self::FusionCore => 30,
            Self::Bunker => 24,
            Self::MissileTurret => 23,
            Self::SensorTower => 25,
            Self::Forge => 63,
            Self::Stargate => 67,
            Self::FleetBeacon => 64,
            Self::RoboticsBay => 70,
            Self::TemplarArchive => 68,
            Self::DarkShrine => 69,
            Self::PhotonCannon => 66,
            Self::EvolutionChamber => 90,
            Self::BanelingNest => 96,
            Self::Gateway => 62,
            Self::CyberneticsCore => 72,
            Self::RoboticsFacility => 71,
            Self::TwilightCouncil => 65,
            Self::ShieldBattery => 1910,
            Self::RoachWarren => 97,
            Self::HydraliskDen => 91,
            Self::LurkerDen => 504,
            Self::InfestationPit => 94,
            Self::UltraliskCavern => 93,
            Self::Spire => 92,
            Self::SpineCrawler => 98,
            Self::SporeCrawler => 99,
            Self::Hatchery => 86,
            Self::SpawningPool => 89,
            Self::CommandCenter => 18,
            Self::Nexus => 59,
        }
    }

    fn builder_kind(self) -> u32 {
        match self {
            Self::Barracks
            | Self::Factory
            | Self::Starport
            | Self::EngineeringBay
            | Self::Armory
            | Self::GhostAcademy
            | Self::FusionCore
            | Self::Bunker
            | Self::MissileTurret
            | Self::SensorTower
            | Self::CommandCenter => 45,
            Self::Gateway
            | Self::Forge
            | Self::Stargate
            | Self::FleetBeacon
            | Self::RoboticsBay
            | Self::TemplarArchive
            | Self::DarkShrine
            | Self::PhotonCannon
            | Self::CyberneticsCore
            | Self::TwilightCouncil
            | Self::RoboticsFacility
            | Self::ShieldBattery
            | Self::Nexus => 84,
            Self::Hatchery
            | Self::SpawningPool
            | Self::RoachWarren
            | Self::HydraliskDen
            | Self::LurkerDen
            | Self::InfestationPit
            | Self::UltraliskCavern
            | Self::Spire
            | Self::SpineCrawler
            | Self::SporeCrawler
            | Self::EvolutionChamber
            | Self::BanelingNest => 104,
        }
    }

    pub fn consumes_worker(self) -> bool {
        self.builder_kind() == WorkerRace::Zerg.worker_type()
    }

    fn matches_structure(self, kind: u32) -> bool {
        match self {
            Self::Barracks => matches!(kind, 21 | 46), // Barracks and BarracksFlying
            Self::Factory => matches!(kind, 27 | 43),  // Factory and FactoryFlying
            Self::Starport => matches!(kind, 28 | 44),
            Self::Gateway => matches!(kind, 62 | 133),
            Self::Hatchery => matches!(kind, 86 | 100 | 101),
            Self::Spire => matches!(kind, 92 | 102),
            Self::CommandCenter => matches!(kind, 18 | 130 | 132),
            _ => kind == self.kind(),
        }
    }

    // Unit type alone cannot establish that an incomplete hall has finished.
    fn hall_morphing(self, unit: &Unit) -> bool {
        unit.orders.iter().any(|order| {
            matches!(
                (self, order.ability),
                (Self::Hatchery, 1216 | 1218) | (Self::CommandCenter, 1450 | 1516)
            )
        })
    }

    fn prerequisite(self, unit: &Unit) -> bool {
        match self {
            Self::Barracks => matches!(unit.kind, 19 | 47), // Depot, either mode
            Self::Factory | Self::GhostAcademy | Self::Bunker => unit.kind == 21,
            Self::Starport => unit.kind == 27,
            Self::FusionCore => unit.kind == 28,
            Self::EngineeringBay => matches!(unit.kind, 18 | 130 | 132),
            Self::Armory => unit.kind == 27,
            Self::MissileTurret | Self::SensorTower => unit.kind == 22,
            Self::Forge | Self::Gateway => matches!(unit.kind, 60 | 894), // Pylon or overcharged Pylon
            Self::Hatchery | Self::CommandCenter | Self::Nexus => true,
            Self::CyberneticsCore => matches!(unit.kind, 62 | 133) && unit.powered,
            Self::RoboticsBay => unit.kind == 71 && unit.powered,
            Self::FleetBeacon => unit.kind == 67 && unit.powered,
            Self::TemplarArchive | Self::DarkShrine => unit.kind == 65 && unit.powered,
            Self::PhotonCannon => unit.kind == 63 && unit.powered,
            Self::BanelingNest | Self::RoachWarren | Self::SpineCrawler | Self::SporeCrawler => {
                unit.kind == 89
            }
            Self::HydraliskDen | Self::Spire | Self::InfestationPit => {
                matches!(unit.kind, 100 | 101)
            }
            Self::LurkerDen => unit.kind == 91,
            Self::UltraliskCavern => unit.kind == 101,
            Self::Stargate
            | Self::RoboticsFacility
            | Self::TwilightCouncil
            | Self::ShieldBattery => unit.kind == 72 && unit.powered,
            Self::EvolutionChamber | Self::SpawningPool => matches!(unit.kind, 86 | 100 | 101),
        }
    }
}

/// The caller validated this builder, route and placement against the latest
/// observation, including power and add-on space where required.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct BuildingPlacement {
    pub builder: ProducerTag,
    pub x: f32,
    pub y: f32,
}

/// Physical evidence for this placement. Pending is the absence of matching
/// evidence in this observation. The caller reconciles the action reply and
/// retries and keeps the request pending through the first delayed frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BuildingProgress {
    Pending,
    Ordered,
    Started { tag: u64 },
    Complete { tag: u64 },
}

#[derive(Debug)]
pub struct ProductionBuilding {
    building: OpeningBuilding,
    ability: u32,
    price: Resources,
    prerequisites_ready: bool,
    observed_pending: bool,
    builder_assigned: bool,
    overlap: bool,
    goal: u32,
    completed_count: u32,
    producers: Vec<ProductionSlot>,
}

impl ProductionBuilding {
    pub fn observe(world: &World, data: &UnitData, building: OpeningBuilding) -> Option<Self> {
        let goal = if building.is_expansion() { 2 } else { 1 };
        Self::observe_goal(world, data, building, goal)
    }

    pub fn observe_expansion(world: &World, data: &UnitData, race: WorkerRace) -> Option<Self> {
        let mut expansion = Self::observe(world, data, OpeningBuilding::expansion(race))?;
        expansion.goal = expansion.completed_count.saturating_add(1).max(2);
        Some(expansion)
    }

    /// Plan toward a total completed structure count, including existing
    /// structures. Keep one building of this type in flight at a time.
    pub fn observe_goal(
        world: &World,
        data: &UnitData,
        building: OpeningBuilding,
        goal: u32,
    ) -> Option<Self> {
        let kind = data.units.get(&building.kind())?;
        if !kind.structure || kind.ability == 0 || kind.ability > i32::MAX as u32 {
            return None;
        }
        let (minerals, gas) = if building.consumes_worker() {
            // UnitTypeData reports cumulative costs. Racket's live overlay
            // subtracts the consumed Drone for the actual build command.
            let drone = data.units.get(&building.builder_kind())?;
            if drone.mineral_cost == 0 {
                return None;
            }
            (
                kind.mineral_cost.checked_sub(drone.mineral_cost)?,
                kind.vespene_cost.checked_sub(drone.vespene_cost)?,
            )
        } else {
            (kind.mineral_cost, kind.vespene_cost)
        };
        if minerals == 0 && gas == 0 {
            return None;
        }

        let mut prerequisites_ready = building.is_expansion();
        let mut observed_pending = false;
        let mut builder_assigned = false;
        let mut complete = 0;
        let mut producers = Vec::new();
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            let ready = unit.progress >= COMPLETE_PROGRESS && !unit.flying;
            prerequisites_ready |= ready && building.prerequisite(unit);
            if building.matches_structure(unit.kind) {
                if unit.progress.is_finite()
                    && (!building.is_expansion() || !unit.flying)
                    && (unit.progress >= COMPLETE_PROGRESS || building.hall_morphing(unit))
                {
                    complete += 1;
                } else if unit.progress < COMPLETE_PROGRESS {
                    observed_pending = true;
                }
            }
            if unit.kind == building.builder_kind() && ready {
                let finished = finished_build(world, data, unit);
                let ordered = !finished && unit.orders.iter().any(|o| o.ability == kind.ability);
                observed_pending |= ordered;
                builder_assigned |= ordered
                    || unit.orders.first().is_some_and(|o| {
                        o.ability == 1
                            && world.allies.get(&o.target).is_some_and(|site| {
                                building.matches_structure(site.kind)
                                    && site.progress < COMPLETE_PROGRESS
                                    && alive(world, site.tag, site)
                            })
                    });
                if (finished || available_builder(world, unit)) && !retreating(world, data, unit) {
                    producers.push(ProductionSlot {
                        producer: ProducerTag(tag),
                        index: 0,
                    });
                }
            }
        }
        producers.sort_unstable_by_key(|s| s.producer.0);
        Some(Self {
            building,
            ability: kind.ability,
            price: Resources {
                minerals,
                gas,
                supply_halves: 0,
            },
            prerequisites_ready,
            observed_pending,
            builder_assigned,
            overlap: false,
            goal,
            completed_count: complete,
            producers,
        })
    }

    /// Overlap facilities only when each outstanding builder has a
    /// matching foundation. Expansions still finish one at a time.
    pub fn observe_batch(
        world: &World,
        data: &UnitData,
        building: OpeningBuilding,
        goal: u32,
    ) -> Option<Self> {
        let mut plan = Self::observe_goal(world, data, building, goal)?;
        if !plan.observed_pending
            || building.is_expansion()
            || plan.completed_count.saturating_add(1) >= goal
        {
            return Some(plan);
        }
        let live = || {
            world
                .allies
                .iter()
                .filter(|(tag, u)| alive(world, **tag, u))
                .map(|(_, u)| u)
        };
        let foundations: Vec<_> = live()
            .filter(|u| building.matches_structure(u.kind) && u.progress < COMPLETE_PROGRESS)
            .collect();
        if foundations.is_empty() || foundations.len() >= (goal - plan.completed_count) as usize {
            return Some(plan);
        }
        // A constructing worker can still show the build order. A walking
        // builder has no matching site yet and must keep its reservation.
        plan.overlap = live()
            .filter(|u| u.kind == building.builder_kind() && !finished_build(world, data, u))
            .flat_map(|u| &u.orders)
            .filter(|o| o.ability == plan.ability)
            .all(|o| {
                foundations.iter().any(|f| {
                    o.target == f.tag
                        || (o.target == 0
                            && o.point.is_some_and(|(x, y)| {
                                (f.x - x).abs() <= SITE_TOLERANCE
                                    && (f.y - y).abs() <= SITE_TOLERANCE
                            }))
                })
            });
        Some(plan)
    }

    pub fn needs_site(&self) -> bool {
        !self.goal_already_complete() && (!self.observed_pending || self.overlap)
    }

    pub fn ability(&self) -> u32 {
        self.ability
    }
    pub fn kind(&self) -> u32 {
        self.building.kind()
    }
    pub fn is_expansion(&self) -> bool {
        self.building.is_expansion()
    }
    pub(crate) fn needs_addon_space(&self) -> bool {
        matches!(
            self.building,
            OpeningBuilding::Factory | OpeningBuilding::Starport
        )
    }
    pub fn trigger_supply(&self) -> u32 {
        self.building.trigger_supply()
    }
    pub fn consumes_worker(&self) -> bool {
        self.building.consumes_worker()
    }
    pub fn price(&self) -> Resources {
        self.price
    }
    pub fn prerequisites_ready(&self) -> bool {
        self.prerequisites_ready
    }
    pub fn goal_already_complete(&self) -> bool {
        self.completed_count >= self.goal
    }
    pub fn completed_count(&self) -> u32 {
        self.completed_count
    }
    pub fn observed_pending(&self) -> bool {
        self.observed_pending
    }

    /// A paid Terran foundation cannot provide a training slot if its
    /// builder died. A replacement SCV can resume it with a Smart order.
    pub fn construction_committed(&self) -> bool {
        self.observed_pending
            && (self.building.builder_kind() != WorkerRace::Terran.worker_type()
                || self.builder_assigned)
    }

    /// Open builder slots share IDs with supply and other worker construction.
    pub fn open_slots(&self) -> impl Iterator<Item = ProductionSlot> + '_ {
        self.producers.iter().copied()
    }

    pub fn producer_tags(&self) -> impl Iterator<Item = ProducerTag> + '_ {
        self.open_slots().map(|slot| slot.producer)
    }

    /// Observe the reserved command's builder order or owned structure at its
    /// site. Installation of an accepted raw order alone never means started.
    /// A Zerg morph remains observable after its Drone is consumed.
    pub fn progress(&self, world: &World, placement: BuildingPlacement) -> BuildingProgress {
        let matches_site = |x: f32, y: f32| {
            (placement.x - x).abs() <= SITE_TOLERANCE && (placement.y - y).abs() <= SITE_TOLERANCE
        };
        let foundation = world
            .allies
            .iter()
            .filter(|&(tag, unit)| {
                alive(world, *tag, unit)
                    && !unit.flying
                    && self.building.matches_structure(unit.kind)
                    && matches_site(unit.x, unit.y)
                    && unit.progress.is_finite()
            })
            .min_by_key(|(tag, _)| **tag);
        if let Some((&tag, unit)) = foundation {
            return if unit.progress >= COMPLETE_PROGRESS {
                BuildingProgress::Complete { tag }
            } else {
                BuildingProgress::Started { tag }
            };
        }
        if world.allies.get(&placement.builder.0).is_some_and(|unit| {
            alive(world, placement.builder.0, unit)
                && unit.kind == self.building.builder_kind()
                && unit.orders.iter().any(|order| {
                    order.ability == self.ability
                        && order.point.is_some_and(|(x, y)| matches_site(x, y))
                })
        }) {
            BuildingProgress::Ordered
        } else {
            BuildingProgress::Pending
        }
    }

    pub fn reserve<'a>(
        &self,
        ledger: &'a mut ResourceLedger,
        placement: BuildingPlacement,
    ) -> Option<BuildingReservation<'a>> {
        if !self.prerequisites_ready
            || !self.needs_site()
            || ledger.opening_buildings_committed.contains(&self.kind())
            || !placement.x.is_finite()
            || !placement.y.is_finite()
        {
            return None;
        }
        let index = self
            .producers
            .binary_search_by_key(&placement.builder.0, |slot| slot.producer.0)
            .ok()?;
        let reservation = ledger.reserve(Purchase {
            price: self.price,
            count: 1,
            candidates: &self.producers[index..=index],
            claim: Claim::Producer,
            upgrade: None,
        })?;
        Some(BuildingReservation {
            reservation,
            kind: self.kind(),
            ability: self.ability,
            placement,
        })
    }
}

#[must_use = "settle with the building command's admission result"]
#[derive(Debug)]
pub struct BuildingReservation<'a> {
    reservation: Reservation<'a>,
    kind: u32,
    ability: u32,
    placement: BuildingPlacement,
}

impl BuildingReservation<'_> {
    pub fn placement(&self) -> BuildingPlacement {
        self.placement
    }

    pub fn slot(&self) -> ProductionSlot {
        self.reservation.slots()[0]
    }

    pub fn action(&self) -> Action {
        Action::UnitCommand {
            ability: self.ability,
            target: Target::Point {
                x: self.placement.x,
                y: self.placement.y,
            },
            tags: vec![self.placement.builder.0],
            queue: false,
        }
    }

    pub fn commit(self, admitted: bool) {
        if admitted {
            let slot = self.slot();
            let ledger = self
                .reservation
                .settle(&[slot])
                .expect("the receipt uses the reserved builder");
            ledger.opening_buildings_committed.insert(self.kind);
        }
    }
}

fn alive(world: &World, tag: u64, unit: &Unit) -> bool {
    tag != 0
        && tag == unit.tag
        && unit.health.is_finite()
        && unit.health > 0.0
        && !unit.hallucination
        && !world.dead_units.contains(&tag)
}

// A gather order can be a mineral walk out of fire. Do not replace it
// with a build order while a damaged worker is still in weapon range.
pub(super) fn retreating(world: &World, data: &UnitData, worker: &Unit) -> bool {
    worker.health + worker.shield < worker.health_max + worker.shield_max
        && !worker.orders.is_empty()
        && world.enemies.values().any(|u| {
            u.progress >= 1.
                && crate::perception::ground_reach(world, data, u).is_some_and(|reach| {
                    f64::from((worker.x - u.x).hypot(worker.y - u.y))
                        <= reach + f64::from(worker.radius)
                })
        })
}

// SC2 can report the SCV's construction order after the building is already
// complete. Only release that exact job, never a walk or a queued follow-up.
pub(super) fn finished_build(world: &World, data: &UnitData, worker: &Unit) -> bool {
    let [order] = worker.orders.as_slice() else {
        return false;
    };
    if worker.kind != WorkerRace::Terran.worker_type()
        || order.ability == 0
        || order.point.is_none() && order.target == 0
    {
        return false;
    }
    let complete = |tag, site: &Unit| {
        // Lowering a Depot changes its unit type immediately.
        let kind = if site.kind == 47 { 19 } else { site.kind };
        site.progress.is_finite()
            && site.progress >= COMPLETE_PROGRESS
            && !site.flying
            && alive(world, tag, site)
            && data
                .units
                .get(&kind)
                .is_some_and(|k| k.structure && k.ability == order.ability)
    };
    if order.target != 0 {
        return world
            .allies
            .get(&order.target)
            .is_some_and(|site| complete(order.target, site));
    }
    world
        .allies
        .iter()
        .any(|(&tag, site)| order.point == Some((site.x, site.y)) && complete(tag, site))
}

fn available_builder(world: &World, worker: &Unit) -> bool {
    worker.orders.iter().all(|order| match order.ability {
        // Generic and race-specific mining orders, including return trips.
        295 | 296 | 298 | 299 | 1183 | 1184 | 3666 | 3667 => true,
        1 => {
            world
                .neutral
                .get(&order.target)
                .is_some_and(|u| u.mineral_contents > 0)
                || world
                    .allies
                    .get(&order.target)
                    .is_some_and(|u| matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132))
        }
        _ => false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::{Order, UnitType};

    #[test]
    fn missile_turret_uses_a_completed_engineering_bay_and_an_scv() {
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            23,
            UnitType {
                ability: 323,
                mineral_cost: 100,
                structure: true,
                ..Default::default()
            },
        );
        for (tag, kind, progress) in [(1, 22, 0.5), (2, 45, 1.), (3, 104, 1.)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    progress,
                    health: 45.,
                    ..Default::default()
                },
            );
        }
        let observe = |world: &World| {
            ProductionBuilding::observe(world, &data, OpeningBuilding::MissileTurret).unwrap()
        };
        assert!(!observe(&world).prerequisites_ready());

        world.allies.get_mut(&1).unwrap().progress = 1.;
        let plan = observe(&world);
        assert!(plan.prerequisites_ready());
        assert!(plan.needs_site());
        assert!(!plan.consumes_worker());
        assert_eq!(plan.ability(), 323);
        assert_eq!(
            plan.price(),
            Resources {
                minerals: 100,
                gas: 0,
                supply_halves: 0,
            }
        );
        assert!(plan.producer_tags().eq([ProducerTag(2)]));
    }

    #[test]
    fn wounded_gatherer_stays_unavailable_until_out_of_fire() {
        let mut w = World::default();
        let mut d = UnitData::default();
        let mut u = Unit {
            health: 20.,
            health_max: 20.,
            shield_max: 20.,
            orders: vec![Order {
                ability: 3666,
                target: 5,
                ..Default::default()
            }],
            ..Default::default()
        };
        d.units.insert(
            74,
            UnitType {
                ground_range: 6.,
                ..Default::default()
            },
        );
        w.enemies.insert(
            1,
            Unit {
                tag: 1,
                kind: 74,
                x: 4.,
                progress: 1.,
                health: 80.,
                ..Default::default()
            },
        );
        assert!(retreating(&w, &d, &u));
        u.shield = 20.;
        assert!(!retreating(&w, &d, &u));
        u.shield = 0.;
        u.x = 11.;
        assert!(!retreating(&w, &d, &u));
    }

    #[test]
    fn repeat_expansion_counts_grounded_morphs_without_treating_them_as_foundations() {
        for (race, hall, morph, ability) in [
            (WorkerRace::Terran, 18, 132, 1516),
            (WorkerRace::Zerg, 86, 100, 1216),
        ] {
            let mut world = World::default();
            let mut data = UnitData::default();
            data.units.insert(
                hall,
                UnitType {
                    ability: 1,
                    mineral_cost: 400,
                    structure: true,
                    ..Default::default()
                },
            );
            data.units.insert(
                104,
                UnitType {
                    mineral_cost: 50,
                    ..Default::default()
                },
            );
            for (tag, kind, flying, orders) in [
                (
                    1,
                    hall,
                    false,
                    vec![Order {
                        ability,
                        ..Default::default()
                    }],
                ),
                (2, morph, false, vec![]),
                (3, morph, true, vec![]),
            ] {
                world.allies.insert(
                    tag,
                    Unit {
                        tag,
                        kind,
                        flying,
                        orders,
                        health: 100.,
                        progress: if tag == 1 { 0.5 } else { 1. },
                        ..Default::default()
                    },
                );
            }
            let natural =
                ProductionBuilding::observe(&world, &data, OpeningBuilding::expansion(race))
                    .unwrap();
            assert!(natural.goal_already_complete());
            let repeat = ProductionBuilding::observe_expansion(&world, &data, race).unwrap();
            assert_eq!(repeat.completed_count(), 2);
            assert!(!repeat.goal_already_complete());
            assert!(!repeat.observed_pending());

            world.allies.get_mut(&1).unwrap().orders.clear();
            let with_foundation =
                ProductionBuilding::observe_expansion(&world, &data, race).unwrap();
            assert_eq!(with_foundation.completed_count(), 1);
            assert!(with_foundation.observed_pending());
        }
    }
}
