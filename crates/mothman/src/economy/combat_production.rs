//! Ledger reservations for combat production and its add-on.

use crate::{
    actions::{Action, Target},
    world::{Unit, UnitData, UnitType, World},
};

use super::{
    Claim, ProducerTag, ProductionSlot, Purchase, Reservation, ResourceLedger, Resources,
    WorkerRace,
};

const COMPLETE_PROGRESS: f32 = 1.0;
const BARRACKS: u32 = 21;
pub const BARRACKS_TECH_LAB: u32 = 37;
pub const BARRACKS_REACTOR: u32 = 38;
const FACTORY: u32 = 27;
const STARPORT: u32 = 28;
const GHOST_ACADEMY: u32 = 26;
const SIEGED_TANK: u32 = 32;
const SIEGE_TANK: u32 = 33;
const VIKING_ASSAULT: u32 = 34;
pub const VIKING_FIGHTER: u32 = 35;
pub const FACTORY_TECH_LAB: u32 = 39;
pub const FACTORY_REACTOR: u32 = 40;
pub const STARPORT_TECH_LAB: u32 = 41;
pub const STARPORT_REACTOR: u32 = 42;
pub const GHOST: u32 = 50;
const MARAUDER: u32 = 51;
pub const HELLION: u32 = 53;
const HELLBAT: u32 = 484;
const MEDIVAC: u32 = 54;
pub const RAVEN: u32 = 56;
pub const BATTLECRUISER: u32 = 57;
const NUKE_UNIT: u32 = 58;
pub const LIBERATOR: u32 = 689;
const LIBERATOR_AG: u32 = 734;
pub const CYCLONE: u32 = 692;
pub const WIDOW_MINE: u32 = 498;
const WIDOW_MINE_BURROWED: u32 = 500;
const STARGATE: u32 = 67;
const ROBOTICS_FACILITY: u32 = 71;
pub const COLOSSUS: u32 = 4;
pub const HIGH_TEMPLAR: u32 = 75;
pub const DARK_TEMPLAR: u32 = 76;
pub const SENTRY: u32 = 77;
pub const PHOENIX: u32 = 78;
pub const CARRIER: u32 = 79;
pub const ADEPT: u32 = 311;
pub const ORACLE: u32 = 495;
pub const TEMPEST: u32 = 496;
pub const DISRUPTOR: u32 = 694;
pub const WARP_PRISM: u32 = 81;
pub const WARP_PRISM_PHASING: u32 = 136;
const IMMORTAL: u32 = 83;
pub const OBSERVER: u32 = 82;
const BANELING_COCOON: u32 = 8;
pub const BANELING: u32 = 9;
const BANELING_BURROWED: u32 = 115;
const ZERGLING: u32 = 105;
const OVERLORD: u32 = 106;
const OVERLORD_COCOON: u32 = 128;
pub const OVERSEER: u32 = 129;
const OVERLORD_TRANSPORT_COCOON: u32 = 892;
pub const OVERLORD_TRANSPORT: u32 = 893;
const HYDRALISK: u32 = 107;
pub const ULTRALISK: u32 = 109;
const ULTRALISK_BURROWED: u32 = 131;
const ROACH: u32 = 110;
pub const INFESTOR: u32 = 111;
const INFESTOR_BURROWED: u32 = 127;
pub const CORRUPTOR: u32 = 112;
const BROOD_LORD_COCOON: u32 = 113;
pub const BROOD_LORD: u32 = 114;
pub const VIPER: u32 = 499;
const RAVAGER: u32 = 688;
const RAVAGER_COCOON: u32 = 687;
const LURKER_EGG: u32 = 501;
pub const LURKER: u32 = 502;
pub const LURKER_BURROWED: u32 = 503;
const LURKER_DEN: u32 = 504;
const SPIRE: u32 = 92;
const GREATER_SPIRE: u32 = 102;

fn addon_parent(kind: u32) -> Option<u32> {
    match kind {
        BARRACKS_TECH_LAB | 38 => Some(BARRACKS),
        FACTORY_TECH_LAB | 40 => Some(FACTORY),
        41 | 42 => Some(28), // Starport
        _ => None,
    }
}

#[derive(Debug, Clone)]
pub struct CombatProduction {
    kind: u32,
    ability: u32,
    price: Resources,
    prerequisites_ready: bool,
    observed_pending: bool,
    pending_count: u32,
    completed_tags: Vec<u64>,
    producers: Vec<ProductionSlot>,
    occupied: Vec<ProducerTag>,
    warp: Option<(u32, Target)>,
    claim: Claim,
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

    /// Tank, Immortal or Corruptor from the corresponding production line.
    pub fn observe_support(world: &World, data: &UnitData, race: WorkerRace) -> Option<Self> {
        let (unit, producer) = match race {
            WorkerRace::Terran => (SIEGE_TANK, FACTORY),
            WorkerRace::Protoss => (IMMORTAL, ROBOTICS_FACILITY),
            WorkerRace::Zerg => (112, 151),
        };
        Self::observe_unit(world, data, unit, producer, race)
    }

