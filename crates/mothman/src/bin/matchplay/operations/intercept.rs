//! Send capable defenders to visible raids. The tactical group owns the fight.
use super::*;
use mothman::{
    engagement::{can_intercept, can_relieve},
    perception::{ground_range, lifted_hall, town_hall, worker},
};

const BURROWED_MINE: u32 = 500;

/// Distant help needs a full squad and time to save the site.
/// Local cover can still engage without waiting for that squad.
pub fn dispatch(local: bool, supported: bool, assembled: bool, timely: bool) -> bool {
    (local && supported) || (assembled && timely)
}

// A flyer can be in range from this side of a cliff even though the
// mineral line itself requires a long detour through another base.
fn firing_post(map: &MapInfo, defender: &Unit, reach: f32, raid: &[&Unit], post: Point) -> Point {
    let start = (f64::from(defender.x), f64::from(defender.y));
    if defender.flying || map.walkable(start, (post.0.into(), post.1.into())) {
        return post;
    }
    let Some(enemy) = raid
        .iter()
        .min_by(|a, b| distance(xy(defender), xy(a)).total_cmp(&distance(xy(defender), xy(b))))
    else {
        return post;
    };
    let target = (enemy.x.into(), enemy.y.into());
    let radius = f64::from(reach + enemy.radius + defender.radius);
    map.approach_path(start, target, radius)
        .and_then(|path| path.last().copied())
        .map_or(post, |(x, y)| (x as f32, y as f32))
}

#[test]
fn a_ground_squad_can_shoot_across_an_impassable_column() {
    // A four by four grid with the third column blocked.
    let raw = [
        0x4a, 16, 0x22, 14, 0x12, 12, 0x08, 1, 0x12, 4, 0x08, 4, 0x10, 4, 0x1a, 2, 0xdd, 0xdd,
    ];
    let map = MapInfo::decode(&raw).unwrap();
    let defender = Unit {
        x: 0.5,
        y: 0.5,
        ..Unit::default()
    };
    let enemy = Unit {
        x: 3.5,
        y: 0.5,
        flying: true,
        ..Unit::default()
    };
    let post = xy(&enemy);
    assert_eq!(
        firing_post(&map, &defender, 2., &[&enemy], post),
        (1.5, 0.5)
    );
    assert_eq!(firing_post(&map, &defender, 1., &[&enemy], post), post);
    assert_eq!(
        firing_post(&map, &defender, 2., &[&enemy], (1.5, 1.5)),
        (1.5, 1.5)
    );
}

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
            group_route(external, source, Intent::Routine, goal, tags);
        }
    }
}

