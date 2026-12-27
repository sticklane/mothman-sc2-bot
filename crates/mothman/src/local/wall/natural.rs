//! Plan the first power field across the ground approach to an expansion.
use super::*;
use crate::world::{UnitData, World};

pub fn plan_natural(map: &MapInfo, world: &World, data: &UnitData, base: Point) -> Option<Wall> {
    let home = crate::local::building::home_hall(world)?;
    let &[enemy] = map.start_locations.as_slice() else {
        return None;
    };
    let mut terrain = Terrain::read(map)?;
    // Static pathing omits the resources occupying the mineral lines.
    for field in world.neutral.values() {
        let Some(kind) = data.units.get(&field.kind) else {
            continue;
        };
        let (width, height) = if kind.has_minerals {
            (2, 1)
        } else if kind.has_vespene {
            (3, 3)
        } else {
            continue;
        };
        for dx in 0..width {
            for dy in 0..height {
                let cell = (
                    field.x.floor() as i32 - 1 + dx,
                    field.y.floor() as i32 - height / 2 + dy,
                );
                if let Some(i) = terrain.index(cell) {
                    terrain.walkable[i] = false;
                    terrain.buildable[i] = false;
                }
            }
        }
    }
    solve(&terrain, (home.x, home.y), enemy, base)
}

fn solve(terrain: &Terrain, home: Point, enemy: Point, base: Point) -> Option<Wall> {
    let main = Pad::hall(home);
    let inside = main
        .cells()
        .flat_map(neighbors)
        .filter(|&c| !main.contains(c) && terrain.walkable(c))
        .min_by(|&a, &b| distance(center(a), enemy).total_cmp(&distance(center(b), enemy)))?;
    let outside = (enemy.0.floor() as i32, enemy.1.floor() as i32);
    let mut flood = Flood::new(terrain, main);
    // A steep height sample on a ramp lip can still carry ground units.
    // Give the attacker every pathable edge when looking for a bypass.
    flood.check_elevation = false;
    let natural = (base.0.floor() as i32, base.1.floor() as i32);
    let hall = Pad::hall(base);
    let high = terrain.height_at(natural)?;
    if !flood.reachable(inside, outside, &[]) {
        return None;
    }
    let mut path = flood.trace(inside, outside);
    let mut slots = Vec::new();
    let mut pylons = Vec::new();
    // A wall can span three production footprints and one guard. Leave room
    // at the hall for a builder and units coming off the mineral line.
    let radius = 3 * 3 + 1 + LIP_RADIUS;
    for x in natural.0 - radius..=natural.0 + radius {
        for y in natural.1 - radius..=natural.1 + radius {
            for size in [2, 3] {
                let pad = Pad {
                    corner: (x, y),
                    size,
                };
                if distance(pad.center(), base) > radius as f32
                    || distance(pad.center(), base) < 6.
                    || !terrain.fits(pad, hall, high)
                {
                    continue;
                }
                if size == 2 {
                    pylons.push(pad);
                } else {
                    slots.push(pad);
                }
            }
        }
    }
    let touches_edge = |pad: Pad| {
        pad.cells()
            .flat_map(neighbors)
            .any(|c| !terrain.walkable(c))
    };
    let mut ends: Vec<_> = slots.iter().copied().filter(|p| touches_edge(*p)).collect();
    ends.sort_by(|a, b| distance(a.center(), base).total_cmp(&distance(b.center(), base)));
    let mut checks = 0;
    for &a in &ends {
        for &b in &slots {
            if a.corner.0.abs_diff(b.corner.0) > 4
                || a.corner.1.abs_diff(b.corner.1) > 4
                || a.overlaps(b)
                || a.beside(b)
            {
                continue;
            }
            for gap in a
                .cells()
                .flat_map(neighbors)
                .filter(|&c| !a.contains(c) && terrain.walkable(c))
            {
                let door = Pad {
                    corner: gap,
                    size: 1,
                };
                if !b.beside(door) || b.contains(gap) {
                    continue;
                }
                for &c in &ends {
                    if !c.beside(b) || c.overlaps(a) || c.overlaps(b) || c.contains(gap) {
                        continue;
                    }
                    let closed = [a, b, c, door];
                    if closed
                        .iter()
                        .any(|p| p.contains(inside) || p.contains(outside))
                        || !path.iter().any(|&s| closed.iter().any(|p| p.contains(s)))
                    {
                        continue;
                    }
                    checks += 1;
                    if checks > MAX_FLOOD_CHECKS {
                        return None;
                    }
                    if flood.reachable(inside, outside, &closed) {
                        // Every seal must also block the bypass just found.
                        path = flood.trace(inside, outside);
                        continue;
                    }
                    if let Some(plan) =
                        power_field(&mut flood, inside, outside, closed, &pylons, hall)
                    {
                        return Some(plan);
                    }
                }
            }
        }
    }
    None
}

