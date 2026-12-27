//! Find a mineral-walk endpoint without claiming or changing the order.

use super::{MapInfo, Point, distance_sq, xy};
use crate::perception::{clears, ground_range, visible_beams};
use crate::world::{Unit, UnitData, World};
use std::collections::BTreeMap;

use crate::perception::{LOCAL_WORKER_RADIUS, MINERAL_RADIUS, enemy_visible};

pub fn escape_patch(world: &World, data: &UnitData, worker: &Unit, threat: &Unit) -> Option<u64> {
    choose_patch(world, data, worker, threat, None)
}

/// A defender still belongs to its original mineral line while attacking.
pub(super) fn choose_patch(
    world: &World,
    data: &UnitData,
    worker: &Unit,
    threat: &Unit,
    assigned_patch: Option<u64>,
) -> Option<u64> {
    let hall = mining_base(world, worker, assigned_patch)?;
    let start = xy(worker);
    let reach = |a: &Unit| reach(world, data, worker, a);
    let primary = reach(threat)?;
    if distance_sq(start, xy(threat)) > primary.powi(2) {
        return None;
    }
    let others: Vec<_> = world
        .enemies
        .values()
        .filter(|u| u.tag != threat.tag)
        .filter_map(|u| reach(u).map(|r| (xy(u), r)))
        .collect();

    let clear = |p| {
        clears(start, p, xy(threat), primary)
            && others
                .iter()
                .all(|&(point, range)| clears(start, p, point, range))
    };
    local_patch(
        world,
        worker,
        hall,
        |p| clear(xy(p)),
        |a, b| super::by_distance(start, a, b),
    )
}

// A worker stops at the near edge. A patch center can be out of reach
// while the worker remains under fire at the mining position.
fn approach(worker: &Unit, resource: &Unit) -> Point {
    let (x, y) = xy(worker);
    let (dx, dy) = (xy(resource).0 - x, xy(resource).1 - y);
    let edge = f64::from(resource.radius + worker.radius);
    let distance = dx.hypot(dy);
    if distance <= edge {
        return (x, y);
    }
    let fraction = 1. - edge / distance;
    (x + fraction * dx, y + fraction * dy)
}

fn local_patch(
    world: &World,
    worker: &Unit,
    hall: &Unit,
    clear: impl Fn(&Unit) -> bool,
    compare: impl Fn(&Unit, &Unit) -> std::cmp::Ordering,
) -> Option<u64> {
    let start = xy(worker);
    let safe = |patch: &Unit| {
        minerals(world, patch)
            && distance_sq(xy(hall), xy(patch)) <= MINERAL_RADIUS.powi(2)
            && distance_sq(start, xy(patch)) <= LOCAL_WORKER_RADIUS.powi(2)
            && clear(patch)
    };
    if world
        .neutral
        .get(&worker.orders.first()?.target)
        .is_some_and(safe)
    {
        return None;
    }
    world
        .neutral
        .values()
        .filter(|patch| safe(patch))
        .min_by(|a, b| compare(a, b))
        .map(|patch| patch.tag)
}

// A short mineral walk sends the miner straight back through the fight.
// Stay on a clear line for as long as possible before the return trip.
fn withdraw(
    world: &World,
    worker: &Unit,
    hall: &Unit,
    clear: impl Fn(Point) -> bool,
) -> Option<u64> {
    local_patch(
        world,
        worker,
        hall,
        |p| clear(approach(worker, p)),
        |a, b| super::by_distance(xy(worker), b, a),
    )
}

fn minerals(world: &World, patch: &Unit) -> bool {
    patch.tag != 0
        && patch.mineral_contents > 0
        && positioned(patch)
        && !world.dead_units.contains(&patch.tag)
        && world
            .visibility(patch.x, patch.y)
            .is_none_or(|state| state == 2)
}

pub(super) fn mining_base<'a>(
    world: &'a World,
    worker: &Unit,
    assigned_patch: Option<u64>,
) -> Option<&'a Unit> {
    let [order] = worker.orders.as_slice() else {
        return None;
    };
    let patch = match order.ability {
        296 | 299 | 1184 | 3667 if worker.buffs.iter().any(|buff| matches!(buff, 271 | 272)) => {
            return local_hall(world, worker, None);
        }
        super::ATTACK | 3674 => assigned_patch?,
        ability if crate::perception::gather(ability) => order.target,
        _ => return None,
    };
    let resource = world.neutral.get(&patch).filter(|p| minerals(world, p))?;
    local_hall(world, worker, Some(resource))
}

fn local_hall<'a>(world: &'a World, worker: &Unit, resource: Option<&Unit>) -> Option<&'a Unit> {
    let town_halls: &[u32] = match worker.kind {
        45 => &[18, 130, 132],
        84 => &[59],
        104 => &[86, 100, 101],
        _ => return None,
    };
    if !alive(worker) || worker.flying || world.dead_units.contains(&worker.tag) {
        return None;
    }
    let target = worker.orders.first()?.target;
    let start = xy(worker);
    world
        .allies
        .values()
        .filter(|u| {
            town_halls.contains(&u.kind)
                && ready_base(world, u)
                && distance_sq(start, xy(u)) <= LOCAL_WORKER_RADIUS.powi(2)
                && match resource {
                    Some(p) => distance_sq(xy(u), xy(p)) <= MINERAL_RADIUS.powi(2),
                    None => target == 0 || target == u.tag,
                }
        })
        .min_by(|a, b| super::by_distance(start, a, b))
}

pub(super) use crate::perception::ground_reach;

fn reach(world: &World, data: &UnitData, worker: &Unit, attacker: &Unit) -> Option<f64> {
    Some(ground_reach(world, data, attacker)? + f64::from(worker.radius.max(0.0)))
}

// An early move can buy time for nearby anti-air. Do not count a
// reinforcement on its way from another base or assume a fair duel.
fn has_cover(world: &World, data: &UnitData, base: &Unit, worker: &Unit) -> bool {
    let local = |u: &Unit| distance_sq(xy(base), xy(u)) <= LOCAL_WORKER_RADIUS.powi(2);
    let guards: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            local(u)
                && distance_sq(xy(worker), xy(u)) <= LOCAL_WORKER_RADIUS.powi(2)
                && alive(u)
                && u.progress >= 1.
                && !u.lifted()
                && !world.dead_units.contains(&u.tag)
                && data
                    .units
                    .get(&u.kind)
                    .is_some_and(|k| k.air_range > 0. && !k.structure)
        })
        .collect();
    let raid: Vec<_> = visible_beams(world).filter(|u| local(u)).collect();
    crate::engagement::can_intercept(&guards, &guards, &raid, data)
}

