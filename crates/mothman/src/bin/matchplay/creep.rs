//! Place directional creep using observed ability and placement results.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    defense::pro_policy::{QUEEN_TUMOR_ABILITY, SPREAD_TUMOR_ABILITY},
    local::{building, income::BASE_RESOURCE_RADIUS},
    scheduler::Candidate,
    transport::game::LocalGame,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    num::NonZeroU32,
};

type Point = (f32, f32);
type Tile = (i32, i32);

const QUEEN: u32 = 126;
const MATURE_TUMOR: u32 = 137;
const INJECT_TIMER: u32 = 11;
const QUEEN_TUMOR: u32 = QUEEN_TUMOR_ABILITY;
const SPREAD_TUMOR: u32 = SPREAD_TUMOR_ABILITY;
const TUMOR_ENERGY: f32 = 25.;
const INJECT_RESERVE: f32 = 25.;
// Limit the walk to an opportunistic Queen cast.
const QUEEN_REACH: f32 = 6.5;
const TUMOR_REACH: f32 = 9.;
// Strict 1-tile safety margin outside 5x5 expansion footprints (half 2.5 + tumor 0.5 + 1.0)
// so own Creep Tumors never self-block future Hatcheries even under half-tile rounding (#701).
const HALL_AND_TUMOR_HALF_WIDTHS: f32 = 4.;
const REJECT_BACKOFF_LOOPS: u32 = 112;

#[derive(Default)]
pub(super) struct Creep {
    lines: Option<Vec<Point>>,
    // The scheduler may decline an offer. Give a different tile a chance
    // instead of repeating the same order or assuming a proposal succeeded.
    offered: BTreeSet<(u64, Tile)>,
    // Per-caster cooldown after CouldntReachTarget (208) so a blocked Queen
    // does not hammer adjacent unreachable tiles behind minerals/cliffs (#694).
    backoff_until: BTreeMap<u64, u32>,
}

