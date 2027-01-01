//! Rank SC2-legal Zerg tech sites around a completed outer Hatchery.
//! Creep, terrain, occupancy and the builder approach are checked by SC2.
use crate::world::{Unit, World};

type Point = (f32, f32);

const HATCHERY_CLEARANCE: f32 = 3.0;
const RESOURCE_RADIUS: f32 = 10.0;
const LAYOUT_RADIUS: f32 = 12.0;
const EGRESS_LENGTH: f32 = 7.0;
const QUEEN_DOOR_HALF: f32 = 0.5;
const QUEEN_LANE_HALF: f32 = 0.75;

pub(super) fn supports(kind: u32) -> bool {
    half_width(kind).is_some()
}

/// High-value/fragile Zerg tech structures stay tucked safely in the main base
/// (falling back to outer creep layout only when the main is full or exposed).
/// Sturdy front-flank structures (Evo 90, BaneNest 96, RoachWarren 97) still
/// prefer the staffed outer natural first when the home is safe.
pub(super) fn prefer_main(kind: u32) -> bool {
    matches!(kind, 91 | 92 | 93 | 94 | 504)
}

/// Whether `find_placement` should try the staffed outer natural Hatchery
/// before the main base for a supported Zerg tech structure.
pub(super) fn try_outer_first(kind: u32, home_exposed: bool) -> bool {
    if !supports(kind) {
        return false;
    }
    if prefer_main(kind) {
        home_exposed
    } else {
        !home_exposed
    }
}

fn half_width(kind: u32) -> Option<f32> {
    match kind {
        // Spire. Greater Spire is a morph, not a placement.
        92 => Some(1.0),
        // Evolution Chamber, Hydralisk Den, Ultralisk Cavern,
        // Infestation Pit, Baneling Nest, Roach Warren and Lurker Den.
        90 | 91 | 93 | 94 | 96 | 97 | 504 => Some(1.5),
        _ => None,
    }
}

fn point(unit: &Unit) -> Point {
    (unit.x, unit.y)
}

fn offset(a: Point, b: Point) -> Point {
    (a.0 - b.0, a.1 - b.1)
}

fn length(v: Point) -> f32 {
    v.0.hypot(v.1)
}

fn distance(a: Point, b: Point) -> f32 {
    length(offset(a, b))
}

fn direction(from: Point, to: Point) -> Option<Point> {
    let delta = offset(to, from);
    let len = length(delta);
    (len.is_finite() && len > 0.).then(|| (delta.0 / len, delta.1 / len))
}

fn alive(world: &World, unit: &Unit) -> bool {
    unit.health > 0. && !unit.hallucination && !unit.flying && !world.dead_units.contains(&unit.tag)
}

fn hatchery(world: &World, unit: &Unit) -> bool {
    matches!(unit.kind, 86 | 100 | 101) && unit.progress >= 1. && alive(world, unit)
}

#[derive(Clone, Copy)]
struct Lane {
    start: Point,
    end: Point,
    half: f32,
}

impl Lane {
    // Intersect the centerline with the candidate footprint expanded by the
    // desired lane clearance on each face. Segment endpoints are included.
    fn blocks(self, site: Point, half: f32) -> bool {
        let width = half + self.half;
        let origin = offset(self.start, site);
        let delta = offset(self.end, self.start);
        let mut enter: f32 = 0.;
        let mut leave: f32 = 1.;
        for (start, step) in [(origin.0, delta.0), (origin.1, delta.1)] {
            if step.abs() <= f32::EPSILON {
                if start.abs() >= width {
                    return false;
                }
                continue;
            }
            let near = (-width - start) / step;
            let far = (width - start) / step;
            enter = enter.max(near.min(far));
            leave = leave.min(near.max(far));
        }
        enter < leave
    }
}

fn leaves_hatchery_open(site: Point, half: f32, bases: &[&Unit]) -> bool {
    bases.iter().all(|base| {
        let (dx, dy) = offset(site, point(base));
        dx.abs().max(dy.abs()) >= HATCHERY_CLEARANCE + half
    })
}