/// Steer away from a sustained beam. Gather orders can leave a loaded
/// worker returning cargo underneath the attacker. A Move interrupts it.
pub(super) fn evade_beam(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    w: &Unit,
    pressure: &crate::engagement::Pressure,
) -> Option<Point> {
    let start = xy(w);
    let (enemy, range) = visible_beams(world)
        .filter_map(|u| reach(world, data, w, u).map(|r| (u, r)))
        .filter(|(u, r)| {
            let gap = distance_sq(start, xy(u)).sqrt() - r;
            if gap <= 0. {
                return true;
            }
            // Look ahead at most two normal game seconds. Only the front
            // worker can react early, even when several lie on this line.
            gap <= 2. * f64::from(data.units[&u.kind].movement_speed)
                && pressure.beam_approaching(u, w)
                && world
                    .allies
                    .values()
                    .filter(|a| {
                        crate::perception::worker(a)
                            && alive(a)
                            && !a.lifted()
                            && !world.dead_units.contains(&a.tag)
                    })
                    .min_by(|a, b| super::by_distance(xy(u), a, b))
                    .is_some_and(|a| a.tag == w.tag)
        })
        .min_by(|(a, _), (b, _)| super::by_distance(start, a, b))?;
    let base = if w.orders.is_empty() {
        world
            .allies
            .values()
            .filter(|b| {
                matches!(b.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                    && alive(b)
                    && !b.flying
                    && b.progress >= 0.999
                    && !world.dead_units.contains(&b.tag)
                    && distance_sq(start, xy(b)) <= LOCAL_WORKER_RADIUS.powi(2)
            })
            .min_by(|a, b| super::by_distance(start, a, b))?
    } else {
        mining_base(world, w, None)?
    };
    let center = xy(enemy);
    let heading = (start.1 - center.1).atan2(start.0 - center.0);
    // Before contact, open a full weapon radius but leave space for
    // formation offsets inside the mining controller's recovery area.
    // In reach, keep the emergency exit and its wider choice of routes.
    let separation = distance_sq(start, center).sqrt();
    let early = separation > range;
    let (radius, limit) = if early {
        if distance_sq(center, xy(base)) > LOCAL_WORKER_RADIUS.powi(2)
            || !has_cover(world, data, base, w)
        {
            return None;
        }
        (separation + range, MINERAL_RADIUS)
    } else {
        (
            range + f64::from(data.units.get(&w.kind)?.movement_speed),
            LOCAL_WORKER_RADIUS,
        )
    };
    [0., 1., -1., 2., -2., 3., -3., 4., -4.]
        .into_iter()
        .find_map(|step| {
            let angle = heading + step * super::FRAC_PI_8;
            let point = (
                center.0 + radius * angle.cos(),
                center.1 + radius * angle.sin(),
            );
            (distance_sq(xy(base), point) <= limit.powi(2)
                && map.pathable(point.0 as f32, point.1 as f32)
                && (!early || super::clear_footprint(world, data, point))
                && world.enemies.values().all(|u| {
                    reach(world, data, w, u).is_none_or(|r| clears(start, point, xy(u), r))
                }))
            .then_some(point)
        })
}

fn ready_base(world: &World, u: &Unit) -> bool {
    matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
        && alive(u)
        && u.progress >= 0.999
        && !u.flying
        && !world.dead_units.contains(&u.tag)
}

pub(super) const MIN_EVACUATION_GROUP: usize = 4;

pub(super) struct Deadline {
    time: f32,
    // Melee contact only warrants a preemptive exit on the far side.
    front: Option<Point>,
    // Destinations allowed before the hall itself is about to fall.
    early_exits: Vec<u64>,
}

impl Deadline {
    // A lifting hall stops accepting cargo immediately. Use the same
    // route and worker eligibility checks as for an imminent loss.
    pub(super) fn immediate() -> Self {
        Self {
            time: 0.,
            front: None,
            early_exits: Vec::new(),
        }
    }

    fn exit(&self, hall: &Unit, to: Point) -> bool {
        self.front
            .is_none_or(|front| opposite(hall, to, front, f64::from(hall.radius)))
    }
}

// Project the attackers onto the escape direction. Leaving alongside
// them can lead a pursuit straight to the next mineral line.
fn opposite(hall: &Unit, to: Point, (fx, fy): Point, clearance: f64) -> bool {
    let (x, y) = xy(hall);
    let (dx, dy) = (to.0 - x, to.1 - y);
    (x - fx) * dx + (y - fy) * dy >= clearance * dx.hypot(dy)
}

// Miners are at risk when a group can cross into range within a second
// and kill a worker before it can clear the weapon radius. Melee uses
// the existing one-second contact window and opposite-side exits.
fn line_exposed(
    world: &World,
    data: &UnitData,
    base: &Unit,
    shooters: &[&Unit],
    pressure: &crate::engagement::Pressure,
    ranged_exit: Option<Point>,
) -> bool {
    // Use the same group size as Recall. Sparse lines still have individual
    // escapes and the existing deadline when the base is about to fall.
    let ranged = ranged_exit.is_some();
    let mut miners = 0;
    let mut danger = false;
    for w in world.allies.values() {
        if !crate::perception::worker(w)
            || distance_sq(xy(w), xy(base)) > MINERAL_RADIUS.powi(2)
            || mining_base(world, w, None).is_none_or(|b| b.tag != base.tag)
        {
            continue;
        }
        miners += 1;
        if !danger {
            let close: Vec<_> = shooters
                .iter()
                .copied()
                .filter(|e| {
                    reach(world, data, w, e).is_some_and(|r| {
                        let kind = &data.units[&e.kind];
                        let advance = f64::from(kind.movement_speed);
                        if distance_sq(xy(e), xy(w)) <= (r + advance).powi(2) {
                            return true;
                        }
                        // Ground raiders can cut off the return trip before they
                        // reach a miner. For ranged fire, only leave early if
                        // the firing circle lies behind the hall along this exit.
                        if let Some(to) = ranged_exit
                            && (e.flying
                                || kind.structure
                                || advance <= 0.
                                || !opposite(base, to, xy(e), r))
                        {
                            return false;
                        }
                        reach(world, data, base, e).is_some_and(|edge| {
                            distance_sq(xy(e), xy(base)) <= (edge + advance).powi(2)
                        })
                    })
                })
                .collect();
            let mut window = 1.0_f32;
            if ranged
                && let Some(speed) = data
                    .units
                    .get(&w.kind)
                    .map(|k| k.movement_speed)
                    .filter(|&v| v > 0.)
            {
                for e in &close {
                    window = window.max(ground_range(e, &data.units[&e.kind]) / speed);
                }
            }
            danger = (ranged && !close.is_empty() && pressure.affects(&[w.tag]))
                || (close.len() > 1
                    && crate::engagement::exposure(&close, &[w], data)
                        .is_some_and(|(time, _)| time <= window));
        }
        if danger && miners >= MIN_EVACUATION_GROUP {
            return true;
        }
    }
    false
}

// A nearby armed group can hold a line without pulling the workers.
// Use the group's estimated endurance under sustained fire.
fn can_hold(world: &World, data: &UnitData, base: &Unit, raid: &[&Unit]) -> bool {
    let mut guards: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            !crate::perception::worker(u)
                && alive(u)
                && u.progress >= 1.
                && !u.lifted()
                && !world.dead_units.contains(&u.tag)
                && distance_sq(xy(base), xy(u)) <= LOCAL_WORKER_RADIUS.powi(2)
                && data.units.get(&u.kind).is_some_and(|k| {
                    raid.iter().any(|e| {
                        super::in_reach(u, k, e)
                            || (k.movement_speed > 0. && super::weapon_range(k, e) > 0.)
                    })
                })
        })
        .collect();
    guards.sort_unstable_by_key(|u| u.tag);
    let Some((_, clear)) = crate::engagement::exposure(&guards, raid, data) else {
        return false;
    };
    crate::engagement::exposure(raid, &guards, data).is_none_or(|(_, lost)| clear < lost)
}

/// A replacement worker can draw pursuers into another mineral line.
/// Check for a group that can reach the hall within one movement
/// second and that the local defenders cannot clear.
pub fn mineral_line_overrun(world: &World, data: &UnitData, hall: &Unit) -> bool {
    let mut raid: Vec<_> = world
        .enemies
        .values()
        .filter(|e| e.progress >= 1. && !crate::perception::worker(e))
        .filter(|e| {
            reach(world, data, hall, e).is_some_and(|r| {
                let k = &data.units[&e.kind];
                (!k.structure || super::fort::active(e, data))
                    && distance_sq(xy(hall), xy(e)) <= (r + f64::from(k.movement_speed)).powi(2)
            })
        })
        .collect();
    if raid.len() < 2 {
        return false;
    }
    raid.sort_unstable_by_key(|e| e.tag);
    !can_hold(world, data, hall, &raid)
}

