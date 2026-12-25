//! Translate observed area damage into exposure windows and feasible escape routes.

use super::{
    Hazard, Point, STRIDE, clear_footprint, distance_sq, escape_with_strides, opens_hazards,
    overlapping, xy,
};
use crate::{
    actions::Target,
    perception::{town_hall, worker},
    world::{MapInfo, Unit, UnitData, World},
};
use std::collections::HashSet;

#[derive(Default)]
pub(crate) struct Warning {
    zones: Vec<Hazard>,
    strikes: Vec<Strike>,
    immediate: usize,
}

struct Strike {
    zone: Hazard,
    first: u32,
    last: u32,
}

// In 5232162 all four player-view dots appeared 316 loops before impact
// and disappeared 16 loops before it. First sight may be late in fog.
// Never wait for a predicted impact to begin an escape.
const STRIKE_LEAD: u32 = 316;
const STRIKE_TAIL: u32 = 20;

pub(crate) struct WorkerMove {
    pub(crate) tags: Vec<u64>,
    pub(crate) point: (f32, f32),
}

impl Warning {
    pub(crate) fn update(&mut self, world: &World) {
        self.zones.clear();
        let now = world.tick;
        self.strikes
            .retain(|s| now >= s.last && now - s.last <= STRIKE_TAIL);
        for effect in &world.effects {
            // Only damaging zones that affect workers. A scan, for example,
            // does not cause a loss by itself.
            if !matches!(effect.id, 1 | 7 | 8 | 9 | 11) {
                continue;
            }
            let Some(radius) = effect.ground_hazard_radius() else {
                continue;
            };
            for &(x, y) in &effect.positions {
                if !x.is_finite() || !y.is_finite() {
                    continue;
                }
                let zone = Hazard {
                    point: (x.into(), y.into()),
                    radius,
                };
                if effect.id != 7 {
                    self.zones.push(zone);
                } else if let Some(old) =
                    self.strikes.iter_mut().find(|s| s.zone.point == zone.point)
                {
                    old.last = now;
                } else {
                    self.strikes.push(Strike {
                        zone,
                        first: now,
                        last: now,
                    });
                }
            }
        }
        self.immediate = self.zones.len();
        self.zones
            .extend(self.strikes.iter().map(|s| s.zone.clone()));
    }

    /// Remaining response time after the shortest possible walk out.
    /// A blocked path can only make this estimate more urgent.
    pub(crate) fn slack(&self, world: &World, unit: &Unit, data: &UnitData) -> u32 {
        let speed = data.units.get(&unit.kind).map_or(0., |u| u.movement_speed);
        self.zones
            .iter()
            .enumerate()
            .filter_map(|(i, zone)| {
                let depth =
                    zone.radius + f64::from(unit.radius) - distance_sq(xy(unit), zone.point).sqrt();
                // A worker approaching a delayed strike has the warning time
                // left. Only subtract walking time for a worker already inside.
                if depth <= 0. && !Self::route_at_risk(world, unit, std::slice::from_ref(zone)) {
                    return None;
                }
                let remaining = i
                    .checked_sub(self.immediate)
                    .and_then(|index| self.strikes.get(index))
                    .map_or(0, |s| STRIKE_LEAD.saturating_sub(world.tick - s.first));
                if speed <= 0. {
                    return Some(0);
                }
                Some(
                    remaining
                        .saturating_sub((depth.max(0.) * 16. / f64::from(speed)).ceil() as u32),
                )
            })
            .min()
            .unwrap_or_default()
    }

    pub(crate) fn worker_orders(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        controlled: &HashSet<u64>,
    ) -> Vec<WorkerMove> {
        if !self.active() {
            return Vec::new();
        }
        let mut workers: Vec<_> = controlled
            .iter()
            .filter(|&&tag| self.needs_escape(world, &world.allies[&tag]))
            .copied()
            .collect();
        workers.sort_unstable();
        let mut moves: Vec<(Point, Vec<u64>)> = Vec::new();
        for &tag in &workers {
            let unit = &world.allies[&tag];
            let Some(point) = self.destination(world, data, map, unit) else {
                continue;
            };
            // Nearby workers can share one event when their paths are clear.
            if let Some((_, tags)) = moves.iter_mut().find(|(shared, _)| {
                distance_sq(point, *shared) <= STRIDE.powi(2)
                    && self.can_share(world, data, map, unit, *shared)
            }) {
                tags.push(tag);
            } else {
                moves.push((point, vec![tag]));
            }
        }
        moves
            .into_iter()
            .map(|((x, y), tags)| WorkerMove {
                tags,
                point: (x as f32, y as f32),
            })
            .collect()
    }