// The last flood ended on the defended side of the closed wall. A Pylon
// belongs there, clear of the approach and within reach of all three pads.
fn power_field(
    flood: &mut Flood<'_>,
    inside: Cell,
    outside: Cell,
    [a, b, c, door]: [Pad; 4],
    pylons: &[Pad],
    hall: Pad,
) -> Option<Wall> {
    if !flood.covers(hall) {
        return None;
    }
    let gap = door.corner;
    let mut choices: Vec<_> = pylons
        .iter()
        .copied()
        .filter(|p| {
            !p.contains(inside)
                && !p.beside(door)
                && flood.covers(*p)
                && [a, b, c]
                    .iter()
                    .all(|s| distance(p.center(), s.center()) <= PYLON_POWER_RADIUS)
        })
        .collect();
    // A Pylon across the axis of the door forces even a nearby unit to turn
    // before it can enter. Prefer the clear aisle, then the shorter walk.
    let across = |p: &Pad| p.cells().any(|(x, y)| x == gap.0 || y == gap.1);
    choices.sort_by(|left, right| {
        across(left).cmp(&across(right)).then_with(|| {
            distance(left.center(), hall.center())
                .total_cmp(&distance(right.center(), hall.center()))
        })
    });
    // Our units still need a route that avoids steep edges. Test the
    // approach with the future Nexus present, then plug the door without
    // relying on that Nexus to complete the wall.
    let mut walkers = Flood::new(flood.terrain, flood.hall);
    for pylon in choices {
        if flood.reachable(inside, outside, &[a, b, c, door, pylon])
            || walkers.reachable(inside, outside, &[a, b, c, door, pylon])
            || !walkers.covers(hall)
            || !walkers.reachable(inside, outside, &[a, b, c, pylon, hall])
        {
            continue;
        }
        let route = walkers.trace(inside, outside);
        if route.contains(&gap) {
            return Some(Wall {
                supply: vec![pylon.center()],
                production: vec![a.center(), b.center(), c.center()],
                gap: Some(center(gap)),
                passage: passage(&route, &[a, b, c, pylon]),
            });
        }
    }
    None
}

impl Flood<'_> {
    fn covers(&self, pad: Pad) -> bool {
        pad.cells().all(|cell| {
            self.terrain
                .index(cell)
                .is_some_and(|i| self.seen[i] == self.round)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const HOME: Point = (10.5, 17.5);
    const BASE: Point = (22.5, 17.5);
    const ENEMY: Point = (50.5, 17.5);

    fn approach(width: i32, bypass: bool) -> Terrain {
        let walkable: Vec<_> = (0..35)
            .flat_map(|y| {
                (0..55).map(move |x| {
                    !(30..36).contains(&x) || (12..12 + width).contains(&y) || bypass && y == 33
                })
            })
            .collect();
        Terrain {
            width: 55,
            height: 35,
            buildable: walkable.clone(),
            elevation: vec![80; walkable.len()],
            walkable,
        }
    }

    #[test]
    fn one_power_field_keeps_a_route_past_the_future_nexus() {
        let terrain = approach(10, false);
        let plan = solve(&terrain, HOME, ENEMY, BASE).unwrap();
        assert_eq!(plan.production.len(), 3);
        let door = plan.gap.unwrap();
        assert!(plan.passage.contains(&door));
        let pad = |(x, y): Point, size| Pad {
            corner: (x.floor() as i32 - 1, y.floor() as i32 - 1),
            size,
        };
        let mut sites: Vec<_> = plan
            .production
            .iter()
            .map(|&site| {
                assert!(distance(site, plan.supply[0]) <= PYLON_POWER_RADIUS);
                pad(site, 3)
            })
            .collect();
        sites.push(pad(plan.supply[0], 2));
        assert!(sites.iter().all(|s| !s.overlaps(Pad::hall(BASE))));
        sites.push(Pad::hall(BASE));
        let mut flood = Flood::new(&terrain, Pad::hall(HOME));
        assert!(flood.reachable((14, 17), (50, 17), &sites));
        sites.pop();
        sites.push(Pad {
            corner: (door.0.floor() as i32, door.1.floor() as i32),
            size: 1,
        });
        assert!(!flood.reachable((14, 17), (50, 17), &sites));
    }

    #[test]
    fn a_pathable_ramp_edge_may_let_attackers_around_the_wall() {
        let mut map = approach(10, true);
        for x in 30..36 {
            let cell = map.index((x, 33)).unwrap();
            map.elevation[cell] -= RAMP_DROP + 1;
        }
        // The narrow detour looks like a cliff to the ramp finder.
        assert!(solve(&map, HOME, ENEMY, BASE).is_none());
    }

    #[test]
    fn no_wall_credit_for_a_bypass_an_island_or_an_open_field() {
        for map in [approach(10, true), approach(0, false), approach(20, false)] {
            assert!(solve(&map, HOME, ENEMY, BASE).is_none());
        }
    }

    #[test]
    fn guard_uses_live_flanks_before_the_far_end_completes() {
        let plan = solve(&approach(10, false), HOME, ENEMY, BASE).unwrap();
        let mut world = World::default();
        for (tag, kind, progress, site) in [
            (1, 60, 1., plan.supply[0]),
            (2, 62, 1., plan.production[0]),
            (3, 72, 0.1, plan.production[1]),
        ] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x: site.0,
                    y: site.1,
                    progress,
                    health: 20.,
                    ..Default::default()
                },
            );
            assert_eq!(
                plan.framed_gap(&world),
                if tag == 3 { plan.gap } else { None }
            );
        }
        world.dead_units.push(3);
        assert_eq!(plan.framed_gap(&world), None);
    }
}
