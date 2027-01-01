//! Do not let an idle unit stuck behind buildings consume every available order.
use super::*;
use mothman::world::Order;

#[derive(Default)]
pub(crate) struct Routes {
    open_on_retry: bool,
    attempts: BTreeMap<u64, Attempt>,
    closed: BTreeSet<u64>,
    depot_commands: BTreeMap<u64, (u32, u32)>,
    guard: Option<(u64, Point)>,
    active_guard: Option<u64>,
}

// Retry at least once every ten game seconds. Discard old evidence.
const MAX_DELAY: u32 = 224;

struct Attempt {
    origin: Point,
    goal: Point,
    tick: u32,
    delay: u32,
}

impl Attempt {
    fn same(&self, unit: &Unit, goal: Point) -> bool {
        distance(self.origin, xy(unit)) < unit.radius && distance(self.goal, goal) < unit.radius
    }
}

impl Routes {
    pub(crate) fn new(open_on_retry: bool) -> Self {
        Self {
            open_on_retry,
            ..Self::default()
        }
    }

    pub(crate) fn filter(&mut self, world: &World, orders: &mut Vec<Candidate>) {
        self.closed
            .retain(|tag| world.allies.contains_key(tag) && !world.dead_units.contains(tag));
        self.depot_commands.retain(|tag, (_, sent)| {
            world.allies.contains_key(tag) && world.tick.saturating_sub(*sent) < DEPOT_CONFIRM_LOOPS
        });
        self.attempts.retain(|tag, state| {
            world.allies.get(tag).is_some_and(|u| {
                world.tick.saturating_sub(state.tick) <= 2 * MAX_DELAY
                    && !world.dead_units.contains(tag)
                    && state.same(u, state.goal)
            })
        });
        orders.retain_mut(|order| {
            if order.source != ARMY || order.ability != ATTACK || order.intent != Intent::Routine {
                return true;
            }
            let Target::Point { x, y } = order.target else {
                return true;
            };
            order.tags.retain(|tag| {
                let Some(state) = self.attempts.get(tag) else {
                    return true;
                };
                let unit = &world.allies[tag];
                !unit.orders.is_empty()
                    || !state.same(unit, (x, y))
                    || world.tick.saturating_sub(state.tick) >= state.delay
            });
            !order.tags.is_empty()
        });
    }

    pub(crate) fn accepted(&mut self, world: &World, action: &Action, army: bool) {
        let Action::UnitCommand {
            ability,
            target,
            tags,
            queue,
        } = action
        else {
            return;
        };
        for tag in tags {
            match *ability {
                LOWER => {
                    self.closed.remove(tag);
                    self.depot_commands.insert(*tag, (LOWER, world.tick));
                }
                RAISE => {
                    self.closed.insert(*tag);
                    self.depot_commands.insert(*tag, (RAISE, world.tick));
                }
                _ => {}
            }
            let old = self.attempts.remove(tag);
            if army
                && !queue
                && *ability == ATTACK
                && let Target::Point { x, y } = target
                && let Some(unit) = world.allies.get(tag)
                && unit.orders.is_empty()
            {
                let goal = (*x, *y);
                if unit.flying || distance(xy(unit), goal) <= ARRIVAL_RADIUS {
                    continue;
                }
                let mut attempt = old.filter(|a| a.same(unit, goal)).unwrap_or(Attempt {
                    origin: xy(unit),
                    goal,
                    tick: world.tick,
                    delay: 0,
                });
                if world.tick > attempt.tick {
                    attempt.delay = attempt
                        .delay
                        .max(world.tick - attempt.tick)
                        .saturating_mul(2)
                        .min(MAX_DELAY);
                }
                attempt.tick = world.tick;
                self.attempts.insert(*tag, attempt);
            }
        }
    }
}

const DEPOT: u32 = 19;
const LOWERED: u32 = 47;
const LOWER: u32 = 556;
const RAISE: u32 = 558;
const DEPOT_CONFIRM_LOOPS: u32 = 24;
const DEPOT_RAISE_DISTANCE: f32 = 14.;
const DEPOT_CLEAR_DISTANCE: f32 = 15.5;
const IMMINENT_BREACH: f32 = 5.5;
const TRANSIT_DISTANCE: f32 = 4.2;
const DEPOT_HALF_WIDTH: f32 = 1.;
const TRAPPED_POCKET_DEPOT_RADIUS: f32 = 7.0;

/// A raid can already be inside the wall. Let allies cross with the
/// same clearance used to keep a lowered gate open. Routine openings
/// need the full safety margin.
pub fn lower_depot(imminent: bool, clear: bool, transit: bool, requested: bool) -> bool {
    !imminent && (transit || (clear && requested))
}

// An order taking a nearby ground unit through the footprint is evidence of
// passage. Standing near a Depot or mining along the wall does not open it.
fn requests_passage(unit: &Unit, point: Point) -> bool {
    unit.orders
        .first()
        .and_then(|order| order.point_xy())
        .is_some_and(|goal| route_near_gap(unit, goal, point))
}

fn route_near_gap(unit: &Unit, goal: Point, point: Point) -> bool {
    if distance(xy(unit), point) > TRANSIT_DISTANCE {
        return false;
    }
    let path = (goal.0 - unit.x, goal.1 - unit.y);
    let toward = (point.0 - unit.x, point.1 - unit.y);
    let squared = path.0 * path.0 + path.1 * path.1;
    if squared <= f32::EPSILON {
        return false;
    }
    let progress = (path.0 * toward.0 + path.1 * toward.1) / squared;
    (0. ..=1.).contains(&progress)
        && distance(
            (unit.x + progress * path.0, unit.y + progress * path.1),
            point,
        ) <= DEPOT_HALF_WIDTH + unit.radius
}

fn ground_contact(world: &World, point: Point, threatening: impl Fn(&Unit) -> bool) -> f32 {
    world
        .enemies
        .values()
        .filter(|enemy| {
            !enemy.flying
                && !enemy.lifted()
                && !enemy.hallucination
                && enemy.health > 0.
                && !world.dead_units.contains(&enemy.tag)
                && threatening(enemy)
                && enemy_visible(world, enemy)
        })
        .map(|enemy| distance(xy(enemy), point))
        .fold(f32::INFINITY, f32::min)
}