    pub(crate) fn active(&self) -> bool {
        !self.zones.is_empty()
    }

    pub(crate) fn exposed(&self, unit: &Unit) -> bool {
        overlapping(unit, &self.zones)
    }

    pub(crate) fn needs_escape(&self, world: &World, unit: &Unit) -> bool {
        self.active()
            && worker(unit)
            && unit.x.is_finite()
            && unit.y.is_finite()
            && (self.exposed(unit) || Self::route_at_risk(world, unit, &self.zones))
    }

    fn route_at_risk(world: &World, unit: &Unit, zones: &[Hazard]) -> bool {
        let mut from = xy(unit);
        for order in &unit.orders {
            let end = match (order.point, order.target) {
                (Some((x, y)), _) => Some((x.into(), y.into())),
                (None, 0) if matches!(order.ability, 296 | 299 | 1184 | 3667) => {
                    Self::deposit(world, unit, from)
                }
                (None, 0) => None,
                (None, tag) => Self::destination_of(world, unit, from, Target::Unit(tag)),
            };
            let Some(end) = end else { continue };
            if end != from && !opens_hazards(from, end, unit, zones) {
                return true;
            }
            from = end;
        }
        false
    }

    // A gather order also commits the worker to returning cargo. Use the
    // near edge of the deposit building, since its center is unreachable.
    fn drop_off(from: Point, hall: &Unit, unit: &Unit) -> Point {
        let center = xy(hall);
        let radius = f64::from(hall.radius + unit.radius);
        if distance_sq(from, center) <= radius * radius {
            return from;
        }
        super::step(center, super::direction(center, from), radius)
    }

    pub(crate) fn unsafe_return(&self, world: &World, unit: &Unit, target: Target) -> bool {
        let Target::Unit(tag) = target else {
            return false;
        };
        let Some(patch) = world.neutral.get(&tag).filter(|p| p.mineral_contents > 0) else {
            return false;
        };
        let from = xy(patch);
        Self::deposit(world, unit, from)
            .is_some_and(|end| end != from && !opens_hazards(from, end, unit, &self.zones))
    }

    fn deposit(world: &World, unit: &Unit, from: Point) -> Option<Point> {
        let distance = |hall: &Unit| distance_sq(xy(hall), from);
        world
            .allies
            .values()
            .filter(|u| town_hall(u, world) && u.progress >= 1.)
            .min_by(|a, b| distance(a).total_cmp(&distance(b)).then(a.tag.cmp(&b.tag)))
            .map(|hall| Self::drop_off(from, hall, unit))
    }

    fn destination_of(world: &World, unit: &Unit, from: Point, target: Target) -> Option<Point> {
        let point = match target {
            Target::Point { x, y } => Some((x.into(), y.into())),
            Target::Unit(tag) => world
                .allies
                .get(&tag)
                .or_else(|| world.neutral.get(&tag))
                .or_else(|| world.enemies.get(&tag))
                .map(|dest| {
                    if town_hall(dest, world) {
                        Self::drop_off(from, dest, unit)
                    } else {
                        xy(dest)
                    }
                }),
            Target::None => None,
        };
        point.filter(|&(x, y)| x.is_finite() && y.is_finite())
    }

    // A short escape around terrain may need several strides. Don't cancel
    // the accepted first step solely because it still ends inside the zone.
    pub(crate) fn advancing(&self, unit: &Unit, target: Target) -> bool {
        let Target::Point { x, y } = target else {
            return false;
        };
        let end = (f64::from(x), f64::from(y));
        distance_sq(xy(unit), end) > f64::from(unit.radius).powi(2)
            && opens_hazards(xy(unit), end, unit, &self.zones)
    }

