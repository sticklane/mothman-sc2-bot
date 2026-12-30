//! Assign one air fighter to a lifted building. Search independently of
//! the ground army, including cliffs and unpathable map edges.
use super::*;
use mothman::owm::{EnemyStructure, EnemyStructureHistory};

#[derive(Default)]
pub(super) struct Hunt {
    seen_hall: bool,
    target: Option<EnemyStructure>,
    remaining: Vec<Point>,
    waypoint: Option<(u64, Point)>,
}

impl Operations {
    /// A Barracks scouting ahead of a base we have never seen is not
    /// evidence that the enemy has evacuated.
    pub(crate) fn seek_flight(&mut self, history: &EnemyStructureHistory) -> bool {
        let mut grounded = false;
        let mut flight = None;
        for site in history.records() {
            if matches!(site.kind, 18 | 36 | 59 | 86 | 100 | 101 | 130 | 132 | 134) {
                self.hunt.seen_hall = true;
                grounded |= !site.flying;
            }
            if site.flying
                && flight.is_none_or(|old: EnemyStructure| {
                    (site.visible, site.last_seen_tick) > (old.visible, old.last_seen_tick)
                })
            {
                flight = Some(*site);
            }
        }
        if grounded || !self.hunt.seen_hall {
            flight = None;
        }
        if self.hunt.target.map(|t| t.tag) != flight.map(|t| t.tag)
            || flight.is_some_and(|t| t.visible)
        {
            self.hunt.remaining.clear();
        }
        self.hunt.target = flight;
        flight.is_some()
    }
}

impl Hunt {
    fn search(&mut self, world: &World, map: &MapInfo, from: Point, last: Point) -> Option<Point> {
        if self.remaining.is_empty() {
            // At 12-tile spacing even the corners are within nine tiles
            // of a search point. Cover partial cells at the map edge.
            let ((x0, y0), (x1, y1)) = map.playable;
            for y in (y0..y1).step_by(12) {
                for x in (x0..x1).step_by(12) {
                    self.remaining.push((
                        (x + x1.min(x + 12)) as f32 * 0.5,
                        (y + y1.min(y + 12)) as f32 * 0.5,
                    ));
                }
            }
            if world.visibility(last.0, last.1) != Some(2) && distance(from, last) > 1. {
                return Some(last);
            }
        }
        // Clear a point on actual sight, even if a different unit saw it.
        self.remaining
            .retain(|&(x, y)| world.visibility(x, y) != Some(2));
        self.remaining
            .iter()
            .copied()
            .min_by(|&a, &b| distance(from, a).total_cmp(&distance(from, b)))
    }

    fn following(&self, unit: &Unit) -> bool {
        let [order] = unit.orders.as_slice() else {
            return false;
        };
        matches!(order.ability, ATTACK | 3674)
            && self.waypoint.is_some_and(|(tag, p)| {
                tag == unit.tag && order.point_xy().is_some_and(|q| distance(p, q) < 0.1)
            })
    }

    pub(super) fn pursue(
        &mut self,
        world: &World,
        map: &MapInfo,
        fighters: &[u64],
        out: &mut Vec<Candidate>,
    ) {
        let Some(site) = self.target else {
            self.waypoint = None;
            return;
        };
        let p = (site.x, site.y);
        let mut idle = None;
        for unit in fighters.iter().filter_map(|t| world.allies.get(t)) {
            if unit.lifted() || out.iter().any(|c| c.tags.contains(&unit.tag)) {
                continue;
            }
            if unit
                .orders
                .first()
                .is_some_and(|o| o.targets_unit(site.tag))
            {
                return;
            }
            if self.following(unit) {
                if !site.visible {
                    return;
                }
                idle = Some(unit);
                break;
            }
            if unit.orders.is_empty()
                && idle.is_none_or(|current| distance(xy(unit), p) < distance(xy(current), p))
            {
                idle = Some(unit);
            }
        }
        let Some(fighter) = idle else { return };
        let target = if site.visible {
            Target::Unit(site.tag)
        } else if let Some((x, y)) = self.search(world, map, xy(fighter), p) {
            self.waypoint = Some((fighter.tag, (x, y)));
            Target::Point { x, y }
        } else {
            return;
        };
        out.push(Candidate {
            source: ARMY,
            intent: Intent::Routine,
            ability: ATTACK,
            target,
            tags: vec![fighter.tag],
            value: 1,
            events: NonZeroU32::MIN,
        });
    }
}