// A cliff between bases can send a mineral walk back through the raid.
// Allow a bend of one hall diameter, so a narrow ramp can still connect
// the lines. Start pads can include a blocked town hall footprint.
fn connected(map: &MapInfo, from: &Unit, to: &Unit) -> bool {
    let (x, y) = xy(from);
    let (dx, dy) = (xy(to).0 - x, xy(to).1 - y);
    let length = dx.hypot(dy);
    let width = f64::from(from.radius + to.radius);
    if !length.is_finite() || length <= width || !width.is_finite() || width <= 0. {
        return false;
    }
    let start = (x.floor() as i32, y.floor() as i32);
    let mut seen = std::collections::HashSet::from([start]);
    let mut stack = vec![start];
    while let Some((i, j)) = stack.pop() {
        for pos in [(i + 1, j), (i - 1, j), (i, j + 1), (i, j - 1)] {
            if !seen.insert(pos) {
                continue;
            }
            let next = (f64::from(pos.0) + 0.5, f64::from(pos.1) + 0.5);
            let (a, b) = (next.0 - x, next.1 - y);
            if (a * dy - b * dx).abs() > width * length
                || !(0.0..=length * length).contains(&(a * dx + b * dy))
                || (a.hypot(b) > f64::from(from.radius)
                    && !map.pathable(next.0 as f32, next.1 as f32))
            {
                continue;
            }
            if distance_sq(next, xy(to)) <= (f64::from(to.radius) + 1.).powi(2) {
                return true;
            }
            stack.push(pos);
        }
    }
    false
}

// Plan for the loss of a mining base while the workers still have a way
// out. Estimate hall endurance and check routes once per base.
pub(super) fn deadlines(
    world: &World,
    data: &UnitData,
    pressure: &crate::engagement::Pressure,
    map: Option<&MapInfo>,
) -> BTreeMap<u64, Deadline> {
    let mut deadlines = BTreeMap::new();
    for base in world.allies.values().filter(|u| ready_base(world, u)) {
        let mut shooters = Vec::new();
        let mut line = Vec::new();
        let mut melee = Vec::new();
        let mut raiders = Vec::new();
        for u in world
            .enemies
            .values()
            .filter(|u| ground_reach(world, data, u).is_some())
        {
            let kind = &data.units[&u.kind];
            let in_range = super::in_reach(u, kind, base);
            if ground_range(u, kind) > 2. {
                let reach = f64::from(kind.ground_range + u.radius + kind.movement_speed);
                if distance_sq(xy(base), xy(u)) <= (LOCAL_WORKER_RADIUS + reach).powi(2) {
                    line.push(u);
                }
                if in_range {
                    shooters.push(u);
                }
            } else {
                if in_range {
                    melee.push(u);
                }
                if !kind.structure
                    && !crate::perception::worker(u)
                    && !u.flying
                    && distance_sq(xy(base), xy(u)) <= MINERAL_RADIUS.powi(2)
                {
                    raiders.push(u);
                }
            }
        }
        // A raid behind the patches can kill miners without reaching the
        // hall. Only weapons able to hit the hall determine its lifetime.
        line.sort_unstable_by_key(|u| u.tag);
        let mut early_exits = Vec::new();
        if let Some(map) = map
            && !line.is_empty()
            && !can_hold(world, data, base, &line)
        {
            for b in world
                .allies
                .values()
                .filter(|b| b.tag != base.tag && ready_base(world, b))
            {
                if !line_exposed(world, data, base, &line, pressure, Some(xy(b))) {
                    continue;
                }
                // A blocked straight corridor can still have a route
                // around the ridge. Each miner also checks both endpoints
                // and compares exposure on the available paths in refuge.
                if connected(map, base, b)
                    || map
                        .approach_path(xy(base), xy(b), f64::from(b.radius) + 1.)
                        .is_some()
                {
                    early_exits.push(b.tag);
                }
            }
        }
        let endurance = if shooters.len() > 1
            || shooters
                .first()
                .is_some_and(|gun| super::fort::active(gun, data))
        {
            shooters.sort_unstable_by_key(|u| u.tag);
            crate::engagement::exposure(&shooters, &[base], data).map(|(time, _)| time)
        } else {
            None
        };
        if endurance.is_some() || !early_exits.is_empty() {
            deadlines.insert(
                base.tag,
                Deadline {
                    time: endurance.unwrap_or(f32::INFINITY),
                    front: None,
                    early_exits,
                },
            );
            continue;
        }
        let attacked = melee.len() >= 2 && pressure.affects(&[base.tag]);
        if (!attacked && raiders.len() < 2)
            || world.allies.values().any(|u| {
                !crate::perception::worker(u)
                    && alive(u)
                    && u.progress >= 1.
                    && !u.lifted()
                    && !world.dead_units.contains(&u.tag)
                    && distance_sq(xy(base), xy(u)) <= MINERAL_RADIUS.powi(2)
                    && data
                        .units
                        .get(&u.kind)
                        .is_some_and(|k| ground_range(u, k) > 0.)
            })
        {
            continue;
        }
        // Without cover, start walking while a lethal melee group is
        // approaching. The exit must still lead away from the whole group.
        raiders.sort_unstable_by_key(|u| u.tag);
        let early = map.is_some()
            && raiders.len() >= 2
            && line_exposed(world, data, base, &raiders, pressure, None);
        if early {
            melee = raiders;
        } else if attacked {
            melee.sort_unstable_by_key(|u| u.tag);
        } else {
            continue;
        }
        if let Some((time, _)) = crate::engagement::exposure(&melee, &[base], data) {
            let n = melee.len() as f64;
            let front = melee
                .iter()
                .fold((0., 0.), |(x, y), u| (x + xy(u).0 / n, y + xy(u).1 / n));
            deadlines.insert(
                base.tag,
                Deadline {
                    time,
                    front: Some(front),
                    early_exits: if early {
                        world
                            .allies
                            .values()
                            .filter(|b| b.tag != base.tag && ready_base(world, b))
                            .map(|b| b.tag)
                            .collect()
                    } else {
                        Vec::new()
                    },
                },
            );
        }
    }
    deadlines
}

// A mineral walk can bend around a cliff into weapon range even when
// both straight segments were clear.
// Count exposed cells along each approach. Keep the first choice on ties.
fn safer_patch(
    map: &MapInfo,
    start: Point,
    exits: &[(&Unit, &Unit)],
    threats: &[(Point, f64)],
    preemptive: bool,
) -> Option<u64> {
    let mut best = None;
    let mut unverified = None;
    let mut fewest = usize::MAX;
    for &(patch, _) in exits {
        let Some(path) = map.approach_path(start, xy(patch), f64::from(patch.radius) + 1.) else {
            // A worker can start inside a cell blocked on the static grid.
            // Keep the nearest unverified exit if no tested route works.
            unverified.get_or_insert(patch.tag);
            continue;
        };
        // A safe destination can be on the far side of the raid. Do not
        // send a safe miner back through the attackers on an early exit.
        if preemptive
            && path.iter().any(|&p| {
                distance_sq(start, p) <= MINERAL_RADIUS.powi(2)
                    && threats.iter().any(|&(e, r)| distance_sq(p, e) <= r.powi(2))
            })
        {
            continue;
        }
        // A cell extends half its diagonal beyond the sampled center.
        let exposed = path
            .iter()
            .filter(|&&p| {
                threats.iter().any(|&(enemy, reach)| {
                    distance_sq(p, enemy) <= (reach + std::f64::consts::FRAC_1_SQRT_2).powi(2)
                })
            })
            .count();
        if exposed < fewest {
            fewest = exposed;
            best = Some(patch.tag);
            if exposed == 0 {
                break;
            }
        }
    }
    best.or(unverified)
}

