//! Estimate income from observed harvesting assignments and planned facility load.
use crate::{economy::WorkerRace, world::World};
use serde::Serialize;

pub const IDEAL_MINERAL_LINE: u32 = 16;
const MINERALS_PER_WORKER: f64 = 58.0 / 60.0;
const OVERSATURATION_FACTOR: f64 = 0.35;
const MINERALS_PER_MULE: f64 = 210.0 / 60.0;
const GAS_PER_WORKER: f64 = 54.0 / 60.0;
pub const BASE_RESOURCE_RADIUS: f32 = 12.0;
const BUILD_COMPLETE_PROGRESS: f32 = 0.999;

#[derive(Clone, Copy, Debug, Serialize)]
pub struct Income {
    pub minerals: f64,
    pub gas: f64,
    pub mineral_workers: u32,
    pub gas_workers: u32,
    pub ready_bases: u32,
    pub active_mining_bases: u32,
    pub depleted_bases: u32,
    pub ready_geysers: u32,
    pub rich_geysers: u32,
    pub active_mules: u32,
    pub total_bases: u32,
    pub facility_drain: f64,
    pub facility_gas_drain: f64,
    pub gas_ratio: f64,
    pub mineral_ratio: f64,
    pub total_slots: u32,
    pub missing_addon_fraction: f64,
}

/// Best case for a depleted line if every committed worker mines minerals.
pub fn can_fund_cycle(workers: u32, loops: f32, cost: u32) -> bool {
    f64::from(workers) * MINERALS_PER_WORKER * f64::from(loops) >= f64::from(cost) * 22.4
}

