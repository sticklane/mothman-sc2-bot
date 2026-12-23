//! A worker may supplement an unfavorable local defense from its mineral
//! patch. Keep track of accepted assignments so only our own attacks can
//! be recalled when a target leaves reach.
use super::*;
use crate::engagement::{Pressure, damage_per_hit, estimate};
use std::collections::BTreeMap;

const GATHER: u32 = 3666;
#[derive(Default)]
pub struct MineralSupport {
    assignments: BTreeMap<u64, (u64, u64)>,
    escaping: BTreeMap<u64, u64>,
}

/// Keep the worker on its escape route until it has reached the patch
/// or another controller has given it a different order.
pub fn can_assist(mining: bool, loaded: bool, ready: bool, escaping: bool, safe: bool) -> bool {
    mining && ready && safe && !(loaded || escaping)
}

// Keep mining through a glancing hit only while shields alone can
// absorb a volley from every visible weapon already in range. Enemy
// cooldowns and orders may be hidden. Do not assume a reload window.
fn shield_covers_volley(world: &World, data: &UnitData, worker: &Unit) -> bool {
    if worker.shield <= 0. || !worker.shield.is_finite() || worker.health != worker.health_max {
        return false;
    }
    let Some(victim) = data.units.get(&worker.kind) else {
        return false;
    };
    let mut damage = 0.;
    for attacker in world.enemies.values() {
        if attacker.hallucination
            || attacker.health <= 0.
            || world.dead_units.contains(&attacker.tag)
            || !crate::perception::enemy_visible(world, attacker)
        {
            continue;
        }
        if attacker
            .orders
            .first()
            .is_some_and(|order| order.target == worker.tag)
        {
            return false;
        }
        let Some(kind) = data.units.get(&attacker.kind) else {
            return false;
        };
        if !in_reach(attacker, kind, worker) {
            continue;
        }
        let mut options = kind
            .weapons
            .iter()
            .filter(|w| matches!(w.target_type, 1 | 3));
        let Some(weapon) = options.next() else {
            return false;
        };
        let Some((hit, _)) = damage_per_hit(weapon, victim) else {
            return false;
        };
        if options.next().is_some() {
            return false;
        }
        damage += f64::from(hit) * f64::from(weapon.attacks);
    }
    damage > 0. && damage < f64::from(worker.shield)
}

fn intercept(worker: &Unit, kind: &UnitType, enemy: &Unit, hazards: &[Hazard]) -> bool {
    let gap = kind.movement_speed * READY_COOLDOWN / 22.4;
    let reach = f64::from(kind.ground_range + worker.radius + enemy.radius + gap);
    kind.ground_range > 0.
        && !overlapping(worker, hazards)
        && (in_reach(worker, kind, enemy)
            || (gap > 0.
                && distance_sq(xy(worker), xy(enemy)) <= reach.powi(2)
                && opens_hazards(xy(worker), xy(enemy), worker, hazards)))
}

fn harvesting(world: &World, worker: &Unit) -> Option<u64> {
    let [order] = worker.orders.as_slice() else {
        return None;
    };
    (matches!(order.ability, 1 | 295 | 298 | 1183 | GATHER)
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

impl MineralSupport {
    /// Call only for members of an acknowledged support command.
    pub fn accepted(&mut self, world: &World, ability: u32, tag: u64, target: u64) {
        let was_attacking = self.assignments.remove(&tag).is_some();
        self.escaping.remove(&tag);
        if ability == GATHER && !was_attacking {
            self.escaping.insert(tag, target);
        }
        if ability == ATTACK
            && let Some(patch) = world.allies.get(&tag).and_then(|u| harvesting(world, u))
        {
            self.assignments.insert(tag, (target, patch));
        }
    }

    pub fn plan(
        &mut self,
        world: &World,
        data: &UnitData,
        guards: &[u64],
        pressure: &Pressure,
    ) -> Vec<Proposal> {
        let mut out = Vec::new();
        let mut claimed = BTreeSet::new();
        let hazards = hazards(world);
        self.escaping.retain(|tag, patch| {
            world.allies.get(tag).and_then(|w| harvesting(world, w)) == Some(*patch)
        });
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
                            && miners.iter().any(|w| in_reach(u, k, w))
                    })
            })
            .collect();
        enemies.sort_by_key(|u| u.tag);

        // Return to the original patch when our attack ends or the target
        // leaves the short intercept window. Always yield to a new order.
        self.assignments.retain(|&tag, &mut (target, patch)| {
            let Some(u) = world.allies.get(&tag) else {
                return false;
            };
            if !world.neutral.get(&patch).is_some_and(|p| p.mineral_contents>0) || world.dead_units.contains(&tag) {
                return false;
            }
            if !u.orders.is_empty() && !matches!(u.orders.as_slice(),[o] if matches!(o.ability,23|3674) && o.target==target)
            {
                return false;
            }
            claimed.insert(tag);
            if u.orders.is_empty() || !enemies.iter().any(|e| {
                e.tag == target && data.units.get(&u.kind).is_some_and(|k| intercept(u, k, e,&hazards))
            })
            {
                out.push(harvest(tag, patch, Intent::Routine));
            }
            true
        });
        if enemies.is_empty() {
            return out;
        }
        for &worker in &miners {
            if claimed.contains(&worker.tag)
                || !pressure.affects(&[worker.tag])
                || (!overlapping(worker, &hazards) && shield_covers_volley(world, data, worker))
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
            let threats: Vec<_> = enemies.iter().copied().filter(|u| local(u)).collect();
            let mut responders: Vec<_> = guards
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| local(u))
                .collect();
            responders.extend(
                self.assignments
                    .iter()
                    .filter(|(_, (target, _))| *target == enemy.tag)
                    .filter_map(|(tag, _)| world.allies.get(tag))
                    .filter(|w| {
                        data.units
                            .get(&w.kind)
                            .is_some_and(|k| intercept(w, k, enemy, &hazards))
                    }),
            );
            let sufficient = |ours: &[&Unit]| {
                estimate(ours, &threats, data).is_some_and(|e| e.first_kill <= e.first_loss)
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
                            w.cooldown <= 0.,
                            self.escaping.contains_key(&w.tag),
                            data.units
                                .get(&w.kind)
                                .is_some_and(|k| intercept(w, k, enemy, &hazards)),
                        )
                })
                .collect();
            available.sort_by(|a, b| by_distance(xy(enemy), a, b));
            let mut tags = vec![];
            for worker in available {
                responders.push(worker);
                tags.push(worker.tag);
                if sufficient(&responders) {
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
        }
        out
    }
}
