//! Route reinforcements around overlapping lines of fire. The local
//! controller keeps ownership of units already taking a shot or escaping.
use super::*;
use mothman::world::Effect;

#[derive(Default)]
pub(super) struct Spines(Vec<(Point, u32)>);

// A complete Lurker attack has nine ordered, unit-spaced spikes. Its
// origin is one step behind the first spike. Never infer an origin from
// a clipped trace. Tactical escapes can still use the individual points.
fn origin(effect: &Effect) -> Option<Point> {
    if effect.id != 12 || effect.alliance != 4 || effect.positions.len() != 9 {
        return None;
    }
    let p = effect.positions[0];
    let q = effect.positions[1];
    let step = (q.0 - p.0, q.1 - p.1);
    if (step.0.hypot(step.1) - 1.).abs() > 0.01 {
        return None;
    }
    let source = (p.0 - step.0, p.1 - step.1);
    effect
        .positions
        .iter()
        .enumerate()
        .all(|(i, &point)| {
            let n = (i + 1) as f32;
            distance(point, (source.0 + step.0 * n, source.1 + step.1 * n)) < 0.01
        })
        .then_some(source)
}

// Closest pass along a finite march, including a route ending inside it.
pub(super) fn clearance(a: Point, b: Point, c: Point) -> f32 {
    let v = (b.0 - a.0, b.1 - a.1);
    let length = v.0 * v.0 + v.1 * v.1;
    if length == 0. {
        return distance(a, c);
    }
    let t = (((c.0 - a.0) * v.0 + (c.1 - a.1) * v.1) / length).clamp(0., 1.);
    distance(c, (a.0 + t * v.0, a.1 + t * v.1))
}

// Find a side of the obstruction that actually connects to the objective.
// Pick a single waypoint at the largest bend. SC2 handles the movement
// between points and the scheduler remains free to grant tactical orders.
fn bend(
    map: &MapInfo,
    start: Point,
    end: Point,
    center: Point,
    radius: f32,
    avoid: impl Fn(Point) -> bool,
) -> Option<Point> {
    use std::collections::VecDeque;
    let width = map.width as usize;
    let size = width.checked_mul(map.height as usize)?;
    let index = |(x, y): Point| map.pathable(x, y).then(|| y as usize * width + x as usize);
    let point = |i: usize| ((i % width) as f32 + 0.5, (i / width) as f32 + 0.5);
    let from = index(start)?;
    let to = index(end)?;
    let mut previous = vec![usize::MAX; size];
    let mut queue = VecDeque::from([from]);
    previous[from] = from;
    while let Some(cell) = queue.pop_front() {
        if cell == to {
            let mut best = None;
            let mut deviation = 0.;
            let mut step = cell;
            while step != from {
                let p = point(step);
                let gap = clearance(start, end, p);
                // A shortest grid route can follow a long straight edge.
                // Its far end can cut back through the fire when approached
                // directly, so consider only safe first legs.
                if gap > deviation
                    && distance(start, p) > ARRIVAL_RADIUS
                    && clearance(start, p, center) >= radius
                {
                    deviation = gap;
                    best = Some(p);
                }
                step = previous[step];
            }
            return best;
        }
        let (x, y) = point(cell);
        for next in [(x + 1., y), (x - 1., y), (x, y + 1.), (x, y - 1.)] {
            if let Some(i) = index(next)
                && previous[i] == usize::MAX
                && !avoid(next)
            {
                previous[i] = cell;
                queue.push_back(i);
            }
        }
    }
    None
}

const RADIUS: f32 = 9.5;

impl Spines {
    fn overlapping(&self, p: Point) -> bool {
        self.0
            .iter()
            .any(|&(q, _)| q != p && distance(p, q) < RADIUS)
    }

    // Revealing a defender should not recall a bypassing melee army
    // to its firing line. Local combat still sees all visible enemies.
    pub(super) fn covered(&self, home: Point, target: Point) -> bool {
        self.0.iter().any(|&(p, _)| {
            distance(target, p) < RADIUS
                && distance(home, p) >= 2. * HOME_RADIUS
                && self.overlapping(p)
        })
    }

