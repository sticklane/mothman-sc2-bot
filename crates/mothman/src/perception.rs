//! Spatial queries over a single current observation.

use crate::world::{Unit, UnitData, UnitType, Weapon, World};
use std::collections::HashMap;

pub const ORACLE: u32 = 495;
pub const ORACLE_WEAPON: u32 = 99;
/// SC2 BuffId::OracleStasisTrapTarget = 129 (BuffId 11 is QueenSpawnLarvaTimer; 72 is legacy Stasis).
pub const STASIS_WARD_BUFF: u32 = 129;
// SC2 exposes Pulsar Beam as a buff, even on builds with no weapon
// entry for the Oracle. The cast range matches lib/sc2-game-constants.rkt.
pub const PULSAR_RANGE: f32 = 4.;

pub fn beam_active(unit: &Unit) -> bool {
    unit.kind == ORACLE && unit.buffs.contains(&ORACLE_WEAPON)
}

/// Oracle Stasis Ward freezes units completely; SC2 rejects all unit orders with NotSupported (2).
pub fn in_stasis(unit: &Unit) -> bool {
    unit.buffs
        .iter()
        .any(|&b| matches!(b, 72 | STASIS_WARD_BUFF))
}

pub(crate) fn visible_beams(world: &World) -> impl Iterator<Item = &Unit> {
    world.enemies.values().filter(|e| {
        beam_active(e)
            && e.health > 0.
            && !e.hallucination
            && !world.dead_units.contains(&e.tag)
            && enemy_visible(world, e)
    })
}

/// Some ResponseData snapshots omit the Oracle weapon. These fallback
/// values come from the SC2 Ground weapon profile when present. Attribute
/// 1 is Light. Prefer the actual match profile and require a visible beam.
pub(crate) fn raid_weapons<'a>(unit: &Unit, kind: &'a UnitType) -> Option<&'a [Weapon]> {
    static BEAM: std::sync::LazyLock<[Weapon; 1]> = std::sync::LazyLock::new(|| {
        [Weapon {
            target_type: 1,
            damage: 15.,
            bonuses: vec![(1, 7.)],
            attacks: 1,
            range: PULSAR_RANGE,
            speed: 0.8601074,
        }]
    });
    if unit.kind == ORACLE && !beam_active(unit) {
        None
    } else if !kind.weapons.is_empty() {
        Some(&kind.weapons)
    } else if beam_active(unit) {
        Some(&BEAM[..])
    } else {
        None
    }
}

/// Upper bound in normal game seconds of equivalent sustained fire.
/// Allow one immediate shot even if the remaining beam lasts less than
/// one attack interval. The visible beam in the Persephone raid drains
/// 0.359375 energy per four loops (16 loops per normal game second).
pub(crate) fn fire_window(unit: &Unit, kind: &UnitType) -> Option<f32> {
    if !beam_active(unit) || unit.energy <= 0. {
        return None;
    }
    let [weapon] = raid_weapons(unit, kind)? else {
        return None;
    };
    Some(unit.energy / 1.4375 + weapon.speed)
}

/// Ground attacks by Carriers, Void Rays and Oracles can be missing
/// from weapon data. Count their potential here even between casts.
pub fn air_attacker(u: &Unit, data: &UnitData) -> bool {
    u.flying
        && !u.lifted()
        && data.units.get(&u.kind).is_some_and(|k| {
            !k.structure && (k.ground_range > 0. || matches!(u.kind, 79 | 80 | 495))
        })
}

pub fn ground_range(unit: &Unit, kind: &UnitType) -> f32 {
    if unit.kind != ORACLE {
        kind.ground_range
    } else if beam_active(unit) {
        PULSAR_RANGE
    } else {
        0.
    }
}

