//! Intercept visible raiders with nearby units that can hit them. The tactical group
//! still owns the fight. Distant units can continue their operation.
use super::*;
use mothman::{
    engagement::can_intercept,
    perception::{ground_range, town_hall, worker},
};

const BURROWED_MINE: u32 = 500;

/// Send idle defenders to the nearest raid within one base transfer. Attack a
/// point so a departing flyer cannot drag them past the defended site.
pub fn guard_air(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    source: u32,
    defenders: &[u64],
    external: &mut Vec<Candidate>,
) {
    let contacts: Vec<_> = world
        .enemies
        .values()
        .filter(|u| {
            u.health > 0.
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && enemy_visible(world, u)
        })
        .collect();
    let mut raids: Vec<_> = contacts
        .iter()
        .copied()
        .filter(|e| {
            super::super::threats::air_attacker(e, data)
                && (source == ARMY
                    || world.allies.values().any(|base| {
                        town_hall(base, world) && distance(xy(base), xy(e)) <= HOME_RADIUS
                    }))
        })
        .collect();
    if raids.is_empty() {
        return;
    }
    raids.sort_by_key(|u| u.tag);
    let mut orders = BTreeMap::<u64, Vec<u64>>::new();
    let ready =
        |u: &&Unit| u.orders.is_empty() && !u.lifted() && !in_local_combat(u, data, &contacts);
    let investment = |u: &Unit| {
        let k = &data.units[&u.kind];
        k.mineral_cost + k.vespene_cost
    };
    let depart = source == ARMY
        && defenders
            .iter()
            .filter_map(|tag| world.allies.get(tag))
            .filter(ready)
            .map(investment)
            .sum::<u32>()
            >= raids.iter().map(|u| investment(u)).sum::<u32>();
    for u in defenders.iter().filter_map(|tag| world.allies.get(tag)) {
        if !u.orders.is_empty() || u.lifted() || external.iter().any(|c| c.tags.contains(&u.tag)) {
            continue;
        }
        let Some(kind) = data.units.get(&u.kind).filter(|k| k.air_range > 0.) else {
            continue;
        };
        if in_local_combat(u, data, &contacts) {
            continue;
        }
        if let Some(raid) = raids
            .iter()
            .filter(|e| depart || distance(xy(e), xy(u)) - kind.air_range <= 2. * HOME_RADIUS)
            .min_by(|a, b| distance(xy(a), xy(u)).total_cmp(&distance(xy(b), xy(u))))
        {
            orders.entry(raid.tag).or_default().push(u.tag);
        }
    }
    for (tag, tags) in orders {
        if let Some(goal) = approach(
            map,
            xy(&world.enemies[&tag]),
            tags.iter().any(|t| !world.allies[t].flying),
        ) {
            group_route(external, source, goal, tags);
        }
    }
}