impl Routes {
    pub(crate) fn exits(
        &self,
        world: &World,
        data: &UnitData,
        blocked_home: Option<Point>,
        orders: &mut Vec<Candidate>,
        trapped: impl Iterator<Item = u64> + Clone,
    ) {
        // A finished unit without space to spawn has no tag yet, so it
        // cannot trigger the movement retries below.
        let waiting = world.allies.values().filter(|u| {
            matches!(u.kind, 21 | 27)
                && live_ground(world, u)
                && !u.orders.is_empty()
                && u.order_progress >= 1.
        });
        let mut lower = Vec::new();
        let mut raise = Vec::new();
        for depot in world.allies.values().filter(|u| {
            matches!(u.kind, DEPOT | LOWERED) && live_ground(world, u) && u.orders.is_empty()
        }) {
            let point = xy(depot);
            let ability = if depot.kind == LOWERED { RAISE } else { LOWER };
            if self
                .depot_commands
                .get(&depot.tag)
                .is_some_and(|&(sent, tick)| {
                    sent == ability && world.tick.saturating_sub(tick) < DEPOT_CONFIRM_LOOPS
                })
            {
                continue;
            }
            let danger = ground_contact(world, point, |_| true);
            let closing = depot.kind == LOWERED && danger <= DEPOT_RAISE_DISTANCE;
            if !closing && depot.kind != DEPOT {
                continue;
            }
            let mobile = |u: &Unit| {
                live_ground(world, u) && data.units.get(&u.kind).is_none_or(|kind| !kind.structure)
            };
            let nearby_ground = world
                .allies
                .values()
                .filter(|u| u.tag != depot.tag && mobile(u));
            let transit = || {
                nearby_ground.clone().any(|u| requests_passage(u, point))
                    || orders.iter().any(|order| {
                        if !matches!(order.ability, MOVE | ATTACK | 3674 | 3794) {
                            return false;
                        }
                        let goal = match order.target {
                            Target::Point { x, y } => (x, y),
                            Target::Unit(tag) => {
                                let Some(target) =
                                    world.enemies.get(&tag).or_else(|| world.allies.get(&tag))
                                else {
                                    return false;
                                };
                                xy(target)
                            }
                            Target::None => return false,
                        };
                        order.tags.iter().any(|tag| {
                            world
                                .allies
                                .get(tag)
                                .is_some_and(|u| mobile(u) && route_near_gap(u, goal, point))
                        })
                    })
            };
            if closing {
                let occupied = nearby_ground
                    .clone()
                    .any(|u| u.overlaps_square(point, DEPOT_HALF_WIDTH))
                    || world.enemies.values().any(|u| {
                        // An enemy at the edge may move clear as the Depot
                        // rises. Do not keep retrying under its center.
                        (u.x - point.0).abs() < DEPOT_HALF_WIDTH
                            && (u.y - point.1).abs() < DEPOT_HALF_WIDTH
                            && mobile(u)
                            && enemy_visible(world, u)
                    });
                if !occupied && (danger <= IMMINENT_BREACH || !transit()) {
                    raise.push(depot.tag);
                }
                continue;
            }
            let near_depot = |tag: u64| {
                world.allies.get(&tag).is_some_and(|u| {
                    mobile(u) && distance(xy(u), point) <= depot.radius + 2. * u.radius + 1.
                })
            };
            let is_wall_depot = world
                .wall
                .as_ref()
                .is_some_and(|wall| wall.supply.contains(&point));
            let near_trapped_pocket = |tag: u64| {
                world.allies.get(&tag).is_some_and(|u| {
                    mobile(u) && distance(xy(u), point) <= TRAPPED_POCKET_DEPOT_RADIUS
                })
            };
            let requested = is_wall_depot
                || self.closed.contains(&depot.tag)
                || blocked_home.is_some_and(|home| distance(home, point) <= HOME_RADIUS)
                || waiting
                    .clone()
                    .any(|site| distance(xy(site), point) <= site.radius + depot.radius + 1.)
                || trapped
                    .clone()
                    .any(|tag| near_depot(tag) || (!is_wall_depot && near_trapped_pocket(tag)))
                || (self.open_on_retry
                    && self.attempts.iter().any(|(&tag, a)| {
                        a.delay > 0
                            && world.allies.get(&tag).is_some_and(|u| u.orders.is_empty())
                            && near_depot(tag)
                    }));
            if lower_depot(
                danger <= IMMINENT_BREACH,
                danger > DEPOT_CLEAR_DISTANCE,
                transit(),
                requested,
            ) {
                lower.push(depot.tag);
            }
        }
        for (ability, mut tags) in [(RAISE, raise), (LOWER, lower)] {
            if !tags.is_empty() {
                tags.sort_unstable();
                orders.push(Candidate {
                    ability,
                    source: 3,
                    tags,
                    target: Target::None,
                    intent: Intent::Routine,
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
    }
}

pub(crate) const WALL_GUARD: u32 = 22;
const ZEALOT: u32 = 73;
const MOVE: u32 = 16;
const HOLD: u32 = 18;
const HOLD_POSITION: u32 = 3793;
const MOVE_MOVE: u32 = 3794;
const ATTACK_ATTACK: u32 = 3674;
const GUARD_DISTANCE: f32 = 6.;
const HOLD_DISTANCE: f32 = 0.35;
const PASSAGE_CLEARANCE: f32 = 1.25;

// Only structures with known square ground footprints are used to infer
// the gap. The observed building centers supply the wall orientation.
fn wall_half_width(unit: &Unit) -> Option<f32> {
    match unit.kind {
        60 | 66 | 1910 => Some(1.0), // Pylon, Cannon, Battery
        62 | 133 | 63 | 64 | 65 | 67 | 68 | 69 | 70 | 71 | 72 => Some(1.5),
        _ => None,
    }
}

fn live_ground(world: &World, unit: &Unit) -> bool {
    unit.progress >= 1.
        && unit.health > 0.
        && !unit.flying
        && !unit.lifted()
        && !unit.hallucination
        && !world.dead_units.contains(&unit.tag)
}

fn find_gap(
    world: &World,
    home: Point,
    guard: Point,
    pathable: impl Fn(Point) -> bool,
) -> Option<Point> {
    let mut walls: Vec<_> = world
        .allies
        .values()
        .filter(|u| live_ground(world, u) && distance(xy(u), home) <= HOME_RADIUS)
        .filter_map(|u| wall_half_width(u).map(|half_width| (u, half_width)))
        .collect();
    walls.sort_unstable_by_key(|(u, _)| u.tag);
    let mut closest = None;
    for (index, &(a, aw)) in walls.iter().enumerate() {
        for &(b, bw) in &walls[index + 1..] {
            for rotated in [false, true] {
                let orient = |(x, y)| if rotated { (y, x) } else { (x, y) };
                let (ax, ay) = orient(xy(a));
                let (bx, by) = orient(xy(b));
                let width = (ax - bx).abs() - aw - bw;
                let low = (ay - aw).max(by - bw);
                let high = (ay + aw).min(by + bw);
                let home_side = orient(home).1;
                if (width - 1.).abs() >= 0.1
                    || high - low < 1.
                    || (low - 1. ..=high + 1.).contains(&home_side)
                {
                    continue;
                }
                let x = ax + (aw + width * 0.5).copysign(bx - ax);
                let y = ((low + high) * 0.5).floor() + 0.5;
                let gap = orient((x, y));
                if pathable(gap)
                    && pathable(orient((x, y - 1.)))
                    && pathable(orient((x, y + 1.)))
                    && !walls.iter().any(|&(u, width)| {
                        (u.x - gap.0).abs() < width && (u.y - gap.1).abs() < width
                    })
                    && closest.is_none_or(|prior| distance(gap, guard) < distance(prior, guard))
                {
                    closest = Some(gap);
                }
            }
        }
    }
    closest
}

fn completed_nexuses(world: &World) -> impl Iterator<Item = &Unit> {
    world
        .allies
        .values()
        .filter(|u| u.kind == 59 && live_ground(world, u))
}

fn observed_door(world: &World, pathable: impl Fn(Point) -> bool) -> Option<(Point, Point)> {
    let zealots = world
        .allies
        .values()
        .filter(|u| u.kind == ZEALOT && live_ground(world, u));
    completed_nexuses(world)
        .filter_map(|nexus| {
            let home = xy(nexus);
            let guard = zealots
                .clone()
                .filter(|u| distance(xy(u), home) <= HOME_RADIUS + GUARD_DISTANCE)
                .min_by(|a, b| {
                    distance(xy(a), home)
                        .total_cmp(&distance(xy(b), home))
                        .then(a.tag.cmp(&b.tag))
                })?;
            let gap = find_gap(world, home, xy(guard), &pathable)?;
            let walk = distance(xy(guard), gap);
            (walk <= GUARD_DISTANCE).then_some((walk, nexus.tag, gap, home))
        })
        .min_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)))
        .map(|(_, _, gap, home)| (gap, home))
}

impl Routes {
    pub(crate) fn guard_tag(&self) -> Option<u64> {
        self.active_guard
    }

