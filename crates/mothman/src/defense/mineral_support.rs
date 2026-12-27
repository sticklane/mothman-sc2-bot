//! A worker may supplement an unfavorable local defense from its mineral
//! patch. Keep track of accepted assignments so only our own attacks can
//! be recalled when a target leaves reach.
use super::*;
use crate::engagement::{Pressure, estimate};
use std::collections::BTreeMap;

mod construction;
mod worker_raid;
const GATHER: u32 = 3666;
#[derive(Default)]
pub struct MineralSupport {
    assignments: BTreeMap<u64, Assignment>,
    contact_assist: bool,
    line_only: bool,
    preserve_movement: bool,
    // Only an accepted attack may transfer this flag into an assignment.
    contact_proposals: BTreeMap<u64, u64>,
    escaping: BTreeMap<u64, (u64, Point)>,
}

struct Assignment {
    target: u64,
    patch: u64,
    brief: bool,
}

/// A miner already beside a raider can help a guard land a volley even
/// when the full group cannot win a sustained exchange.
pub fn contact_shot(covered: bool, adjacent: bool, hit: bool, survives: bool) -> bool {
    covered && adjacent && survives && !hit
}

// A mineral walk lets workers overlap until they attack. Estimate how
// much of a full surround each needs at the outer edge of melee range.
// Obstacles and other units may leave less room than this open circle.
fn contact_angle(worker: &Unit, target: &Unit, data: &UnitData) -> f32 {
    let Some(k) = data.units.get(&worker.kind) else {
        return 0.;
    };
    let reach = target.radius + worker.radius + k.ground_range;
    if worker.radius <= 0. || reach <= worker.radius {
        return 0.;
    }
    2. * (worker.radius / reach).asin()
}

fn engaged(world: &World, data: &UnitData, guards: &[u64], enemy: &Unit) -> bool {
    guards.iter().filter_map(|t| world.allies.get(t)).any(|u| {
        u.health > 0. && u.progress >= 1. && !u.hallucination
            && !world.dead_units.contains(&u.tag)
            && matches!(u.orders.first(), Some(o) if matches!(o.ability, ATTACK | 3674) && o.target == enemy.tag)
            && data.units.get(&u.kind).is_some_and(|k| in_reach(u, k, enemy))
    })
}

/// Keep the worker on its escape route until it has reached the patch
/// or another controller has given it a different order.
pub fn can_assist(mining: bool, loaded: bool, ready: bool, escaping: bool, safe: bool) -> bool {
    mining && ready && safe && !(loaded || escaping)
}

/// During a hazard even a survivable volley cannot justify staying put.
pub fn keep_mining(hazard: bool, moving: bool, shielded: bool, survives: bool) -> bool {
    !hazard && survives && (moving || shielded)
}

fn hold_route(world: &World, data: &UnitData, worker: &Unit, hazard: bool, moving: bool) -> bool {
    // Cooldowns may be hidden. Count every in-range weapon and never
    // assume a reload window. An explicit direct target gives no buffer.
    let Some(damage) = visible_volley(world, data, worker) else {
        return false;
    };
    let budget = worker.health + worker.shield;
    let shielded = worker.health == worker.health_max && damage < f64::from(worker.shield);
    let survives = budget.is_finite() && damage > 0. && damage < f64::from(budget);
    keep_mining(hazard, moving, shielded, survives)
}

fn survives_volley(world: &World, data: &UnitData, worker: &Unit, budget: f32) -> bool {
    visible_volley(world, data, worker)
        .is_some_and(|damage| damage > 0. && damage < f64::from(budget))
}

// UnitData speeds are per normal game second. Weapon cooldowns are in loops.
fn travel_distance(kind: &UnitType, loops: f32) -> f32 {
    kind.movement_speed * loops / 16.
}

fn intercept(worker: &Unit, kind: &UnitType, enemy: &Unit, hazards: &[Hazard]) -> bool {
    let gap = travel_distance(kind, READY_COOLDOWN);
    let reach = f64::from(kind.ground_range + worker.radius + enemy.radius + gap);
    kind.ground_range > 0.
        && !overlapping(worker, hazards)
        && (in_reach(worker, kind, enemy)
            || (gap > 0.
                && distance_sq(xy(worker), xy(enemy)) <= reach.powi(2)
                && opens_hazards(xy(worker), xy(enemy), worker, hazards)))
}