    pub(super) fn observe(&mut self, world: &World) {
        // Bridge the gap between volleys. At four-loop sampling we saw
        // spines for 12-16 loops and repeat fire after 32-36 loops.
        self.0
            .retain(|&(_, tick)| world.tick.saturating_sub(tick) <= 24);
        for source in world.effects.iter().filter_map(origin) {
            if let Some((_, last)) = self.0.iter_mut().find(|(p, _)| distance(*p, source) < 0.1) {
                *last = world.tick;
            } else {
                self.0.push((source, world.tick));
            }
        }
    }
}

// Melee must close through the firing line. Ranged support can engage
// from its edge and loses firing time on a wide detour.
pub fn needs_detour(overlap: bool, near_home: bool, melee: bool, crosses: bool) -> bool {
    overlap && !near_home && melee && crosses
}

impl Operations {
    pub(super) fn flank(
        &self,
        map: &MapInfo,
        data: &UnitData,
        goal: Point,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
    ) -> Option<Candidate> {
        let guns = &self.spines.0;
        if guns.len() < 2 {
            return None;
        }
        let home = self.home?;
        // Nine one-unit spikes plus the effect radius. Require two
        // overlapping sources away from home on this approach.
        let radius = RADIUS;
        let eligible = |u: &Unit| {
            can_recall(
                u.orders.is_empty(),
                self.retreat.owns_route(u),
                in_local_combat(u, data, visible),
                !u.flying && !u.lifted() && data.units[&u.kind].movement_speed > 0.,
            )
        };
        let blocked = |u: &Unit, p: Point| {
            let here = xy(u);
            let gap = distance(here, p);
            let to = u.orders.first().and_then(|o| o.point).unwrap_or(goal);
            let range = data.units[&u.kind].ground_range;
            if gap <= radius + u.radius || gap >= 2. * HOME_RADIUS {
                return false;
            }
            needs_detour(
                self.spines.overlapping(p),
                distance(home, p) < 2. * HOME_RADIUS,
                range > 0. && range <= MELEE_RANGE,
                clearance(here, to, p) < radius + u.radius,
            ) && eligible(u)
        };
        let (unit, center) = guns.iter().find_map(|&(p, _)| {
            force
                .iter()
                .copied()
                .filter(|u| blocked(u, p))
                .max_by(|a, b| distance(xy(a), p).total_cmp(&distance(xy(b), p)))
                .map(|u| (u, p))
        })?;
        let start = xy(unit);
        let destination = if distance(center, goal) > HOME_RADIUS {
            goal
        } else {
            map.start_locations
                .iter()
                .copied()
                .filter(|&p| distance(p, home) > HOME_RADIUS)
                .min_by(|&a, &b| distance(a, center).total_cmp(&distance(b, center)))?
        };
        let via = bend(map, start, destination, center, radius, |p| {
            guns.iter()
                .any(|&(q, _)| distance(p, q) < radius + unit.radius)
        })?;
        let mut tags = vec![];
        force.retain(|u| {
            if !blocked(u, center) || clearance(xy(u), via, center) < radius {
                return true;
            }
            tags.push(u.tag);
            false
        });
        (!tags.is_empty()).then_some(Candidate {
            source: ARMY,
            intent: Intent::Routine,
            ability: 16,
            target: Target::Point { x: via.0, y: via.1 },
            tags,
            value: 1,
            events: NonZeroU32::MIN,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(source: Point) -> Effect {
        Effect {
            id: 12,
            alliance: 4,
            radius: 0.5,
            positions: (1..=9)
                .map(|n| (source.0 - 0.8 * n as f32, source.1 + 0.6 * n as f32))
                .collect(),
            ..Default::default()
        }
    }

    #[test]
    fn only_complete_hostile_lines_create_a_contact() {
        let mut e = line((119., 71.));
        assert!(distance(origin(&e).unwrap(), (119., 71.)) < 0.001);
        e.alliance = 1;
        assert_eq!(origin(&e), None);
        e.alliance = 4;
        e.id = 9;
        assert_eq!(origin(&e), None);
        e.id = 12;
        e.positions.swap(4, 6);
        assert_eq!(origin(&e), None);
        e.positions.pop();
        assert_eq!(origin(&e), None);
    }

    #[test]
    fn new_vision_does_not_turn_a_bypass_back_into_the_firing_line() {
        let home = (0., 0.);
        let target = (42., 40.);
        let mut spines = Spines(vec![((40., 40.), 28), ((60., 40.), 28)]);
        assert!(!spines.covered(home, target));
        spines.0.push(((41., 41.), 28));
        assert!(spines.covered(home, target));
        assert!(!spines.covered(home, (62., 40.)));
        assert!(!spines.covered((38., 40.), target));
        spines.observe(&World {
            tick: 56,
            ..Default::default()
        });
        assert!(!spines.covered(home, target));
    }

    #[test]
    fn one_gun_cannot_form_an_overlapping_zone_with_itself() {
        let mut history = Spines::default();
        let mut world = World {
            tick: 80,
            effects: vec![line((119., 71.)), line((119.001, 71.))],
            ..Default::default()
        };
        history.observe(&world);
        assert_eq!(history.0.len(), 1);
        world.tick = 84;
        world.effects = vec![line((119., 73.))];
        history.observe(&world);
        assert_eq!(history.0.len(), 2);
        world.tick = 108;
        world.effects.clear();
        history.observe(&world);
        assert_eq!(history.0.len(), 1);
        world.tick = 112;
        history.observe(&world);
        assert!(history.0.is_empty());
    }
    // Encoded GameInfo with a 48 by 48 pathing grid.
    fn field(wall: bool) -> MapInfo {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        for _ in 0..48 {
            let mut row = [0xff; 6];
            if wall {
                row[3] = 0;
            }
            bytes.extend(row);
        }
        MapInfo::decode(&bytes).unwrap()
    }

    #[test]
    fn no_waypoint_across_an_impassable_wall() {
        let start = (5., 24.);
        let end = (44., 24.);
        let avoid = |p| distance(p, (22., 24.)) <= 10.;
        assert_eq!(bend(&field(true), start, end, (22., 24.), 9.5, avoid), None);
        let via = bend(&field(false), start, end, (22., 24.), 9.5, avoid).unwrap();
        assert!(!avoid(via));
        assert!(clearance(start, via, (22., 24.)) >= 9.5);
        assert!(clearance(start, end, via) >= 10.);
        assert_eq!(clearance(start, start, end), 39.);
    }

    #[test]
    fn only_idle_or_owned_melee_may_divert() {
        use mothman::world::{Order, UnitType};
        let mut ops = Operations {
            home: Some((0., 0.)),
            ..Default::default()
        };
        let goal = (44., 24.);
        let mut data = UnitData::default();
        for (kind, range) in [(105, 0.1), (110, 4.)] {
            data.units.insert(
                kind,
                UnitType {
                    movement_speed: 3.,
                    ground_range: range,
                    ..Default::default()
                },
            );
        }
        let mut units: Vec<_> = (1..=7)
            .map(|tag| Unit {
                tag,
                kind: 105,
                x: 5.,
                y: 24.,
                radius: 0.5,
                health: 35.,
                progress: 1.,
                ..Default::default()
            })
            .collect();
        let attack = Order {
            ability: ATTACK,
            point: Some(goal),
            ..Order::default()
        };
        for u in &mut units[1..4] {
            u.orders.push(attack.clone());
        }
        ops.retreat.record(2, true);
        ops.retreat.record(3, true);
        units[2].orders.push(attack);
        units[4].kind = 110;
        units[5].flying = true;
        units[6].x = 22.;
        let map = field(false);
        let mut force = units.iter().collect();
        ops.spines.0 = vec![((22., 24.), 100)];
        assert!(ops.flank(&map, &data, goal, &[], &mut force).is_none());
        ops.spines.0.push(((23.5, 24.), 100));
        ops.home = Some((20., 20.));
        assert!(ops.flank(&map, &data, goal, &[], &mut force).is_none());
        ops.home = Some((0., 0.));
        let order = ops.flank(&map, &data, goal, &[], &mut force).unwrap();
        assert_eq!(order.tags, [1, 2]);
        assert_eq!(order.ability, 16);
        assert_eq!(force.len(), 5);
    }
}
