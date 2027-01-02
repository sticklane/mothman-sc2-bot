//! Plan opening walls using static terrain, ground routes and building footprints.
use crate::{
    economy::WorkerRace,
    world::{MapInfo, Unit},
};
use std::collections::VecDeque;

type Cell = (i32, i32);
type Point = (f32, f32);

pub use crate::world::Wall;

mod natural;
pub use natural::plan_natural;

const SIDES: [Cell; 4] = [(1, 0), (-1, 0), (0, 1), (0, -1)];
const RAMP_DROP: u8 = 8;
const RAMP_SEARCH: usize = 32;
const LIP_RADIUS: i32 = 6;
const CANDIDATE_LIMIT: usize = 36;
const MAX_FLOOD_CHECKS: usize = 1200;
const PYLON_POWER_RADIUS: f32 = 6.5;

fn neighbors((x, y): Cell) -> impl Iterator<Item = Cell> {
    SIDES.into_iter().map(move |(dx, dy)| (x + dx, y + dy))
}

fn center((x, y): Cell) -> Point {
    (x as f32 + 0.5, y as f32 + 0.5)
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

// Preserve the approach within one production footprint of the wall.
// Farther inside, workers can route around new buildings in the open base.
fn passage(route: &[Cell], wall: &[Pad]) -> Vec<Point> {
    let width = wall.iter().map(|p| p.size).max().unwrap_or_default();
    route
        .iter()
        .copied()
        .filter(|&(x, y)| {
            wall.iter().any(|p| {
                let (i, j) = p.corner;
                (i - width..i + p.size + width).contains(&x)
                    && (j - width..j + p.size + width).contains(&y)
            })
        })
        .map(center)
        .collect()
}

#[derive(Clone, Copy)]
struct Pad {
    corner: Cell,
    size: i32,
}

impl Pad {
    fn hall((x, y): Point) -> Self {
        Self {
            corner: ((x - 2.5).round() as i32, (y - 2.5).round() as i32),
            size: 5,
        }
    }

    fn center(self) -> Point {
        (
            self.corner.0 as f32 + self.size as f32 / 2.,
            self.corner.1 as f32 + self.size as f32 / 2.,
        )
    }

    fn cells(self) -> impl Iterator<Item = Cell> {
        let (x, y) = self.corner;
        (x..x + self.size).flat_map(move |i| (y..y + self.size).map(move |j| (i, j)))
    }

    fn contains(self, (x, y): Cell) -> bool {
        (self.corner.0..self.corner.0 + self.size).contains(&x)
            && (self.corner.1..self.corner.1 + self.size).contains(&y)
    }

    fn overlaps(self, other: Self) -> bool {
        self.cells().any(|cell| other.contains(cell))
    }

    fn beside(self, other: Self) -> bool {
        self.cells()
            .any(|cell| neighbors(cell).any(|n| other.contains(n)))
    }

    fn addon(self) -> Self {
        // Terran add-ons apply to a 3x3 parent and extend from the bottom-right.
        Self {
            corner: (self.corner.0 + self.size, self.corner.1),
            size: 2,
        }
    }
}

struct Terrain {
    width: i32,
    height: i32,
    walkable: Vec<bool>,
    buildable: Vec<bool>,
    elevation: Vec<u8>,
}

impl Terrain {
    fn read(map: &MapInfo) -> Option<Self> {
        let mut terrain = Self {
            width: i32::try_from(map.width).ok()?,
            height: i32::try_from(map.height).ok()?,
            walkable: Vec::new(),
            buildable: Vec::new(),
            elevation: Vec::new(),
        };
        for y in 0..terrain.height {
            for x in 0..terrain.width {
                let (x, y) = center((x, y));
                terrain.walkable.push(map.pathable(x, y));
                terrain.buildable.push(map.buildable(x, y));
                terrain.elevation.push(map.elevation(x, y)?);
            }
        }
        Some(terrain)
    }

    fn index(&self, (x, y): Cell) -> Option<usize> {
        ((0..self.width).contains(&x) && (0..self.height).contains(&y))
            .then(|| y as usize * self.width as usize + x as usize)
    }

    fn walkable(&self, cell: Cell) -> bool {
        self.index(cell).is_some_and(|i| self.walkable[i])
    }

    fn buildable(&self, cell: Cell) -> bool {
        self.index(cell).is_some_and(|i| self.buildable[i])
    }

    fn height_at(&self, cell: Cell) -> Option<u8> {
        self.index(cell).map(|index| self.elevation[index])
    }

    fn level(&self, pad: Pad, high: u8) -> bool {
        pad.cells().all(|c| {
            self.height_at(c)
                .is_some_and(|h| h.abs_diff(high) < RAMP_DROP)
        })
    }

    fn fits(&self, pad: Pad, hall: Pad, high: u8) -> bool {
        self.level(pad, high) && self.buildable_pad(pad, hall, high)
    }

    fn buildable_pad(&self, pad: Pad, hall: Pad, high: u8) -> bool {
        // A legal pad at the ramp lip can have a low corner. Use the
        // center for elevation and the entire footprint for buildability.
        let (x, y) = pad.center();
        !pad.overlaps(hall)
            && self
                .height_at((x.floor() as i32, y.floor() as i32))
                .is_some_and(|h| h.abs_diff(high) < RAMP_DROP)
            && pad.cells().all(|cell| self.buildable(cell))
    }

    fn candidate_pads(
        &self,
        lip: Cell,
        size: i32,
        hall: Pad,
        high: u8,
        race: WorkerRace,
    ) -> Vec<Pad> {
        let (x, y) = lip;
        let mut pads = Vec::new();
        for i in x - LIP_RADIUS..=x + LIP_RADIUS {
            for j in y - LIP_RADIUS..=y + LIP_RADIUS {
                let pad = Pad {
                    corner: (i, j),
                    size,
                };
                if self.buildable_pad(pad, hall, high)
                    && (race == WorkerRace::Terran || self.level(pad, high))
                {
                    pads.push(pad);
                }
            }
        }
        pads.sort_by(|a, b| {
            distance(a.center(), center(lip)).total_cmp(&distance(b.center(), center(lip)))
        });
        pads.truncate(CANDIDATE_LIMIT);
        pads
    }
}

struct Flood<'a> {
    terrain: &'a Terrain,
    seen: Vec<u32>,
    parent: Vec<Cell>,
    round: u32,
    queue: VecDeque<Cell>,
    hall: Pad,
    check_elevation: bool,
}

