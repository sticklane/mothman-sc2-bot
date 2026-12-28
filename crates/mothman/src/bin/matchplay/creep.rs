//! Place directional creep using observed ability and placement results.
use mothman::{
    actions::Target,
    arbitration::Intent,
    defense::pro_policy::{QUEEN_TUMOR_ABILITY, SPREAD_TUMOR_ABILITY},
    local::{building, income::BASE_RESOURCE_RADIUS},
    scheduler::Candidate,
    transport::game::LocalGame,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{collections::BTreeSet, error::Error, num::NonZeroU32};

type Point = (f32, f32);
type Tile = (i32, i32);

const QUEEN: u32 = 126;
const MATURE_TUMOR: u32 = 137;
const QUEEN_TUMOR: u32 = QUEEN_TUMOR_ABILITY;
const SPREAD_TUMOR: u32 = SPREAD_TUMOR_ABILITY;
const TUMOR_ENERGY: f32 = 25.;
const INJECT_RESERVE: f32 = 25.;
// Limit the walk to an opportunistic Queen cast.
const QUEEN_REACH: f32 = 6.5;
const TUMOR_REACH: f32 = 9.;
const HALL_AND_TUMOR_HALF_WIDTHS: f32 = 3.;

#[derive(Default)]
pub(super) struct Creep {
    lines: Option<Vec<Point>>,
    // The scheduler may decline an offer. Give a different tile a chance
    // instead of repeating the same order or assuming a proposal succeeded.
    offered: BTreeSet<(u64, Tile)>,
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

fn ability(world: &World, data: &UnitData, unit: &Unit, threatened: bool) -> Option<u32> {
    if !alive(world, unit) || unit.progress < 1. || !unit.orders.is_empty() {
        return None;
    }
    match unit.kind {
        MATURE_TUMOR => Some(SPREAD_TUMOR),
        QUEEN
            if !threatened
                && unit.energy >= TUMOR_ENERGY + INJECT_RESERVE
                && !hostile_ground_near(world, data, point(unit), BASE_RESOURCE_RADIUS) =>
        {
            Some(QUEEN_TUMOR)
        }
        _ => None,
    }
}

// SC2 may approve a tumor placement even when another unit blocks
// the Queen's approach. A mature tumor spreads without walking.
fn blocks_tile(unit: &Unit, site: Point) -> bool {
    (unit.x - site.0).abs().max((unit.y - site.1).abs()) < unit.radius + 0.5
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
        let claimed: BTreeSet<_> = external
            .iter()
            .flat_map(|order| order.tags.iter())
            .copied()
            .collect();
        let mut actors: Vec<_> = world
            .allies
            .values()
            .filter(|unit| !claimed.contains(&unit.tag))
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
                        && !matches!(world.visibility(x, y), Some(0 | 1))
                        && !hostile_ground_near(world, data, (x, y), 0.)
                        && lines.iter().all(|&(hx, hy)| {
                            (x - hx).abs() >= HALL_AND_TUMOR_HALF_WIDTHS
                                || (y - hy).abs() >= HALL_AND_TUMOR_HALF_WIDTHS
                        })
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
}