/// Workers disappear inside a gas structure. Check the approach before
/// they enter, while a mineral walk can still interrupt the trip.
fn gas_diversion(world: &World, data: &UnitData, worker: &Unit) -> Option<u64> {
    let [order] = worker.orders.as_slice() else {
        return None;
    };
    let gas = world.allies.get(&order.target)?;
    if !crate::perception::gather(order.ability)
        || !crate::perception::gas_structure(gas.kind)
        || !alive(gas)
        || gas.flying
        || !gas.progress.is_finite()
        || gas.progress < 1.
        || gas.vespene_contents <= 0
        || world.dead_units.contains(&gas.tag)
    {
        return None;
    }
    let start = xy(worker);
    let safe = |p| {
        world
            .enemies
            .values()
            .all(|e| reach(world, data, worker, e).is_none_or(|r| clears(start, p, xy(e), r)))
    };
    if safe(approach(worker, gas)) {
        return None;
    }
    let hall = local_hall(world, worker, Some(gas))?;
    withdraw(world, worker, hall, safe)
}

// Break ties between equally safe routes. Keep distance order while
// both lines have room. After that, one extra miner on a depleted
// line costs more than one extra miner on a fresh line.
fn crowding(base: &Unit, incoming: &BTreeMap<u64, u32>) -> f64 {
    if base.ideal_harvesters <= 0 {
        return f64::INFINITY;
    }
    let assigned = f64::from(base.assigned_harvesters.max(0));
    let pending = f64::from(incoming.get(&base.tag).copied().unwrap_or(0));
    ((assigned + pending + 1.) / f64::from(base.ideal_harvesters)).max(1.)
}

/// Miners exposed to concentrated fire can mineral-walk to the
/// next base. Leave builders and existing transfers alone.
pub(super) fn refuge(
    world: &World,
    data: &UnitData,
    worker: &Unit,
    hit: bool,
    map: Option<&MapInfo>,
    deadlines: &BTreeMap<u64, Deadline>,
    incoming: &mut BTreeMap<u64, u32>,
) -> Option<u64> {
    if let Some(patch) = gas_diversion(world, data, worker) {
        return Some(patch);
    }
    let start = xy(worker);
    let direct = world.enemies.values().any(|u| {
        data.units.get(&u.kind).is_some_and(|k| {
            ground_range(u, k) > 2.
                && super::in_reach(u, k, worker)
                && alive(u)
                && enemy_visible(world, u)
                && !world.dead_units.contains(&u.tag)
        })
    }) && (hit
        || super::visible_volley(world, data, worker)
            .is_some_and(|damage| damage >= f64::from(worker.health + worker.shield)));
    if !direct && deadlines.is_empty() {
        return None;
    }
    let hall = mining_base(world, worker, None)?;
    let deadline = deadlines.get(&hall.tag);
    if !direct && deadline.is_none() {
        return None;
    }
    let threats: Vec<_> = world
        .enemies
        .values()
        .filter_map(|u| reach(world, data, worker, u).map(|r| (xy(u), r)))
        .collect();
    let safe = |point| {
        threats
            .iter()
            .all(|&(enemy, r)| clears(start, point, enemy, r))
    };
    let shelter =
        |u: &Unit| u.tag != hall.tag && !deadlines.contains_key(&u.tag) && ready_base(world, u);
    // A temporarily blocked exit can open as the raiders move. A long
    // walk across the current line can strand the worker on the wrong side.
    if direct && !world.allies.values().any(shelter) {
        return withdraw(world, worker, hall, safe);
    }
    let mut exits: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            shelter(u) && (direct || deadline.is_some_and(|t| t.exit(hall, xy(u)))) && safe(xy(u))
        })
        .filter_map(|base| {
            world
                .neutral
                .values()
                .filter(|p| {
                    minerals(world, p)
                        && distance_sq(xy(base), xy(p)) <= MINERAL_RADIUS.powi(2)
                        // A patch can lie within both radii. Ordering the
                        // original patch again leaves the miner in danger.
                        && distance_sq(xy(base), xy(p)) < distance_sq(xy(hall), xy(p))
                        && safe(xy(p))
                })
                .min_by(|a, b| super::by_distance(start, a, b))
                .map(|patch| (patch, base))
        })
        .collect();
    exits.sort_by(|(a, _), (b, _)| super::by_distance(start, a, b));
    let &(nearest, base) = exits.first()?;
    // Keep the original deadline based on the shortest trip. Before
    // then only compare eligible exits, even if another line has room.
    let early = if direct {
        false
    } else {
        let t = deadline?;
        let speed = data.units.get(&worker.kind)?.movement_speed;
        let due = speed > 0. && f64::from(t.time * speed) <= distance_sq(start, xy(nearest)).sqrt();
        if !due {
            exits.retain(|(_, b)| t.early_exits.contains(&b.tag));
            exits.first()?;
        }
        !due || t.time == 0. || t.early_exits.contains(&base.tag)
    };
    // Stable sorts preserve distance on ties. A defended line can
    // still be fighting, so a quiet destination wins over a free job.
    exits.sort_by(|(_, a), (_, b)| crowding(a, incoming).total_cmp(&crowding(b, incoming)));
    exits.sort_by_key(|&(_, b)| {
        world.in_defender_zone(b)
            || threats
                .iter()
                .any(|&(p, _)| distance_sq(xy(b), p) <= LOCAL_WORKER_RADIUS.powi(2))
    });
    let preemptive = early
        && threats
            .iter()
            .all(|&(e, r)| distance_sq(start, e) > r.powi(2));
    let selected = if let Some(map) = map
        && (exits.len() > 1 || preemptive)
    {
        safer_patch(map, start, &exits, &threats, preemptive)?
    } else {
        exits[0].0.tag
    };
    let (_, destination) = exits.iter().find(|(p, _)| p.tag == selected)?;
    *incoming.entry(destination.tag).or_default() += 1;
    Some(selected)
}

/// A cliff can route a mineral walk past another line. Only interrupt
/// our own gather when SC2 has taken the worker out of the original
/// line in the opposite direction from the target. A lateral bend can
/// increase the distance to the patch while still making progress.
pub(super) fn settle(
    world: &World,
    data: &UnitData,
    worker: &Unit,
    target: u64,
    origin: Point,
) -> Option<u64> {
    let start = xy(worker);
    let goal = world.neutral.get(&target)?;
    if !alive(worker)
        || worker.lifted()
        || world.dead_units.contains(&worker.tag)
        || distance_sq(start, origin) <= MINERAL_RADIUS.powi(2)
        || (start.0 - origin.0) * (xy(goal).0 - origin.0)
            + (start.1 - origin.1) * (xy(goal).1 - origin.1)
            >= 0.
        || distance_sq(start, xy(goal)) <= LOCAL_WORKER_RADIUS.powi(2)
    {
        return None;
    }
    let hall = world
        .allies
        .values()
        .filter(|b| {
            ready_base(world, b)
                && !world.in_defender_zone(b)
                && distance_sq(start, xy(b)) <= MINERAL_RADIUS.powi(2)
                && distance_sq(xy(goal), xy(b)) > MINERAL_RADIUS.powi(2)
        })
        .min_by(|a, b| super::by_distance(start, a, b))?;
    // A clear town hall is insufficient when the worker is still being
    // chased. Allow a second of closing distance before changing course.
    let mut threats = Vec::new();
    for enemy in world.enemies.values() {
        let Some(r) = reach(world, data, worker, enemy) else {
            continue;
        };
        let point = xy(enemy);
        let closing = f64::from(data.units[&enemy.kind].movement_speed);
        if distance_sq(start, point) <= (r + closing).powi(2)
            || distance_sq(xy(hall), point) <= LOCAL_WORKER_RADIUS.powi(2)
            || !clears(start, xy(hall), point, r)
        {
            return None;
        }
        threats.push((point, r));
    }
    world
        .neutral
        .values()
        .filter(|p| {
            minerals(world, p)
                && distance_sq(xy(p), xy(hall)) <= MINERAL_RADIUS.powi(2)
                && threats.iter().all(|&(point, r)| {
                    clears(start, xy(p), point, r) && clears(xy(p), xy(hall), point, r)
                })
        })
        .min_by(|a, b| super::by_distance(start, a, b))
        .map(|p| p.tag)
}