impl<'a> Flood<'a> {
    fn new(terrain: &'a Terrain, hall: Pad) -> Self {
        Self {
            terrain,
            seen: vec![0; terrain.walkable.len()],
            parent: vec![(0, 0); terrain.walkable.len()],
            round: 0,
            queue: VecDeque::new(),
            hall,
            check_elevation: true,
        }
    }

    fn start(&mut self, inside: Cell) {
        self.queue.clear();
        self.round += 1;
        self.visit(inside, inside, &[]);
    }

    fn visit(&mut self, cell: Cell, previous: Cell, blockers: &[Pad]) -> bool {
        let Some(i) = self.terrain.index(cell) else {
            return false;
        };
        if self.seen[i] == self.round
            || !self.terrain.walkable[i]
            || self.check_elevation
                && self
                    .terrain
                    .height_at(previous)
                    .is_some_and(|h| h.abs_diff(self.terrain.elevation[i]) >= RAMP_DROP)
            || self.hall.contains(cell)
            || blockers.iter().any(|pad| pad.contains(cell))
        {
            return false;
        }
        self.seen[i] = self.round;
        self.parent[i] = previous;
        self.queue.push_back(cell);
        true
    }

    fn reachable(&mut self, inside: Cell, outside: Cell, blockers: &[Pad]) -> bool {
        self.search(inside, outside, blockers, false)
    }

    // Small ground units can squeeze past the corner of a raised Depot
    // on a slope. Give attackers diagonal steps and every walkable ramp
    // tile. Still require the ordinary exit path with the add-on in place.
    fn bypass(&mut self, inside: Cell, outside: Cell, blockers: &[Pad]) -> bool {
        let elevation = self.check_elevation;
        self.check_elevation = false;
        let open = self.search(inside, outside, blockers, true);
        self.check_elevation = elevation;
        open
    }