/// A live grounded town hall, including a foundation under construction.
pub fn town_hall(unit: &Unit, world: &World) -> bool {
    matches!(unit.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
        && !unit.flying
        && live_site(unit, world)
}

/// A hovering Command Center or Orbital reserves a site but cannot mine.
pub fn lifted_hall(unit: &Unit, world: &World) -> bool {
    matches!(unit.kind, 36 | 134) && unit.flying && live_site(unit, world)
}

fn live_site(unit: &Unit, world: &World) -> bool {
    unit.tag != 0
        && unit.health.is_finite()
        && unit.health > 0.
        && !unit.hallucination
        && unit.x.is_finite()
        && unit.y.is_finite()
        && !world.dead_units.contains(&unit.tag)
}

/// Distance from the center of a visible attacker to the edge of its ground weapon.
pub(crate) fn ground_reach(world: &World, data: &UnitData, attacker: &Unit) -> Option<f64> {
    if attacker.tag == 0
        || !attacker.health.is_finite()
        || attacker.health <= 0.
        || attacker.hallucination
        || !attacker.x.is_finite()
        || !attacker.y.is_finite()
        || attacker.lifted()
        || !enemy_visible(world, attacker)
        || world.dead_units.contains(&attacker.tag)
    {
        return None;
    }
    let range = ground_range(attacker, data.units.get(&attacker.kind)?);
    (range.is_finite() && range > 0.0)
        .then(|| f64::from(range) + f64::from(attacker.radius.max(0.0)))
}

/// A straight segment may leave a threat circle but must never enter one.
pub fn clears(start: (f64, f64), end: (f64, f64), enemy: (f64, f64), reach: f64) -> bool {
    let distance_sq = |a: (f64, f64), b: (f64, f64)| (a.0 - b.0).powi(2) + (a.1 - b.1).powi(2);
    let range_squared = reach * reach;
    if distance_sq(end, enemy) <= range_squared {
        return false;
    }
    let dx = end.0 - start.0;
    let dy = end.1 - start.1;
    let toward_enemy = (enemy.0 - start.0) * dx + (enemy.1 - start.1) * dy;
    if distance_sq(start, enemy) <= range_squared {
        return toward_enemy <= 0.0;
    }
    let length_squared = dx * dx + dy * dy;
    if length_squared == 0.0 {
        return true;
    }
    let t = (toward_enemy / length_squared).clamp(0.0, 1.0);
    distance_sq((start.0 + t * dx, start.1 + t * dy), enemy) > range_squared
}

/// A raw contact can outlive vision of its tile. Keep the sighting for
/// threat estimates, but do not spend a direct attack on a known fog cell.
/// Old captures without MapState still have the raw display-type check.
pub fn enemy_visible(world: &World, enemy: &Unit) -> bool {
    !matches!(world.visibility(enemy.x, enemy.y), Some(0 | 1))
}

// Mineral lines come from the nearest eight patches within the source's
// classification radius. Only workers in the local owned-base area qualify.
pub const MINERAL_RADIUS: f64 = 11.5;
pub(crate) const LOCAL_WORKER_RADIUS: f64 = 14.5;

const CELL_SIZE: f64 = 4.0;

type Cell = (i32, i32);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Units {
    Allies,
    Workers,
    Enemies,
}

#[derive(Default)]
struct Bucket<'a> {
    allies: Vec<&'a Unit>,
    enemies: Vec<&'a Unit>,
}

/// A spatial index that borrows each unit from the observation.
/// Its lifetime prevents queries against stale frame data.
pub struct FramePerception<'a> {
    pub(crate) world: &'a World,
    pub(crate) max_worker_radius: f32,
    pub(crate) max_ally_radius: f32,
    pub(crate) max_enemy_radius: f32,
    cells: HashMap<Cell, Bucket<'a>>,
}

impl<'a> FramePerception<'a> {
    pub fn new(world: &'a World) -> Self {
        let mut max_worker_radius = 0f32;
        let mut max_ally_radius = 0f32;
        let mut max_enemy_radius = 0f32;
        let mut cells = HashMap::<Cell, Bucket<'a>>::new();
        for unit in world.allies.values().filter(|unit| positioned(unit)) {
            max_ally_radius = max_ally_radius.max(unit.radius);
            if worker(unit) {
                max_worker_radius = max_worker_radius.max(unit.radius);
            }
            cells
                .entry(cell(unit.x, unit.y))
                .or_default()
                .allies
                .push(unit);
        }
        for unit in world.enemies.values().filter(|unit| positioned(unit)) {
            max_enemy_radius = max_enemy_radius.max(unit.radius);
            cells
                .entry(cell(unit.x, unit.y))
                .or_default()
                .enemies
                .push(unit);
        }
        Self {
            world,
            cells,
            max_worker_radius,
            max_ally_radius,
            max_enemy_radius,
        }
    }