fn alive(unit: &Unit) -> bool {
    unit.tag != 0
        && unit.health > 0.0
        && unit.health.is_finite()
        && !unit.hallucination
        && positioned(unit)
}

fn positioned(unit: &Unit) -> bool {
    unit.x.is_finite() && unit.y.is_finite()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::{Order, UnitType};

    fn refuge(
        world: &World,
        data: &UnitData,
        worker: &Unit,
        hit: bool,
        map: Option<&MapInfo>,
        deadlines: &BTreeMap<u64, Deadline>,
    ) -> Option<u64> {
        super::refuge(
            world,
            data,
            worker,
            hit,
            map,
            deadlines,
            &mut BTreeMap::new(),
        )
    }

    #[test]
    fn retreat_segment_does_not_enter_threat_or_move_toward_engaged_attacker() {
        assert!(clears((0.0, 0.0), (0.0, 6.0), (0.0, -2.0), 5.0));
        assert!(!clears((0.0, 0.0), (0.0, -9.0), (0.0, -2.0), 5.0));
        assert!(!clears((0.0, 0.0), (0.0, 9.0), (0.0, 5.0), 2.0));
    }

    #[test]
    fn chooses_local_patch_for_miner_and_mineral_return_only() {
        let u = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 40.0,
            progress: 1.0,
            ..Unit::default()
        };
        let mut world = World::default();
        world.allies.insert(1, u(1, 59, 1.0));
        for (tag, x) in [(4, -3.0), (5, 5.0), (6, 20.0)] {
            world.neutral.insert(
                tag,
                Unit {
                    mineral_contents: 500,
                    ..u(tag, 341, x)
                },
            );
        }
        let data = UnitData {
            units: [(
                49,
                UnitType {
                    ground_range: 4.0,
                    ..UnitType::default()
                },
            )]
            .into(),
        };
        let threat = u(7, 49, -2.0);
        let mut worker = u(2, 84, 0.0);
        worker.orders.push(Order {
            ability: 298,
            target: 4,
            ..Order::default()
        });
        assert_eq!(escape_patch(&world, &data, &worker, &threat), Some(5));
        worker.orders[0].target = 5;
        assert_eq!(escape_patch(&world, &data, &worker, &threat), None);
        worker.orders[0] = Order {
            ability: 299,
            target: 1,
            ..Order::default()
        };
        assert_eq!(escape_patch(&world, &data, &worker, &threat), None);
        worker.buffs.push(271);
        assert_eq!(escape_patch(&world, &data, &worker, &threat), Some(5));
        world.enemies.insert(8, u(8, 49, 5.0));
        assert_eq!(escape_patch(&world, &data, &worker, &threat), None);
    }

    fn deadlines(world: &World, data: &UnitData) -> BTreeMap<u64, Deadline> {
        super::deadlines(world, data, &Default::default(), None)
    }

    #[test]
    fn divert_only_exposed_unqueued_gas_trips_before_the_worker_disappears() {
        let site = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 45.,
            progress: 1.,
            radius: 0.5,
            ..Default::default()
        };
        let mut data = UnitData::default();
        data.units.insert(
            49,
            UnitType {
                ground_range: 5.,
                ..Default::default()
            },
        );
        for (kind, base, extractor, gather) in
            [(45, 18, 20, 295), (84, 59, 61, 298), (104, 86, 88, 1183)]
        {
            let mut world = World::default();
            let mut worker = site(1, kind, 0.);
            worker.orders.push(Order {
                ability: gather,
                target: 3,
                ..Default::default()
            });
            world.allies.insert(2, site(2, base, 0.));
            world.allies.insert(
                3,
                Unit {
                    vespene_contents: 1000,
                    radius: 1.5,
                    ..site(3, extractor, -6.)
                },
            );
            world.neutral.insert(
                4,
                Unit {
                    mineral_contents: 500,
                    ..site(4, 341, 5.)
                },
            );
            let escape = |w: &World, u: &Unit| refuge(w, &data, u, false, None, &BTreeMap::new());
            // Only the structure center is covered. The worker stops at x=-4.
            world.enemies.insert(5, site(5, 49, -11.));
            assert_eq!(escape(&world, &worker), None);
            world.enemies.get_mut(&5).unwrap().x = -9.;
            assert_eq!(escape(&world, &worker), Some(4));
            world.enemies.insert(6, site(6, 49, 8.));
            assert_eq!(escape(&world, &worker), None);
            world.dead_units.push(6);
            assert_eq!(escape(&world, &worker), Some(4));
            worker.orders.push(Order::default());
            assert_eq!(escape(&world, &worker), None);
            worker.orders.pop();
            worker.orders[0].ability = 320;
            assert_eq!(escape(&world, &worker), None);
            worker.orders[0].ability = 3666;
            world.allies.get_mut(&3).unwrap().progress = 0.8;
            assert_eq!(escape(&world, &worker), None);
        }
    }

    #[test]
    fn a_local_escape_needs_room_at_the_mining_edge_and_preserves_clear_orders() {
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 45.,
            progress: 1.,
            radius: 0.5,
            ..Default::default()
        };
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            49,
            UnitType {
                ground_range: 5.,
                ..Default::default()
            },
        );
        let mut miner = unit(1, 45, 0.);
        miner.orders.push(Order {
            ability: 3666,
            target: 3,
            ..Default::default()
        });
        world.allies.insert(2, unit(2, 18, 0.));
        world.enemies.insert(7, unit(7, 49, -4.));
        for (tag, x) in [(3, -2.), (4, 2.5), (5, 5.), (6, 8.)] {
            world.neutral.insert(
                tag,
                Unit {
                    mineral_contents: 500,
                    ..unit(tag, 341, x)
                },
            );
        }
        let escape = |w: &World, u: &Unit, hit| refuge(w, &data, u, hit, None, &BTreeMap::new());
        assert_eq!(escape(&world, &miner, false), None);
        assert_eq!(escape(&world, &miner, true), Some(6));
        // A second line lies behind the attacker. Do not walk the miner
        // away from the exit while waiting for a clear path to that line.
        world.allies.insert(8, unit(8, 18, -24.));
        world.neutral.insert(
            9,
            Unit {
                mineral_contents: 500,
                ..unit(9, 341, -26.)
            },
        );
        assert_eq!(escape(&world, &miner, true), None);
        world.dead_units.push(8);
        assert_eq!(escape(&world, &miner, true), Some(6));
        miner.orders[0].target = 5;
        assert_eq!(escape(&world, &miner, true), None);
        miner.orders[0].target = 3;
        world.dead_units.extend([5, 6]);
        // Patch 4 is 6.5 from the attacker. The worker stops 5.5 away.
        assert_eq!(escape(&world, &miner, true), None);
    }

    fn terrain(gap: usize) -> MapInfo {
        // Packed 16 by 16 grid with a wall at x=8 and one opening.
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        for y in 0..16 {
            raw.extend([255, if y == gap { 255 } else { 127 }]);
        }
        MapInfo::decode(&raw).unwrap()
    }

    #[test]
    fn only_change_mineral_patch_when_the_detour_reduces_exposure() {
        let start = (5.5, 8.5);
        let site = |tag, x, y| Unit {
            tag,
            x,
            y,
            ..Default::default()
        };
        let east = site(1, 11.5, 8.5);
        let south = site(2, 5.5, 1.5);
        let near = site(3, 10.5, 8.5);
        let far = site(4, 5.5, 2.5);
        let exits = [(&near, &east), (&far, &south)];
        // The straight route to the east clears the shooter, but the
        // actual crossing is at the gap in the wall under its gun.
        let threat = [((8.5, 14.5), 2.)];
        // The sole exit is behind the shooter. Defer a preemptive walk,
        // but let a miner already under fire take the remaining option.
        assert_eq!(
            safer_patch(&terrain(13), start, &exits[..1], &threat, true),
            None
        );
        assert_eq!(
            safer_patch(&terrain(13), start, &exits[..1], &threat, false),
            Some(near.tag)
        );
        assert_eq!(
            safer_patch(&terrain(13), start, &exits, &threat, true),
            Some(far.tag)
        );
        assert_eq!(
            safer_patch(&terrain(13), start, &exits, &threat, false),
            Some(far.tag)
        );
        assert_eq!(
            safer_patch(&terrain(8), start, &exits, &threat, false),
            Some(near.tag)
        );
        assert_eq!(
            safer_patch(&terrain(13), start, &exits, &[], false),
            Some(near.tag)
        );
        assert_eq!(
            safer_patch(&terrain(17), start, &exits, &[], false),
            Some(far.tag)
        );
    }

    #[test]
    fn unguarded_miners_can_leave_before_their_hall_is_in_range() {
        use crate::world::Weapon;
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            y: 8.5,
            health: 45.,
            progress: 1.,
            ..Default::default()
        };
        let weapon = |damage, target_type| Weapon {
            damage,
            target_type,
            speed: 1.,
            attacks: 1,
            ..Default::default()
        };
        let mut data = UnitData::default();
        data.units.insert(
            45,
            UnitType {
                movement_speed: 3.,
                ..Default::default()
            },
        );
        data.units.insert(
            55,
            UnitType {
                ground_range: 6.,
                weapons: vec![weapon(18., 1)],
                ..Default::default()
            },
        );
        data.units.insert(
            23,
            UnitType {
                structure: true,
                air_range: 7.,
                weapons: vec![weapon(50., 2)],
                ..Default::default()
            },
        );
        let mut world = World::default();
        for (tag, x) in [(1, 5.5), (2, 13.5)] {
            world.allies.insert(
                tag,
                Unit {
                    radius: 1.5,
                    health: 1500.,
                    ..unit(tag, 18, x)
                },
            );
        }
        for (tag, x) in [(3, 1.5), (4, 14.5)] {
            world.neutral.insert(
                tag,
                Unit {
                    mineral_contents: 500,
                    ..unit(tag, 341, x)
                },
            );
        }
        for tag in 5..9 {
            world.allies.insert(
                tag,
                Unit {
                    orders: vec![Order {
                        ability: 3666,
                        target: 3,
                        ..Default::default()
                    }],
                    ..unit(tag, 45, 2.5)
                },
            );
        }
        let map = terrain(8);
        let exit = |w: &World| {
            let times = super::deadlines(w, &data, &Default::default(), Some(&map));
            refuge(w, &data, &w.allies[&5], false, Some(&map), &times)
        };
        for tag in [10, 11] {
            let flyer = Unit {
                flying: true,
                ..unit(tag, 55, -2.5)
            };
            assert!(!super::super::in_reach(
                &flyer,
                &data.units[&55],
                &world.allies[&1]
            ));
            world.enemies.insert(tag, flyer);
            assert_eq!(exit(&world), (tag == 11).then_some(4));
        }
        world.allies.insert(
            12,
            Unit {
                health: 250.,
                ..unit(12, 23, 2.5)
            },
        );
        assert_eq!(exit(&world), None);
        world.allies.get_mut(&12).unwrap().progress = 0.99;
        assert_eq!(exit(&world), Some(4));
        world.allies.get_mut(&2).unwrap().progress = 0.99;
        assert_eq!(exit(&world), None);
    }

    #[test]
    fn a_nearby_ramp_can_connect_two_lines_but_a_long_detour_cannot() {
        let hall = |x| Unit {
            x,
            y: 8.5,
            radius: 1.5,
            ..Default::default()
        };
        let a = hall(2.5);
        let b = hall(13.5);
        assert!(connected(&terrain(10), &a, &b));
        assert!(!connected(&terrain(1), &a, &b));
        assert!(!connected(&terrain(1), &b, &a));
    }

    #[test]
    fn early_exit_needs_a_short_lived_base_and_a_miner_with_a_clear_job() {
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 40.,
            progress: 1.,
            ..Default::default()
        };
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.,
                weapons: vec![crate::world::Weapon {
                    damage: 5.,
                    attacks: 1,
                    speed: 1.,
                    target_type: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        for (base, worker) in [(18, 45), (59, 84), (86, 104)] {
            data.units.insert(base, UnitType::default());
            data.units.insert(
                worker,
                UnitType {
                    movement_speed: 3.,
                    ..Default::default()
                },
            );
            world.allies.insert(1, unit(1, base, 10.));
            world.allies.insert(2, unit(2, base, 40.));
            for (tag, x) in [(3, 14.), (4, 36.)] {
                world.neutral.insert(
                    tag,
                    Unit {
                        mineral_contents: 900,
                        ..unit(tag, 341, x)
                    },
                );
            }
            let mut miner = unit(5, worker, 14.);
            miner.orders.push(Order {
                ability: 3666,
                target: 3,
                ..Default::default()
            });
            world.enemies.clear();
            world.enemies.insert(6, unit(6, 48, 6.));
            assert!(deadlines(&world, &data).is_empty());
            if base == 18 {
                let mut lifting = world.clone();
                lifting.allies.insert(5, miner.clone());
                let mut builder = miner.clone();
                builder.tag = 7;
                builder.orders[0].ability = 319;
                lifting.allies.insert(7, builder);
                let plan = |w: &World, closing| {
                    super::super::MineralSupport::line_defense().plan_with_exit(
                        w,
                        &data,
                        &[],
                        &Default::default(),
                        None,
                        closing,
                    )
                };
                assert!(plan(&lifting, None).is_empty());
                let orders = plan(&lifting, Some(1));
                assert_eq!(orders.len(), 1);
                assert_eq!(orders[0].tags, [5]);
                assert_eq!(orders[0].order.target, 4);
                // A departing base cannot justify crossing a gun line.
                lifting.enemies.get_mut(&6).unwrap().x = 25.;
                assert!(plan(&lifting, Some(1)).is_empty());
            }
            data.units.get_mut(&48).unwrap().structure = true;
            let times = deadlines(&world, &data);
            assert_eq!(times[&1].time, 8.);
            assert_eq!(refuge(&world, &data, &miner, false, None, &times), None);
            world.allies.get_mut(&1).unwrap().health = 30.;
            let times = deadlines(&world, &data);
            assert_eq!(refuge(&world, &data, &miner, false, None, &times), Some(4));
            world.allies.get_mut(&1).unwrap().health = 40.;
            data.units.get_mut(&48).unwrap().structure = false;
            world.enemies.insert(7, unit(7, 48, 6.));
            let times = deadlines(&world, &data);
            assert_eq!(times[&1].time, 4.);
            assert_eq!(refuge(&world, &data, &miner, false, None, &times), Some(4));
            world.allies.get_mut(&1).unwrap().shield = 200.;
            assert_eq!(
                refuge(
                    &world,
                    &data,
                    &miner,
                    false,
                    None,
                    &deadlines(&world, &data)
                ),
                None
            );
            // A sturdy base does not protect a miner against a lethal group.
            // Builders and a lone mobile attacker must not empty the line.
            for tag in 10..10 + MIN_EVACUATION_GROUP as u64 {
                world.allies.insert(
                    tag,
                    Unit {
                        tag,
                        ..miner.clone()
                    },
                );
            }
            let exposed = |world: &World, data: &UnitData| {
                line_exposed(
                    world,
                    data,
                    &world.allies[&1],
                    &[&world.enemies[&6], &world.enemies[&7]],
                    &Default::default(),
                    Some(xy(&world.allies[&2])),
                )
            };
            data.units.get_mut(&48).unwrap().movement_speed = 3.;
            assert!(!exposed(&world, &data));
            data.units.get_mut(&48).unwrap().weapons[0].damage = 20.;
            assert!(exposed(&world, &data));
            assert!(!line_exposed(
                &world,
                &data,
                &world.allies[&1],
                &[&world.enemies[&6]],
                &Default::default(),
                Some(xy(&world.allies[&2])),
            ));
            world.allies.get_mut(&10).unwrap().orders[0].ability = 881;
            assert!(!exposed(&world, &data));
            world.allies.retain(|&tag, _| tag < 10);
            data.units.get_mut(&48).unwrap().weapons[0].damage = 5.;
            for (ability, target) in [(3666, 99), (881, 0), (3666, 4)] {
                miner.orders[0].ability = ability;
                miner.orders[0].target = target;
                assert_eq!(refuge(&world, &data, &miner, false, None, &times), None);
            }
            miner.orders[0].target = 3;
            miner.orders.push(Order::default());
            assert_eq!(refuge(&world, &data, &miner, false, None, &times), None);
            miner.orders.pop();
            world.enemies.insert(8, unit(8, 48, 43.));
            world.enemies.insert(9, unit(9, 48, 43.));
            world.allies.get_mut(&1).unwrap().shield = 0.;
            assert_eq!(
                refuge(
                    &world,
                    &data,
                    &miner,
                    false,
                    None,
                    &deadlines(&world, &data)
                ),
                None
            );
        }
    }

    #[test]
    fn only_move_exposed_miner_to_clear_completed_base() {
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 45.,
            progress: 1.,
            ..Unit::default()
        };
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            49,
            UnitType {
                ground_range: 5.,
                weapons: vec![crate::world::Weapon {
                    damage: 4.,
                    attacks: 2,
                    target_type: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        for (worker, base) in [(45, 18), (104, 86), (84, 59)] {
            data.units.insert(worker, UnitType::default());
            world.allies.insert(1, unit(1, base, 1.));
            world.allies.insert(2, unit(2, base, 27.));
            for (tag, x) in [(3, 4.), (4, 24.)] {
                world.neutral.insert(
                    tag,
                    Unit {
                        mineral_contents: 1500,
                        ..unit(tag, 341, x)
                    },
                );
            }
            let mut miner = unit(5, worker, 2.);
            miner.orders.push(Order {
                ability: 3666,
                target: 3,
                ..Default::default()
            });
            world.enemies.clear();
            world.enemies.insert(6, unit(6, 49, -2.));
            assert_eq!(
                refuge(
                    &world,
                    &data,
                    &miner,
                    false,
                    None,
                    &deadlines(&world, &data)
                ),
                None
            );
            assert_eq!(
                refuge(&world, &data, &miner, true, None, &deadlines(&world, &data)),
                Some(4)
            );
            // A second raid is near the destination but off the direct
            // path. Use a quiet line if available, even for a lone miner.
            let mut split = world.clone();
            let mut flanker = unit(12, 49, 27.);
            flanker.y = 10.;
            split.enemies.insert(12, flanker);
            let escape = |w: &World| refuge(w, &data, &miner, true, None, &deadlines(w, &data));
            assert_eq!(escape(&split), Some(4));
            split.allies.insert(13, unit(13, base, 52.));
            split.neutral.insert(
                14,
                Unit {
                    mineral_contents: 1500,
                    ..unit(14, 341, 49.)
                },
            );
            assert_eq!(escape(&split), Some(14));
            split.dead_units.push(12);
            assert_eq!(escape(&split), Some(4));
            // One vacancy at the near base. The next miner needs to
            // see the first proposal even before SC2 reports the trip.
            let near = split.allies.get_mut(&2).unwrap();
            near.assigned_harvesters = 7;
            near.ideal_harvesters = 8;
            split.allies.get_mut(&13).unwrap().ideal_harvesters = 16;
            let mut incoming = BTreeMap::new();
            for target in [4, 14] {
                assert_eq!(
                    super::refuge(
                        &split,
                        &data,
                        &miner,
                        true,
                        None,
                        &BTreeMap::new(),
                        &mut incoming
                    ),
                    Some(target)
                );
            }
            assert_eq!(incoming, BTreeMap::from([(2, 1), (13, 1)]));
            // A rejected proposal does not take a job next frame.
            assert_eq!(escape(&split), Some(4));
            split.allies.get_mut(&2).unwrap().assigned_harvesters = 14;
            split.allies.get_mut(&13).unwrap().assigned_harvesters = 17;
            assert_eq!(escape(&split), Some(14));
            // Before the hall is about to fall, compare jobs only among
            // cleared exits. Either the near or the far one can be blocked.
            for (allowed, patch) in [(vec![2], Some(4)), (vec![13], Some(14)), (vec![], None)] {
                let times = BTreeMap::from([(
                    1,
                    Deadline {
                        time: f32::INFINITY,
                        front: None,
                        early_exits: allowed,
                    },
                )]);
                assert_eq!(refuge(&split, &data, &miner, false, None, &times), patch);
            }
            // The richer line is contested. Keep the nearer shelter.
            split.dead_units.clear();
            split.enemies.get_mut(&12).unwrap().x = 52.;
            assert_eq!(escape(&split), Some(4));
            for tag in 7..12 {
                world.enemies.insert(tag, unit(tag, 49, -2.));
            }
            assert_eq!(
                refuge(
                    &world,
                    &data,
                    &miner,
                    false,
                    None,
                    &deadlines(&world, &data)
                ),
                Some(4)
            );
            world.allies.get_mut(&2).unwrap().progress = 0.6;
            assert_eq!(
                refuge(&world, &data, &miner, true, None, &deadlines(&world, &data)),
                None
            );
            world.allies.get_mut(&2).unwrap().progress = 1.;
            world.enemies.insert(12, unit(12, 49, 14.));
            assert_eq!(
                refuge(&world, &data, &miner, true, None, &deadlines(&world, &data)),
                None
            );
            world.enemies.remove(&12);
            miner.orders[0].target = 4;
            assert_eq!(
                refuge(&world, &data, &miner, true, None, &deadlines(&world, &data)),
                None
            );
            miner.orders[0].target = 3;
            miner.orders.push(Order::default());
            assert_eq!(
                refuge(&world, &data, &miner, true, None, &deadlines(&world, &data)),
                None
            );
            miner.orders = vec![Order {
                ability: 299,
                target: 1,
                ..Default::default()
            }];
            miner.buffs.push(271);
            assert_eq!(
                refuge(&world, &data, &miner, true, None, &deadlines(&world, &data)),
                Some(4)
            );
        }
    }

    #[test]
    fn a_lethal_approach_can_cut_off_the_return_trip_before_hall_damage() {
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            y: 8.5,
            health: 40.,
            progress: 1.,
            radius: 0.5,
            ..Default::default()
        };
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(59, UnitType::default());
        data.units.insert(
            84,
            UnitType {
                movement_speed: 3.,
                ..Default::default()
            },
        );
        data.units.insert(
            73,
            UnitType {
                ground_range: 1.,
                movement_speed: 4.,
                weapons: vec![crate::world::Weapon {
                    damage: 8.,
                    attacks: 1,
                    speed: 1.,
                    target_type: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        world.allies.insert(
            1,
            Unit {
                radius: 2.5,
                health: 1000.,
                ..unit(1, 59, 10.)
            },
        );
        world.allies.insert(2, unit(2, 59, 26.));
        for (tag, x) in [(3, 15.), (4, 23.)] {
            world.neutral.insert(
                tag,
                Unit {
                    mineral_contents: 900,
                    ..unit(tag, 341, x)
                },
            );
        }
        for tag in 5..9 {
            world.allies.insert(
                tag,
                Unit {
                    orders: vec![Order {
                        ability: 3666,
                        target: 3,
                        ..Default::default()
                    }],
                    ..unit(tag, 84, 14.)
                },
            );
        }
        let map = terrain(8);
        let exit = |world: &World| {
            let times = super::deadlines(world, &data, &Default::default(), Some(&map));
            refuge(world, &data, &world.allies[&5], false, Some(&map), &times)
        };
        for tag in 10..14 {
            world.enemies.insert(tag, unit(tag, 73, 3.));
        }
        assert_eq!(exit(&world), None);
        world.enemies.insert(14, unit(14, 73, 3.));
        assert_eq!(exit(&world), Some(4));
        world.allies.insert(15, unit(15, 73, 9.));
        assert_eq!(exit(&world), None);
        world.allies.remove(&15);
        world.allies.get_mut(&2).unwrap().progress = 0.5;
        assert_eq!(exit(&world), None);
        world.allies.get_mut(&2).unwrap().progress = 1.;
        world.enemies.get_mut(&14).unwrap().hallucination = true;
        assert_eq!(exit(&world), None);

        // The miners are out of range. A mobile firing line can reach
        // the hall in a second. Only the exit across the hall qualifies.
        let kind = data.units.get_mut(&73).unwrap();
        kind.ground_range = 4.;
        kind.movement_speed = 2.;
        let exposed = |w: &World, to| {
            let guns: Vec<_> = w.enemies.values().collect();
            line_exposed(
                w,
                &data,
                &w.allies[&1],
                &guns,
                &Default::default(),
                Some(to),
            )
        };
        let across = xy(&world.allies[&2]);
        assert!(exposed(&world, across));
        assert!(!exposed(&world, (10., 25.)));
        for enemy in world.enemies.values_mut() {
            enemy.flying = true;
        }
        assert!(!exposed(&world, across));
        for enemy in world.enemies.values_mut() {
            enemy.flying = false;
            enemy.x = -1.;
        }
        assert!(!exposed(&world, across));
    }

    #[test]
    fn sparse_melee_needs_damage_an_unguarded_line_and_a_far_side_exit() {
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 40.,
            progress: 1.,
            radius: 0.5,
            ..Default::default()
        };
        let mut w = World::default();
        let mut data = UnitData::default();
        data.units.insert(59, UnitType::default());
        data.units.insert(
            73,
            UnitType {
                ground_range: 1.,
                weapons: vec![crate::world::Weapon {
                    damage: 8.,
                    attacks: 1,
                    speed: 1.,
                    target_type: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        let mut hall = unit(1, 59, 10.);
        hall.radius = 2.5;
        w.allies.insert(1, hall);
        w.enemies.insert(2, unit(2, 73, 6.5));
        w.enemies.insert(3, unit(3, 73, 6.5));
        let before = w.clone();
        w.tick = 4;
        w.allies.get_mut(&1).unwrap().health -= 8.;
        let hit = crate::engagement::Pressure::between(&before, &w);
        assert!(deadlines(&w, &data).is_empty());
        let times = super::deadlines(&w, &data, &hit, None);
        let hall = &w.allies[&1];
        assert!(times[&1].exit(hall, (40., 0.)));
        assert!(!times[&1].exit(hall, (10., 30.)));
        assert!(!times[&1].exit(hall, (-20., 0.)));
        w.allies.insert(4, unit(4, 73, 11.));
        assert!(super::deadlines(&w, &data, &hit, None).is_empty());
        w.allies.remove(&4);
        w.enemies.remove(&3);
        assert!(super::deadlines(&w, &data, &hit, None).is_empty());
    }

    #[test]
    fn only_our_uninterrupted_escape_can_stop_at_another_line() {
        let mut w = World::default();
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 40.,
            progress: 1.,
            ..Default::default()
        };
        w.allies.insert(1, unit(1, 59, 10.));
        w.allies.insert(2, unit(2, 59, 40.));
        for (tag, x) in [(3, 14.), (4, 36.)] {
            w.neutral.insert(
                tag,
                Unit {
                    mineral_contents: 900,
                    ..unit(tag, 341, x)
                },
            );
        }
        let gather = Order {
            ability: 3666,
            target: 4,
            ..Default::default()
        };
        w.allies.insert(
            5,
            Unit {
                orders: vec![gather.clone()],
                ..unit(5, 84, 12.)
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            73,
            UnitType {
                ground_range: 1.,
                movement_speed: 4.,
                ..Default::default()
            },
        );
        let mut support = super::super::MineralSupport::line_defense();
        let run = |s: &mut super::super::MineralSupport, w: &World| {
            s.plan(w, &data, &[], &Default::default())
        };
        assert!(run(&mut support, &w).is_empty());
        let mut departure = w.clone();
        departure.allies.get_mut(&5).unwrap().x = -10.;
        support.accepted(&departure, 3666, 5, 4);
        // Passing the line while getting closer is not a detour.
        assert!(run(&mut support, &w).is_empty());
        // The patch is farther away after this bend, but part of the
        // movement was toward it. Preserve the route.
        assert_eq!(settle(&w, &data, &w.allies[&5], 4, (20., 15.)), None);
        departure.allies.get_mut(&5).unwrap().x = 34.;
        support.accepted(&departure, 3666, 5, 4);
        w.enemies.insert(6, unit(6, 73, 20.));
        assert!(run(&mut support, &w).is_empty());
        w.allies.get_mut(&5).unwrap().x = 21.;
        w.enemies.get_mut(&6).unwrap().x = 25.;
        assert!(run(&mut support, &w).is_empty());
        w.allies.get_mut(&5).unwrap().x = 12.;
        w.enemies.clear();
        let actions = run(&mut support, &w);
        assert_eq!(actions.len(), 1);
        assert_eq!(actions[0].order.target, 3);
        w.allies.get_mut(&5).unwrap().orders.push(gather);
        assert!(run(&mut support, &w).is_empty());
        w.allies.get_mut(&5).unwrap().orders.pop();
        assert!(run(&mut support, &w).is_empty());
    }
}