pub fn observe(world: &World, race: WorkerRace) -> Income {
    let (town_halls, gas_structures, rich_gas) = match race {
        WorkerRace::Zerg => (&[86, 100, 101][..], [88, 1995], 1995),
        WorkerRace::Terran => (&[18, 36, 130, 132, 134][..], [20, 1943], 1943),
        WorkerRace::Protoss => (&[59][..], [61, 1994], 1994),
    };
    let units = world.allies.values().filter(|unit| {
        unit.health > 0. && !unit.hallucination && !world.dead_units.contains(&unit.tag)
    });
    let bases = units.clone().filter(|unit| town_halls.contains(&unit.kind));
    let total_bases = bases.clone().count() as u32;
    let ready_halls: Vec<_> = bases
        // Use the same finished hall as Census and the mining controller.
        .filter(|unit| unit.progress >= 1.0 && !unit.flying)
        .collect();
    let ready_bases = ready_halls.len() as u32;
    let has_neutral_minerals = world
        .neutral
        .values()
        .any(|p| p.mineral_contents > 0 && !world.dead_units.contains(&p.tag));
    let active_mining_bases = if has_neutral_minerals {
        ready_halls
            .iter()
            .filter(|hall| {
                world.neutral.values().any(|p| {
                    p.mineral_contents > 0
                        && !world.dead_units.contains(&p.tag)
                        && (hall.x - p.x).powi(2) + (hall.y - p.y).powi(2)
                            <= BASE_RESOURCE_RADIUS.powi(2)
                })
            })
            .count() as u32
    } else {
        ready_bases
    };
    let depleted_bases = ready_bases.saturating_sub(active_mining_bases);
    let mineral_workers = ready_halls
        .iter()
        .map(|unit| unit.assigned_harvesters.max(0) as u32)
        .sum::<u32>();
    let active_mules = units
        .clone()
        .filter(|unit| unit.kind == 268 && unit.progress >= BUILD_COMPLETE_PROGRESS)
        .count() as u32;

    let geysers = units
        .clone()
        .filter(|unit| gas_structures.contains(&unit.kind));
    let reports_gas = geysers.clone().any(|unit| unit.vespene_contents > 0);
    let mut ready_geysers = 0;
    let mut rich_geysers = 0;
    let mut gas_workers = 0;
    for geyser in geysers.filter(|unit| {
        unit.progress >= BUILD_COMPLETE_PROGRESS
            && (unit.vespene_contents > 0 || !reports_gas && unit.ideal_harvesters > 0)
            && ready_halls.iter().any(|hall| {
                (hall.x - unit.x).powi(2) + (hall.y - unit.y).powi(2)
                    <= BASE_RESOURCE_RADIUS.powi(2)
            })
    }) {
        ready_geysers += 1;
        rich_geysers += u32::from(geyser.kind == rich_gas);
        gas_workers += geyser.assigned_harvesters.max(0) as u32;
    }

    let ideal_mineral_workers = IDEAL_MINERAL_LINE * ready_bases.max(1);
    let physical_mineral_workers = 24 * ready_bases.max(1);
    let standard_workers = mineral_workers.min(ideal_mineral_workers);
    let oversaturated_workers = mineral_workers
        .min(physical_mineral_workers)
        .saturating_sub(ideal_mineral_workers);
    let minerals = MINERALS_PER_WORKER
        * (f64::from(standard_workers) + f64::from(oversaturated_workers) * OVERSATURATION_FACTOR)
        + MINERALS_PER_MULE * f64::from(active_mules);
    let rich_multiplier = 1.0 + f64::from(rich_geysers) / f64::from(ready_geysers.max(1));
    let gas = GAS_PER_WORKER * f64::from(gas_workers) * rich_multiplier;

    let count = |kinds: &[u32]| {
        units
            .clone()
            .filter(|unit| kinds.contains(&unit.kind))
            .count()
    };
    let (facility_drain, gas_drain, total_slots, missing_addon_fraction) = match race {
        WorkerRace::Terran => {
            let barracks = count(&[21, 46]);
            let factories = count(&[27, 43]);
            let starports = count(&[28, 44]);
            let ready = units
                .clone()
                .filter(|unit| {
                    matches!(unit.kind, 21 | 27 | 28)
                        && unit.progress >= BUILD_COMPLETE_PROGRESS
                        && !unit.flying
                })
                .count();
            let addons = count(&[37, 38, 39, 40, 41, 42]);
            (
                5.0 * barracks as f64 + 6.5 * (factories + starports) as f64,
                0.8 * barracks as f64 + 2.8 * factories as f64 + 3.6 * starports as f64,
                (barracks + factories + starports).max(1) as u32,
                ready.saturating_sub(addons) as f64 / ready.max(1) as f64,
            )
        }
        WorkerRace::Protoss => {
            let gateways = count(&[62, 133]);
            let robotics = count(&[71]);
            let stargates = count(&[67]);
            (
                5.2 * gateways as f64 + 8.0 * robotics as f64 + 7.5 * stargates as f64,
                1.5 * gateways as f64 + 3.4 * robotics as f64 + 3.8 * stargates as f64,
                (gateways + robotics + stargates).max(1) as u32,
                0.0,
            )
        }
        WorkerRace::Zerg => {
            let hatcheries = total_bases.max(1);
            // Past 5:00 when Lair/Hive tech is online, Zerg gas consumption scales with
            // Hydra/Lurker/Ravager/Baneling/Viper/Corruptor/Infestor/BroodLord production
            // instead of stalling at 4 Extractors (#458).
            let has_lair_or_hive = world.tick >= crate::local::macro_meta::MACRO_META_MIN_TICK
                && count(&[100, 101]) > 0;
            let gas_per_hatch = if has_lair_or_hive { 3.2 } else { 2.2 };
            (
                9.5 * f64::from(hatcheries),
                gas_per_hatch * f64::from(hatcheries),
                3 * hatcheries,
                0.0,
            )
        }
    };

    Income {
        minerals,
        gas,
        mineral_workers,
        gas_workers,
        ready_bases,
        active_mining_bases,
        depleted_bases,
        ready_geysers,
        rich_geysers,
        active_mules,
        total_bases,
        facility_drain,
        facility_gas_drain: gas_drain,
        gas_ratio: (gas_drain / gas.max(1.0)).clamp(0.0, 3.0),
        mineral_ratio: ((facility_drain - gas_drain) / minerals.max(2.0)).clamp(0.0, 3.0),
        total_slots,
        missing_addon_fraction,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::Unit;

    fn own(world: &mut World, kind: u32, progress: f32, assigned: i32) -> &mut Unit {
        let tag = world.allies.len() as u64 + 1;
        world.allies.entry(tag).or_insert(Unit {
            tag,
            kind,
            progress,
            assigned_harvesters: assigned,
            health: 1.0,
            ..Unit::default()
        })
    }

    fn close(actual: f64, expected: f64) {
        assert!((actual - expected).abs() < 1e-9, "{actual} != {expected}");
    }

    #[test]
    fn nearly_complete_halls_have_no_mining_capacity() {
        let mut world = World::default();
        own(&mut world, 86, 1., 13);
        own(&mut world, 86, 0.9995, 4);
        own(&mut world, 86, 1., 10).hallucination = true;
        let dead = own(&mut world, 86, 1., 14).tag;
        world.dead_units.push(dead);
        let income = observe(&world, WorkerRace::Zerg);
        assert_eq!(
            (
                income.ready_bases,
                income.total_bases,
                income.mineral_workers
            ),
            (1, 2, 13)
        );
    }

    #[test]
    fn zerg_income_uses_observed_staffing_and_counts_pending_hatches() {
        let mut world = World::default();
        own(&mut world, 100, 1.0, 26);
        own(&mut world, 86, 0.5, 2);
        own(&mut world, 88, 1.0, 3).vespene_contents = 1000;
        own(&mut world, 1995, 1.0, 3).vespene_contents = 1000;
        own(&mut world, 88, 1.0, 3).ideal_harvesters = 3;
        let remote = own(&mut world, 1995, 1.0, 3);
        remote.vespene_contents = 1000;
        remote.x = 50.0;

        let income = observe(&world, WorkerRace::Zerg);
        assert_eq!((income.ready_bases, income.total_bases), (1, 2));
        assert_eq!(
            (
                income.mineral_workers,
                income.gas_workers,
                income.ready_geysers
            ),
            (26, 6, 2)
        );
        close(income.minerals, (16.0 + 8.0 * 0.35) * 58.0 / 60.0);
        close(income.gas, 8.1);
        close(income.facility_drain, 19.0);
        close(income.gas_ratio, 4.4 / 8.1);
        close(income.mineral_ratio, 14.6 / income.minerals);
        assert_eq!(income.total_slots, 6);
    }

    #[test]
    fn terran_counts_flying_capacity_but_uses_grounded_mining_and_addon_denominator() {
        let mut world = World::default();
        own(&mut world, 132, 1.0, 14);
        own(&mut world, 134, 1.0, 12).flying = true;
        own(&mut world, 268, 1.0, 0);
        own(&mut world, 21, 1.0, 0);
        own(&mut world, 27, 1.0, 0);
        own(&mut world, 44, 1.0, 0).flying = true;
        own(&mut world, 38, 0.5, 0);

        let income = observe(&world, WorkerRace::Terran);
        assert_eq!((income.ready_bases, income.total_bases), (1, 2));
        assert_eq!(income.mineral_workers, 14);
        assert_eq!(income.total_slots, 3);
        close(income.minerals, 14.0 * 58.0 / 60.0 + 3.5);
        close(income.facility_drain, 18.0);
        close(income.gas_ratio, 3.0);
        close(income.missing_addon_fraction, 0.5);
    }

    #[test]
    fn protoss_weights_all_gate_types_and_does_not_infer_income_from_facilities() {
        let mut world = World::default();
        own(&mut world, 59, 1.0, 0);
        own(&mut world, 133, 1.0, 0);
        own(&mut world, 71, 0.5, 0);
        own(&mut world, 67, 1.0, 0);
        own(&mut world, 67, 1.0, 0).health = 0.0;

        let income = observe(&world, WorkerRace::Protoss);
        assert_eq!(income.total_slots, 3);
        close(income.minerals, 0.0);
        close(income.gas, 0.0);
        close(income.facility_drain, 20.7);
        close(income.mineral_ratio, 3.0);
        close(income.missing_addon_fraction, 0.0);
    }
}