    pub(crate) fn unsafe_target(&self, world: &World, unit: &Unit, target: Target) -> bool {
        if !self.active() || !worker(unit) {
            return false;
        }
        Self::destination_of(world, unit, xy(unit), target).is_some_and(|point| {
            let start = xy(unit);
            // A nearby resource outside the blast can still pull a worker
            // through the dot. A stationary target needs no route test.
            !self.clear_at(unit, point)
                || (point != start && !opens_hazards(start, point, unit, &self.zones))
        })
    }

    fn destination(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        unit: &Unit,
    ) -> Option<Point> {
        let start = xy(unit);
        let depth = self
            .zones
            .iter()
            .map(|hazard| {
                hazard.radius + f64::from(unit.radius) - distance_sq(start, hazard.point).sqrt()
            })
            .fold(0.0, f64::max);
        let stride = depth + STRIDE;
        escape_with_strides(
            world,
            data,
            map,
            unit,
            &self.zones,
            &[stride, STRIDE],
            unit.orders.len() == 1,
        )
    }

    fn can_share(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        unit: &Unit,
        point: Point,
    ) -> bool {
        self.clear_at(unit, point)
            && clear_footprint(world, data, point)
            && map.walkable(xy(unit), point)
            && opens_hazards(xy(unit), point, unit, &self.zones)
    }