    pub(crate) fn guard_gap(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        verified_gap: Option<Point>,
        orders: &mut Vec<Candidate>,
    ) {
        let pathable = |(x, y)| map.pathable(x, y);
        let door = if let Some(gap) = verified_gap.filter(|&point| pathable(point)) {
            completed_nexuses(world)
                .min_by(|a, b| {
                    distance(xy(a), gap)
                        .total_cmp(&distance(xy(b), gap))
                        .then(a.tag.cmp(&b.tag))
                })
                .map(|nexus| (gap, xy(nexus)))
        } else {
            observed_door(world, pathable)
        };
        let Some((gap, home)) = door else {
            self.guard = None;
            self.active_guard = None;
            return;
        };
        self.guard_at(world, data, Some(gap), home, pathable, orders);
    }

    fn guard_at(
        &mut self,
        world: &World,
        data: &UnitData,
        gap: Option<Point>,
        home: Point,
        pathable: impl Fn(Point) -> bool,
        orders: &mut Vec<Candidate>,
    ) {
        self.active_guard = None;
        let Some(gap) = gap else {
            self.guard = None;
            return;
        };
        let old = self.guard.and_then(|(tag, point)| {
            (point == gap)
                .then(|| world.allies.get(&tag))
                .flatten()
                .filter(|u| live_ground(world, u) && distance(xy(u), gap) <= GUARD_DISTANCE)
        });
        let danger = ground_contact(world, gap, |enemy| {
            // An unarmed building can stay visible after the last attacker
            // dies. It does not need a Zealot holding the door indefinitely.
            enemy.kind == 24 // A Bunker can shelter weapons of its passengers.
                || data.units.get(&enemy.kind).is_none_or(|kind| {
                    !kind.structure || kind.movement_speed > 0. || kind.ground_range > 0.
                })
        });
        let transit = world.allies.values().any(|u| {
            old.is_none_or(|guard| guard.tag != u.tag)
                && live_ground(world, u)
                && requests_passage(u, gap)
        }) || orders.iter().any(|order| {
            let Target::Point { x, y } = order.target else {
                return false;
            };
            order.tags.iter().any(|tag| {
                old.is_none_or(|guard| guard.tag != *tag)
                    && world
                        .allies
                        .get(tag)
                        .is_some_and(|u| live_ground(world, u) && route_near_gap(u, (x, y), gap))
            })
        });

        if danger > DEPOT_RAISE_DISTANCE || danger > IMMINENT_BREACH && transit {
            if danger > DEPOT_CLEAR_DISTANCE {
                clear_firing_lane(world, data, gap, home, &pathable, orders);
            }
            let releasing = old.filter(|guard| {
                distance(xy(guard), gap) <= PASSAGE_CLEARANCE
                    || has_guard_order(guard, MOVE, Target::Point { x: gap.0, y: gap.1 })
            });
            if let Some(guard) = releasing
                && let Some(dir) = direction_to(gap, home)
                && let Some(inside) = [2., 2.5, 3.]
                    .into_iter()
                    .flat_map(|step| {
                        [0., 0.75, -0.75].into_iter().map(move |side| {
                            (
                                gap.0 + step * dir.0 - side * dir.1,
                                gap.1 + step * dir.1 + side * dir.0,
                            )
                        })
                    })
                    // The nearest Nexus can be across the ramp. If the
                    // direction to it runs into a wall, follow the planned
                    // passage back inside, including around a corner.
                    .chain(
                        world
                            .wall
                            .iter()
                            .filter(|wall| wall.gap == Some(gap))
                            .flat_map(|wall| {
                                wall.passage
                                    .iter()
                                    .copied()
                                    .skip_while(|&p| p != gap)
                                    .filter(|&p| distance(gap, p) > PASSAGE_CLEARANCE)
                            }),
                    )
                    .find(|&point| {
                        pathable(point)
                            && world.allies.values().all(|unit| {
                                let Some(half) = wall_half_width(unit) else {
                                    return true;
                                };
                                !live_ground(world, unit)
                                    || (unit.x - point.0).abs() >= half + guard.radius
                                    || (unit.y - point.1).abs() >= half + guard.radius
                            })
                    })
            {
                self.request_guard(
                    guard,
                    MOVE,
                    Target::Point {
                        x: inside.0,
                        y: inside.1,
                    },
                    false,
                    orders,
                );
            }
            self.guard = releasing.map(|guard| (guard.tag, gap));
            return;
        }
        let guard = old.or_else(|| {
            world
                .allies
                .values()
                .filter(|u| {
                    u.kind == ZEALOT
                        && live_ground(world, u)
                        && distance(xy(u), gap) <= GUARD_DISTANCE
                })
                .min_by(|a, b| {
                    distance(xy(a), gap)
                        .total_cmp(&distance(xy(b), gap))
                        .then(a.tag.cmp(&b.tag))
                })
        });
        let Some(guard) = guard else {
            self.guard = None;
            return;
        };
        self.guard = Some((guard.tag, gap));
        let at_gap = distance(xy(guard), gap) <= HOLD_DISTANCE;
        let (ability, target) = if at_gap {
            (HOLD, Target::None)
        } else {
            (MOVE, Target::Point { x: gap.0, y: gap.1 })
        };
        let queued_move = !at_gap && queued_guard_move(world, data, guard, gap);
        self.request_guard(guard, ability, target, queued_move, orders);
    }