    fn search(&mut self, inside: Cell, outside: Cell, blockers: &[Pad], diagonals: bool) -> bool {
        if blockers
            .iter()
            .any(|p| p.contains(inside) || p.contains(outside))
        {
            return false;
        }
        self.start(inside);
        while let Some(cell) = self.queue.pop_front() {
            if cell == outside {
                return true;
            }
            for next in neighbors(cell) {
                self.visit(next, cell, blockers);
            }
            if diagonals {
                for (x, y) in [(-1, -1), (-1, 1), (1, -1), (1, 1)] {
                    self.visit((cell.0 + x, cell.1 + y), cell, blockers);
                }
            }
        }
        false
    }

    fn trace(&self, inside: Cell, mut point: Cell) -> Vec<Cell> {
        let mut route = Vec::new();
        while point != inside {
            route.push(point);
            point = self.parent[self.terrain.index(point).expect("path cell in map")];
        }
        route
    }

    fn ramp(&mut self, inside: Cell, high: u8) -> Option<(Cell, Cell)> {
        self.start(inside);
        for _ in 0..RAMP_SEARCH {
            let count = self.queue.len();
            for _ in 0..count {
                let cell = self.queue.pop_front()?;
                if !self.terrain.buildable(cell)
                    && self
                        .terrain
                        .height_at(cell)
                        .is_some_and(|h| h.saturating_add(RAMP_DROP) <= high)
                {
                    let route = self.trace(inside, cell);
                    let lip = route
                        .into_iter()
                        .take_while(|&c| !self.terrain.buildable(c))
                        .last()?;
                    // Continue beyond the ramp lip. A piece may otherwise
                    // appear to seal the path simply by covering the endpoint.
                    let outside = self.ramp_exit(cell, high).unwrap_or(cell);
                    return Some((lip, outside));
                }
                for next in neighbors(cell) {
                    self.visit(next, cell, &[]);
                }
            }
        }
        None
    }

    fn ramp_exit(&mut self, lower: Cell, high: u8) -> Option<Cell> {
        self.start(lower);
        while let Some(cell) = self.queue.pop_front() {
            if self.terrain.buildable(cell) {
                return Some(cell);
            }
            for next in neighbors(cell) {
                if self
                    .terrain
                    .height_at(next)
                    .is_some_and(|h| h.saturating_add(RAMP_DROP) <= high)
                {
                    self.visit(next, cell, &[]);
                }
            }
        }
        None
    }
}

pub fn plan(map: &MapInfo, hall: &Unit, race: WorkerRace) -> Option<Wall> {
    if race == WorkerRace::Zerg || !hall.x.is_finite() || !hall.y.is_finite() {
        return None;
    }
    let high = map.elevation(hall.x, hall.y)?;
    let terrain = Terrain::read(map)?;
    solve(&terrain, (hall.x, hall.y), high, race)
}

fn solve(terrain: &Terrain, home: Point, high: u8, race: WorkerRace) -> Option<Wall> {
    let hall = Pad::hall(home);
    let (hx, hy) = (home.0.floor() as i32, home.1.floor() as i32);
    let inside = (-4..=4)
        .flat_map(|x| (-4..=4).map(move |y| (hx + x, hy + y)))
        .filter(|&c| !hall.contains(c) && terrain.walkable(c) && terrain.height_at(c) == Some(high))
        .min_by(|&a, &b| distance(center(a), home).total_cmp(&distance(center(b), home)))?;
    let mut flood = Flood::new(terrain, hall);
    let (lip, outside) = flood.ramp(inside, high)?;
    if !flood.reachable(inside, outside, &[]) {
        return None;
    }
    let original = flood.trace(inside, outside);
    let supply = terrain.candidate_pads(lip, 2, hall, high, race);
    let production = terrain.candidate_pads(lip, 3, hall, high, race);
    match race {
        WorkerRace::Terran => terran(
            &mut flood,
            inside,
            outside,
            &original,
            &supply,
            &production,
            high,
        ),
        WorkerRace::Protoss => protoss(&mut flood, inside, outside, lip, &supply, &production),
        WorkerRace::Zerg => None,
    }
}

