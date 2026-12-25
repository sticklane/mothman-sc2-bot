//! Estimate a ground approach on the observed static pathing grid.
//! SC2 can choose a different route around structures or moving units.

use super::MapInfo;
use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap};

type Point = (f64, f64);
type Cell = (i32, i32);

fn center((x, y): Cell) -> Point {
    (f64::from(x) + 0.5, f64::from(y) + 0.5)
}

impl MapInfo {
    /// A* with octile distance. Stop near the destination because a base
    /// can occupy an unwalkable start pad. Never cut a blocked corner.
    pub fn approach_path(&self, from: Point, to: Point, radius: f64) -> Option<Vec<Point>> {
        if !radius.is_finite()
            || radius < 0.
            || ![from.0, from.1, to.0, to.1].iter().all(|v| v.is_finite())
        {
            return None;
        }
        let cell = |(x, y): Point| (x.floor() as i32, y.floor() as i32);
        let start = cell(from);
        let (gx, gy) = cell(to);
        if !self.pathing.read(start.0, start.1)
            || !(0..self.pathing.width).contains(&gx)
            || !(0..self.pathing.height).contains(&gy)
        {
            return None;
        }
        let remaining = |(x, y): Cell| {
            let dx = (x - gx).abs();
            let dy = (y - gy).abs();
            10 * dx.max(dy) + 4 * dx.min(dy)
        };
        let mut frontier = BinaryHeap::from([Reverse((remaining(start), 0, start))]);
        let mut visited = HashMap::from([(start, (0, start))]);
        while let Some(Reverse((_, cost, pos @ (x, y)))) = frontier.pop() {
            if cost != visited[&pos].0 {
                continue;
            }
            let (px, py) = center(pos);
            if (px - to.0).hypot(py - to.1) <= radius {
                let mut route = Vec::new();
                let mut p = pos;
                while p != start {
                    route.push(center(p));
                    p = visited[&p].1;
                }
                route.reverse();
                return Some(route);
            }
            for dx in -1..=1 {
                for dy in -1..=1 {
                    let next = (x + dx, y + dy);
                    let diagonal = dx != 0 && dy != 0;
                    let total = cost + if diagonal { 14 } else { 10 };
                    if visited.get(&next).is_some_and(|v| v.0 <= total)
                        || !self.pathing.read(next.0, next.1)
                        || (diagonal
                            && (!self.pathing.read(next.0, y) || !self.pathing.read(x, next.1)))
                    {
                        continue;
                    }
                    visited.insert(next, (total, pos));
                    frontier.push(Reverse((total + remaining(next), total, next)));
                }
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_blocked_straight_leg_can_still_have_a_safe_detour() {
        // A four by four grid with just the second cell of row zero blocked.
        let raw = [
            0x4a, 16, 0x22, 14, 0x12, 12, 0x08, 1, 0x12, 4, 0x08, 4, 0x10, 4, 0x1a, 2, 0xbf, 0xff,
        ];
        let map = MapInfo::decode(&raw).unwrap();
        let start = (0.5, 0.5);
        let end = (3.5, 0.5);
        assert!(!map.walkable(start, end));
        let path = map.approach_path(start, end, 0.).unwrap();
        assert_eq!(path.last(), Some(&end));
        assert!(path.contains(&(1.5, 1.5)));
        assert!(!path.contains(&(1.5, 0.5)));
    }

    #[test]
    fn cannot_cross_a_diagonal_crack_or_leave_the_grid() {
        // Four rows of four tiles. Only (0,0) and (1,1) are walkable.
        let raw = [
            0x4a, 16, 0x22, 14, 0x12, 12, 0x08, 1, 0x12, 4, 0x08, 4, 0x10, 4, 0x1a, 2, 0x84, 0,
        ];
        let map = MapInfo::decode(&raw).unwrap();
        let start = (0.5, 0.5);
        assert!(map.approach_path(start, (1.5, 1.5), 0.).is_none());
        assert!(map.approach_path(start, (4., 1.), 5.).is_none());
        assert_eq!(map.approach_path(start, start, 0.), Some(vec![]));
    }
}