// A miner can cover the approach during its remaining reload. Keep the
// full escape window when the raider is already in striking distance.
fn ready_on_arrival(worker: &Unit, data: &UnitData, enemy: &Unit) -> bool {
    data.units.get(&worker.kind).is_some_and(|kind| {
        let reach = kind.ground_range + worker.radius + enemy.radius;
        let travel = travel_distance(kind, worker.cooldown);
        travel > 0. && distance_sq(xy(worker), xy(enemy)) >= f64::from(reach + travel).powi(2)
    })
}

/// A brief assist already owns its return trip. Only rotate a committed
/// defender with a live attack after taking damage during its reload.
pub fn rotate_defender(attacking: bool, brief: bool, hit: bool, reloading: bool) -> bool {
    attacking && !brief && hit && reloading
}

pub fn may_redirect(attacking: bool, brief: bool, ready: bool, in_range: bool) -> bool {
    attacking && !brief && ready && !in_range
}

// An assigned defender can spend its entire attack chasing a raider
// through other melee units. Take a swing now, keeping a reachable target
// even when another one is weaker. Only an acknowledgement changes ownership.
fn contact_instead(
    world: &World,
    data: &UnitData,
    worker: &Unit,
    assignment: &Assignment,
    enemies: &[&Unit],
) -> Option<u64> {
    let kind = data.units.get(&worker.kind)?;
    let current = world.enemies.get(&assignment.target)?;
    if !may_redirect(
        !worker.orders.is_empty(),
        assignment.brief,
        worker.cooldown <= 0.,
        in_reach(worker, kind, current),
    ) {
        return None;
    }
    enemies
        .iter()
        .copied()
        .filter(|e| in_reach(worker, kind, e))
        .filter(|e| e.health + e.shield <= current.health + current.shield)
        .min_by(|a, b| {
            (a.health + a.shield)
                .total_cmp(&(b.health + b.shield))
                .then_with(|| by_distance(xy(worker), a, b))
        })
        .map(|e| e.tag)
}

fn harvesting(world: &World, worker: &Unit) -> Option<u64> {
    let [order] = worker.orders.as_slice() else {
        return None;
    };
    (crate::perception::gather(order.ability)
        && world
            .neutral
            .get(&order.target)
            .is_some_and(|u| u.mineral_contents > 0))
    .then_some(order.target)
}

fn harvest(tag: u64, patch: u64, intent: Intent) -> Proposal {
    Proposal {
        tags: vec![tag],
        order: Order {
            ability: GATHER,
            target: patch,
            point: None,
        },
        intent,
    }
}

// A nearby melee raider can close before an exposed worker gets away.
// Other sightings cannot trigger a pull across the mineral line.
pub fn approaching_line(melee: bool, closing: bool, near_patch: bool, safe: bool) -> bool {
    melee && closing && near_patch && safe
}

impl MineralSupport {
    /// Ordinary games defend the line against close melee raids and unfinished guns.
    /// The broader support policy remains an explicit experimental option.
    pub fn line_defense() -> Self {
        Self {
            line_only: true,
            ..Self::with_contact_assist(true).with_movement_buffer()
        }
    }

    /// Let a miner already in motion continue through a survivable hit.
    /// Explicit focus, ambiguous volleys and hazards still permit escape.
    pub fn with_movement_buffer(mut self) -> Self {
        self.preserve_movement = true;
        self
    }

    pub fn with_contact_assist(contact_assist: bool) -> Self {
        Self {
            contact_assist,
            ..Self::default()
        }
    }

    /// Exclude reserved producers before joining independent mineral walks.
    /// A direct attack still needs every member of its original group.
    pub fn available_orders(
        proposals: impl IntoIterator<Item = Proposal>,
        reserved: impl Fn(u64) -> bool,
    ) -> Vec<Proposal> {
        let mut orders: Vec<Proposal> = Vec::new();
        for mut proposal in proposals {
            // Point defense tolerates a smaller group. Never cancel construction
            // or discard all the other responders because one slot was taken.
            if proposal.order.ability == ATTACK && proposal.order.point.is_some() {
                proposal.tags.retain(|tag| !reserved(*tag));
                if proposal.tags.is_empty() {
                    continue;
                }
            } else if proposal.tags.iter().copied().any(&reserved) {
                continue;
            }
            if proposal.intent == Intent::Escape
                && proposal.order.ability == GATHER
                && let Some(group) = orders
                    .iter_mut()
                    .find(|other| other.intent == proposal.intent && other.order == proposal.order)
            {
                group.tags.extend(proposal.tags);
            } else {
                orders.push(proposal);
            }
        }
        orders
    }