fn terran(
    flood: &mut Flood<'_>,
    inside: Cell,
    outside: Cell,
    original: &[Cell],
    supply: &[Pad],
    production: &[Pad],
    high: u8,
) -> Option<Wall> {
    let mut checks = 0;
    let mut fallback = None;
    for &rax in production {
        let addon = rax.addon();
        if !flood.terrain.fits(addon, flood.hall, high) {
            continue;
        }
        for (i, &first) in supply.iter().enumerate() {
            if first.overlaps(rax) || first.overlaps(addon) {
                continue;
            }
            for &second in &supply[i + 1..] {
                let closed = [rax, first, second];
                let joined = [rax.beside(first), rax.beside(second), first.beside(second)];
                if second.overlaps(rax)
                    || second.overlaps(addon)
                    || second.overlaps(first)
                    || joined.into_iter().filter(|&joint| joint).count() < 2
                    || closed
                        .iter()
                        .any(|p| p.contains(inside) || p.contains(outside))
                    || !original
                        .iter()
                        .any(|&c| closed.iter().any(|p| p.contains(c)))
                {
                    continue;
                }
                if checks == MAX_FLOOD_CHECKS {
                    return fallback;
                }
                checks += 1;
                if flood.reachable(inside, outside, &closed) {
                    continue;
                }
                let bypass = flood.bypass(inside, outside, &closed);
                // Only use a sloped footprint if we can rule out a bypass.
                if bypass
                    && (fallback.is_some() || !closed.iter().all(|&p| flood.terrain.level(p, high)))
                    || !flood.reachable(inside, outside, &[rax, addon])
                {
                    continue;
                }
                let wall = Wall {
                    supply: vec![first.center(), second.center()],
                    production: vec![rax.center()],
                    gap: None,
                    passage: passage(&flood.trace(inside, outside), &closed),
                };
                if !bypass {
                    return Some(wall);
                }
                // The diagonal test can also cross cliff corners. Keep a
                // working gate on the ordinary route if all candidates fail it.
                fallback = Some(wall);
            }
        }
    }
    fallback
}

fn protoss(
    flood: &mut Flood<'_>,
    inside: Cell,
    outside: Cell,
    lip: Cell,
    supply: &[Pad],
    production: &[Pad],
) -> Option<Wall> {
    let mut checks = 0;
    for (i, &gate) in production.iter().enumerate() {
        for &core in &production[i + 1..] {
            if gate.overlaps(core) {
                continue;
            }
            for &pylon in supply {
                if pylon.overlaps(gate)
                    || pylon.overlaps(core)
                    || distance(pylon.center(), gate.center()) > PYLON_POWER_RADIUS
                    || distance(pylon.center(), core.center()) > PYLON_POWER_RADIUS
                {
                    continue;
                }
                if checks == MAX_FLOOD_CHECKS {
                    return None;
                }
                checks += 1;
                if !flood.reachable(inside, outside, &[gate, core, pylon]) {
                    continue;
                }
                let route = flood.trace(inside, outside);
                for &c in &route {
                    let door = Pad { corner: c, size: 1 };
                    let adjacent = [gate, core, pylon]
                        .into_iter()
                        .filter(|&pad| pad.beside(door))
                        .count();
                    if c == outside
                        || distance(center(c), center(lip)) > LIP_RADIUS as f32
                        || adjacent < 2
                        || flood.reachable(inside, outside, &[gate, core, pylon, door])
                    {
                        continue;
                    }
                    return Some(Wall {
                        supply: vec![pylon.center()],
                        production: vec![gate.center(), core.center()],
                        gap: Some(center(c)),
                        passage: passage(&route, &[gate, core, pylon]),
                    });
                }
            }
        }
    }
    None
}