impl Operations {
    // A new contact at the departure site can appear just after we
    // started to reclaim a landing pad. Keep guards on that front and
    // turn back only our own attack moves that have not entered combat.
    fn guard_departure(
        &self,
        working: &[&Unit],
        hovering: &[&Unit],
        raiders: &[&Unit],
        data: &UnitData,
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        for &base in working {
            let local = |p| distance(xy(base), p) <= HOME_RADIUS;
            let mut recall = Vec::new();
            force.retain(|u| {
                let k = &data.units[&u.kind];
                if !local(xy(u))
                    || !raiders.iter().any(|e| {
                        local(xy(e))
                            && if e.flying {
                                k.air_range > 0.
                            } else {
                                k.ground_range > 0.
                            }
                    })
                {
                    return true;
                }
                if self.retreat.owns_route(u)
                    && u.orders[0].point_xy().is_some_and(|p| {
                        !local(p) && hovering.iter().any(|h| distance(xy(h), p) <= HOME_RADIUS)
                    })
                    && !in_local_combat(u, data, raiders)
                {
                    recall.push(u.tag);
                }
                false
            });
            if !recall.is_empty() {
                group_route(external, ARMY, Intent::Reinforce, xy(base), recall);
            }
        }
    }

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
        let raider = |e: &Unit| {
            e.health > 0.
                && !e.hallucination
                && !e.lifted()
                && !world.dead_units.contains(&e.tag)
                && data.units.get(&e.kind).is_some_and(|k| {
                    !k.structure
                        && if e.kind == BURROWED_MINE {
                            e.cloak != 1
                        } else {
                            ground_range(e, k) > 0. && !worker(e)
                        }
                })
        };
        let mut raiders: Vec<_> = visible.iter().copied().filter(|e| raider(e)).collect();
        // Also recall nearby AA / ground defenders when an unrevealed cloaked raider
        // (`world.hidden_enemies`, e.g. cloaked Banshee or Dark Templar) is raiding a
        // working mineral line so defenders are already positioned when detection arrives
        // (#605 Target #5 / #5257861).
        if !world.hidden_enemies.is_empty() {
            let working_halls: Vec<&Unit> = world
                .allies
                .values()
                .filter(|b| town_hall(b, world) && b.progress >= 1. && b.assigned_harvesters > 0)
                .collect();
            for hidden in world.hidden_enemies.values() {
                if hidden.hallucination || world.dead_units.contains(&hidden.tag) {
                    continue;
                }
                let Some(&base) = working_halls
                    .iter()
                    .find(|b| distance(xy(b), xy(hidden)) <= HOME_RADIUS)
                else {
                    continue;
                };
                let Some(goal) = approach(map, xy(hidden), true) else {
                    continue;
                };
                let want_air = hidden.flying;
                let mut recall = Vec::new();
                for &u in force.iter() {
                    let k = &data.units[&u.kind];
                    let capable = if want_air {
                        k.air_range > 0.
                    } else {
                        k.ground_range > 0. || k.air_range > 0.
                    };
                    if !capable
                        || u.lifted()
                        || distance(xy(u), xy(base)) > 45.0
                        || in_local_combat(u, data, visible)
                    {
                        continue;
                    }
                    if can_recall(
                        u.orders.is_empty(),
                        self.outbound.contains_key(&u.tag),
                        false,
                        true,
                    ) && distance(xy(u), goal) > ARRIVAL_RADIUS
                    {
                        recall.push(u.tag);
                    }
                }
                if !recall.is_empty() {
                    force.retain(|u| !recall.contains(&u.tag));
                    group_route(external, ARMY, Intent::Reinforce, goal, recall);
                }
            }
        }
        if raiders.is_empty() {
            return covered;
        }
        raiders.sort_by_key(|u| u.tag);
        let mut bases: Vec<_> = world
            .allies
            .values()
            .filter(|b| {
                (town_hall(b, world) && (b.progress >= 1. || self.wave_aborted))
                    || (lifted_hall(b, world) && b.orders.is_empty())
            })
            .collect();
        bases.sort_by_key(|u| (u.flying, u.tag));
        // Allocate separate responders to simultaneous air and ground
        // contacts. A unit assigned in one pass is unavailable in the next.
        let (grounded, hovering) = bases.split_at(bases.partition_point(|b| !b.flying));
        for (sites, air) in [
            (grounded, true),
            (grounded, false),
            (hovering, true),
            (hovering, false),
        ] {
            if air
                && sites.iter().any(|b| {
                    b.flying
                        && raiders
                            .iter()
                            .any(|e| distance(xy(b), xy(e)) <= HOME_RADIUS)
                })
            {
                // A reported contact can outlive vision of its tile. Keep
                // local cover through that gap without targeting it in fog.
                let contacts: Vec<_> = world.enemies.values().filter(|e| raider(e)).collect();
                self.guard_departure(grounded, hovering, &contacts, data, force, external);
            }
            for &base in sites {
                let local = |u: &Unit| distance(xy(base), xy(u)) <= HOME_RADIUS;
                // An evacuated hall can still be saved. Require both damage
                // and a weapon in reach before diverting guards to it.
                let under_fire = |e: &Unit| {
                    (base.health < base.health_max || base.shield < base.shield_max)
                        && distance(xy(base), xy(e))
                            <= base.radius + e.radius + ground_range(e, &data.units[&e.kind])
                };
                let mut raid: Vec<_> = raiders
                    .iter()
                    .copied()
                    .filter(|e| e.flying == air && local(e) && !covered.contains(&e.tag))
                    .filter(|e| {
                        if e.kind == BURROWED_MINE {
                            base.assigned_harvesters > 0
                        } else if base.flying {
                            // A hovering hall still needs its mineral line cleared.
                            true
                        } else if air {
                            base.assigned_harvesters > 0 || under_fire(e)
                        } else {
                            self.wave_aborted
                                || under_fire(e)
                                || (base.assigned_harvesters > 0
                                    && world.allies.values().any(|u| {
                                        worker(u)
                                            && local(u)
                                            && mothman::defense::in_reach(
                                                e,
                                                &data.units[&e.kind],
                                                u,
                                            )
                                    }))
                        }
                    })
                    .collect();
                if raid.is_empty() {
                    continue;
                }
                let mine = raid.iter().any(|e| e.kind == BURROWED_MINE);
                let local_response = self.wave_aborted && !air && !mine && !base.flying;
                let nearby = air || mine || guard::contestable(base, data, force, visible);
                if !nearby {
                    if local_response {
                        continue;
                    }
                    // The support behind the attackers will join a rescue fight.
                    raid = raiders
                        .iter()
                        .copied()
                        .filter(|e| !e.flying && local(e) && !covered.contains(&e.tag))
                        .collect();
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
                    // Let the arrival estimate limit relief from a quiet line.
                    // Units defending another active front stay there.
                    let stationed =
                        !local(u) && bases.iter().any(|b| distance(xy(b), xy(u)) <= HOME_RADIUS);
                    if stationed
                        && bases.iter().any(|b| {
                            distance(xy(b), xy(u)) <= HOME_RADIUS
                                && visible
                                    .iter()
                                    .any(|e| distance(xy(b), xy(e)) <= HOME_RADIUS)
                        })
                    {
                        continue;
                    }
                    let remote =
                        (air && stationed) || distance(xy(u), xy(base)) - reach > 2. * HOME_RADIUS;
                    if remote && mine {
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
                            .point_xy()
                            .is_some_and(|p| distance(p, goal) <= tolerance);
                    let pursuing = local_response
                        && u.orders.first().is_some_and(|o| {
                            matches!(o.ability, ATTACK | 3674)
                                && raid.iter().any(|e| o.targets_unit(e.tag))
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
                        choices.push((!busy, eta, u, remote));
                    }
                }
                // Do not stack melee reinforcements on an area target
                // when ranged cover is available.
                if mine
                    && choices
                        .iter()
                        .any(|(_, _, u, _)| data.units[&u.kind].ground_range > MELEE_RANGE)
                {
                    choices.retain(|(send, _, u, _)| {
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
                let mut arrival = 0_f32;
                // There is time to assemble a winning group for a landing.
                let mut local_help = nearby && !base.flying;
                let mut commit = false;
                let count = choices.len();
                for (route, eta, u, remote) in choices.iter().copied() {
                    local_help &= !remote;
                    arrival = arrival.max(eta.max(u.cooldown / 16.));
                    assigned.push(u);
                    strength += data.units[&u.kind].food_required;
                    if route && distance(xy(u), goal) > 0.25 {
                        send.push(u);
                    }
                    let assembled = strength >= DEPARTURE_SUPPLY.max(threat);
                    if !assembled && assigned.len() < count {
                        continue;
                    }
                    // Keep the close intercept for nearby skirmishes and
                    // mines. A transfer must be able to save the base.
                    // For flying raiders over a working mineral line (Banshee/Oracle/Muta),
                    // allow nearby outbound AA units to recall even if none is standing inside
                    // HOME_RADIUS yet (#605 Target #5 / #5257861).
                    let supported = if air {
                        (assigned.iter().any(|a| local(a))
                            || ((self.post_opening
                                || world.tick >= 6720
                                || raid.iter().any(|e| matches!(e.cloak, 2 | 3)))
                                && base.assigned_harvesters > 0
                                && strength >= threat))
                            && (send.is_empty() || can_intercept(&assigned, &send, &raid, data))
                    } else {
                        mine || strength >= threat
                    };
                    let next = choices
                        .get(assigned.len())
                        .map(|(_, eta, u, _)| eta.max(u.cooldown / 16.));
                    let timely =
                        assembled && can_relieve(&assigned, &raid, base, arrival, next, data);
                    if dispatch(local_help, supported, assembled, timely) {
                        commit = true;
                        break;
                    }
                }
                if commit || base.flying {
                    // Do not redispatch an undersized force to this same
                    // fight through the strategic nearest-target fallback.
                    covered.extend(raid.iter().map(|e| e.tag));
                }
                if commit {
                    force.retain(|u| !assigned.iter().any(|a| a.tag == u.tag));
                    if let Some(lead) = send.first() {
                        let goal = if air {
                            firing_post(map, lead, data.units[&lead.kind].air_range, &raid, goal)
                        } else {
                            goal
                        };
                        let tags = send.iter().map(|u| u.tag).collect();
                        group_route(external, ARMY, Intent::Reinforce, goal, tags);
                    }
                }
            }
        }
        covered
    }
}