    /// Query an inclusive circle around a world point, returning units by tag.
    pub fn query_radius(&self, units: Units, x: f32, y: f32, radius: f32) -> Vec<&'a Unit> {
        let mut result = Vec::new();
        self.visit_radius(units, x, y, radius, |unit, _| result.push(unit));
        result.sort_unstable_by_key(|unit| unit.tag);
        result
    }

    /// Find the closest unit within the radius, preferring the smaller tag on a tie.
    pub fn nearest(&self, units: Units, x: f32, y: f32, radius: f32) -> Option<&'a Unit> {
        self.nearest_with(units, x, y, radius, |_| true)
    }

    /// Find the closest unit that also satisfies a caller's contact rules.
    pub fn nearest_with(
        &self,
        units: Units,
        x: f32,
        y: f32,
        radius: f32,
        mut predicate: impl FnMut(&Unit) -> bool,
    ) -> Option<&'a Unit> {
        let mut best: Option<(&Unit, f64)> = None;
        self.visit_radius(units, x, y, radius, |unit, distance| {
            if predicate(unit)
                && best.is_none_or(|(other, other_distance)| {
                    distance < other_distance
                        || (distance == other_distance && unit.tag < other.tag)
                })
            {
                best = Some((unit, distance));
            }
        });
        best.map(|(unit, _)| unit)
    }

    fn visit_radius(
        &self,
        units: Units,
        x: f32,
        y: f32,
        radius: f32,
        mut visit: impl FnMut(&'a Unit, f64),
    ) {
        if !x.is_finite() || !y.is_finite() || !radius.is_finite() || radius < 0.0 {
            return;
        }
        let (x, y, radius) = (f64::from(x), f64::from(y), f64::from(radius));
        let (min_x, max_x) = (cell_axis(x - radius), cell_axis(x + radius));
        let (min_y, max_y) = (cell_axis(y - radius), cell_axis(y + radius));
        let square = radius * radius;
        let mut visit_bucket = |bucket: &Bucket<'a>| {
            let members = match units {
                Units::Allies | Units::Workers => &bucket.allies,
                Units::Enemies => &bucket.enemies,
            };
            for &unit in members {
                let dx = f64::from(unit.x) - x;
                let dy = f64::from(unit.y) - y;
                let distance = dx * dx + dy * dy;
                if distance <= square && (units != Units::Workers || worker(unit)) {
                    visit(unit, distance);
                }
            }
        };

        // A large sparse query can cross many empty cells. Visit occupied
        // buckets directly when that is cheaper than enumerating the rectangle.
        let width = (i64::from(max_x) - i64::from(min_x) + 1) as u64;
        let height = (i64::from(max_y) - i64::from(min_y) + 1) as u64;
        if width.saturating_mul(height) <= self.cells.len() as u64 {
            for ix in min_x..=max_x {
                for iy in min_y..=max_y {
                    if let Some(bucket) = self.cells.get(&(ix, iy)) {
                        visit_bucket(bucket);
                    }
                }
            }
        } else {
            for (&(ix, iy), bucket) in &self.cells {
                if (min_x..=max_x).contains(&ix) && (min_y..=max_y).contains(&iy) {
                    visit_bucket(bucket);
                }
            }
        }
    }
}

fn cell(x: f32, y: f32) -> Cell {
    (cell_axis(f64::from(x)), cell_axis(f64::from(y)))
}

fn cell_axis(coordinate: f64) -> i32 {
    (coordinate / CELL_SIZE).floor() as i32
}

fn positioned(unit: &Unit) -> bool {
    unit.x.is_finite() && unit.y.is_finite()
}

pub fn gas_structure(kind: u32) -> bool {
    matches!(kind, 20 | 61 | 88 | 1943 | 1994 | 1995)
}

// Interpret Smart as Gather only when its target is a resource.
pub(crate) fn gather(ability: u32) -> bool {
    matches!(ability, 1 | 295 | 298 | 1183 | 3666)
}