    fn request_guard(
        &mut self,
        guard: &Unit,
        ability: u32,
        target: Target,
        queued_move: bool,
        orders: &mut Vec<Candidate>,
    ) {
        if orders
            .iter()
            .any(|order| order.intent == Intent::Escape && order.tags.contains(&guard.tag))
        {
            return;
        }
        self.active_guard = Some(guard.tag);
        if queued_move || has_guard_order(guard, ability, target) {
            claim_guard(orders, guard.tag);
        } else {
            guard_command(orders, guard.tag, ability, target);
        }
    }
}

// A ranged unit can stop at first contact just outside the door. When a
// follower needs the same lane, spend the reload stepping toward a harmless
// target. Never pull a ready shooter or interrupt a different queued task.
fn clear_firing_lane(
    world: &World,
    data: &UnitData,
    gap: Point,
    home: Point,
    pathable: impl Fn(Point) -> bool,
    orders: &mut Vec<Candidate>,
) {
    for u in world.allies.values() {
        if !live_ground(world, u) || u.cooldown <= 0. || distance(xy(u), gap) > TRANSIT_DISTANCE {
            continue;
        }
        let Some(first) = u.orders.first() else {
            continue;
        };
        let Some(target) = first.target_tag().and_then(|t| world.enemies.get(&t)) else {
            continue;
        };
        let Some(kind) = data.units.get(&u.kind) else {
            continue;
        };
        // Spend at most the remaining reload, leaving room to stop outside
        // the target footprint. A partial step can leave the lane occupied.
        let step = (kind.movement_speed * u.cooldown / 16.)
            .min(TRANSIT_DISTANCE)
            .min(distance(xy(u), xy(target)) - target.radius - u.radius);
        if kind.ground_range <= 2. * u.radius
            || u.radius <= 0.
            || step < 2. * u.radius
            || distance(xy(u), home) <= distance(gap, home)
            || !enemy_visible(world, target)
            || !data
                .units
                .get(&target.kind)
                .is_some_and(|k| k.structure && k.ground_range == 0.)
            || u.orders.iter().any(|o| {
                !matches!(o.ability, ATTACK | 3674)
                    || (!o.targets_unit(target.tag) && o.point_xy() != Some(xy(target)))
            })
            || orders
                .iter()
                .any(|o| o.intent != Intent::Routine && o.tags.contains(&u.tag))
        {
            continue;
        }
        let Some(dir) = direction_to(xy(u), xy(target)) else {
            continue;
        };
        let next = (u.x + dir.0 * step, u.y + dir.1 * step);
        if !pathable(next)
            || distance(next, gap) <= distance(xy(u), gap)
            || !world.allies.values().any(|other| {
                other.tag != u.tag
                    && live_ground(world, other)
                    && distance(xy(other), gap) < distance(xy(u), gap)
                    && distance(xy(other), xy(u)) <= u.radius + other.radius + HOLD_DISTANCE
                    && other
                        .orders
                        .iter()
                        .any(|o| o.targets_unit(target.tag) || o.point_xy() == Some(xy(target)))
            })
        {
            continue;
        }
        guard_command(
            orders,
            u.tag,
            MOVE,
            Target::Point {
                x: next.0,
                y: next.1,
            },
        );
        return;
    }
}

fn direction_to(from: Point, to: Point) -> Option<Point> {
    let distance = distance(from, to);
    (distance >= 2.).then(|| ((to.0 - from.0) / distance, (to.1 - from.1) / distance))
}

fn guard_move_matches(order: &Order, point: Point) -> bool {
    matches!(order.ability, MOVE | MOVE_MOVE)
        && order
            .point_xy()
            .is_some_and(|p| distance(p, point) <= HOLD_DISTANCE)
}

fn queued_guard_move(world: &World, data: &UnitData, guard: &Unit, gap: Point) -> bool {
    // SC2 can report a local Attack ahead of the accepted Move. Keep that
    // Move while the attack can fire in place. An attack-move or a chase
    // can take the guard out of position and must still be interrupted.
    let [attack, step] = guard.orders.as_slice() else {
        return false;
    };
    if !matches!(attack.ability, ATTACK | ATTACK_ATTACK) || !guard_move_matches(step, gap) {
        return false;
    }
    let Some(enemy) = attack.target_tag().and_then(|t| world.enemies.get(&t)) else {
        return false;
    };
    let Some(weapon) = data
        .units
        .get(&guard.kind)
        .filter(|kind| kind.ground_range > 0.)
    else {
        return false;
    };
    live_ground(world, enemy)
        && enemy_visible(world, enemy)
        && distance(xy(guard), xy(enemy)) <= weapon.ground_range + guard.radius + enemy.radius
}

fn has_guard_order(unit: &Unit, ability: u32, target: Target) -> bool {
    if ability == HOLD {
        // Under contact SC2 can report Attack first and our accepted Hold
        // second. Preserve it unless the current order is taking the guard
        // away from the door.
        let leaving = unit.orders.first().is_some_and(|order| {
            matches!(order.ability, MOVE | MOVE_MOVE)
                && order
                    .point_xy()
                    .is_some_and(|p| distance(xy(unit), p) > HOLD_DISTANCE)
        });
        return !leaving
            && unit
                .orders
                .iter()
                .any(|o| matches!(o.ability, HOLD | HOLD_POSITION));
    }
    match (ability, target) {
        (MOVE, Target::Point { x, y }) => unit
            .orders
            .first()
            .is_some_and(|order| guard_move_matches(order, (x, y))),
        _ => false,
    }
}

fn claim_guard(orders: &mut Vec<Candidate>, tag: u64) {
    orders.retain_mut(|order| {
        if order.intent == Intent::Routine {
            order.tags.retain(|&other| other != tag);
        }
        !order.tags.is_empty()
    });
}

fn guard_command(orders: &mut Vec<Candidate>, tag: u64, ability: u32, target: Target) {
    claim_guard(orders, tag);
    orders.push(Candidate {
        source: WALL_GUARD,
        ability,
        tags: vec![tag],
        target,
        intent: Intent::Routine,
        value: 2,
        events: NonZeroU32::MIN,
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOAL: Target = Target::Point { x: 20., y: 25. };

    fn order() -> Candidate {
        Candidate {
            source: ARMY,
            ability: ATTACK,
            tags: vec![1],
            intent: Intent::Routine,
            target: GOAL,
            value: 1,
            events: NonZeroU32::MIN,
        }
    }

    fn stuck() -> (World, Routes) {
        let mut w = World::default();
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                radius: 0.5,
                health: 40.,
                progress: 1.,
                ..Unit::default()
            },
        );
        let mut r = Routes::default();
        let attack = Action::UnitCommand {
            ability: ATTACK,
            target: GOAL,
            tags: vec![1],
            queue: false,
        };
        for t in [4, 8] {
            w.tick = t;
            r.accepted(&w, &attack, true);
        }
        w.tick = 12;
        (w, r)
    }

    #[test]
    fn suppress_only_identical_idle_retries_and_allow_new_tasks() {
        let (mut w, mut r) = stuck();
        let mut orders = vec![
            order(),
            Candidate {
                tags: vec![1, 2],
                ..order()
            },
            Candidate {
                target: Target::Unit(8),
                ..order()
            },
            Candidate {
                intent: Intent::Escape,
                ..order()
            },
            Candidate {
                target: Target::Point { x: 2., y: 8. },
                ..order()
            },
            Candidate {
                source: GUARDS,
                ..order()
            },
            Candidate {
                intent: Intent::Queue,
                ..order()
            },
        ];
        r.filter(&w, &mut orders);
        assert_eq!(orders.len(), 6);
        assert_eq!(orders[0].tags, vec![2]);
        assert!(orders[1..].iter().all(|o| o.tags == [1]));
        w.tick = 16;
        let mut retry = vec![order()];
        r.filter(&w, &mut retry);
        assert_eq!(retry.len(), 1);
    }

    #[test]
    fn progress_expiry_death_or_reassignment_forget_the_failed_route() {
        for case in 0..4 {
            let (mut w, mut r) = stuck();
            match case {
                0 => w.allies.get_mut(&1).unwrap().x = 1.,
                1 => w.tick += 2 * MAX_DELAY,
                2 => {
                    w.allies.remove(&1);
                }
                _ => r.accepted(
                    &w,
                    &Action::UnitCommand {
                        ability: 16,
                        target: GOAL,
                        tags: vec![1],
                        queue: false,
                    },
                    false,
                ),
            }
            r.filter(&w, &mut vec![]);
            assert!(r.attempts.is_empty());
        }
    }

    #[test]
    fn blocked_expansion_only_opens_completed_local_depots_away_from_ground_contact() {
        let mut world = World::default();
        let routes = Routes::default();
        for (tag, x, progress) in [(1, 8., 1.), (2, 60., 1.), (3, 3., 0.5)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    x,
                    progress,
                    kind: DEPOT,
                    health: 400.,
                    ..Default::default()
                },
            );
        }
        let mut orders = Vec::new();
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
        routes.exits(
            &world,
            &UnitData::default(),
            Some((0., 0.)),
            &mut orders,
            std::iter::empty(),
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, LOWER);
        assert_eq!(orders[0].tags, [1]);
        orders.clear();
        world.enemies.insert(
            4,
            Unit {
                tag: 4,
                health: 40.,
                ..Default::default()
            },
        );
        routes.exits(
            &world,
            &UnitData::default(),
            Some((0., 0.)),
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
    }