impl Operations {
    pub(super) fn intercept(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        let mut covered = BTreeSet::new();
        let mut raiders: Vec<_> = visible
            .iter()
            .copied()
            .filter(|e| {
                !e.lifted()
                    && !world.dead_units.contains(&e.tag)
                    && data.units.get(&e.kind).is_some_and(|k| {
                        !k.structure
                            && if e.kind == BURROWED_MINE {
                                e.cloak != 1
                            } else {
                                ground_range(e, k) > 0. && !worker(e)
                            }
                    })
            })
            .collect();
        if raiders.is_empty() {
            return covered;
        }
        raiders.sort_by_key(|u| u.tag);
        let mut bases: Vec<_> = world
            .allies
            .values()
            .filter(|b| town_hall(b, world) && (b.progress >= 1. || self.wave_aborted))
            .collect();
        bases.sort_by_key(|u| u.tag);
        // Allocate separate responders to simultaneous air and ground
        // contacts. A unit assigned in one pass is unavailable in the next.
        for air in [true, false] {
            for &base in &bases {
                let local = |u: &Unit| distance(xy(base), xy(u)) <= HOME_RADIUS;
                // An evacuated hall can still be saved. Require both damage
                // and a weapon in reach before diverting guards to it.
                let raid: Vec<_> = raiders
                    .iter()
                    .copied()
                    .filter(|e| e.flying == air && local(e) && !covered.contains(&e.tag))
                    .filter(|e| {
                        if air || e.kind == BURROWED_MINE {
                            base.assigned_harvesters > 0
                        } else if self.wave_aborted {
                            // A contested foundation can end an opening before it takes damage.
                            true
                        } else {
                            (base.health < base.health_max || base.shield < base.shield_max)
                                && distance(xy(base), xy(e))
                                    <= base.radius + e.radius + data.units[&e.kind].ground_range
                        }
                    })
                    .collect();
                if raid.is_empty() {
                    continue;
                }
                let mine = raid.iter().any(|e| e.kind == BURROWED_MINE);
                let local_response = self.wave_aborted && !air && !mine;
                // Include the visible support behind the attackers. A
                // losing engagement belongs to the army's regroup logic.
                if !air && !mine && !guard::contestable(base, data, force, visible) {
                    continue;
                }
                // Join the nearest ground engagement. A mineral-line post can
                // leave the responders out of range on the far side of the hall.
                let goal = if air {
                    let engagement = force
                        .iter()
                        .copied()
                        .filter(|u| {
                            local(u) && !u.flying && !u.lifted() && in_local_combat(u, data, &raid)
                        })
                        .min_by(|a, b| {
                            distance(xy(a), xy(base)).total_cmp(&distance(xy(b), xy(base)))
                        });
                    engagement
                        .and_then(|u| approach(map, xy(u), true))
                        .or_else(|| watch::post(world, map, base))
                        .or_else(|| approach(map, xy(raid[0]), true))
                } else {
                    approach(map, xy(raid[0]), true)
                };
                let Some(goal) = goal else {
                    continue;
                };
                let mut choices = Vec::new();
                for &u in force.iter() {
                    let k = &data.units[&u.kind];
                    let reach = if air { k.air_range } else { k.ground_range };
                    let capable =
                        reach > 0. && k.movement_speed > 0. && k.food_required > 0. && !u.lifted();
                    if !capable || (local_response && !local(u)) {
                        continue;
                    }
                    // Reinforce across the gap between bases, up to two base
                    // radii of travel to firing range. A revealed mine may
                    // need help from an adjacent quiet line.
                    if !local(u)
                        && (distance(xy(u), xy(base)) - reach > 2. * HOME_RADIUS
                            || bases.iter().any(|b| {
                                distance(xy(b), xy(u)) <= HOME_RADIUS
                                    && (air
                                        || visible
                                            .iter()
                                            .any(|e| distance(xy(b), xy(e)) <= HOME_RADIUS))
                            }))
                    {
                        continue;
                    }
                    // A moving raider can close the gap before the responders'
                    // original attack point updates. Keep counting that approach.
                    let tolerance = if local_response {
                        ASSEMBLY_RADIUS
                    } else {
                        ARRIVAL_RADIUS
                    };
                    let returning = self.retreat.owns_route(u)
                        && u.orders[0]
                            .point
                            .is_some_and(|p| distance(p, goal) <= tolerance);
                    let pursuing = local_response
                        && u.orders.first().is_some_and(|o| {
                            matches!(o.ability, ATTACK | 3674)
                                && raid.iter().any(|e| e.tag == o.target)
                        });
                    let busy = in_local_combat(u, data, &raid) || returning || pursuing;
                    if busy
                        || can_recall(
                            u.orders.is_empty(),
                            self.outbound.contains_key(&u.tag),
                            in_local_combat(u, data, visible),
                            capable,
                        )
                    {
                        let eta = (distance(xy(u), goal) - reach).max(0.) / k.movement_speed;
                        choices.push((!busy, eta, u));
                    }
                }
                // Do not stack melee reinforcements on an area target
                // when ranged cover is available.
                if mine
                    && choices
                        .iter()
                        .any(|(_, _, u)| data.units[&u.kind].ground_range > MELEE_RANGE)
                {
                    choices.retain(|(send, _, u)| {
                        !*send || data.units[&u.kind].ground_range > MELEE_RANGE
                    });
                }
                choices.sort_by(|a, b| {
                    a.0.cmp(&b.0)
                        .then_with(|| a.1.total_cmp(&b.1))
                        .then_with(|| a.2.tag.cmp(&b.2.tag))
                });
                let threat: f32 = raid.iter().map(|u| data.units[&u.kind].food_required).sum();
                let mut strength = 0.;
                let mut assigned = Vec::new();
                let mut send = vec![];
                for (route, _, u) in choices {
                    assigned.push(u);
                    strength += data.units[&u.kind].food_required;
                    if route && distance(xy(u), goal) > 0.25 {
                        send.push(u);
                    }
                    if strength >= DEPARTURE_SUPPLY.max(threat) {
                        break;
                    }
                }
                // Deployed mines have no sustained weapon profile. Clear a
                // revealed mine before it can disappear and fire again.
                if !assigned.is_empty()
                    && (air || mine || strength >= threat)
                    && (!air
                        || (assigned.iter().any(|u| local(u))
                            && (send.is_empty() || can_intercept(&assigned, &send, &raid, data))))
                {
                    force.retain(|u| !assigned.iter().any(|a| a.tag == u.tag));
                    covered.extend(raid.iter().map(|e| e.tag));
                    attack_route(external, goal, send.iter().map(|u| u.tag).collect());
                }
            }
        }
        covered
    }
}