/// The same return ability delivers either gas or minerals. Only count
/// workers with the normal or rich mineral cargo buff.
pub fn returning_minerals(unit: &Unit) -> bool {
    unit.orders
        .first()
        .is_some_and(|o| matches!(o.ability, 296 | 299 | 1184 | 3667))
        && unit.buffs.iter().any(|buff| matches!(buff, 271 | 272))
}

/// Effective ground movement speed accounting for observable buffs (Stimpack),
/// researched friendly Zerg speed upgrades, and SC2 Zerg creep bonus.
pub fn effective_ground_speed(world: &World, data: &UnitData, unit: &Unit, is_ally: bool) -> f32 {
    let Some(kind) = data.units.get(&unit.kind) else {
        return 0.0;
    };
    let mut speed = kind.movement_speed;
    if speed <= 0.0 || unit.flying {
        return speed;
    }
    if unit.buffs.iter().any(|b| matches!(*b, 24 | 27)) {
        speed *= 1.50;
    }
    if is_ally {
        match unit.kind {
            110 if world.upgrades.contains(&2) => speed *= 1.3333, // Roach Glial Reconstitution
            105 if world.upgrades.contains(&66) => speed *= 1.593, // Zergling Metabolic Boost
            9 if world.upgrades.contains(&75) => speed *= 1.18,    // Baneling Centrifugal Hooks
            107 if world.upgrades.contains(&135) => speed *= 1.25, // Hydralisk Muscular Augments
            109 if world.upgrades.contains(&88) => speed *= 1.20,  // Ultralisk Anabolic Synthesis
            _ => {}
        }
    }
    if kind.race == 2 && world.on_creep(unit.x, unit.y) {
        speed *= if unit.kind == 126 { 2.667 } else { 1.30 };
    }
    speed
}

/// True when a live armed non-flying combat unit cannot outrun at least one visible
/// pursuing enemy that it can actually shoot back (e.g. off-creep Roaches at 3.15
/// being chased by Stalkers at 4.13 or stimmed Marines at 4.72). Turning to run across
/// the map in this state causes free pursuit casualties; standing and trading is strictly
/// better than dying in the back (#694, #695).
pub fn caught_by_faster_pursuer(
    world: &World,
    data: &UnitData,
    unit: &Unit,
    extra_margin: f32,
) -> bool {
    if unit.flying || worker(unit) || unit.health <= 0.0 || unit.hallucination {
        return false;
    }
    let Some(own_kind) = data.units.get(&unit.kind) else {
        return false;
    };
    if own_kind.structure || own_kind.movement_speed <= 0.0 {
        return false;
    }
    let own_speed = effective_ground_speed(world, data, unit, true);
    if own_speed <= 0.0 {
        return false;
    }
    world.enemies.values().any(|enemy| {
        if enemy.health <= 0.0
            || enemy.hallucination
            || world.dead_units.contains(&enemy.tag)
            || !enemy_visible(world, enemy)
        {
            return false;
        }
        let Some(enemy_kind) = data.units.get(&enemy.kind) else {
            return false;
        };
        if enemy_kind.structure || enemy_kind.movement_speed <= 0.0 {
            return false;
        }
        let own_range = if enemy.flying {
            own_kind.air_range
        } else {
            ground_range(unit, own_kind)
        };
        if own_range <= 0.0 {
            return false;
        }
        let enemy_range = ground_range(enemy, enemy_kind);
        if enemy_range <= 0.0 {
            return false;
        }
        let enemy_speed = effective_ground_speed(world, data, enemy, false);
        if enemy_speed <= own_speed * 1.06 {
            return false;
        }
        let engage_dist = if own_range >= 2.0 {
            (enemy_range + unit.radius + enemy.radius + extra_margin).clamp(6.5, 12.5)
        } else {
            (enemy_range + unit.radius + enemy.radius + 1.5).clamp(4.0, 6.5)
        };
        (enemy.x - unit.x).hypot(enemy.y - unit.y) <= engage_dist
    })
}

pub fn worker(unit: &Unit) -> bool {
    matches!(unit.kind, 45 | 84 | 104 | 268) && unit.health > 0.0 && !unit.hallucination
}

