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
    second_waypoint: Option<(u64, Point)>,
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
    fn search(
        &mut self,
        world: &World,
        map: &MapInfo,
        from: Point,
        last: Point,
        farthest: bool,
    ) -> Option<Point> {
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
            if !farthest && world.visibility(last.0, last.1) != Some(2) && distance(from, last) > 1.
            {
                return Some(last);
            }
        }
        // Clear a point on actual sight, even if a different unit saw it.
        self.remaining
            .retain(|&(x, y)| world.visibility(x, y) != Some(2));
        if farthest {
            self.remaining.iter().copied().max_by(|&a, &b| {
                distance(from, a)
                    .total_cmp(&distance(from, b))
                    .then_with(|| a.0.total_cmp(&b.0))
                    .then_with(|| a.1.total_cmp(&b.1))
            })
        } else {
            self.remaining.iter().copied().min_by(|&a, &b| {
                distance(from, a)
                    .total_cmp(&distance(from, b))
                    .then_with(|| a.0.total_cmp(&b.0))
                    .then_with(|| a.1.total_cmp(&b.1))
            })
        }
    }

    fn following_slot(slot: Option<(u64, Point)>, unit: &Unit) -> bool {
        let [order] = unit.orders.as_slice() else {
            return false;
        };
        matches!(order.ability, ATTACK | 3674)
            && slot.is_some_and(|(tag, p)| {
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
            self.second_waypoint = None;
            return;
        };
        let p = (site.x, site.y);
        let mut idle = None;
        let mut first_active = false;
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
            if Self::following_slot(self.waypoint, unit) {
                if !site.visible {
                    first_active = true;
                    break;
                }
                idle = Some(unit);
                break;
            }
            if !Self::following_slot(self.second_waypoint, unit)
                && unit.orders.is_empty()
                && idle.is_none_or(|current| distance(xy(unit), p) < distance(xy(current), p))
            {
                idle = Some(unit);
            }
        }
        if !first_active && let Some(fighter) = idle {
            let target = if site.visible {
                self.second_waypoint = None;
                Some(Target::Unit(site.tag))
            } else if let Some((x, y)) = self.search(world, map, xy(fighter), p, false) {
                self.waypoint = Some((fighter.tag, (x, y)));
                Some(Target::Point { x, y })
            } else {
                None
            };
            if let Some(target) = target {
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
        // In late-game (>= 10:00) fog searches for lifted buildings, dispatch a second idle
        // air fighter toward the opposite search corner so remaining lifted structures die 2x faster.
        if world.tick >= 13_440 && !site.visible {
            let second_busy = fighters
                .iter()
                .filter_map(|t| world.allies.get(t))
                .any(|u| Self::following_slot(self.second_waypoint, u));
            if !second_busy
                && let Some(second) = fighters
                    .iter()
                    .filter_map(|t| world.allies.get(t))
                    .filter(|u| {
                        !u.lifted()
                            && u.orders.is_empty()
                            && self.waypoint.is_none_or(|(tag, _)| tag != u.tag)
                            && !out.iter().any(|c| c.tags.contains(&u.tag))
                    })
                    .min_by_key(|u| u.tag)
                && let Some((x, y)) = self.search(
                    world,
                    map,
                    self.waypoint.map_or(xy(second), |(_, wp)| wp),
                    p,
                    true,
                )
            {
                self.second_waypoint = Some((second.tag, (x, y)));
                out.push(Candidate {
                    source: ARMY,
                    intent: Intent::Routine,
                    ability: ATTACK,
                    target: Target::Point { x, y },
                    tags: vec![second.tag],
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
    }
}