    #[test]
    fn lower_only_adjacent_safe_depots_for_a_finished_unit_still_in_the_queue() {
        let mut world = World::default();
        let routes = Routes::default();
        let mut orders = Vec::new();
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 27,
                health: 500.,
                radius: 1.8125,
                progress: 1.,
                order_progress: 0.99,
                orders: vec![mothman::world::Order {
                    ability: 591,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        for (tag, x) in [(2, 2.5), (3, 6.)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: DEPOT,
                    x,
                    progress: 1.,
                    health: 400.,
                    radius: 1.25,
                    ..Default::default()
                },
            );
        }
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
        world.allies.get_mut(&1).unwrap().order_progress = 1.;
        world.enemies.insert(
            4,
            Unit {
                tag: 4,
                health: 40.,
                ..Default::default()
            },
        );
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
        world.enemies.clear();
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, LOWER);
        assert_eq!(orders[0].tags, [2]);
        orders.clear();
        world.allies.get_mut(&1).unwrap().orders.clear();
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
    }

    #[test]
    fn open_only_a_safe_nearby_exit_and_close_it_on_ground_contact() {
        let (mut w, mut r) = stuck();
        let depot = |tag, x| Unit {
            tag,
            x,
            kind: DEPOT,
            radius: 1.,
            progress: 1.,
            health: 400.,
            ..Unit::default()
        };
        w.allies.insert(2, depot(2, 1.5));
        w.allies.insert(3, depot(3, 9.));
        w.enemies.insert(
            4,
            Unit {
                tag: 4,
                health: 30.,
                ..Unit::default()
            },
        );
        let mut orders = vec![];
        r.exits(
            &w,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
        w.enemies.get_mut(&4).unwrap().flying = true;
        // Slowing a repeat order must not authorize lowering a Depot.
        r.exits(
            &w,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
        r.open_on_retry = true;
        r.exits(
            &w,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, LOWER);
        assert_eq!(orders[0].tags, [2]);
        orders.clear();
        w.allies.get_mut(&2).unwrap().kind = LOWERED;
        w.allies.get_mut(&1).unwrap().x = -0.1;
        w.enemies.get_mut(&4).unwrap().flying = false;
        r.exits(
            &w,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert_eq!(orders[0].ability, RAISE);
        orders.clear();
        r.accepted(
            &w,
            &Action::UnitCommand {
                ability: LOWER,
                target: Target::None,
                tags: vec![2],
                queue: false,
            },
            false,
        );
        r.exits(
            &w,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, RAISE);
        assert_eq!(orders[0].tags, [2]);
    }

    fn ground_unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            health: 40.,
            radius: 0.5,
            progress: 1.,
            ..Unit::default()
        }
    }

    #[test]
    fn a_reloading_shooter_can_make_room_for_a_blocked_follower() {
        use mothman::world::{Order, UnitType};
        let mut data = UnitData::default();
        data.units.insert(
            74,
            UnitType {
                ground_range: 6.,
                movement_speed: 3.,
                ..Default::default()
            },
        );
        data.units.insert(
            90,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let mut w = World::default();
        let mut leader = ground_unit(1, 74, 12., 10.);
        leader.orders.push(Order::unit(ATTACK, 3));
        let mut follower = ground_unit(2, 74, 11., 10.);
        follower.orders.push(Order::point(ATTACK, 18., 10.));
        w.enemies.insert(3, ground_unit(3, 90, 18., 10.));
        w.allies.insert(1, leader);
        w.allies.insert(2, follower);
        let run = |world: &World, allowed: bool| {
            let mut orders = Vec::new();
            clear_firing_lane(
                world,
                &data,
                (10., 10.),
                (0., 10.),
                |_| allowed,
                &mut orders,
            );
            orders
        };
        assert!(run(&w, true).is_empty());
        w.allies.get_mut(&1).unwrap().cooldown = 12.;
        assert!(run(&w, false).is_empty());
        let orders = run(&w, true);
        assert_eq!(orders[0].tags, [1]);
        assert_eq!(orders[0].target, Target::Point { x: 14.25, y: 10. });
        w.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: HOLD,
            ..Default::default()
        });
        assert!(run(&w, true).is_empty());
        w.allies.get_mut(&1).unwrap().orders.pop();
        w.allies.remove(&2);
        assert!(run(&w, true).is_empty());
    }

    #[test]
    fn returning_defenders_can_pass_a_closed_gate_until_a_breach_is_imminent() {
        let mut w = World::default();
        w.allies.insert(1, ground_unit(1, DEPOT, 0., 0.));
        w.allies.insert(2, ground_unit(2, 48, -2., 0.));
        w.enemies.insert(3, ground_unit(3, 49, 9., 0.));
        let opens = |world: &World| {
            let mut orders = Vec::new();
            Routes::default().exits(
                world,
                &UnitData::default(),
                None,
                &mut orders,
                [2].into_iter(),
            );
            orders
                .iter()
                .any(|order| order.ability == LOWER && order.tags == [1])
        };
        assert!(!opens(&w));
        w.allies
            .get_mut(&2)
            .unwrap()
            .orders
            .push(mothman::world::Order::point(ATTACK, 9., 0.));
        assert!(opens(&w));
        w.enemies.get_mut(&3).unwrap().x = IMMINENT_BREACH;
        assert!(!opens(&w));
    }

    #[test]
    fn depot_stays_open_for_transit_until_breach_and_never_raises_into_a_unit() {
        let mut world = World::default();
        let routes = Routes::default();
        world.allies.insert(1, ground_unit(1, LOWERED, 0., 0.));
        let mut passing = ground_unit(2, ZEALOT, -2., 0.);
        passing
            .orders
            .push(mothman::world::Order::point(MOVE, 3., 0.));
        world.allies.insert(2, passing);
        world.enemies.insert(3, ground_unit(3, 105, 9., 0.));
        let mut orders = Vec::new();
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
        world.enemies.get_mut(&3).unwrap().x = 4.;
        world.allies.get_mut(&2).unwrap().x = 0.;
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
        world.allies.get_mut(&2).unwrap().x = 2.;
        world.enemies.get_mut(&3).unwrap().x = 0.75;
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert!(orders.is_empty());
        world.enemies.get_mut(&3).unwrap().x = 1.25;
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert_eq!(orders[0].ability, RAISE);
        orders.clear();
        world.enemies.clear();
        world.allies.get_mut(&1).unwrap().kind = DEPOT;
        world.allies.get_mut(&2).unwrap().orders[0].target =
            mothman::world::OrderTarget::from_point_raw(-3., 0.);
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert_eq!(orders[0].ability, LOWER);
    }

    #[test]
    fn zealot_holds_the_observed_gap_under_contact_then_clears_passage() {
        let mut world = World::default();
        world.allies.insert(1, ground_unit(1, 62, 10.5, 10.5));
        world.allies.insert(2, ground_unit(2, 60, 14., 10.));
        world.allies.insert(3, ground_unit(3, ZEALOT, 12.5, 8.));
        world.enemies.insert(4, ground_unit(4, 105, 12.5, 15.));
        let home = (12.5, 5.);
        let gap = find_gap(&world, home, (12.5, 8.), |_| true);
        assert_eq!(gap, Some((12.5, 10.5)));
        assert_eq!(find_gap(&world, home, (12.5, 8.), |p| Some(p) != gap), None);
        let mut routes = Routes::default();
        let mut orders = Vec::new();
        routes.guard_at(
            &world,
            &UnitData::default(),
            gap,
            home,
            |_| true,
            &mut orders,
        );
        assert_eq!(orders[0].ability, MOVE);
        assert_eq!(orders[0].tags, [3]);
        world.allies.get_mut(&3).unwrap().y = 10.5;
        orders.clear();
        routes.guard_at(
            &world,
            &UnitData::default(),
            gap,
            home,
            |_| true,
            &mut orders,
        );
        assert_eq!(orders[0].ability, HOLD);
        world.enemies.get_mut(&4).unwrap().flying = true;
        orders.clear();
        routes.guard_at(
            &world,
            &UnitData::default(),
            gap,
            home,
            |_| true,
            &mut orders,
        );
        assert_eq!(orders[0].ability, MOVE);
        assert_eq!(orders[0].target, Target::Point { x: 12.5, y: 8.5 });
    }

    #[test]
    fn opens_only_the_safe_depot_near_trapped_units_or_a_proposed_march() {
        let mut world = World::default();
        let routes = Routes::default();
        world.allies.insert(1, ground_unit(1, DEPOT, 0., 0.));
        world.allies.insert(2, ground_unit(2, DEPOT, 7., 0.));
        world.allies.insert(3, ground_unit(3, 48, -2., 0.));
        let mut orders = Vec::new();
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            [3].into_iter(),
        );
        assert_eq!(orders[0].tags, [1]);
        let march = Candidate {
            source: ARMY,
            tags: vec![3],
            ability: ATTACK,
            target: Target::Point { x: 4., y: 0. },
            intent: Intent::Routine,
            value: 1,
            events: NonZeroU32::MIN,
        };
        orders.clear();
        orders.push(march);
        assert!(world.allies[&3].orders.is_empty());
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            std::iter::empty(),
        );
        assert_eq!(orders[1].tags, [1]);
        orders.truncate(1);
        world.enemies.insert(4, ground_unit(4, 105, 3., 0.));
        routes.exits(
            &world,
            &UnitData::default(),
            None,
            &mut orders,
            [3].into_iter(),
        );
        assert_eq!(orders.len(), 1);
    }

    #[test]
    fn natural_wall_door_remains_eligible_with_an_earlier_main_nexus() {
        let mut world = World::default();
        let units = [
            (1, 59, 33.5, 138.5),
            (2, 59, 32.5, 113.5),
            (3, 62, 38.5, 104.5),
            (4, 1910, 34., 104.),
            (5, 60, 36., 106.),
            (6, 62, 37.5, 101.5),
            (7, 72, 33.5, 101.5),
            (8, ZEALOT, 35.37, 101.95),
        ];
        for (tag, kind, x, y) in units {
            world.allies.insert(tag, ground_unit(tag, kind, x, y));
        }
        assert_eq!(
            observed_door(&world, |_| true),
            Some(((35.5, 101.5), (32.5, 113.5)))
        );
    }

    #[test]
    fn neighboring_barracks_does_not_count_as_a_unit_inside_the_depot() {
        let mut world = World::default();
        let mut barracks = ground_unit(2, 21, -2.5, 0.5);
        barracks.radius = 1.8125;
        world.allies.insert(1, ground_unit(1, LOWERED, 0., 0.));
        world.allies.insert(2, barracks);
        world.enemies.insert(3, ground_unit(3, 105, 5., 0.));
        let mut data = UnitData::default();
        data.units.insert(
            21,
            mothman::world::UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let mut orders = Vec::new();
        Routes::default().exits(&world, &data, None, &mut orders, std::iter::empty());
        assert_eq!(orders[0].ability, RAISE);
    }

    #[test]
    fn maintains_guard_ownership_without_duplicating_orders_or_displacing_escape() {
        let mut world = World::default();
        let mut routes = Routes::default();
        let gap = Some((12.5, 10.5));
        let home = (12.5, 5.);
        let mut zealot = ground_unit(1, ZEALOT, 12.5, 10.5);
        zealot.orders.push(mothman::world::Order {
            ability: HOLD_POSITION,
            ..Default::default()
        });
        world.allies.insert(1, zealot);
        world.enemies.insert(2, ground_unit(2, 105, 12.5, 14.));
        let mut orders = Vec::new();
        routes.guard_at(
            &world,
            &UnitData::default(),
            gap,
            home,
            |_| true,
            &mut orders,
        );
        assert_eq!(routes.guard_tag(), Some(1));
        assert!(orders.is_empty());

        let mut escape = order();
        escape.intent = Intent::Escape;
        orders.push(escape);
        routes.guard_at(
            &world,
            &UnitData::default(),
            gap,
            home,
            |_| true,
            &mut orders,
        );
        assert_eq!(routes.guard_tag(), None);
        assert_eq!(orders[0].intent, Intent::Escape);

        world.enemies.clear();
        world.allies.get_mut(&1).unwrap().orders[0] =
            mothman::world::Order::point(MOVE_MOVE, 12.5, 8.55);
        orders.clear();
        routes.guard_at(
            &world,
            &UnitData::default(),
            gap,
            home,
            |_| true,
            &mut orders,
        );
        assert_eq!(routes.guard_tag(), Some(1));
        assert!(orders.is_empty());

        world.allies.get_mut(&1).unwrap().y = 8.7;
        routes.guard_at(
            &world,
            &UnitData::default(),
            gap,
            home,
            |_| true,
            &mut orders,
        );
        assert_eq!(routes.guard_tag(), None);
    }

    #[test]
    fn guard_keeps_a_queued_move_while_fighting_in_place() {
        let mut world = World::default();
        let mut routes = Routes::default();
        let gap = (12.5, 10.5);
        let home = (12.5, 5.);
        let mut guard = ground_unit(1, ZEALOT, 12.5, 10.);
        guard.orders = vec![Order::unit(ATTACK, 2), Order::point(MOVE_MOVE, 12.5, 10.45)];
        world.allies.insert(1, guard);
        world.enemies.insert(2, ground_unit(2, 105, 12.5, 11.));
        let mut data = UnitData::default();
        data.units.insert(
            ZEALOT,
            mothman::world::UnitType {
                ground_range: 0.1,
                ..Default::default()
            },
        );

        let mut orders = vec![order()];
        routes.guard_at(&world, &data, Some(gap), home, |_| true, &mut orders);
        assert_eq!(routes.guard_tag(), Some(1));
        assert!(orders.is_empty());

        let mut escape = order();
        escape.intent = Intent::Escape;
        orders.push(escape);
        routes.guard_at(&world, &data, Some(gap), home, |_| true, &mut orders);
        assert_eq!(routes.guard_tag(), None);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].intent, Intent::Escape);

        // The same queue is no longer safe if the active target retreats
        // beyond reach. Reassert the move rather than let the guard chase.
        world.enemies.get_mut(&2).unwrap().y = 13.;
        orders.clear();
        routes.guard_at(&world, &data, Some(gap), home, |_| true, &mut orders);
        assert_eq!(routes.guard_tag(), Some(1));
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, MOVE);
        assert_eq!(orders[0].target, Target::Point { x: gap.0, y: gap.1 });
    }

    #[test]
    fn guard_only_accepts_an_immediate_queue_for_the_requested_point() {
        let gap = (12.5, 10.5);
        let mut world = World::default();
        world.enemies.insert(2, ground_unit(2, 105, 12.5, 11.));
        let mut data = UnitData::default();
        data.units.insert(
            ZEALOT,
            mothman::world::UnitType {
                ground_range: 0.1,
                ..Default::default()
            },
        );
        let mut guard = ground_unit(1, ZEALOT, 12.5, 10.);
        let attack = Order::unit(ATTACK_ATTACK, 2);
        let step = Order::at_point(MOVE, gap);
        let away = Order::point(MOVE, 12.5, 8.5);
        let march = Order::at_point(ATTACK, gap);

        guard.orders = vec![attack, step];
        assert!(queued_guard_move(&world, &data, &guard, gap));
        for orders in [
            vec![march, step],
            vec![away, step],
            vec![attack, away],
            vec![attack, away, step],
            vec![attack, step, away],
        ] {
            guard.orders = orders;
            assert!(!queued_guard_move(&world, &data, &guard, gap));
        }

        guard.orders = vec![attack, step];
        world.dead_units.push(2);
        assert!(!queued_guard_move(&world, &data, &guard, gap));
    }

    #[test]
    fn queued_hold_survives_combat_and_unarmed_remnants_release_the_guard() {
        let mut world = World::default();
        let mut routes = Routes::default();
        let gap = Some((12.5, 10.5));
        let home = (12.5, 5.);
        let mut zealot = ground_unit(1, ZEALOT, 12.5, 10.5);
        zealot.orders = vec![
            mothman::world::Order::unit(ATTACK, 2),
            mothman::world::Order {
                ability: HOLD,
                ..Default::default()
            },
        ];
        world.allies.insert(1, zealot);
        world.enemies.insert(2, ground_unit(2, 105, 12.5, 14.));
        world.enemies.insert(3, ground_unit(3, 90, 12.5, 20.));
        let mut data = UnitData::default();
        data.units.insert(
            90,
            mothman::world::UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let mut orders = Vec::new();
        routes.guard_at(&world, &data, gap, home, |_| true, &mut orders);
        assert_eq!(routes.guard_tag(), Some(1));
        assert!(orders.is_empty());

        world.enemies.remove(&2);
        routes.guard_at(&world, &data, gap, home, |_| true, &mut orders);
        assert_eq!(orders[0].ability, MOVE);

        // A new nearby enemy overrides the release order, even if the
        // previous Hold still appears later in SC2's order list.
        let zealot = world.allies.get_mut(&1).unwrap();
        zealot.orders[0] = mothman::world::Order::point(MOVE, 12.5, 8.5);
        world.enemies.insert(4, ground_unit(4, 105, 12.5, 14.));
        orders.clear();
        routes.guard_at(&world, &data, gap, home, |_| true, &mut orders);
        assert_eq!(orders[0].ability, HOLD);
    }

    #[test]
    fn a_blocked_guard_follows_the_passage_inside_even_when_the_nearest_base_is_outside() {
        let mut world = World::default();
        let gap = (10.5, 10.5);
        let outside = (13.5, 10.5);
        let inside = (8.5, 10.5);
        world.wall = Some(mothman::world::Wall {
            gap: Some(gap),
            passage: vec![outside, gap, (9.5, 10.5), inside],
            supply: vec![(10., 12.)],
            production: vec![],
        });
        let mut guard = ground_unit(1, ZEALOT, gap.0, gap.1);
        guard.orders.push(mothman::world::Order {
            ability: HOLD_POSITION,
            ..Default::default()
        });
        world.allies.insert(1, guard);
        world.allies.insert(2, ground_unit(2, 60, 10., 12.));
        let mut routes = Routes {
            guard: Some((1, gap)),
            ..Default::default()
        };
        let mut orders = Vec::new();
        routes.guard_at(
            &world,
            &UnitData::default(),
            Some(gap),
            (10.5, 20.5),
            |p| p.1 <= gap.1,
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, MOVE);
        assert_eq!(
            orders[0].target,
            Target::Point {
                x: inside.0,
                y: inside.1
            }
        );
        assert_eq!(routes.guard_tag(), Some(1));
    }

    #[test]
    fn release_can_step_laterally_around_a_building_on_the_home_side() {
        let mut world = World::default();
        let mut routes = Routes::default();
        let gap = (35.5, 101.5);
        let home = (32.5, 113.5);
        world.allies.insert(1, ground_unit(1, ZEALOT, gap.0, gap.1));
        world.allies.insert(2, ground_unit(2, 1910, 34., 104.));
        routes.guard = Some((1, gap));
        let mut orders = Vec::new();
        routes.guard_at(
            &world,
            &UnitData::default(),
            Some(gap),
            home,
            |_| true,
            &mut orders,
        );
        let Target::Point { x, y } = orders[0].target else {
            panic!("expected release point")
        };
        assert_eq!(orders[0].ability, MOVE);
        assert!(x >= 35.5 && y > gap.1);
    }

    #[test]
    fn w30_trapped_tank_lowers_interior_pocket_depot_within_7_tiles_not_wall_depot() {
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            DEPOT,
            mothman::world::UnitType {
                structure: true,
                ..Default::default()
            },
        );
        // Reproduce end#04 trapped Tank at (43, 44) and interior SupplyDepot at (47, 45) (dist 4.12t).
        world.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 33, // SiegeTank
                x: 43.0,
                y: 44.0,
                radius: 0.875,
                progress: 1.0,
                health: 175.0,
                ..Unit::default()
            },
        );
        world.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: DEPOT,
                x: 47.0,
                y: 45.0,
                radius: 1.125,
                progress: 1.0,
                health: 400.0,
                ..Unit::default()
            },
        );
        let routes = Routes::default();
        let mut orders = Vec::new();

        // 1. Safe interior Depot within 7.0 tiles of a confirmed trapped mobile unit lowers cleanly.
        routes.exits(&world, &data, None, &mut orders, std::iter::once(10));
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, LOWER);
        assert_eq!(orders[0].tags, [20]);

        // 2. When a visible ground enemy is within DEPOT_CLEAR_DISTANCE (15.5t), stay raised.
        orders.clear();
        world.enemies.insert(99, ground_unit(99, 73, 55.0, 45.0));
        routes.exits(&world, &data, None, &mut orders, std::iter::once(10));
        assert!(orders.is_empty());

        // 3. A ramp wall Depot (`world.wall.supply`) stays raised under enemy contact, and an
        //    interior Depot beyond TRAPPED_POCKET_DEPOT_RADIUS (7.0t) does not open.
        world.wall = Some(mothman::world::Wall {
            supply: vec![(47.0, 45.0)],
            production: vec![],
            passage: vec![],
            gap: None,
        });
        orders.clear();
        routes.exits(&world, &data, None, &mut orders, std::iter::once(10));
        assert!(
            orders.is_empty(),
            "wall depot must stay raised under enemy contact"
        );

        world.enemies.clear();
        world.wall = None;
        world.allies.insert(
            21,
            Unit {
                tag: 21,
                kind: DEPOT,
                x: 52.0,
                y: 44.0,
                radius: 1.125,
                progress: 1.0,
                health: 400.0,
                ..Unit::default()
            },
        );
        orders.clear();
        routes.exits(&world, &data, None, &mut orders, std::iter::once(10));
        assert_eq!(orders.len(), 1);
        assert_eq!(
            orders[0].tags,
            [20],
            "only interior Depot within 7.0t lowers"
        );
    }
}