/// The build plan owns production. Operations can also use armed units
/// from earlier plans. Workers and Queens have separate controllers.
pub fn field_army(world: &World, data: &UnitData) -> Vec<u64> {
    let mut tags: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            u.tag != 0
                && u.progress >= 1.
                && u.health > 0.
                && !u.hallucination
                && !in_stasis(u)
                && !world.dead_units.contains(&u.tag)
                && !worker(u)
                && u.kind != 126
                && !matches!(u.kind, 12..=17)
                && data.units.get(&u.kind).is_some_and(|k| {
                    !k.structure
                        && k.food_required > 0.
                        && k.movement_speed > 0.
                        && (k.ground_range > 0. || k.air_range > 0.)
                })
        })
        .map(|u| u.tag)
        .collect();
    tags.sort_unstable();
    tags
}

/// All live, commandable non-worker combat units including 0-weapon casters,
/// Banelings, deployed Siege Tanks/Lurkers, Queens, and combat transports.
/// Used by pro-imitation policy modes without altering `field_army`.
pub fn combat_units(world: &World, data: &UnitData) -> Vec<u64> {
    let mut tags: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            u.tag != 0
                && u.progress >= 1.
                && u.health > 0.
                && !u.hallucination
                && !in_stasis(u)
                && !world.dead_units.contains(&u.tag)
                && !worker(u)
                && !matches!(
                    u.kind,
                    8 | 12
                        ..=17
                            | 85
                            | 103
                            | 106
                            | 151
                            | 268
                            | 501
                            | 687
                            | 824
                            | 830
                            | 892
                            | 1911
                            | 2588
                )
                && data.units.get(&u.kind).is_some_and(|k| {
                    !k.structure
                        && (k.food_required > 0.
                            || matches!(u.kind, 82 | 129 | 733 | 801 | 893)
                            || k.ground_range > 0.
                            || k.air_range > 0.)
                })
        })
        .map(|u| u.tag)
        .collect();
    tags.sort_unstable();
    tags
}

#[cfg(test)]
mod combat_unit_tests {
    use super::*;
    use crate::world::UnitType;

    #[test]
    fn combat_units_include_casters_and_banelings_without_altering_field_army() {
        let mut world = World::default();
        let mut data = UnitData::default();
        let add = |world: &mut World,
                   data: &mut UnitData,
                   tag: u64,
                   kind: u32,
                   food: f32,
                   speed: f32,
                   range: f32,
                   structure: bool| {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    health: 50.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
            data.units.insert(
                kind,
                UnitType {
                    food_required: food,
                    movement_speed: speed,
                    ground_range: range,
                    structure,
                    ..Default::default()
                },
            );
        };
        add(&mut world, &mut data, 1, 48, 1.0, 3.15, 5.0, false); // Marine
        add(&mut world, &mut data, 2, 499, 3.0, 4.13, 0.0, false); // Viper (0 weapon)
        add(&mut world, &mut data, 3, 9, 0.5, 3.5, 0.0, false); // Baneling (0 weapon)
        add(&mut world, &mut data, 4, 32, 3.0, 0.0, 13.0, false); // Sieged Tank (0 speed)
        add(&mut world, &mut data, 5, 126, 2.0, 1.31, 5.0, false); // Queen
        add(&mut world, &mut data, 6, 45, 1.0, 3.94, 0.2, false); // SCV (worker)
        add(&mut world, &mut data, 7, 151, 0.0, 0.0, 0.0, false); // Larva
        add(&mut world, &mut data, 8, 106, 0.0, 0.9, 0.0, false); // Overlord
        add(&mut world, &mut data, 9, 18, 0.0, 0.0, 0.0, true); // Command Center
        add(&mut world, &mut data, 10, 893, 0.0, 1.27, 0.0, false); // Overlord Transport
        add(&mut world, &mut data, 11, 17, 0.0, 3.15, 0.1, false); // ChangelingZergling
        add(&mut world, &mut data, 12, 48, 1.0, 3.15, 5.0, false); // Stasis-frozen Marine
        world
            .allies
            .get_mut(&12)
            .unwrap()
            .buffs
            .push(STASIS_WARD_BUFF);

        assert_eq!(field_army(&world, &data), vec![1]);
        assert_eq!(combat_units(&world, &data), vec![1, 2, 3, 4, 5, 10]);
        assert!(in_stasis(&world.allies[&12]));
    }

