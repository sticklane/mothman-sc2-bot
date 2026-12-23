//! Spatial queries over a single current observation.

use crate::world::{Unit, World};
use std::collections::HashMap;

/// A raw contact can outlive vision of its tile. Keep the sighting for
/// threat estimates, but do not spend a direct attack on a known fog cell.
/// Old captures without MapState still have the raw display-type check.
pub fn enemy_visible(world: &World, enemy: &Unit) -> bool {
    !matches!(world.visibility(enemy.x, enemy.y), Some(0 | 1))
}

// Mineral lines come from the nearest eight patches within the source's
// classification radius. Only workers in the local owned-base area qualify.
pub(crate) const MINERAL_RADIUS: f64 = 11.5;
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

pub(crate) fn worker(unit: &Unit) -> bool {
    matches!(unit.kind, 45 | 84 | 104 | 268) && unit.health > 0.0 && !unit.hallucination
}