/// Returns a ranked site from a placement-confirmed subset. Keep the caller's
/// ordinary main-base placement when the outer layout has no suitable site.
/// A zero-distance reply is ambiguous without the builder's position.
pub(super) fn rank(
    world: &World,
    kind: u32,
    hall: &Unit,
    legal: &[Point],
    paths: &[f32],
) -> Option<Point> {
    let half = half_width(kind)?;
    if legal.len() != paths.len() || !hatchery(world, hall) {
        return None;
    }
    let bases: Vec<_> = world
        .allies
        .values()
        .filter(|u| hatchery(world, u))
        .collect();
    let main = bases.iter().min_by_key(|u| u.tag)?;
    if hall.tag == main.tag || !bases.iter().any(|u| u.tag == hall.tag) {
        return None;
    }
    let home = point(hall);
    let to_front = direction(point(main), home)?;
    let front_point = (
        home.0 + EGRESS_LENGTH * to_front.0,
        home.1 + EGRESS_LENGTH * to_front.1,
    );
    // With no verified choke map, reserve connected passages to the other
    // Hatchery and out of the expansion. Soft tech goes to either flank.
    let mut lanes = vec![Lane {
        start: home,
        end: front_point,
        half: QUEEN_LANE_HALF,
    }];
    if let Some(inner) = bases
        .iter()
        .copied()
        .filter(|u| u.tag != hall.tag)
        .min_by(|a, b| {
            distance(home, point(a))
                .total_cmp(&distance(home, point(b)))
                .then(a.tag.cmp(&b.tag))
        })
    {
        lanes.push(Lane {
            start: home,
            end: point(inner),
            half: QUEEN_LANE_HALF,
        });
    }

    for base in &bases {
        let start = point(base);
        if distance(start, home) > LAYOUT_RADIUS + RESOURCE_RADIUS {
            continue;
        }
        for resource in world.neutral.values().filter(|u| {
            (u.mineral_contents > 0 || u.vespene_contents > 0)
                && distance(start, point(u)) <= RESOURCE_RADIUS
        }) {
            lanes.push(Lane {
                start,
                end: point(resource),
                half: QUEEN_LANE_HALF,
            });
        }
        // A completed Extractor replaces its neutral geyser in observations.
        for extractor in world.allies.values().filter(|u| {
            matches!(u.kind, 88 | 1995)
                && u.vespene_contents > 0
                && alive(world, u)
                && distance(start, point(u)) <= RESOURCE_RADIUS
        }) {
            lanes.push(Lane {
                start,
                end: point(extractor),
                half: QUEEN_LANE_HALF,
            });
        }
    }
    for queen in world
        .allies
        .values()
        .filter(|u| u.kind == 126 && alive(world, u) && distance(home, point(u)) <= EGRESS_LENGTH)
    {
        if let Some(target) = queen.orders.first().and_then(|order| order.point_xy())
            && distance(home, target) <= LAYOUT_RADIUS
        {
            lanes.push(Lane {
                start: point(queen),
                end: target,
                half: QUEEN_LANE_HALF,
            });
        }
    }
    let spawn: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            matches!(u.kind, 103 | 151)
                && alive(world, u)
                && distance(home, point(u)) <= EGRESS_LENGTH
        })
        .collect();
    let wall_gap = world.wall.as_ref().and_then(|wall| wall.gap);
    // Evolution Chambers and Roach Warrens can shelter the front flanks.
    // Do not move the first Pool or use a tech purchase as a choke seal.
    let front_structure = matches!(kind, 90 | 97);

    legal
        .iter()
        .copied()
        .zip(paths.iter().copied())
        .filter(|&(site, path)| {
            path.is_finite()
                && path > 0.
                && distance(home, site) <= LAYOUT_RADIUS
                && leaves_hatchery_open(site, half, &bases)
                && !lanes.iter().any(|lane| lane.blocks(site, half))
                && wall_gap.is_none_or(|gap| {
                    let (dx, dy) = offset(site, gap);
                    dx.abs().max(dy.abs()) >= half + QUEEN_DOOR_HALF
                })
                && spawn.iter().all(|unit| {
                    let (dx, dy) = offset(site, point(unit));
                    dx.abs().max(dy.abs()) >= half + unit.radius.max(QUEEN_DOOR_HALF)
                })
        })
        .min_by(|&(a, a_path), &(b, b_path)| {
            let score = |site, path| {
                let (dx, dy) = offset(site, home);
                let forward = dx * to_front.0 + dy * to_front.1;
                let side = if front_structure { -forward } else { forward };
                path + distance(site, home) + side
            };
            score(a, a_path).total_cmp(&score(b, b_path))
        })
        .map(|(site, _)| site)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::{Order, Wall};

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            health: 100.,
            progress: 1.,
            ..Default::default()
        }
    }

    fn base() -> (World, Unit) {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 86, 0., 0.));
        let natural = unit(2, 86, 25., 0.);
        world.allies.insert(2, natural.clone());
        (world, natural)
    }

    #[test]
    fn keeps_first_pool_and_main_placement_on_existing_route() {
        let (world, natural) = base();
        assert!(!supports(89));
        assert!(!supports(86));
        assert!(!supports(88));
        assert!(supports(90));
        assert_eq!(rank(&world, 89, &natural, &[(29., 5.)], &[6.]), None);
        assert_eq!(
            rank(&world, 90, &world.allies[&1], &[(5., 5.)], &[6.]),
            None
        );
    }

    #[test]
    fn respects_legal_reachable_sites_and_preserves_mining_and_queen_exit() {
        let (mut world, hall) = base();
        let mut mineral = unit(3, 341, 25., 9.);
        mineral.mineral_contents = 1_500;
        world.neutral.insert(3, mineral);
        world.wall = Some(Wall {
            gap: Some((30., -5.)),
            passage: Vec::new(),
            supply: Vec::new(),
            production: Vec::new(),
        });
        let legal = [
            (25., 6.),  // mineral lane
            (30., 0.),  // front
            (20., 0.),  // path between bases
            (30., -5.), // observed Queen door
            (25., -5.), // unreachable
            (29., 5.),  // feasible flank
        ];
        assert_eq!(
            rank(&world, 90, &hall, &legal, &[2., 2., 2., 2., 0., 9.]),
            Some((29., 5.))
        );
        assert_eq!(rank(&world, 90, &hall, &legal, &[2.]), None);
    }

    #[test]
    fn protects_larva_and_queen_orders_and_tucks_soft_tech() {
        let (mut world, hall) = base();
        world.allies.insert(3, unit(3, 151, 27., -4.));
        let mut queen = unit(4, 126, 21., 4.);
        queen.orders.push(Order::point(0, 26., 6.));
        world.allies.insert(4, queen);
        let candidates = [(28., -5.), (24., 5.), (20., -5.), (30., 5.)];
        assert_eq!(
            rank(&world, 94, &hall, &candidates, &[1., 1., 5., 5.]),
            Some((20., -5.))
        );
        assert_eq!(
            rank(&world, 90, &hall, &candidates, &[1., 1., 5., 5.]),
            Some((30., 5.))
        );
    }

    #[test]
    fn fragile_zerg_tech_prefers_main_unless_home_is_exposed() {
        // Fragile/high-value tech: HydraDen (91), Spire (92), UltraCavern (93),
        // InfestationPit (94), LurkerDen (504).
        for kind in [91, 92, 93, 94, 504] {
            assert!(supports(kind));
            assert!(prefer_main(kind));
            assert!(
                !try_outer_first(kind, false),
                "fragile tech {kind} must prefer main when safe"
            );
            assert!(
                try_outer_first(kind, true),
                "fragile tech {kind} must fall back to outer natural when main is exposed"
            );
        }
        // Sturdy front-flank/early tech keeps outer natural preference when safe.
        for kind in [90, 96, 97] {
            assert!(supports(kind));
            assert!(!prefer_main(kind));
            assert!(try_outer_first(kind, false));
            assert!(!try_outer_first(kind, true));
        }
        // First Pool (89) stays on main route always.
        assert!(!supports(89));
        assert!(!prefer_main(89));
        assert!(!try_outer_first(89, false));
        assert!(!try_outer_first(89, true));
    }
}