    #[test]
    fn w24_slow_ground_unit_detects_faster_pursuer_unless_on_creep_or_speed_upgraded() {
        let mut data = UnitData::default();
        data.units.insert(
            110,
            UnitType {
                race: 2,
                movement_speed: 3.15,
                ground_range: 4.0,
                food_required: 2.0,
                ..Default::default()
            },
        ); // Roach
        data.units.insert(
            74,
            UnitType {
                race: 3,
                movement_speed: 4.13,
                ground_range: 6.0,
                air_range: 6.0,
                food_required: 2.0,
                ..Default::default()
            },
        ); // Stalker
        data.units.insert(
            48,
            UnitType {
                race: 1,
                movement_speed: 3.15,
                ground_range: 5.0,
                air_range: 5.0,
                food_required: 1.0,
                ..Default::default()
            },
        ); // Marine
        data.units.insert(
            55,
            UnitType {
                race: 1,
                movement_speed: 3.85,
                ground_range: 6.0,
                food_required: 3.0,
                ..Default::default()
            },
        ); // Banshee
        data.units.insert(
            66,
            UnitType {
                race: 3,
                movement_speed: 0.0,
                ground_range: 7.0,
                structure: true,
                ..Default::default()
            },
        ); // Photon Cannon

        let roach = Unit {
            tag: 1,
            kind: 110,
            x: 10.0,
            y: 10.0,
            radius: 0.5,
            health: 100.0,
            progress: 1.0,
            ..Default::default()
        };
        let stalker = Unit {
            tag: 2,
            kind: 74,
            x: 18.0,
            y: 10.0,
            radius: 0.625,
            health: 160.0,
            progress: 1.0,
            ..Default::default()
        };
        let mut world = World::default();
        world.allies.insert(1, roach.clone());
        world.enemies.insert(2, stalker);

        // 1. Off-creep Roach (3.15) chased by Stalker (4.13) at 8.0t -> cannot outrun.
        assert!(caught_by_faster_pursuer(&world, &data, &roach, 4.0));

        // 2. With Glial Reconstitution (upgrade 2 -> 4.20), Roach outruns Stalker -> can flee.
        world.upgrades.push(2);
        assert!(!caught_by_faster_pursuer(&world, &data, &roach, 4.0));
        world.upgrades.clear();

        // 3. On creep (3.15 * 1.30 = 4.095 vs 4.13 <= 1.06x), Roach can disengage cleanly.
        world.creep_map = crate::world::CreepMap::from_pixels(32, 32, vec![1u8; 32 * 32]);
        assert!(!caught_by_faster_pursuer(&world, &data, &roach, 4.0));
        world.creep_map = None;

        // 4. Equal-speed un-stimmed Marine (3.15) does not trigger; Stimmed Marine (4.725) does.
        world.enemies.clear();
        let mut marine = Unit {
            tag: 3,
            kind: 48,
            x: 16.0,
            y: 10.0,
            radius: 0.375,
            health: 45.0,
            progress: 1.0,
            ..Default::default()
        };
        world.enemies.insert(3, marine.clone());
        assert!(!caught_by_faster_pursuer(&world, &data, &roach, 4.0));
        marine.buffs.push(27);
        world.enemies.insert(3, marine);
        assert!(caught_by_faster_pursuer(&world, &data, &roach, 4.0));

        // 5. Air unit Roach cannot shoot (Banshee) and static defense (Cannon) never block retreat.
        world.enemies.clear();
        world.enemies.insert(
            4,
            Unit {
                tag: 4,
                kind: 55,
                x: 15.0,
                y: 10.0,
                flying: true,
                health: 140.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.enemies.insert(
            5,
            Unit {
                tag: 5,
                kind: 66,
                x: 15.0,
                y: 11.0,
                health: 300.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(!caught_by_faster_pursuer(&world, &data, &roach, 4.0));
    }
}