impl Wall {
    // An empty door is useless if the next building cuts off its approach.
    pub(crate) fn clear(&self, (x, y): Point, half: f32) -> bool {
        let apart =
            |(a, b): Point, size| (a - x).abs() >= half + size || (b - y).abs() >= half + size;
        self.gap.is_none_or(|p| apart(p, 0.5))
            && self.passage.iter().all(|&p| apart(p, 0.5))
            && self.supply.iter().all(|&p| apart(p, 1.))
            && self.production.iter().all(|&p| {
                apart(p, 1.5) && (self.gap.is_some() || apart((p.0 + 2.5, p.1 - 0.5), 1.))
            })
    }

    pub(super) fn prefer(&self, world: &crate::world::World, kind: u32, sites: &mut Vec<Point>) {
        let (slots, half) = match kind {
            19 | 60 => (&self.supply, 1.0_f32),
            21 | 62 | 72 => (&self.production, 1.5_f32),
            _ => return,
        };
        let free = slots.iter().copied().filter(|&p| {
            world.within_playable_build_bounds(p, half)
                && !world.footprint_on_creep(p, half)
                && !world.allies.values().any(|u| {
                    !u.flying
                        && !u.hallucination
                        && u.health > 0.
                        && ((u.x, u.y) == p && matches!(u.kind, 19 | 47 | 60 | 21 | 62 | 72 | 133)
                            || u.orders.iter().any(|o| {
                                o.point_xy() == Some(p)
                                    && matches!(o.ability, 319 | 321 | 881 | 883 | 894)
                            }))
                })
        });
        sites.splice(..0, free);
    }