fn point(unit: &Unit) -> Point {
    (unit.x, unit.y)
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn alive(world: &World, unit: &Unit) -> bool {
    unit.tag != 0
        && unit.health > 0.
        && !unit.hallucination
        && !unit.flying
        && !world.dead_units.contains(&unit.tag)
}

fn hostile_ground_near(world: &World, data: &UnitData, site: Point, margin: f32) -> bool {
    world.enemies.values().any(|unit| {
        unit.health > 0.
            && !unit.hallucination
            && !world.dead_units.contains(&unit.tag)
            && !matches!(world.visibility(unit.x, unit.y), Some(0 | 1))
            && data.units.get(&unit.kind).is_some_and(|kind| {
                let range = mothman::perception::ground_range(unit, kind);
                range > 0. && distance(point(unit), site) <= range + unit.radius + margin
            })
    })
}

/// Keep at least 1 dedicated home Queen focused on injecting an unbuffed completed Hatchery
/// before walking away to drop a Creep Tumor (#791).
fn sole_queen_for_unbuffed_hatchery(world: &World, queen: &Unit) -> bool {
    world.allies.values().any(|hall| {
        matches!(hall.kind, 86 | 100 | 101)
            && alive(world, hall)
            && hall.progress >= 1.0
            && !hall.buffs.contains(&INJECT_TIMER)
            && distance(point(queen), point(hall)) <= BASE_RESOURCE_RADIUS
            && world
                .allies
                .values()
                .filter(|other| {
                    other.kind == QUEEN
                        && alive(world, other)
                        && other.progress >= 1.0
                        && distance(point(other), point(hall)) <= BASE_RESOURCE_RADIUS
                })
                .count()
                <= 1
    })
}

fn ability(world: &World, data: &UnitData, unit: &Unit, threatened: bool) -> Option<u32> {
    if !alive(world, unit) || unit.progress < 1. || !unit.orders.is_empty() {
        return None;
    }
    match unit.kind {
        MATURE_TUMOR => Some(SPREAD_TUMOR),
        QUEEN
            if !threatened
                && unit.energy >= TUMOR_ENERGY + INJECT_RESERVE
                && !sole_queen_for_unbuffed_hatchery(world, unit)
                && !hostile_ground_near(world, data, point(unit), BASE_RESOURCE_RADIUS) =>
        {
            Some(QUEEN_TUMOR)
        }
        _ => None,
    }
}

// SC2 may approve a tumor placement even when another unit blocks
// the Queen's approach. A mature tumor spreads without walking.
fn clears_expansion_pad(site: Point, hall_center: Point) -> bool {
    (site.0 - hall_center.0).abs() >= HALL_AND_TUMOR_HALF_WIDTHS
        || (site.1 - hall_center.1).abs() >= HALL_AND_TUMOR_HALF_WIDTHS
}

fn blocks_tile(unit: &Unit, site: Point) -> bool {
    (unit.x - site.0).abs().max((unit.y - site.1).abs()) < unit.radius + 0.5
}

fn neutral_obstacle(unit: &Unit) -> bool {
    unit.health > 0. || unit.mineral_contents > 0 || unit.vespene_contents > 0
}

// Verify the Queen has a clear walkable corridor to `site` without crossing a
// cliff jump, unpathable gap, mineral/geyser wall, or friendly structure so
// QUEEN_TUMOR_ABILITY (1694) does not fail with CouldntReachTarget (208).
fn walkable_queen_approach(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    site: Point,
) -> bool {
    if !map.buildable_or_pathable(site.0, site.1) {
        return false;
    }
    if world
        .neutral
        .values()
        .any(|n| neutral_obstacle(n) && blocks_tile(n, site))
        || world.enemies.values().any(|e| {
            e.health > 0. && !e.flying && !world.dead_units.contains(&e.tag) && blocks_tile(e, site)
        })
    {
        return false;
    }
    let origin = point(unit);
    let dist = distance(origin, site);
    let steps = (dist / 0.5).ceil().max(1.0) as u32;
    let mut prev_elev = map.elevation(origin.0, origin.1);
    for i in 1..=steps {
        let t = i as f32 / steps as f32;
        let sx = origin.0 + (site.0 - origin.0) * t;
        let sy = origin.1 + (site.1 - origin.1) * t;
        if !map.pathable(sx, sy) {
            return false;
        }
        if let (Some(pe), Some(ce)) = (prev_elev, map.elevation(sx, sy)) {
            if pe.abs_diff(ce) > 12 {
                return false;
            }
            prev_elev = Some(ce);
        }
        if world
            .neutral
            .values()
            .any(|n| neutral_obstacle(n) && distance(point(n), (sx, sy)) < n.radius.max(0.5) + 0.35)
        {
            return false;
        }
        if world.allies.values().any(|other| {
            other.tag != unit.tag
                && alive(world, other)
                && data.units.get(&other.kind).is_some_and(|k| k.structure)
                && distance(point(other), (sx, sy)) < other.radius.max(0.5) + 0.35
        }) {
            return false;
        }
    }
    true
}

fn candidates(origin: Point, goal: Point, reach: f32) -> Vec<(Tile, Point)> {
    let radius = reach.ceil() as i32;
    let (x, y) = (origin.0.floor() as i32, origin.1.floor() as i32);
    let mut points = Vec::new();
    for dx in -radius..=radius {
        for dy in -radius..=radius {
            let tile = (x + dx, y + dy);
            let center = (tile.0 as f32 + 0.5, tile.1 as f32 + 0.5);
            if distance(origin, center) <= reach && distance(center, goal) < distance(origin, goal)
            {
                points.push((tile, center));
            }
        }
    }
    points.sort_by(|a, b| {
        distance(a.1, goal)
            .total_cmp(&distance(b.1, goal))
            .then(a.0.cmp(&b.0))
    });
    points
}

impl Creep {
    pub(super) fn rejected(&mut self, tick: u32, action: &Action) {
        if let Action::UnitCommand {
            tags,
            ability,
            target,
            ..
        } = action
            && matches!(*ability, QUEEN_TUMOR | SPREAD_TUMOR)
        {
            let until = tick.saturating_add(REJECT_BACKOFF_LOOPS);
            for &tag in tags {
                self.backoff_until.insert(tag, until);
                if let Target::Point { x, y } = *target {
                    self.offered
                        .insert((tag, (x.floor() as i32, y.floor() as i32)));
                }
            }
        }
    }

    pub(super) fn propose(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        threatened: bool,
        external: &mut Vec<Candidate>,
    ) -> Result<(), Box<dyn Error>> {
        let Some(home) = building::home_hall(world) else {
            return Ok(());
        };
        self.offered
            .retain(|(tag, _)| world.allies.contains_key(tag));
        self.backoff_until
            .retain(|tag, until| world.tick < *until && world.allies.contains_key(tag));
        let claimed: BTreeSet<_> = external
            .iter()
            .flat_map(|order| order.tags.iter())
            .copied()
            .collect();
        let mut actors: Vec<_> = world
            .allies
            .values()
            .filter(|unit| {
                !claimed.contains(&unit.tag)
                    && self
                        .backoff_until
                        .get(&unit.tag)
                        .is_none_or(|&until| world.tick >= until)
            })
            .filter_map(|unit| {
                ability(world, data, unit, threatened).map(|ability| (unit, ability))
            })
            .collect();
        if actors.is_empty() {
            return Ok(());
        }
        let lines = self
            .lines
            .get_or_insert_with(|| building::starting_resource_lines(world, data));
        let halls: Vec<_> = world
            .allies
            .values()
            .filter(|u| building::town_hall(u, world))
            .collect();
        let goal = lines
            .iter()
            .copied()
            .find(|&line| {
                halls
                    .iter()
                    .all(|hall| distance(point(hall), line) > BASE_RESOURCE_RADIUS)
            })
            .or_else(|| {
                map.start_locations
                    .iter()
                    .copied()
                    .max_by(|&a, &b| distance(point(home), a).total_cmp(&distance(point(home), b)))
            });
        let Some(goal) = goal else { return Ok(()) };
        // Propagate existing creep before using Queen energy.
        actors.sort_by(|(a, ab), (b, bb)| {
            bb.cmp(ab)
                .then_with(|| distance(point(a), goal).total_cmp(&distance(point(b), goal)))
                .then(a.tag.cmp(&b.tag))
        });
        let tags: Vec<_> = actors.iter().map(|(unit, _)| unit.tag).collect();
        let available = game.available_abilities(&tags, false)?;
        for (unit, cast) in actors {
            if !available
                .get(&unit.tag)
                .is_some_and(|ids| ids.contains(&cast))
            {
                continue;
            }
            let reach = if cast == SPREAD_TUMOR {
                TUMOR_REACH
            } else {
                QUEEN_REACH
            };
            let sites: Vec<_> = candidates(point(unit), goal, reach)
                .into_iter()
                .filter(|&(tile, (x, y))| {
                    !self.offered.contains(&(unit.tag, tile))
                        && map.pathable(x, y)
                        && (cast != QUEEN_TUMOR
                            || walkable_queen_approach(world, data, map, unit, (x, y)))
                        && !matches!(world.visibility(x, y), Some(0 | 1))
                        && !hostile_ground_near(world, data, (x, y), 0.)
                        && lines
                            .iter()
                            .all(|&hall_center| clears_expansion_pad((x, y), hall_center))
                        && !world.allies.values().any(|other| {
                            alive(world, other)
                                && ((matches!(other.kind, 87 | 137 | 138)
                                    && distance((x, y), point(other)) < reach / 2.)
                                    || (cast == QUEEN_TUMOR
                                        && other.tag != unit.tag
                                        && blocks_tile(other, (x, y))))
                        })
                })
                .collect();
            let points: Vec<_> = sites.iter().map(|&(_, point)| point).collect();
            let legal = game.placements(cast, unit.tag, &points)?;
            if let Some(((tile, (x, y)), _)) =
                sites.into_iter().zip(legal).find(|&(_, valid)| valid)
            {
                self.offered.insert((unit.tag, tile));
                external.push(Candidate {
                    source: 3,
                    intent: Intent::Routine,
                    ability: cast,
                    target: Target::Point { x, y },
                    tags: vec![unit.tag],
                    value: 1,
                    events: NonZeroU32::MIN,
                });
                break;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_queen_can_block_an_adjacent_tumor_tile() {
        let unit = Unit {
            x: 2.75,
            y: 3.28,
            radius: 0.75,
            ..Default::default()
        };
        assert!(blocks_tile(&unit, (2.5, 2.5)));
        assert!(!blocks_tile(&unit, (2.5, 1.5)));
    }

    #[test]
    fn queens_preserve_an_inject_and_tumors_require_maturity() {
        let world = World::default();
        let data = UnitData::default();
        let mut unit = Unit {
            tag: 1,
            kind: QUEEN,
            energy: 49.,
            health: 100.,
            progress: 1.,
            ..Default::default()
        };
        assert_eq!(ability(&world, &data, &unit, false), None);
        unit.energy = 50.;
        assert_eq!(ability(&world, &data, &unit, false), Some(QUEEN_TUMOR));
        assert_eq!(ability(&world, &data, &unit, true), None);
        unit.kind = MATURE_TUMOR;
        unit.progress = 0.5;
        assert_eq!(ability(&world, &data, &unit, false), None);
        unit.progress = 1.;
        assert_eq!(ability(&world, &data, &unit, false), Some(SPREAD_TUMOR));
    }

    #[test]
    fn directional_tiles_move_forward_without_requiring_a_walk() {
        let origin = (2., 3.);
        let goal = (25., 3.);
        let points = candidates(origin, goal, QUEEN_REACH);
        assert!(!points.is_empty());
        assert!(
            points
                .iter()
                .all(|&(_, p)| distance(origin, p) <= QUEEN_REACH
                    && distance(p, goal) < distance(origin, goal))
        );
        assert!(
            points
                .windows(2)
                .all(|pair| distance(pair[0].1, goal) <= distance(pair[1].1, goal))
        );
    }

    #[test]
    fn w24_queen_approach_rejects_unpathable_gap_and_mineral_wall_and_sets_208_backoff() {
        // 16x16 map with an unpathable vertical cliff strip at x == 6 (bit 6 cleared in each row).
        let mut pixels = vec![0xffu8; 32];
        for row in 0..16 {
            pixels[row * 2] &= !(1u8 << 1); // MSB-first bit 6 in 16-wide row -> col 6
        }
        let mut bytes = vec![
            0x4a, 0x2e, 0x22, 0x2c, 0x12, 0x2a, 8, 1, 0x12, 4, 8, 16, 16, 16, 0x1a, 32,
        ];
        bytes.extend_from_slice(&pixels);
        let map = MapInfo::decode(&bytes).unwrap();
        let data = UnitData::default();
        let mut world = World::default();
        let queen = Unit {
            tag: 7,
            kind: QUEEN,
            x: 3.5,
            y: 8.5,
            radius: 0.875,
            health: 175.,
            progress: 1.,
            ..Default::default()
        };
        world.allies.insert(7, queen.clone());

        // Clear tile on same side of cliff passes.
        assert!(walkable_queen_approach(
            &world,
            &data,
            &map,
            &queen,
            (5.5, 8.5)
        ));
        // Tile across unpathable cliff strip at x=6 is rejected even though (8.5, 8.5) is pathable.
        assert!(map.pathable(8.5, 8.5));
        assert!(!walkable_queen_approach(
            &world,
            &data,
            &map,
            &queen,
            (8.5, 8.5)
        ));

        // Neutral mineral blocking the corridor between Queen (3.5, 8.5) and (3.5, 12.5) rejects.
        world.neutral.insert(
            99,
            Unit {
                tag: 99,
                kind: 341,
                x: 3.5,
                y: 10.5,
                radius: 0.75,
                mineral_contents: 900,
                ..Default::default()
            },
        );
        assert!(!walkable_queen_approach(
            &world,
            &data,
            &map,
            &queen,
            (3.5, 12.5)
        ));

        // ActionResult(208) rejection sets 112-loop backoff and blacklists the rejected tile.
        let mut creep = Creep::default();
        let rejected_action = Action::UnitCommand {
            tags: vec![7],
            ability: QUEEN_TUMOR,
            target: Target::Point { x: 5.5, y: 8.5 },
            queue: false,
        };
        creep.rejected(5_000, &rejected_action);
        assert_eq!(
            creep.backoff_until.get(&7),
            Some(&(5_000 + REJECT_BACKOFF_LOOPS))
        );
        assert!(creep.offered.contains(&(7, (5, 8))));
        assert!(
            !clears_expansion_pad((13.5, 10.0), (10.0, 10.0)),
            "tumor 3.5t from expansion center must be rejected to keep 5x5 footprint clear"
        );
        assert!(
            clears_expansion_pad((14.0, 10.0), (10.0, 10.0)),
            "tumor 4.0t from expansion center clears 5x5 footprint with full safety margin"
        );
    }

    #[test]
    fn w32_sole_queen_prioritizes_unbuffed_hatchery_inject_over_creep_tumor() {
        let mut world = World::default();
        let data = UnitData::default();
        let queen = Unit {
            tag: 1,
            kind: QUEEN,
            x: 12.0,
            y: 10.0,
            energy: 55.0,
            health: 175.0,
            progress: 1.0,
            ..Default::default()
        };
        let mut hall = Unit {
            tag: 2,
            kind: 86,
            x: 10.0,
            y: 10.0,
            health: 1500.0,
            progress: 1.0,
            ..Default::default()
        };
        world.allies.insert(1, queen.clone());
        world.allies.insert(2, hall.clone());

        // Sole Queen next to unbuffed Hatchery holds off on Creep Tumor so inject runs first.
        assert_eq!(ability(&world, &data, &queen, false), None);

        // Once the Hatchery has active inject buff (11), excess >= 50 energy may cast tumor.
        hall.buffs.push(INJECT_TIMER);
        world.allies.insert(2, hall.clone());
        assert_eq!(ability(&world, &data, &queen, false), Some(QUEEN_TUMOR));

        // Or if a 2nd Queen covers the unbuffed Hatchery, creep Queen is free to spread creep.
        hall.buffs.clear();
        world.allies.insert(2, hall);
        world.allies.insert(
            3,
            Unit {
                tag: 3,
                ..queen.clone()
            },
        );
        assert_eq!(ability(&world, &data, &queen, false), Some(QUEEN_TUMOR));
    }
}