    pub fn observe_marauder(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, MARAUDER, BARRACKS, WorkerRace::Terran)
    }

    pub fn observe_medivac(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, MEDIVAC, STARPORT, WorkerRace::Terran)
    }

    pub fn observe_ghost(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, GHOST, BARRACKS, WorkerRace::Terran)
    }

    pub fn observe_viking(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, VIKING_FIGHTER, STARPORT, WorkerRace::Terran)
    }

    pub fn observe_widow_mine(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, WIDOW_MINE, FACTORY, WorkerRace::Terran)
    }

    pub fn observe_hellion(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, HELLION, FACTORY, WorkerRace::Terran)
    }

    pub fn observe_cyclone(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, CYCLONE, FACTORY, WorkerRace::Terran)
    }

    pub fn observe_liberator(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, LIBERATOR, STARPORT, WorkerRace::Terran)
    }

    pub fn observe_raven(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, RAVEN, STARPORT, WorkerRace::Terran)
    }

    pub fn observe_battlecruiser(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, BATTLECRUISER, STARPORT, WorkerRace::Terran)
    }

    pub fn observe_starport_lab(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, STARPORT_TECH_LAB, STARPORT, WorkerRace::Terran)
    }

    /// Arm an idle completed Ghost Academy (26) with a Tactical Nuke (`710`, `100m/100g/0 supply`)
    /// through `ResourceLedger` when at least one Ghost (50) is alive.
    pub fn observe_nuke_arm(world: &World, data: &UnitData) -> Option<Self> {
        const ARM_SILO_WITH_NUKE: u32 = 710;
        let nuke = data.units.get(&NUKE_UNIT);
        let price = Resources {
            minerals: nuke.map_or(100, |k| k.mineral_cost.max(100)),
            gas: nuke.map_or(100, |k| k.vespene_cost.max(100)),
            supply_halves: 0,
        };
        let has_ghost = world
            .allies
            .iter()
            .any(|(&tag, u)| alive(world, tag, u) && u.kind == GHOST && complete(u));
        let mut pending_count = 0u32;
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) || unit.kind != GHOST_ACADEMY || !complete(unit) {
                continue;
            }
            if unit.orders.iter().any(|o| o.ability == ARM_SILO_WITH_NUKE) {
                pending_count = pending_count.saturating_add(1);
                occupied.push(ProducerTag(tag));
            } else if unit.orders.is_empty()
                && unit
                    .ready
                    .as_ref()
                    .is_some_and(|r| r.contains(&ARM_SILO_WITH_NUKE))
            {
                producers.push(ProductionSlot {
                    producer: ProducerTag(tag),
                    index: 0,
                });
            }
        }
        let prerequisites_ready = has_ghost && (!producers.is_empty() || pending_count > 0);
        if !prerequisites_ready {
            producers.clear();
        }
        producers.sort_unstable_by_key(|s| s.producer.0);
        occupied.sort_unstable_by_key(|t| t.0);
        Some(Self {
            kind: NUKE_UNIT,
            ability: ARM_SILO_WITH_NUKE,
            price,
            prerequisites_ready,
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags: Vec::new(),
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    pub fn observe_high_templar(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, HIGH_TEMPLAR, 62, WorkerRace::Protoss)
    }

    pub fn observe_dark_templar(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, DARK_TEMPLAR, 62, WorkerRace::Protoss)
    }

    pub fn observe_sentry(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, SENTRY, 62, WorkerRace::Protoss)
    }

    pub fn observe_adept(world: &World, data: &UnitData) -> Option<Self> {
        let has_cyber = world
            .allies
            .iter()
            .any(|(&tag, u)| alive(world, tag, u) && u.kind == 72 && complete(u) && u.powered);
        if !has_cyber {
            return None;
        }
        Self::observe_unit(world, data, ADEPT, 62, WorkerRace::Protoss)
    }

    pub fn observe_phoenix(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, PHOENIX, STARGATE, WorkerRace::Protoss)
    }

    pub fn observe_oracle(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, ORACLE, STARGATE, WorkerRace::Protoss)
    }

    pub fn observe_disruptor(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(
            world,
            data,
            DISRUPTOR,
            ROBOTICS_FACILITY,
            WorkerRace::Protoss,
        )
    }

    pub fn observe_tempest(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, TEMPEST, STARGATE, WorkerRace::Protoss)
    }

    pub fn observe_carrier(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, CARRIER, STARGATE, WorkerRace::Protoss)
    }

    pub fn observe_warp_prism(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(
            world,
            data,
            WARP_PRISM,
            ROBOTICS_FACILITY,
            WorkerRace::Protoss,
        )
    }

    /// Morph one safe idle Overlord (106) into an Overlord Transport (893) via Base75689
    /// `2708` (`MorphToTransportOverlord`, `25m / 25g / 0 supply`) once Lair/Hive is complete.
    pub fn observe_overlord_transport(world: &World, _data: &UnitData) -> Option<Self> {
        const MORPH_OVERLORD_TRANSPORT: u32 = 2708;
        let price = Resources {
            minerals: 25,
            gas: 25,
            supply_halves: 0,
        };
        let mut prerequisites_ready = false;
        let mut pending_count = 0u32;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            if matches!(unit.kind, 100 | 101) && complete(unit) {
                prerequisites_ready = true;
            }
            if unit.kind == OVERLORD_TRANSPORT {
                if complete(unit) {
                    completed_tags.push(tag);
                } else {
                    pending_count = pending_count.saturating_add(1);
                }
            } else if unit.kind == OVERLORD_TRANSPORT_COCOON {
                pending_count = pending_count.saturating_add(1);
            } else if unit.kind == OVERLORD && complete(unit) {
                if unit
                    .orders
                    .iter()
                    .any(|o| o.ability == MORPH_OVERLORD_TRANSPORT)
                {
                    pending_count = pending_count.saturating_add(1);
                    occupied.push(ProducerTag(tag));
                } else if unit.health >= unit.health_max * 0.80 {
                    producers.push(ProductionSlot {
                        producer: ProducerTag(tag),
                        index: 0,
                    });
                }
            }
        }
        if !prerequisites_ready {
            producers.clear();
        }
        completed_tags.sort_unstable();
        producers.sort_unstable_by_key(|s| s.producer.0);
        occupied.sort_unstable_by_key(|t| t.0);
        Some(Self {
            kind: OVERLORD_TRANSPORT,
            ability: MORPH_OVERLORD_TRANSPORT,
            price,
            prerequisites_ready,
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags,
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    pub fn observe_hydralisk(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, HYDRALISK, 151, WorkerRace::Zerg)
    }

    pub fn observe_corruptor(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, CORRUPTOR, 151, WorkerRace::Zerg)
    }

    pub fn observe_viper(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, VIPER, 151, WorkerRace::Zerg)
    }

    pub fn observe_ultralisk(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, ULTRALISK, 151, WorkerRace::Zerg)
    }

    pub fn observe_infestor(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, INFESTOR, 151, WorkerRace::Zerg)
    }

    /// Morph a completed idle Spire (92) into a Greater Spire (102) once Hive (101) completes,
    /// using Base75689 `UPGRADETOGREATERSPIRE_GREATERSPIRE = 1220` (`100m / 150g / 0 supply`).
    pub fn observe_greater_spire_morph(world: &World, _data: &UnitData) -> Option<Self> {
        const MORPH_GREATER_SPIRE: u32 = 1220;
        let price = Resources {
            minerals: 100,
            gas: 150,
            supply_halves: 0,
        };
        let mut has_hive = false;
        let mut pending_count = 0u32;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            if unit.kind == 101 && complete(unit) {
                has_hive = true;
            }
            if unit.kind == GREATER_SPIRE {
                if complete(unit) {
                    completed_tags.push(tag);
                } else {
                    pending_count = pending_count.saturating_add(1);
                }
            } else if unit.kind == SPIRE && complete(unit) {
                if unit.orders.iter().any(|o| o.ability == MORPH_GREATER_SPIRE) {
                    pending_count = pending_count.saturating_add(1);
                    occupied.push(ProducerTag(tag));
                } else if unit.orders.is_empty() {
                    producers.push(ProductionSlot {
                        producer: ProducerTag(tag),
                        index: 0,
                    });
                }
            }
        }
        if !has_hive || !completed_tags.is_empty() {
            producers.clear();
        }
        completed_tags.sort_unstable();
        producers.sort_unstable_by_key(|s| s.producer.0);
        occupied.sort_unstable_by_key(|t| t.0);
        Some(Self {
            kind: GREATER_SPIRE,
            ability: MORPH_GREATER_SPIRE,
            price,
            prerequisites_ready: has_hive,
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags,
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    /// Morph a safe completed Corruptor (112) into a Brood Lord (114) once Greater Spire (102)
    /// completes, using exact Base75689 `MORPHTOBROODLORD_BROODLORD = 1372` (`150m / 150g / 2 supply`).
    pub fn observe_brood_lord_morph(world: &World, data: &UnitData) -> Option<Self> {
        const MORPH_BROOD_LORD: u32 = 1372;
        let bl = data.units.get(&BROOD_LORD)?;
        let cor = data.units.get(&CORRUPTOR)?;
        let supply_delta = (bl.food_required - cor.food_required).max(0.0);
        let price = Resources {
            minerals: bl.mineral_cost.saturating_sub(cor.mineral_cost).max(150),
            gas: bl.vespene_cost.saturating_sub(cor.vespene_cost).max(150),
            supply_halves: ((supply_delta * 2.0).round() as u32).max(4),
        };
        let mut prerequisites_ready = false;
        let mut pending_count = 0u32;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        let enemies: Vec<(f32, f32)> = world
            .enemies
            .values()
            .filter(|e| e.health > 0.0 && !e.hallucination && !world.dead_units.contains(&e.tag))
            .map(|e| (e.x, e.y))
            .collect();
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            if unit.kind == GREATER_SPIRE && complete(unit) {
                prerequisites_ready = true;
            }
            if unit.kind == BROOD_LORD {
                if complete(unit) {
                    completed_tags.push(tag);
                } else {
                    pending_count = pending_count.saturating_add(1);
                }
            } else if unit.kind == BROOD_LORD_COCOON {
                pending_count = pending_count.saturating_add(1);
            } else if unit.kind == CORRUPTOR && complete(unit) {
                if unit.orders.iter().any(|o| o.ability == MORPH_BROOD_LORD) {
                    pending_count = pending_count.saturating_add(1);
                    occupied.push(ProducerTag(tag));
                } else if unit.health >= unit.health_max * 0.70
                    && !enemies
                        .iter()
                        .any(|&(ex, ey)| (ex - unit.x).hypot(ey - unit.y) <= 10.0)
                {
                    producers.push(ProductionSlot {
                        producer: ProducerTag(tag),
                        index: 0,
                    });
                }
            }
        }
        if !prerequisites_ready {
            producers.clear();
        }
        completed_tags.sort_unstable();
        producers.sort_unstable_by_key(|s| s.producer.0);
        occupied.sort_unstable_by_key(|t| t.0);
        Some(Self {
            kind: BROOD_LORD,
            ability: MORPH_BROOD_LORD,
            price,
            prerequisites_ready,
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags,
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    /// Morph a safe, completed Zergling (105) into a Baneling (9) once Baneling Nest (96) is
    /// complete, using the exact morph delta cost (`25m / 25g / 0 supply`) and the dynamic
    /// `MorphToBaneling` ability from `ResponseData.abilities` (`4119` on AcropolisAIE, `4121`
    /// on LeyLinesAIE_v3; fallback `4121` when unit-test catalogs omit `abilities`).
    pub fn observe_baneling_morph(world: &World, data: &UnitData) -> Option<Self> {
        let morph_baneling = data.morph_baneling_ability();
        let bane = data.units.get(&BANELING)?;
        let ling = data.units.get(&ZERGLING)?;
        // Base75689 lists one Zergling at 25m / 0.5 supply (pair catalogs list 50m / 1.0 supply);
        // Baneling total is 50m / 25g => morph delta is 25m / 25g / 0 supply.
        let ling_single_minerals = if ling.food_required >= 0.9 {
            ling.mineral_cost / 2
        } else {
            ling.mineral_cost
        };
        let price = Resources {
            minerals: bane.mineral_cost.saturating_sub(ling_single_minerals),
            gas: bane.vespene_cost,
            supply_halves: 0,
        };
        let mut prerequisites_ready = false;
        let mut pending_count = 0u32;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        let mut enemies: Vec<(f32, f32)> = Vec::new();
        for e in world.enemies.values() {
            if e.health > 0.0 && !e.hallucination && !world.dead_units.contains(&e.tag) {
                enemies.push((e.x, e.y));
            }
        }
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            if unit.kind == 96 && complete(unit) {
                prerequisites_ready = true;
            }
            if matches!(unit.kind, BANELING | BANELING_BURROWED) {
                if complete(unit) {
                    completed_tags.push(tag);
                } else {
                    pending_count = pending_count.saturating_add(1);
                }
            } else if unit.kind == BANELING_COCOON {
                pending_count = pending_count.saturating_add(1);
            } else if unit.kind == ZERGLING && complete(unit) && !unit.is_burrowed && !unit.lifted()
            {
                if unit.orders.iter().any(|o| {
                    o.ability == morph_baneling
                        || o.ability == 4121
                        || o.ability == 4119
                        || o.ability == bane.ability
                }) {
                    pending_count = pending_count.saturating_add(1);
                    occupied.push(ProducerTag(tag));
                } else if unit.health >= unit.health_max * 0.70
                    && !enemies
                        .iter()
                        .any(|&(ex, ey)| (ex - unit.x).hypot(ey - unit.y) <= 8.0)
                {
                    producers.push(ProductionSlot {
                        producer: ProducerTag(tag),
                        index: 0,
                    });
                }
            }
        }
        if !prerequisites_ready {
            producers.clear();
        }
        completed_tags.sort_unstable();
        producers.sort_unstable_by_key(|slot| slot.producer.0);
        occupied.sort_unstable_by_key(|tag| tag.0);
        Some(Self {
            kind: BANELING,
            ability: morph_baneling,
            price,
            prerequisites_ready,
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags,
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    pub fn observe_observer(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(
            world,
            data,
            OBSERVER,
            ROBOTICS_FACILITY,
            WorkerRace::Protoss,
        )
    }

    pub fn observe_colossus(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(
            world,
            data,
            COLOSSUS,
            ROBOTICS_FACILITY,
            WorkerRace::Protoss,
        )
    }

    /// Morph a safe, completed Hydralisk (107) into a Lurker (502) once Lurker Den (504) is
    /// complete, using the exact morph delta cost (`Lurker - Hydralisk = 50m / 100g / 1.0 supply`)
    /// and the real Base75689 `MorphToLurker` ability (`2332`, NOT `data.pb`'s `2104` which SC2
    /// rejects with `ActionResult(2) = NotSupported`, #445).
    pub fn observe_lurker_morph(world: &World, data: &UnitData) -> Option<Self> {
        const MORPH_LURKER: u32 = 2332;
        let lurker = data.units.get(&LURKER)?;
        let hydra = data.units.get(&HYDRALISK)?;
        let supply_delta = (lurker.food_required - hydra.food_required).max(0.0);
        let price = Resources {
            minerals: lurker.mineral_cost.saturating_sub(hydra.mineral_cost),
            gas: lurker.vespene_cost.saturating_sub(hydra.vespene_cost),
            supply_halves: (supply_delta * 2.0).round() as u32,
        };
        let mut prerequisites_ready = false;
        let mut pending_count = 0u32;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        let mut enemies: Vec<(f32, f32)> = Vec::new();
        for e in world.enemies.values() {
            if e.health > 0.0 && !e.hallucination && !world.dead_units.contains(&e.tag) {
                enemies.push((e.x, e.y));
            }
        }
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            if unit.kind == LURKER_DEN && complete(unit) {
                prerequisites_ready = true;
            }
            if matches!(unit.kind, LURKER | LURKER_BURROWED) {
                if complete(unit) {
                    completed_tags.push(tag);
                } else {
                    pending_count = pending_count.saturating_add(1);
                }
            } else if unit.kind == LURKER_EGG {
                pending_count = pending_count.saturating_add(1);
            } else if unit.kind == HYDRALISK
                && complete(unit)
                && !unit.is_burrowed
                && !unit.lifted()
            {
                if unit
                    .orders
                    .iter()
                    .any(|o| o.ability == MORPH_LURKER || o.ability == lurker.ability)
                {
                    pending_count = pending_count.saturating_add(1);
                    occupied.push(ProducerTag(tag));
                } else if unit.health >= unit.health_max * 0.75
                    && !enemies
                        .iter()
                        .any(|&(ex, ey)| (ex - unit.x).hypot(ey - unit.y) <= 10.0)
                {
                    producers.push(ProductionSlot {
                        producer: ProducerTag(tag),
                        index: 0,
                    });
                }
            }
        }
        if !prerequisites_ready {
            producers.clear();
        }
        completed_tags.sort_unstable();
        producers.sort_unstable_by_key(|slot| slot.producer.0);
        occupied.sort_unstable_by_key(|tag| tag.0);
        Some(Self {
            kind: LURKER,
            ability: MORPH_LURKER,
            price,
            prerequisites_ready,
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags,
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    /// Morph a safe, completed Overlord (106) into a mobile detector Overseer (129) once Lair or
    /// Hive is complete, using the exact morph delta cost (`Overseer - Overlord = 50m / 50g / 0f`).
    pub fn observe_overseer_morph(world: &World, data: &UnitData) -> Option<Self> {
        let overseer = data.units.get(&OVERSEER)?;
        let overlord = data.units.get(&OVERLORD)?;
        if overseer.ability == 0 || overseer.ability > i32::MAX as u32 {
            return None;
        }
        let price = Resources {
            minerals: overseer.mineral_cost.saturating_sub(overlord.mineral_cost),
            gas: overseer.vespene_cost.saturating_sub(overlord.vespene_cost),
            supply_halves: 0,
        };
        let mut prerequisites_ready = false;
        let mut pending_count = 0u32;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        let mut enemies: Vec<(f32, f32)> = Vec::new();
        for e in world.enemies.values() {
            if e.health > 0.0 && !e.hallucination && !world.dead_units.contains(&e.tag) {
                enemies.push((e.x, e.y));
            }
        }
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            if matches!(unit.kind, 100 | 101) && complete(unit) {
                prerequisites_ready = true;
            }
            if matches!(unit.kind, OVERSEER | 1912) {
                if complete(unit) {
                    completed_tags.push(tag);
                } else {
                    pending_count = pending_count.saturating_add(1);
                }
            } else if unit.kind == OVERLORD_COCOON {
                pending_count = pending_count.saturating_add(1);
            } else if unit.kind == OVERLORD && complete(unit) {
                if unit.orders.iter().any(|o| o.ability == overseer.ability) {
                    pending_count = pending_count.saturating_add(1);
                    occupied.push(ProducerTag(tag));
                } else if unit.health >= unit.health_max * 0.75
                    && !enemies
                        .iter()
                        .any(|&(ex, ey)| (ex - unit.x).hypot(ey - unit.y) <= 10.0)
                {
                    producers.push(ProductionSlot {
                        producer: ProducerTag(tag),
                        index: 0,
                    });
                }
            }
        }
        if !prerequisites_ready {
            producers.clear();
        }
        completed_tags.sort_unstable();
        producers.sort_unstable_by_key(|slot| slot.producer.0);
        occupied.sort_unstable_by_key(|tag| tag.0);
        Some(Self {
            kind: OVERSEER,
            ability: overseer.ability,
            price,
            prerequisites_ready,
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags,
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    /// Morph a healthy, completed, out-of-immediate-danger Roach into a Ravager using the
    /// exact morph delta cost (`Ravager - Roach = 25m / 75g / 1.0 supply`).
    pub fn observe_ravager_morph(world: &World, data: &UnitData) -> Option<Self> {
        let ravager = data.units.get(&RAVAGER)?;
        let roach = data.units.get(&ROACH)?;
        if ravager.ability == 0 || ravager.ability > i32::MAX as u32 {
            return None;
        }
        let supply_delta = (ravager.food_required - roach.food_required).max(0.0);
        let price = Resources {
            minerals: ravager.mineral_cost.saturating_sub(roach.mineral_cost),
            gas: ravager.vespene_cost.saturating_sub(roach.vespene_cost),
            supply_halves: (supply_delta * 2.0).round() as u32,
        };
        let mut prerequisites_ready = false;
        let mut pending_count = 0u32;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        let mut enemies: Vec<(f32, f32)> = Vec::new();
        for e in world.enemies.values() {
            if e.health > 0.0 && !e.hallucination && !world.dead_units.contains(&e.tag) {
                enemies.push((e.x, e.y));
            }
        }
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            if unit.kind == 97 && complete(unit) {
                prerequisites_ready = true;
            }
            if unit.kind == RAVAGER {
                if complete(unit) {
                    completed_tags.push(tag);
                } else {
                    pending_count = pending_count.saturating_add(1);
                }
            } else if unit.kind == RAVAGER_COCOON {
                pending_count = pending_count.saturating_add(1);
            } else if unit.kind == ROACH && complete(unit) && !unit.is_burrowed && !unit.lifted() {
                if unit.orders.iter().any(|o| o.ability == ravager.ability) {
                    pending_count = pending_count.saturating_add(1);
                    occupied.push(ProducerTag(tag));
                } else if unit.health >= unit.health_max * 0.75
                    && !enemies
                        .iter()
                        .any(|&(ex, ey)| (ex - unit.x).hypot(ey - unit.y) <= 8.0)
                {
                    producers.push(ProductionSlot {
                        producer: ProducerTag(tag),
                        index: 0,
                    });
                }
            }
        }
        if !prerequisites_ready {
            producers.clear();
        }
        completed_tags.sort_unstable();
        producers.sort_unstable_by_key(|slot| slot.producer.0);
        occupied.sort_unstable_by_key(|tag| tag.0);
        Some(Self {
            kind: RAVAGER,
            ability: ravager.ability,
            price,
            prerequisites_ready,
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags,
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    pub fn observe_barracks_lab(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, BARRACKS_TECH_LAB, BARRACKS, WorkerRace::Terran)
    }

    /// An idle, grounded bare Barracks can attach a Reactor to double Marine output.
    pub fn observe_barracks_reactor(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, BARRACKS_REACTOR, BARRACKS, WorkerRace::Terran)
    }

    /// An idle, grounded Factory can build its own Tech Lab.
    pub fn observe_factory_lab(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, FACTORY_TECH_LAB, FACTORY, WorkerRace::Terran)
    }

    /// An idle, grounded bare Factory can attach a Reactor to double light mech output.
    pub fn observe_factory_reactor(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, FACTORY_REACTOR, FACTORY, WorkerRace::Terran)
    }

    /// An idle, grounded bare Starport can attach a Reactor to double Medivac/Viking/Liberator output.
    pub fn observe_starport_reactor(world: &World, data: &UnitData) -> Option<Self> {
        Self::observe_unit(world, data, STARPORT_REACTOR, STARPORT, WorkerRace::Terran)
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

    /// Give a new Queen to the idle hall farthest from existing Queens.
    pub fn prefer_uncovered_hall(&mut self, world: &World) {
        if self.kind != 126 || self.completed_tags.is_empty() {
            return;
        }
        let nearest = |slot: &ProductionSlot| {
            let b = &world.allies[&slot.producer.0];
            self.completed_tags
                .iter()
                .map(|tag| &world.allies[tag])
                .map(|q| (q.x - b.x).hypot(q.y - b.y))
                .min_by(f32::total_cmp)
                .unwrap_or(0.)
        };
        self.producers
            .sort_by(|a, b| nearest(b).total_cmp(&nearest(a)));
    }

    /// Observe physical slots for a known recipe. The caller must validate
    /// the unit/producer pair and any extra technology requirements.
    pub fn observe_unit(
        world: &World,
        data: &UnitData,
        kind: u32,
        producer_kind: u32,
        race: WorkerRace,
    ) -> Option<Self> {
        let target = data.units.get(&kind)?;
        let addon = addon_parent(kind);
        let is_addon = addon.is_some();
        if target.structure != is_addon || target.ability == 0 || target.ability > i32::MAX as u32 {
            return None;
        }
        if addon.is_some_and(|parent| parent != producer_kind || race != WorkerRace::Terran) {
            return None;
        }
        let price = command_price(kind, target)?;
        let tech_kind = match kind {
            COLOSSUS | DISRUPTOR => 70, // Robotics Bay
            GHOST => 26,                // Ghost Academy
            BATTLECRUISER => 30,        // Fusion Core
            HIGH_TEMPLAR => 68,         // Templar Archives
            DARK_TEMPLAR => 69,         // Dark Shrine
            SENTRY | 74 => 72,          // Cybernetics Core
            ORACLE | PHOENIX => 67,     // Stargate
            TEMPEST | CARRIER => 64,    // Fleet Beacon
            110 => 97,                  // Roach Warren
            HYDRALISK => 91,            // Hydralisk Den
            CORRUPTOR => 92,            // Spire
            INFESTOR => 94,             // Infestation Pit
            VIPER => 101,               // Hive
            ULTRALISK => 93,            // Ultralisk Cavern
            _ if race == WorkerRace::Zerg => 89,
            _ => producer_kind,
        };
        let mut tech_building_ready = false;
        let mut tech_lab_producer_ready = false;
        let mut pending_count = 0u32;
        let mut completed_tags = Vec::new();
        let mut producers = Vec::new();
        let mut occupied = Vec::new();
        for (&tag, unit) in &world.allies {
            if !alive(world, tag, unit) {
                continue;
            }
            let completed = complete(unit);
            let same_unit = unit.kind == kind
                || (kind == SIEGE_TANK && unit.kind == SIEGED_TANK)
                || (kind == HELLION && unit.kind == HELLBAT)
                || (kind == VIKING_FIGHTER && unit.kind == VIKING_ASSAULT)
                || (kind == LIBERATOR && unit.kind == LIBERATOR_AG)
                || (kind == WIDOW_MINE && unit.kind == WIDOW_MINE_BURROWED)
                || (kind == WARP_PRISM && unit.kind == WARP_PRISM_PHASING)
                || (kind == OBSERVER && unit.kind == 1911)
                || (kind == ULTRALISK && unit.kind == ULTRALISK_BURROWED)
                || (kind == INFESTOR && unit.kind == INFESTOR_BURROWED);
            if same_unit {
                if completed {
                    completed_tags.push(tag);
                } else {
                    pending_count = pending_count.saturating_add(1);
                }
            }
            if !matches!(kind, SIEGE_TANK | MARAUDER | RAVEN | CYCLONE)
                && (unit.kind == tech_kind
                    || matches!((tech_kind, unit.kind), (62, 133) | (92, 102)))
                && completed
                && !unit.flying
            {
                tech_building_ready |= race != WorkerRace::Protoss || unit.powered;
            }

            let is_producer = if kind == 126 {
                matches!(unit.kind, 86 | 100 | 101)
            } else {
                unit.kind == producer_kind
            };
            let is_egg = producer_kind == 151 && unit.kind == 103;
            if !is_producer && !is_egg {
                continue;
            }
            let queued = unit
                .orders
                .iter()
                .filter(|order| order.ability == target.ability)
                .count() as u32;
            pending_count = pending_count.saturating_add(queued);
            if !is_producer {
                continue;
            }
            let ready = completed && !unit.flying && (race != WorkerRace::Protoss || unit.powered);
            let has_required_addon = match kind {
                SIEGE_TANK | MARAUDER | GHOST | RAVEN | BATTLECRUISER | CYCLONE => {
                    has_tech_lab(world, unit)
                }
                _ if is_addon => unit.add_on_tag == 0,
                _ => true,
            };
            if matches!(
                kind,
                SIEGE_TANK | MARAUDER | GHOST | RAVEN | BATTLECRUISER | CYCLONE
            ) && ready
                && has_required_addon
            {
                tech_lab_producer_ready = true;
            }
            let producer = ProducerTag(tag);
            if unit.contaminated() || !unit.orders.is_empty() {
                occupied.push(producer);
            } else if ready && has_required_addon {
                producers.push(ProductionSlot { producer, index: 0 });
            }
        }
        let prerequisites_ready = match kind {
            SIEGE_TANK | MARAUDER | RAVEN | CYCLONE => tech_lab_producer_ready,
            GHOST | BATTLECRUISER => tech_building_ready && tech_lab_producer_ready,
            _ => tech_building_ready,
        };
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
            observed_pending: pending_count > 0,
            pending_count,
            completed_tags,
            producers,
            occupied,
            warp: None,
            claim: Claim::Producer,
        })
    }

    /// A named job may use the second slot of a completed, attached Reactor
    /// when the producer is already training the same recipe.
    pub fn with_reactor_lane(mut self, world: &World) -> Self {
        if !self.prerequisites_ready || self.addon_parent().is_some() {
            return self;
        }
        for &producer in &self.occupied {
            let Some(building) = world.allies.get(&producer.0) else {
                continue;
            };
            if !matches!(building.kind, BARRACKS | FACTORY | 28)
                || !complete(building)
                || building.flying
                || building.contaminated()
                || !matches!(building.orders.as_slice(), [order] if order.ability == self.ability)
            {
                continue;
            }
            if world
                .allies
                .get(&building.add_on_tag)
                .is_some_and(|reactor| {
                    matches!(reactor.kind, 6 | 38 | 40 | 42)
                        && alive(world, building.add_on_tag, reactor)
                        && complete(reactor)
                        && !reactor.flying
                })
            {
                self.producers.push(ProductionSlot { producer, index: 1 });
                self.claim = Claim::Slot;
            }
        }
        self
    }

    /// A ready Warp Gate takes a point target. Keep the ordinary training
    /// ability for tech lookup and use the alternate only for dispatch.
    pub(crate) fn use_warp_gates(
        &mut self,
        ability: u32,
        point: (f32, f32),
        gates: Vec<ProductionSlot>,
    ) {
        if self.prerequisites_ready && self.producers.is_empty() && !gates.is_empty() {
            self.producers = gates;
            self.warp = Some((
                ability,
                Target::Point {
                    x: point.0,
                    y: point.1,
                },
            ));
        }
    }

    pub fn kind(&self) -> u32 {
        self.kind
    }

    pub fn addon_parent(&self) -> Option<u32> {
        addon_parent(self.kind)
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

    /// Exact count of morphing cocoons/eggs, incomplete units, and queued orders of this type.
    pub fn pending_count(&self) -> u32 {
        self.pending_count
    }

    pub fn total_units(&self) -> u32 {
        self.completed_units().saturating_add(self.pending_count)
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

    pub fn retain_producers(&mut self, allowed: impl Fn(&ProductionSlot) -> bool) {
        self.producers.retain(allowed);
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

    /// Preview the same physical slot and budget used by reserve_next.
    pub fn can_reserve_next(&self, ledger: &ResourceLedger) -> bool {
        !self.observed_pending
            && !ledger.opening_combat_committed.contains(&self.kind)
            && !ledger.preview(self.purchase()).is_empty()
    }

    /// Preview the same physical slot and budget used by reserve_idle.
    pub fn can_reserve_idle(&self, ledger: &ResourceLedger) -> bool {
        !ledger.opening_combat_committed.contains(&self.kind)
            && !ledger.preview(self.purchase()).is_empty()
    }

    fn purchase(&self) -> Purchase<'_> {
        Purchase {
            price: self.price,
            count: 1,
            candidates: &self.producers,
            claim: self.claim,
            upgrade: None,
        }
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
        let order = ledger.reserve(self.purchase())?;
        let (ability, target) = self.warp.unwrap_or((self.ability, Target::None));
        Some(CombatReservation {
            order,
            kind: self.kind,
            ability,
            target,
        })
    }
}

#[derive(Debug)]
#[must_use = "settle with the combat train command's admission result"]
pub struct CombatReservation<'a> {
    order: Reservation<'a>,
    kind: u32,
    ability: u32,
    target: Target,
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
            target: self.target,
            tags: vec![self.slot().producer.0],
            queue: false,
        }
    }

    pub fn commit(self, admitted: bool) {
        if admitted {
            let ledger = self.order.settle_all();
            ledger.opening_combat_committed.insert(self.kind);
        }
    }
}

fn command_price(kind: u32, target: &UnitType) -> Option<Resources> {
    // Base75689 describes one Zergling as 25M and 0.5 supply. Match Racket's
    // pair normalization and also accept a catalog already priced per pair.
    let multiplier = match (kind == 105, target.food_required) {
        (true, 0.5) => 2,
        (true, 1.0) | (false, _) => 1,
        _ => return None,
    };
    let supply_halves = f64::from(target.food_required) * 2.0 * f64::from(multiplier);
    let minerals = target.mineral_cost.checked_mul(multiplier)?;
    let gas = target.vespene_cost.checked_mul(multiplier)?;
    let valid_supply = if addon_parent(kind).is_some() {
        supply_halves == 0.0
    } else {
        (1.0..=f64::from(u32::MAX)).contains(&supply_halves) && supply_halves.fract() == 0.0
    };
    if (minerals == 0 && gas == 0) || !valid_supply {
        return None;
    }
    Some(Resources {
        minerals,
        gas,
        supply_halves: supply_halves as u32,
    })
}

fn complete(unit: &Unit) -> bool {
    unit.progress >= COMPLETE_PROGRESS && unit.progress.is_finite()
}

/// An orphaned Tech Lab is visible but cannot research Barracks upgrades.
pub fn attached_to_barracks(world: &World, lab: u64) -> bool {
    lab != 0
        && world.allies.iter().any(|(&tag, u)| {
            u.kind == BARRACKS
                && u.add_on_tag == lab
                && alive(world, tag, u)
                && complete(u)
                && !u.flying
        })
}

pub fn has_completed_tech_lab(world: &World, producer: &Unit) -> bool {
    has_tech_lab(world, producer)
}

fn has_tech_lab(world: &World, factory: &Unit) -> bool {
    world.allies.get(&factory.add_on_tag).is_some_and(|lab| {
        matches!(lab.kind, 5 | 37 | FACTORY_TECH_LAB | 41)
            && alive(world, factory.add_on_tag, lab)
            && complete(lab)
            && !lab.flying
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
mod tests {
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
    fn zerg_support_waits_for_tech_and_excludes_eggs_from_idle_larvae() {
        for (kind, site, ability) in [(107, 91, 1345), (112, 92, 1353)] {
            let mut data = UnitData::default();
            data.units.insert(
                kind,
                UnitType {
                    ability,
                    food_required: 2.,
                    mineral_cost: 100,
                    vespene_cost: 50,
                    ..Default::default()
                },
            );
            let mut w = World::default();
            for (tag, kind) in [(1, 89), (2, 151), (3, site)] {
                w.allies.insert(tag, unit(tag, kind));
            }
            let observe = |w: &World| {
                CombatProduction::observe_unit(w, &data, kind, 151, WorkerRace::Zerg).unwrap()
            };
            w.allies.get_mut(&3).unwrap().progress = 0.9;
            assert!(observe(&w).open_slots().next().is_none());
            w.allies.get_mut(&3).unwrap().progress = 1.;
            let mut egg = unit(4, 103);
            egg.orders.push(Order {
                ability,
                ..Default::default()
            });
            w.allies.insert(4, egg);
            assert!(observe(&w).observed_pending());
            assert_eq!(
                observe(&w)
                    .open_slots()
                    .map(|s| s.producer.0)
                    .collect::<Vec<_>>(),
                [2]
            );
            if site == 92 {
                w.allies.get_mut(&3).unwrap().kind = 102;
                assert!(observe(&w).prerequisites_ready());
            }
        }
    }

    #[test]
    fn terran_addons_reserve_an_idle_bare_parent() {
        let cases = [
            (BARRACKS, BARRACKS_TECH_LAB, 421),
            (BARRACKS, 38, 422),
            (FACTORY, FACTORY_TECH_LAB, 454),
            (FACTORY, 40, 455),
            (28, 41, 487),
            (28, 42, 488),
        ];
        for (parent, addon, ability) in cases {
            let mut data = UnitData::default();
            data.units.insert(
                addon,
                UnitType {
                    ability,
                    structure: true,
                    mineral_cost: 50,
                    vespene_cost: 50,
                    ..UnitType::default()
                },
            );
            let mut world = World::default();
            world.allies.insert(1, unit(1, parent));
            world.allies.insert(
                2,
                Unit {
                    add_on_tag: 3,
                    ..unit(2, parent)
                },
            );
            world.allies.insert(3, unit(3, addon));
            let plan =
                CombatProduction::observe_unit(&world, &data, addon, parent, WorkerRace::Terran)
                    .unwrap();
            let mut ledger = ResourceLedger::new(plan.price(), plan.open_slots(), [], []);
            assert!(plan.can_reserve_next(&ledger));
            plan.reserve_next(&mut ledger).unwrap().commit(false);
            assert!(plan.can_reserve_next(&ledger));
            plan.reserve_next(&mut ledger).unwrap().commit(true);
            assert!(!plan.can_reserve_next(&ledger));
            let occupied =
                ResourceLedger::new(plan.price(), plan.open_slots(), [ProducerTag(1)], []);
            assert!(!plan.can_reserve_next(&occupied));
            assert_eq!(plan.ability(), ability);
            assert_eq!(
                plan.open_slots()
                    .map(|slot| slot.producer)
                    .collect::<Vec<_>>(),
                [ProducerTag(1)]
            );
            assert!(
                CombatProduction::observe_unit(
                    &world,
                    &data,
                    addon,
                    parent + 1,
                    WorkerRace::Terran
                )
                .is_none()
            );
        }
    }

    #[test]
    fn named_train_reserves_the_second_reactor_lane() {
        let mut data = UnitData::default();
        data.units.insert(
            53,
            UnitType {
                ability: 595,
                mineral_cost: 100,
                food_required: 2.,
                ..UnitType::default()
            },
        );
        let order = Order {
            ability: 595,
            ..Order::default()
        };
        let mut world = World::default();
        world.allies.insert(
            1,
            Unit {
                add_on_tag: 2,
                orders: vec![order],
                ..unit(1, FACTORY)
            },
        );
        world.allies.insert(2, unit(2, 40));
        let observe = |world: &World| {
            CombatProduction::observe_unit(world, &data, 53, FACTORY, WorkerRace::Terran).unwrap()
        };
        assert!(observe(&world).open_slots().next().is_none());
        let named = observe(&world).with_reactor_lane(&world);
        let mut ledger = ResourceLedger::new(
            named.price(),
            named.open_slots(),
            named.occupied_producers(),
            [],
        );
        let queued = named.reserve_idle(&mut ledger).unwrap();
        assert_eq!(queued.slot().index, 1);
        queued.commit(true);
        assert!(named.reserve_idle(&mut ledger).is_none());
        world.allies.get_mut(&1).unwrap().orders.push(order);
        assert!(
            observe(&world)
                .with_reactor_lane(&world)
                .open_slots()
                .next()
                .is_none()
        );
        world.allies.get_mut(&1).unwrap().orders.pop();
        world.allies.get_mut(&2).unwrap().progress = 0.5;
        assert!(
            observe(&world)
                .with_reactor_lane(&world)
                .open_slots()
                .next()
                .is_none()
        );
    }

    #[test]
    fn factory_orders_a_lab_then_trains_a_tank_from_the_attached_lab() {
        let lab_price = Resources {
            minerals: 50,
            gas: 25,
            supply_halves: 0,
        };
        let tank_price = Resources {
            minerals: 150,
            gas: 125,
            supply_halves: 6,
        };
        let data = UnitData {
            units: [
                (
                    FACTORY_TECH_LAB,
                    UnitType {
                        ability: 454,
                        structure: true,
                        mineral_cost: lab_price.minerals,
                        vespene_cost: lab_price.gas,
                        ..UnitType::default()
                    },
                ),
                (
                    SIEGE_TANK,
                    UnitType {
                        ability: 591,
                        mineral_cost: tank_price.minerals,
                        vespene_cost: tank_price.gas,
                        food_required: 3.0,
                        ..UnitType::default()
                    },
                ),
            ]
            .into(),
            ..UnitData::default()
        };
        let mut world = World::default();
        world.allies.insert(1, unit(1, FACTORY));
        world.allies.insert(2, unit(2, FACTORY));
        world.allies.insert(3, unit(3, FACTORY_TECH_LAB));
        world.allies.insert(4, unit(4, 40)); // Factory Reactor.
        world.allies.get_mut(&2).unwrap().add_on_tag = 4;
        let tanks = |world: &World| {
            CombatProduction::observe_support(world, &data, WorkerRace::Terran).unwrap()
        };
        let labs = |world: &World| CombatProduction::observe_factory_lab(world, &data).unwrap();
        assert_eq!(tanks(&world).open_slots().count(), 0);
        assert!(!tanks(&world).prerequisites_ready());
        let lab = labs(&world);
        assert_eq!(lab.price(), lab_price);
        assert_eq!(lab.open_slots().count(), 1);
        let mut ledger = ResourceLedger::new(lab_price, lab.open_slots(), [], []);
        let order = lab.reserve_idle(&mut ledger).unwrap();
        assert_eq!(
            order.action(),
            Action::UnitCommand {
                ability: 454,
                target: Target::None,
                tags: vec![1],
                queue: false,
            }
        );
        order.commit(true);
        assert_eq!(ledger.available(), Resources::default());
        assert!(lab.reserve_idle(&mut ledger).is_none());

        world.allies.get_mut(&1).unwrap().add_on_tag = 3;
        world.allies.get_mut(&3).unwrap().progress = 0.9;
        assert_eq!(labs(&world).open_slots().count(), 0);
        assert_eq!(tanks(&world).open_slots().count(), 0);
        world.allies.get_mut(&3).unwrap().progress = 1.0;
        world.allies.get_mut(&1).unwrap().buffs.push(36);
        let paused = tanks(&world);
        assert!(paused.prerequisites_ready());
        assert_eq!(paused.open_slots().count(), 0);
        world.allies.get_mut(&1).unwrap().buffs.clear();
        world.allies.insert(5, unit(5, SIEGED_TANK));
        let tank = tanks(&world);
        assert_eq!(tank.completed_tags(), &[5]);
        assert_eq!(tank.price(), tank_price);
        assert!(tank.prerequisites_ready());
        let mut ledger = ResourceLedger::new(tank_price, tank.open_slots(), [], []);
        let order = tank.reserve_idle(&mut ledger).unwrap();
        assert_eq!(order.slot().producer, ProducerTag(1));
        assert_eq!(tank.ability(), 591);
        world.dead_units.push(3);
        assert_eq!(tanks(&world).open_slots().count(), 0);
    }

    #[test]
    fn immortal_requires_a_powered_robotics_facility() {
        let data = UnitData {
            units: [(
                IMMORTAL,
                UnitType {
                    ability: 979,
                    mineral_cost: 275,
                    vespene_cost: 100,
                    food_required: 4.0,
                    ..UnitType::default()
                },
            )]
            .into(),
            ..UnitData::default()
        };
        let mut world = World::default();
        world.allies.insert(1, unit(1, ROBOTICS_FACILITY));
        let observe = |world: &World| {
            CombatProduction::observe_support(world, &data, WorkerRace::Protoss).unwrap()
        };
        assert_eq!(observe(&world).open_slots().count(), 0);
        world.allies.get_mut(&1).unwrap().powered = true;
        let immortal = observe(&world);
        let mut ledger = ResourceLedger::new(immortal.price(), immortal.open_slots(), [], []);
        let order = immortal.reserve_idle(&mut ledger).unwrap();
        assert_eq!(order.slot().producer, ProducerTag(1));
        assert_eq!(immortal.ability(), 979);
        assert!(CombatProduction::observe_support(&world, &data, WorkerRace::Zerg).is_none());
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
            ..UnitData::default()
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

    #[test]
    fn v27_marauder_medivac_hydralisk_and_ravager_morph_production() {
        let mut data = UnitData::default();
        for &(id, ab, m, g, food, structure) in &[
            (21u32, 321u32, 150u32, 0u32, 0.0f32, true),
            (28, 329, 150, 100, 0.0, true),
            (37, 421, 50, 25, 0.0, true),
            (51, 563, 100, 25, 2.0, false),
            (54, 620, 100, 100, 2.0, false),
            (91, 1157, 150, 100, 0.0, true),
            (97, 1165, 150, 0, 0.0, true),
            (107, 1345, 100, 50, 2.0, false),
            (110, 1351, 75, 25, 2.0, false),
            (688, 2330, 100, 100, 3.0, false),
        ] {
            data.units.insert(
                id,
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

        // Marauder requires Tech Lab on Barracks; Medivac trains from Starport.
        let mut w_t = World::default();
        let mut rax_naked = unit(1, 21);
        rax_naked.add_on_tag = 0;
        let mut rax_lab = unit(2, 21);
        rax_lab.add_on_tag = 3;
        w_t.allies.insert(1, rax_naked);
        w_t.allies.insert(2, rax_lab);
        w_t.allies.insert(3, unit(3, 37));
        w_t.allies.insert(4, unit(4, 28));
        let mar = CombatProduction::observe_marauder(&w_t, &data).unwrap();
        assert!(mar.prerequisites_ready());
        assert_eq!(mar.open_slots().count(), 1);
        let med = CombatProduction::observe_medivac(&w_t, &data).unwrap();
        assert!(med.prerequisites_ready());
        assert_eq!(med.open_slots().count(), 1);

        // Ravager morph delta cost is 25m / 75g / 1.0 supply (2 halves) and skips enemies <= 8t.
        let mut w_z = World::default();
        w_z.allies.insert(10, unit(10, 97)); // Roach Warren
        w_z.allies.insert(11, unit(11, 91)); // Hydralisk Den
        w_z.allies.insert(12, unit(12, 151)); // Larva
        let mut safe_roach = unit(13, 110);
        safe_roach.x = 5.0;
        safe_roach.health = 145.0;
        safe_roach.health_max = 145.0;
        let mut threatened_roach = unit(14, 110);
        threatened_roach.x = 20.0;
        threatened_roach.health = 145.0;
        threatened_roach.health_max = 145.0;
        let mut enemy = unit(99, 51);
        enemy.x = 24.0;
        w_z.allies.insert(13, safe_roach);
        w_z.allies.insert(14, threatened_roach);
        w_z.enemies.insert(99, enemy);
        let rav = CombatProduction::observe_ravager_morph(&w_z, &data).unwrap();
        assert_eq!(rav.price().minerals, 25);
        assert_eq!(rav.price().gas, 75);
        assert_eq!(rav.price().supply_halves, 2);
        let slots: Vec<u64> = rav.open_slots().map(|s| s.producer.0).collect();
        assert_eq!(
            slots,
            vec![13],
            "only safe non-threatened Roach should morph"
        );
        let hydra = CombatProduction::observe_hydralisk(&w_z, &data).unwrap();
        assert!(hydra.prerequisites_ready());
        assert_eq!(hydra.open_slots().count(), 1);
    }

    #[test]
    fn v28_observer_and_overseer_morph_production() {
        let mut data = UnitData::default();
        for &(id, ab, m, g, food, structure) in &[
            (71u32, 885u32, 150u32, 100u32, 0.0f32, true),
            (82, 977, 25, 75, 1.0, false),
            (100, 1216, 500, 100, 0.0, true),
            (106, 1344, 100, 0, 0.0, false),
            (129, 1448, 150, 50, 0.0, false),
        ] {
            data.units.insert(
                id,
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
        let mut wp = World::default();
        let mut robo = unit(1, 71);
        robo.powered = true;
        wp.allies.insert(1, robo);
        let obs = CombatProduction::observe_observer(&wp, &data).unwrap();
        assert!(obs.prerequisites_ready());
        assert_eq!(obs.price().minerals, 25);
        assert_eq!(obs.price().gas, 75);
        assert_eq!(obs.open_slots().count(), 1);

        let mut wz = World::default();
        wz.allies.insert(10, unit(10, 100)); // Lair
        let mut safe_ov = unit(11, 106);
        safe_ov.x = 5.0;
        safe_ov.health = 200.0;
        safe_ov.health_max = 200.0;
        let mut danger_ov = unit(12, 106);
        danger_ov.x = 25.0;
        danger_ov.health = 200.0;
        danger_ov.health_max = 200.0;
        let mut enemy = unit(99, 55);
        enemy.x = 28.0;
        wz.allies.insert(11, safe_ov);
        wz.allies.insert(12, danger_ov);
        wz.enemies.insert(99, enemy);
        let ovs = CombatProduction::observe_overseer_morph(&wz, &data).unwrap();
        assert!(ovs.prerequisites_ready());
        assert_eq!(ovs.price().minerals, 50);
        assert_eq!(ovs.price().gas, 50);
        assert_eq!(ovs.price().supply_halves, 0);
        assert_eq!(
            ovs.open_slots().map(|s| s.producer.0).collect::<Vec<_>>(),
            vec![11]
        );
    }

    #[test]
    fn v28b_colossus_and_lurker_morph_production() {
        let mut data = UnitData::default();
        for &(id, ab, m, g, food, structure) in &[
            (70u32, 892u32, 150u32, 150u32, 0.0f32, true),
            (71, 885, 150, 100, 0.0, true),
            (4, 978, 300, 200, 6.0, false),
            (107, 1345, 100, 50, 2.0, false),
            (504, 1163, 100, 150, 0.0, true),
            (502, 2332, 150, 150, 3.0, false),
        ] {
            data.units.insert(
                id,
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
        let mut wp = World::default();
        let mut robo = unit(1, 71);
        robo.powered = true;
        let mut bay = unit(2, 70);
        bay.powered = true;
        wp.allies.insert(1, robo);
        wp.allies.insert(2, bay);
        let col = CombatProduction::observe_colossus(&wp, &data).unwrap();
        assert!(col.prerequisites_ready());
        assert_eq!(col.price().minerals, 300);
        assert_eq!(col.price().gas, 200);
        assert_eq!(col.price().supply_halves, 12);
        assert_eq!(col.open_slots().count(), 1);

        let mut wz = World::default();
        wz.allies.insert(10, unit(10, 504)); // Lurker Den
        let mut safe_hydra = unit(11, 107);
        safe_hydra.x = 5.0;
        safe_hydra.health = 90.0;
        safe_hydra.health_max = 90.0;
        let mut danger_hydra = unit(12, 107);
        danger_hydra.x = 25.0;
        danger_hydra.health = 90.0;
        danger_hydra.health_max = 90.0;
        let mut enemy = unit(99, 51);
        enemy.x = 28.0;
        wz.allies.insert(11, safe_hydra);
        wz.allies.insert(12, danger_hydra);
        wz.enemies.insert(99, enemy);
        let lurk = CombatProduction::observe_lurker_morph(&wz, &data).unwrap();
        assert!(lurk.prerequisites_ready());
        assert_eq!(lurk.price().minerals, 50);
        assert_eq!(lurk.price().gas, 100);
        assert_eq!(lurk.price().supply_halves, 2);
        assert_eq!(
            lurk.open_slots().map(|s| s.producer.0).collect::<Vec<_>>(),
            vec![11]
        );
    }

    #[test]
    fn w09_pending_count_total_units_and_pro_unit_observers() {
        let mut data = UnitData::default();
        for &(id, ab, m, g, food, structure) in &[
            (21u32, 321u32, 150u32, 0u32, 0.0f32, true),
            (26, 327, 150, 50, 0.0, true),
            (27, 328, 150, 100, 0.0, true),
            (28, 329, 150, 100, 0.0, true),
            (35, 624, 150, 75, 2.0, false),
            (37, 421, 50, 25, 0.0, true),
            (50, 562, 150, 125, 2.0, false),
            (498, 614, 75, 25, 2.0, false),
            (62, 883, 150, 0, 0.0, true),
            (68, 890, 150, 200, 0.0, true),
            (71, 885, 150, 100, 0.0, true),
            (75, 919, 50, 150, 2.0, false),
            (81, 976, 250, 0, 2.0, false),
            (9, 80, 50, 25, 0.5, false),
            (92, 1158, 200, 200, 0.0, true),
            (93, 1159, 150, 200, 0.0, true),
            (96, 1162, 100, 50, 0.0, true),
            (100, 1216, 500, 100, 0.0, true),
            (101, 1218, 500, 150, 0.0, true),
            (105, 1343, 25, 0, 0.5, false),
            (106, 1344, 100, 0, 0.0, false),
            (109, 1348, 275, 200, 6.0, false),
            (112, 1353, 150, 100, 2.0, false),
            (129, 1448, 150, 50, 0.0, false),
            (499, 1354, 100, 200, 3.0, false),
        ] {
            data.units.insert(
                id,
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

        // Exact pending_count fixes the W08B 8-Overseer over-morph bug:
        // 2 parallel OverlordCocoons (128) + 1 completed Overseer (129) => total_units == 3.
        let mut wz_ov = World::default();
        wz_ov.allies.insert(1, unit(1, 100)); // Lair
        wz_ov.allies.insert(2, unit(2, 129)); // 1 completed Overseer
        wz_ov.allies.insert(3, unit(3, 128)); // cocoon 1
        wz_ov.allies.insert(4, unit(4, 128)); // cocoon 2
        wz_ov.allies.insert(5, unit(5, 106)); // idle Overlord
        let ovs = CombatProduction::observe_overseer_morph(&wz_ov, &data).unwrap();
        assert_eq!(ovs.completed_units(), 1);
        assert_eq!(ovs.pending_count(), 2);
        assert_eq!(ovs.total_units(), 3);
        assert!(ovs.observed_pending());

        // Terran W09 units: Ghost (requires GhostAcademy + Barracks TechLab), Viking, WidowMine.
        let mut wt = World::default();
        let mut rax = unit(10, 21);
        rax.add_on_tag = 11;
        wt.allies.insert(10, rax);
        wt.allies.insert(11, unit(11, 37));
        wt.allies.insert(12, unit(12, 26)); // GhostAcademy
        wt.allies.insert(13, unit(13, 27)); // Factory
        wt.allies.insert(14, unit(14, 28)); // Starport
        wt.allies.insert(15, unit(15, 34)); // VikingAssault counted with VikingFighter
        wt.allies.insert(16, unit(16, 500)); // WidowMineBurrowed counted with WidowMine
        let ghost = CombatProduction::observe_ghost(&wt, &data).unwrap();
        assert!(ghost.prerequisites_ready());
        assert_eq!(ghost.open_slots().count(), 1);
        let viking = CombatProduction::observe_viking(&wt, &data).unwrap();
        assert!(viking.prerequisites_ready());
        assert_eq!(viking.completed_units(), 1);
        let mine = CombatProduction::observe_widow_mine(&wt, &data).unwrap();
        assert!(mine.prerequisites_ready());
        assert_eq!(mine.completed_units(), 1);

        // Protoss W09 units: High Templar (powered Archive + Gateway) & Warp Prism (Phasing counts).
        let mut wp = World::default();
        for &(tag, kind) in &[(20u64, 62u32), (21, 68), (22, 71), (23, 136)] {
            let mut u = unit(tag, kind);
            u.powered = true;
            wp.allies.insert(tag, u);
        }
        let ht = CombatProduction::observe_high_templar(&wp, &data).unwrap();
        assert!(ht.prerequisites_ready());
        assert_eq!(ht.open_slots().count(), 1);
        let prism = CombatProduction::observe_warp_prism(&wp, &data).unwrap();
        assert!(prism.prerequisites_ready());
        assert_eq!(prism.completed_units(), 1);

        // Zerg W09 units: Baneling morph (delta 25/25/0), Corruptor, Viper (Hive), Ultralisk.
        let mut wz = World::default();
        wz.allies.insert(30, unit(30, 89)); // SpawningPool
        wz.allies.insert(31, unit(31, 96)); // BanelingNest
        wz.allies.insert(32, unit(32, 92)); // Spire
        wz.allies.insert(33, unit(33, 101)); // Hive
        wz.allies.insert(34, unit(34, 93)); // UltraliskCavern
        wz.allies.insert(35, unit(35, 151)); // Larva
        let mut ling = unit(36, 105);
        ling.x = 5.0;
        wz.allies.insert(36, ling);
        wz.allies.insert(37, unit(37, 8)); // BanelingCocoon
        let bane = CombatProduction::observe_baneling_morph(&wz, &data).unwrap();
        assert!(bane.prerequisites_ready());
        assert_eq!(
            bane.ability(),
            4121,
            "must use real Base75689 morph-baneling 4121, not 80"
        );
        assert_eq!(bane.price().minerals, 25);
        assert_eq!(bane.price().gas, 25);
        assert_eq!(bane.price().supply_halves, 0);
        assert_eq!(bane.pending_count(), 1);
        assert_eq!(bane.open_slots().count(), 1);
        let cor = CombatProduction::observe_corruptor(&wz, &data).unwrap();
        assert!(cor.prerequisites_ready());
        let vip = CombatProduction::observe_viper(&wz, &data).unwrap();
        assert!(vip.prerequisites_ready());
        let ult = CombatProduction::observe_ultralisk(&wz, &data).unwrap();
        assert!(ult.prerequisites_ready());
    }

    #[test]
    fn observe_nuke_arm_requires_sc2_ready_ability_710() {
        let mut data = UnitData::default();
        data.units.insert(
            NUKE_UNIT,
            UnitType {
                mineral_cost: 100,
                vespene_cost: 100,
                ..Default::default()
            },
        );
        let mut world = World::default();
        let ghost = Unit {
            tag: 1,
            kind: GHOST,
            health: 100.0,
            health_max: 100.0,
            progress: 1.0,
            ..Default::default()
        };
        let mut acad = Unit {
            tag: 2,
            kind: GHOST_ACADEMY,
            health: 1250.0,
            health_max: 1250.0,
            progress: 1.0,
            ..Default::default()
        };
        world.allies.insert(1, ghost);
        world.allies.insert(2, acad.clone());

        // Without SC2 ready-ability confirmation, observe_nuke_arm yields zero slots.
        let unprobed = CombatProduction::observe_nuke_arm(&world, &data).unwrap();
        assert_eq!(unprobed.open_slots().count(), 0);

        // Armed academy (ready list lacks 710) yields zero slots.
        acad.ready = Some(vec![16, 17]);
        world.allies.insert(2, acad.clone());
        let armed = CombatProduction::observe_nuke_arm(&world, &data).unwrap();
        assert_eq!(armed.open_slots().count(), 0);

        // Unarmed academy (ready list includes 710) exposes 1 producer slot.
        acad.ready = Some(vec![710]);
        world.allies.insert(2, acad);
        let unarmed = CombatProduction::observe_nuke_arm(&world, &data).unwrap();
        assert!(unarmed.prerequisites_ready());
        assert_eq!(unarmed.open_slots().count(), 1);
    }

    #[test]
    fn observe_lurker_morph_uses_base75689_ability_2332() {
        let mut data = UnitData::default();
        data.units.insert(
            HYDRALISK,
            UnitType {
                mineral_cost: 100,
                vespene_cost: 50,
                food_required: 2.0,
                ability: 1345,
                ..Default::default()
            },
        );
        data.units.insert(
            LURKER,
            UnitType {
                mineral_cost: 150,
                vespene_cost: 150,
                food_required: 3.0,
                ability: 2104, // data.pb generic id rejected by SC2 with code 2
                ..Default::default()
            },
        );
        let mut world = World::default();
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: LURKER_DEN,
                health: 850.0,
                health_max: 850.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: HYDRALISK,
                health: 90.0,
                health_max: 90.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let lurk = CombatProduction::observe_lurker_morph(&world, &data).unwrap();
        assert!(lurk.prerequisites_ready());
        assert_eq!(lurk.ability(), 2332);
        assert_eq!(lurk.price().minerals, 50);
        assert_eq!(lurk.price().gas, 100);
        assert_eq!(lurk.price().supply_halves, 2);
        assert_eq!(lurk.open_slots().count(), 1);
    }

    #[test]
    fn observe_baneling_morph_uses_dynamic_ability_id_from_response_data() {
        let mut data = UnitData::default();
        data.units.insert(
            ZERGLING,
            UnitType {
                mineral_cost: 25,
                vespene_cost: 0,
                food_required: 0.5,
                ability: 1343,
                ..Default::default()
            },
        );
        data.units.insert(
            BANELING,
            UnitType {
                mineral_cost: 50,
                vespene_cost: 25,
                food_required: 0.5,
                ability: 80,
                ..Default::default()
            },
        );
        let mut world = World::default();
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 96,
                health: 850.0,
                health_max: 850.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: ZERGLING,
                health: 35.0,
                health_max: 35.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Synthetic catalog without abilities falls back to 4121.
        let default_plan = CombatProduction::observe_baneling_morph(&world, &data).unwrap();
        assert_eq!(default_plan.ability(), 4121);

        // AcropolisAIE catalog maps MorphToBaneling -> 4119.
        data.abilities.insert(
            4119,
            crate::world::AbilityInfo {
                link_name: "MorphToBaneling".to_owned(),
                link_index: 0,
                available: true,
            },
        );
        let acropolis_plan = CombatProduction::observe_baneling_morph(&world, &data).unwrap();
        assert_eq!(acropolis_plan.ability(), 4119);
    }
}