    /// Call only for members of an acknowledged support command.
    pub fn accepted(&mut self, world: &World, ability: u32, tag: u64, target: u64) {
        let previous = self.assignments.remove(&tag);
        self.escaping.remove(&tag);
        // A short swing or withdrawal from a foundation needs a full return trip.
        // Reacquiring that same worker as soon as Gather becomes visible
        // can keep toggling orders without either mining or firing.
        if ability == GATHER
            && previous.as_ref().is_none_or(|a| {
                a.brief
                    || world
                        .enemies
                        .get(&a.target)
                        .is_some_and(|e| e.progress < 1.)
            })
            && let Some(worker) = world.allies.get(&tag)
        {
            self.escaping.insert(tag, (target, xy(worker)));
        }
        if ability == ATTACK
            && let Some(patch) = world
                .allies
                .get(&tag)
                .and_then(|u| harvesting(world, u))
                .or_else(|| previous.map(|a| a.patch))
        {
            let brief = self.contact_proposals.remove(&tag) == Some(target);
            self.assignments.insert(
                tag,
                Assignment {
                    target,
                    patch,
                    brief,
                },
            );
        }
    }

    pub fn plan(
        &mut self,
        world: &World,
        data: &UnitData,
        guards: &[u64],
        pressure: &Pressure,
    ) -> Vec<Proposal> {
        self.plan_with_map(world, data, guards, pressure, None)
    }

    pub fn plan_with_map(
        &mut self,
        world: &World,
        data: &UnitData,
        guards: &[u64],
        pressure: &Pressure,
        map: Option<&MapInfo>,
    ) -> Vec<Proposal> {
        self.plan_with_exit(world, data, guards, pressure, map, None)
    }