    fn clear_at(&self, unit: &Unit, point: Point) -> bool {
        self.zones.iter().all(|hazard| {
            distance_sq(point, hazard.point) >= (hazard.radius + f64::from(unit.radius)).powi(2)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::{Effect, Order};

    fn map() -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([255; 32]);
        MapInfo::decode(&raw).unwrap()
    }

    fn worker_at(tag: u64, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind: 104,
            x,
            y,
            radius: 0.375,
            health: 40.,
            ..Unit::default()
        }
    }

    fn world() -> World {
        World {
            effects: vec![Effect {
                id: 7,
                positions: vec![(5., 8.)],
                ..Effect::default()
            }],
            ..World::default()
        }
    }

    #[test]
    fn groups_nearby_workers_on_a_walkable_escape_and_keeps_the_move() {
        let mut world = world();
        world.allies.insert(1, worker_at(1, 11., 8.));
        world.allies.insert(2, worker_at(2, 11.2, 8.));
        world.allies.insert(3, worker_at(3, 15., 8.));
        let mut warning = Warning::default();
        warning.update(&world);
        let controlled = HashSet::from([1, 2, 3]);
        let map = map();
        let data = UnitData::default();
        let orders = warning.worker_orders(&world, &data, &map, &controlled);
        let [order] = orders.as_slice() else {
            panic!("expected one shared move");
        };
        assert_eq!(order.tags, [1, 2]);
        let (x, y) = order.point;
        assert!((x - 5.).hypot(y - 8.) > 8.375);
        for tag in [1, 2] {
            world.allies.get_mut(&tag).unwrap().orders = vec![Order {
                ability: 16,
                point: Some(order.point),
                ..Order::default()
            }];
        }
        assert!(
            warning
                .worker_orders(&world, &data, &map, &controlled)
                .is_empty()
        );
    }

    #[test]
    fn rejects_a_route_back_through_the_dot_while_effect_is_reported() {
        let mut world = world();
        let mut worker = worker_at(1, 15., 15.);
        world.neutral.insert(2, worker_at(2, 1., 1.));
        let patch = Target::Unit(2);
        let mut warning = Warning::default();
        warning.update(&world);
        assert!(!warning.needs_escape(&world, &worker));
        assert!(warning.unsafe_target(&world, &worker, patch));
        assert!(!warning.unsafe_target(&world, &worker, Target::Unit(99)));
        worker.orders.push(Order {
            ability: 3666,
            target: 2,
            point: None,
        });
        assert!(warning.needs_escape(&world, &worker));
        world.effects[0].id = 6;
        let mut warning = Warning::default();
        warning.update(&world);
        assert!(!warning.needs_escape(&world, &worker));
        assert!(!warning.unsafe_target(&world, &worker, patch));
    }

    #[test]
    fn slack_accounts_for_distance_elapsed_time_and_overlapping_immediate_damage() {
        let mut world = world();
        let mut data = UnitData::default();
        data.units.insert(
            104,
            crate::world::UnitType {
                movement_speed: 4.,
                ..Default::default()
            },
        );
        let mut warning = Warning::default();
        let unit = worker_at(1, 5., 8.);
        warning.update(&world);
        let initial = warning.slack(&world, &unit, &data);
        assert_eq!(initial, STRIKE_LEAD - 34);
        for tick in [16, 32, 48] {
            world.tick = tick;
            warning.update(&world);
            assert_eq!(warning.slack(&world, &unit, &data), initial - tick);
        }
        for id in [1, 8, 9, 11] {
            world.effects.truncate(1);
            world.effects.push(Effect {
                id,
                positions: vec![(5., 8.)],
                ..Default::default()
            });
            warning.update(&world);
            assert_eq!(warning.slack(&world, &unit, &data), 0);
        }
        world.effects[1].alliance = 1;
        world.effects[1].id = 9;
        warning.update(&world);
        assert_eq!(warning.slack(&world, &unit, &data), initial - 48);
    }

    #[test]
    fn safe_patch_can_have_a_dangerous_cargo_route() {
        let mut world = world();
        world.effects[0].id = 1;
        let mut warning = Warning::default();
        warning.update(&world);
        let unit = worker_at(1, 12., 8.);
        world.neutral.insert(
            2,
            Unit {
                mineral_contents: 100,
                ..worker_at(2, 10., 8.)
            },
        );
        world.allies.insert(
            3,
            Unit {
                kind: 18,
                progress: 1.,
                radius: 2.5,
                ..worker_at(3, 1., 8.)
            },
        );
        let patch = Target::Unit(2);
        assert!(!warning.unsafe_target(&world, &unit, patch));
        assert!(warning.unsafe_return(&world, &unit, patch));
        let mut loaded = unit.clone();
        loaded.orders.push(Order {
            ability: 3667,
            ..Default::default()
        });
        assert!(warning.needs_escape(&world, &loaded));
        world.allies.get_mut(&3).unwrap().x = 7.;
        assert!(!warning.needs_escape(&world, &loaded));
        assert!(!warning.unsafe_return(&world, &unit, patch));
        assert!(!warning.unsafe_target(&world, &unit, Target::Unit(3)));
    }

    #[test]
    fn observed_route_uses_only_the_deadline_it_crosses() {
        let mut world = world();
        let mut data = UnitData::default();
        data.units.insert(
            104,
            crate::world::UnitType {
                movement_speed: 4.,
                ..Default::default()
            },
        );
        let mut warning = Warning::default();
        let mut unit = worker_at(1, 15., 8.);
        unit.orders.push(Order {
            ability: 16,
            point: Some((4., 8.)),
            ..Default::default()
        });
        world.effects.push(Effect {
            id: 1,
            positions: vec![(15., 14.)],
            ..Default::default()
        });
        warning.update(&world);
        assert!(warning.needs_escape(&world, &unit));
        assert_eq!(warning.slack(&world, &unit, &data), STRIKE_LEAD);
        world.tick = 12;
        warning.update(&world);
        assert_eq!(warning.slack(&world, &unit, &data), STRIKE_LEAD - 12);
        world.effects[1].positions = vec![(10., 8.)];
        warning.update(&world);
        assert_eq!(warning.slack(&world, &unit, &data), 0);
    }

    #[test]
    fn a_short_escape_can_continue_until_arrival_or_a_new_threat() {
        let mut world = world();
        let mut warning = Warning::default();
        warning.update(&world);
        let unit = worker_at(1, 8., 8.);
        let waypoint = Target::Point { x: 10., y: 8. };
        assert!(warning.unsafe_target(&world, &unit, waypoint));
        assert!(warning.advancing(&unit, waypoint));
        assert!(!warning.advancing(&worker_at(1, 10., 8.), waypoint));
        world.effects.push(Effect {
            id: 11,
            positions: vec![(11., 8.)],
            ..Default::default()
        });
        warning.update(&world);
        assert!(!warning.advancing(&unit, waypoint));
    }
}