    /// A foundation already blocks ground movement. Staff the opening once
    /// the two flanks exist, even if another part of the wall is unfinished.
    /// This says where a unit can hold, not whether all bypasses are closed.
    pub fn framed_gap(&self, world: &crate::world::World) -> Option<Point> {
        let gap = self.gap?;
        let door = Pad {
            corner: (gap.0.floor() as i32, gap.1.floor() as i32),
            size: 1,
        };
        let flanks = world.allies.values().filter(|u| {
            let site = (u.x, u.y);
            let size = match u.kind {
                60 if self.supply.contains(&site) => 2,
                62 | 72 | 133 if self.production.contains(&site) => 3,
                _ => return false,
            };
            u.progress > 0.
                && u.health > 0.
                && !u.flying
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && Pad {
                    corner: (u.x.floor() as i32 - 1, u.y.floor() as i32 - 1),
                    size,
                }
                .beside(door)
        });
        (flanks.take(2).count() == 2).then_some(gap)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ramp(passage_width: i32) -> Terrain {
        let mut terrain = Terrain {
            width: 29,
            height: 26,
            walkable: Vec::new(),
            buildable: Vec::new(),
            elevation: Vec::new(),
        };
        for y in 0..terrain.height {
            for x in 0..terrain.width {
                let open = (2..24).contains(&y)
                    && (x <= 7 || x >= 18 || (9..9 + passage_width).contains(&y));
                terrain.walkable.push(open);
                terrain.buildable.push(open && !(9..12).contains(&x));
                terrain.elevation.push(match x {
                    0..=8 => 80,
                    9 => 87,
                    10 => 93,
                    11 => 99,
                    _ => 100,
                });
            }
        }
        terrain
    }

    const HOME: Point = (23.5, 12.5);
    const INSIDE: Cell = (20, 12);
    const OUTSIDE: Cell = (8, 12);
    const HALL: Pad = Pad {
        corner: (21, 10),
        size: 5,
    };

    fn pad(center: Point, size: i32) -> Pad {
        let half = size as f32 / 2.;
        Pad {
            corner: ((center.0 - half) as i32, (center.1 - half) as i32),
            size,
        }
    }

    #[test]
    fn a_pylon_can_block_the_approach_without_overlapping_the_gate() {
        let route: Vec<_> = (101..=110).map(|y| (35, y)).collect();
        let wall = Wall {
            supply: vec![],
            production: vec![(33.5, 101.5), (37.5, 101.5)],
            gap: Some((35.5, 101.5)),
            passage: passage(&route, &[pad((33.5, 101.5), 3), pad((37.5, 101.5), 3)]),
        };
        assert!(!wall.clear((36., 106.), 1.));
        assert!(wall.clear((36., 107.), 1.));
    }

    #[test]
    fn terran_has_a_seal_with_room_for_the_addon_when_depots_lower() {
        let terrain = ramp(7);
        let wall = solve(&terrain, HOME, 100, WorkerRace::Terran).unwrap();
        assert_eq!(wall.supply.len(), 2);
        assert_eq!(wall.production.len(), 1);
        let rax = pad(wall.production[0], 3);
        let first = pad(wall.supply[0], 2);
        let second = pad(wall.supply[1], 2);
        let addon = rax.addon();
        assert!(terrain.fits(addon, HALL, 100));
        assert!(!first.overlaps(addon) && !second.overlaps(addon));
        let mut flood = Flood::new(&terrain, HALL);
        assert!(!flood.reachable(INSIDE, OUTSIDE, &[rax, first, second]));
        assert!(flood.reachable(INSIDE, OUTSIDE, &[rax, addon]));
        assert!(!wall.passage.is_empty());
    }

    #[test]
    fn protoss_has_power_and_a_guardable_open_tile() {
        let terrain = ramp(7);
        let wall = solve(&terrain, HOME, 100, WorkerRace::Protoss).unwrap();
        let guard = pad(wall.gap.unwrap(), 1);
        assert!(wall.passage.contains(&guard.center()));
        let pylon = pad(wall.supply[0], 2);
        let gate = pad(wall.production[0], 3);
        let core = pad(wall.production[1], 3);
        assert!(distance(gate.center(), pylon.center()) <= PYLON_POWER_RADIUS);
        assert!(distance(core.center(), pylon.center()) <= PYLON_POWER_RADIUS);
        let mut flood = Flood::new(&terrain, HALL);
        assert!(flood.reachable(INSIDE, OUTSIDE, &[gate, core, pylon]));
        assert!(!flood.reachable(INSIDE, OUTSIDE, &[gate, core, pylon, guard]));
    }

    #[test]
    fn open_terrain_is_not_a_ramp_wall() {
        let terrain = ramp(22);
        assert!(solve(&terrain, HOME, 100, WorkerRace::Terran).is_none());
    }

    #[test]
    fn an_abrupt_drop_near_the_hall_does_not_hide_the_real_ramp() {
        let mut terrain = ramp(7);
        let cell = terrain.index((19, 12)).unwrap();
        terrain.elevation[cell] = 80;
        let wall = solve(&terrain, HOME, 100, WorkerRace::Terran).unwrap();
        assert!(wall.production[0].0 < 17.);
    }

    #[test]
    fn a_lower_corner_is_legal_only_when_buildable() {
        let mut terrain = ramp(7);
        let pad = Pad {
            corner: (13, 11),
            size: 2,
        };
        let corner = terrain.index(pad.corner).unwrap();
        terrain.elevation[corner] = 84;
        assert!(!terrain.level(pad, 100));
        assert!(!terrain.fits(pad, HALL, 100));
        assert!(terrain.buildable_pad(pad, HALL, 100));
        terrain.buildable[corner] = false;
        assert!(!terrain.buildable_pad(pad, HALL, 100));
    }

    #[test]
    fn flood_cannot_leap_a_corner_or_an_abrupt_height_change() {
        let mut terrain = Terrain {
            width: 2,
            height: 2,
            walkable: vec![true, false, false, true],
            buildable: vec![false; 4],
            elevation: vec![100; 4],
        };
        let absent = Pad {
            corner: (0, 0),
            size: 0,
        };
        let mut flood = Flood::new(&terrain, absent);
        assert!(flood.bypass((0, 0), (1, 1), &[]));
        assert!(!flood.reachable((0, 0), (1, 1), &[]));
        terrain.walkable[1] = true;
        assert!(Flood::new(&terrain, absent).reachable((0, 0), (1, 1), &[]));
        terrain.elevation[3] = 84;
        assert!(!Flood::new(&terrain, absent).reachable((0, 0), (1, 1), &[]));
    }
}