    pub fn plan_with_exit(
        &mut self,
        world: &World,
        data: &UnitData,
        guards: &[u64],
        pressure: &Pressure,
        map: Option<&MapInfo>,
        closing: Option<u64>,
    ) -> Vec<Proposal> {
        self.contact_proposals.clear();
        let melee = |u: &Unit| {
            !u.flying
                && !crate::perception::worker(u)
                && data
                    .units
                    .get(&u.kind)
                    .is_some_and(|k| !k.structure && k.ground_range > 0. && k.ground_range <= 2.)
        };
        let mut out = Vec::new();
        let mut claimed = BTreeSet::new();
        if self.line_only
            && let Some(map) = map
        {
            out = splash::scatter_miners(world, data, map, |u| {
                let a = self.assignments.get(&u.tag)?;
                (u.orders.first()?.target == a.target).then_some(a.patch)
            });
            claimed.extend(out.iter().flat_map(|p| p.tags.iter().copied()));
        }
        if self.line_only
            && world.enemies.values().any(|e| {
                data.units
                    .get(&e.kind)
                    .is_some_and(|k| ground_range(e, k) > 0.)
            })
        {
            let mut deadlines = mineral_escape::deadlines(world, data, pressure, map);
            if let Some(hall) = closing {
                deadlines.insert(hall, mineral_escape::Deadline::immediate());
            }
            let beam_map = map.filter(|_| crate::perception::visible_beams(world).next().is_some());
            let mut workers: Vec<_> = world
                .allies
                .values()
                .filter(|u| crate::perception::worker(u))
                .collect();
            // Workers share available jobs in proposal order. Discard the
            // reservations each observation, including rejected proposals.
            workers.sort_unstable_by_key(|w| w.tag);
            let mut incoming = BTreeMap::new();
            for w in workers {
                if claimed.contains(&w.tag)
                    || self.assignments.contains_key(&w.tag)
                    || world.dead_units.contains(&w.tag)
                    || w.lifted()
                {
                    continue;
                }
                if let Some(point) =
                    beam_map.and_then(|m| mineral_escape::evade_beam(world, data, m, w, pressure))
                {
                    out.push(move_proposal(vec![w.tag], point));
                    claimed.insert(w.tag);
                } else if let Some(patch) = mineral_escape::refuge(
                    world,
                    data,
                    w,
                    pressure.affects(&[w.tag]),
                    map,
                    &deadlines,
                    &mut incoming,
                ) {
                    out.push(harvest(w.tag, patch, Intent::Escape));
                    claimed.insert(w.tag);
                }
            }
            out.sort_by_key(|p| p.tags[0]);
        }
        let sites = if self.line_only {
            construction::threats(world, data)
        } else {
            Vec::new()
        };
        let worker_contact =
            self.line_only && world.enemies.values().any(crate::perception::worker);
        if self.line_only
            && self.assignments.is_empty()
            && self.escaping.is_empty()
            && sites.is_empty()
            && !world.enemies.values().any(melee)
            && !worker_contact
        {
            return out;
        }
        let hazards = hazards(world);
        self.escaping.retain(|tag, (patch, _)| {
            world.allies.get(tag).and_then(|w| harvesting(world, w)) == Some(*patch)
        });
        for (&tag, &(patch, origin)) in &self.escaping {
            if !claimed.contains(&tag)
                && let Some(local) =
                    mineral_escape::settle(world, data, &world.allies[&tag], patch, origin)
            {
                out.push(harvest(tag, local, Intent::Escape));
                claimed.insert(tag);
            }
        }
        let mut miners: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                matches!(u.kind, 45 | 84 | 104)
                    && u.progress >= 1.
                    && u.health > 0.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            })
            .collect();
        miners.sort_by_key(|u| u.tag);
        if worker_contact {
            out.extend(self.worker_defense(world, data, &miners, &mut claimed, &hazards, pressure));
        }
        let near_line = |enemy: &Unit| {
            miners.iter().any(|w| {
                let patch = self
                    .assignments
                    .get(&w.tag)
                    .map(|a| a.patch)
                    .or_else(|| harvesting(world, w));
                patch.and_then(|t| world.neutral.get(&t)).is_some_and(|p| {
                    distance_sq(xy(enemy), xy(p)) <= crate::perception::MINERAL_RADIUS.powi(2)
                })
            })
        };
        let mut enemies: Vec<_> = world
            .enemies
            .values()
            .filter(|u| {
                !u.flying
                    && !u.hallucination
                    && u.cloak != 1
                    && u.health > 0.
                    && targetable(u)
                    && crate::perception::enemy_visible(world, u)
                    && !world.dead_units.contains(&u.tag)
                    && data.units.get(&u.kind).is_some_and(|k| {
                        !k.structure
                            && k.ground_range > 0.
                            && if self.line_only {
                                approaching_line(
                                    melee(u),
                                    miners.iter().any(|w| {
                                        in_reach(u, k, w)
                                            || distance_sq(xy(u), xy(w))
                                                <= f64::from(k.movement_speed).powi(2)
                                    }),
                                    near_line(u),
                                    !overlapping(u, &hazards),
                                )
                            } else {
                                miners.iter().any(|w| in_reach(u, k, w))
                            }
                    })
            })
            .collect();
        enemies.sort_by_key(|u| u.tag);

        let reaches = |w: &Unit, kind: &UnitType, e: &Unit| {
            intercept(w, kind, e, &hazards)
                || (self.line_only
                    && distance_sq(xy(w), xy(e)) <= crate::perception::MINERAL_RADIUS.powi(2)
                    && !overlapping(w, &hazards)
                    && opens_hazards(xy(w), xy(e), w, &hazards))
        };
        // Keep a defender on the line if another raider is still in reach.
        // Yield to new orders and preserve each worker's patch until release.
        let mut switches = BTreeMap::<u64, Vec<u64>>::new();
        self.assignments.retain(|&tag, assignment| {
            let Assignment { target, patch, brief } = *assignment;
            let Some(u) = world.allies.get(&tag) else { return false };
            if !world.neutral.get(&patch).is_some_and(|p| p.mineral_contents > 0)
                || world.dead_units.contains(&tag)
                || (!u.orders.is_empty() && !matches!(u.orders.as_slice(), [o] if matches!(o.ability,ATTACK|3674) && o.target==target))
            {
                return false;
            }
            if !claimed.insert(tag) {return true;}
            if !u.orders.is_empty() && !pressure.affects(&[tag]) && !overlapping(u, &hazards)
                && sites.iter().any(|site| site.target.tag == target && site.can_leave(u, data))
            {
                return true;
            }
            // The assignment owns this attack. Use its reload window to
            // mineral-walk out of melee contact after a confirmed hit.
            if self.line_only && rotate_defender(
                !u.orders.is_empty(), brief, pressure.affects(&[tag]), u.cooldown > READY_COOLDOWN,
            )
                && let Some(exit) = enemies.iter().find_map(|e|
                    mineral_escape::choose_patch(world, data, u, e, Some(patch)))
                && opens_hazards(xy(u), xy(&world.neutral[&exit]), u, &hazards)
            {
                out.push(harvest(tag, exit, Intent::Escape));
                return true;
            }
            if self.line_only && !overlapping(u, &hazards)
                && let Some(contact) = contact_instead(world, data, u, assignment, &enemies)
            {
                switches.entry(contact).or_default().push(tag);
                return true;
            }
            let keep = enemies.iter().any(|e| {
                e.tag == target && data.units.get(&u.kind).is_some_and(|k| {
                    if brief {
                        u.cooldown <= 0. && in_reach(u, k, e)
                            && engaged(world, data, guards, e)
                            && !pressure.affects(&[tag]) && !overlapping(u, &hazards)
                            && survives_volley(world, data, u, u.health + u.shield)
                    } else {
                        reaches(u,k,e)
                    }
                })
            });
            if u.orders.is_empty() || !keep {
                // When several threats remain, let the normal group planner
                // allocate workers instead of splitting them by proximity.
                if self.line_only && !brief && !keep
                    && !world.enemies.contains_key(&target)
                    && let Some(k) = data.units.get(&u.kind)
                    && let Some(next) = {
                        let mut local = enemies.iter().copied().filter(|e| reaches(u, k, e));
                        local.next().filter(|_| local.next().is_none())
                    }
                {
                    switches.entry(next.tag).or_default().push(tag);
                } else {
                    out.push(harvest(tag, patch, Intent::Routine));
                }
            }
            true
        });
        for (target, tags) in switches {
            out.push(Proposal {
                tags,
                order: Order {
                    ability: ATTACK,
                    target,
                    point: None,
                },
                intent: Intent::Routine,
            });
        }
        if enemies.is_empty() {
            for site in sites {
                let active = miners.iter().copied().filter(|w| {
                    self.assignments
                        .get(&w.tag)
                        .is_some_and(|a| a.target == site.target.tag)
                });
                let free = miners.iter().copied().filter(|w| {
                    !claimed.contains(&w.tag)
                        && !self.escaping.contains_key(&w.tag)
                        && !pressure.affects(&[w.tag])
                });
                if let Some(team) =
                    construction::dispatch(world, data, &site, active, free, &hazards)
                {
                    claimed.extend(&team.tags);
                    out.push(team);
                }
            }
            return out;
        }
        for &worker in &miners {
            if claimed.contains(&worker.tag)
                || !pressure.affects(&[worker.tag])
                || hold_route(
                    world,
                    data,
                    worker,
                    overlapping(worker, &hazards),
                    self.preserve_movement && pressure.moving_when_hit(worker.tag),
                )
            {
                continue;
            }
            if let Some(patch) = enemies
                .iter()
                .find_map(|e| escape_patch(world, data, worker, e))
            {
                out.push(harvest(worker.tag, patch, Intent::Escape));
                claimed.insert(worker.tag);
            }
        }
        for &enemy in &enemies {
            let local = |u: &Unit| distance_sq(xy(u), xy(enemy)) <= DEFENSE_PERIMETER.powi(2);
            let reaches = |w: &Unit| {
                data.units
                    .get(&w.kind)
                    .is_some_and(|k| reaches(w, k, enemy))
            };
            // Direct targets must be reachable, but the weapons covering
            // them can still hit a miner who cannot retaliate.
            let mut threats: Vec<_> = enemies.iter().copied().filter(|u| local(u)).collect();
            if self.line_only {
                threats.extend(world.enemies.values().filter(|u| {
                    distance_sq(xy(u), xy(enemy)) <= crate::perception::MINERAL_RADIUS.powi(2)
                        && enemies.binary_search_by_key(&u.tag, |e| e.tag).is_err()
                        && mineral_escape::ground_reach(world, data, u).is_some()
                }));
                threats.sort_unstable_by_key(|e| e.tag);
            }
            let mut responders: Vec<_> = guards
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| local(u))
                .collect();
            responders.extend(
                self.assignments
                    .iter()
                    .filter(|(_, a)| a.target == enemy.tag && !a.brief)
                    .filter_map(|(tag, _)| world.allies.get(tag))
                    .filter(|w| reaches(w)),
            );
            let sufficient = |ours: &[&Unit]| {
                estimate(ours, &threats, data).is_some_and(|e| {
                    e.first_kill <= e.first_loss
                        || (self.line_only && e.allied_endurance >= e.enemy_endurance)
                })
            };
            if sufficient(&responders) {
                continue;
            }
            let mut available: Vec<_> = miners
                .iter()
                .copied()
                .filter(|w| {
                    !claimed.contains(&w.tag)
                        && can_assist(
                            harvesting(world, w).is_some(),
                            w.buffs.iter().any(|b| matches!(b, 271 | 272)),
                            w.cooldown <= 0.
                                || (self.line_only && ready_on_arrival(w, data, enemy)),
                            self.escaping.contains_key(&w.tag),
                            reaches(w),
                        )
                })
                .collect();
            available.sort_by(|a, b| by_distance(xy(enemy), a, b));
            let mut tags = vec![];
            let mut enough = false;
            let mut arc: f32 = responders
                .iter()
                .filter(|w| crate::perception::worker(w))
                .map(|w| contact_angle(w, enemy, data))
                .sum();
            for &worker in &available {
                arc += contact_angle(worker, enemy, data);
                if arc > std::f32::consts::TAU {
                    break;
                }
                responders.push(worker);
                tags.push(worker.tag);
                if sufficient(&responders) {
                    enough = true;
                    claimed.extend(&tags);
                    out.push(Proposal {
                        tags,
                        order: Order {
                            ability: ATTACK,
                            target: enemy.tag,
                            point: None,
                        },
                        intent: if in_reach(worker, &data.units[&worker.kind], enemy) {
                            Intent::ReadyShot
                        } else {
                            Intent::Routine
                        },
                    });
                    break;
                }
            }
            if self.contact_assist && !enough && !available.is_empty() {
                let covered = engaged(world, data, guards, enemy);
                let tags: Vec<_> = available
                    .into_iter()
                    .filter(|w| {
                        contact_shot(
                            covered,
                            w.cooldown <= 0. && in_reach(w, &data.units[&w.kind], enemy),
                            pressure.affects(&[w.tag]),
                            survives_volley(world, data, w, w.health + w.shield),
                        )
                    })
                    .map(|u| u.tag)
                    .collect();
                if !tags.is_empty() {
                    claimed.extend(&tags);
                    self.contact_proposals
                        .extend(tags.iter().map(|&tag| (tag, enemy.tag)));
                    out.push(Proposal {
                        tags,
                        order: Order {
                            ability: ATTACK,
                            target: enemy.tag,
                            point: None,
                        },
                        intent: Intent::ReadyShot,
                    });
                }
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escape_orders_share_a_patch_only_after_builder_reservations() {
        let escape = |tag| harvest(tag, 100, Intent::Escape);
        let other = harvest(4, 101, Intent::Escape);
        let resume = harvest(5, 100, Intent::Routine);
        let attack = Proposal {
            tags: vec![2, 6],
            order: Order {
                ability: ATTACK,
                target: 77,
                ..Default::default()
            },
            intent: Intent::Routine,
        };
        let orders = MineralSupport::available_orders(
            [
                escape(1),
                other.clone(),
                escape(2),
                resume.clone(),
                escape(3),
                attack,
            ],
            |tag| tag == 2,
        );
        let mut group = escape(1);
        group.tags.push(3);
        assert_eq!(orders, [group, other, resume]);
    }
}
