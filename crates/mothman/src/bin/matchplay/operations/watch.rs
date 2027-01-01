//! Keep a local guard while the attacking force is far from a working base.
use super::*;
use mothman::perception::MINERAL_RADIUS;

/// Do not send existing guards away just because a distant force took
/// losses. Once it is gone, let the next attack assemble normally.
pub fn keep_reserve(
    away: bool,
    assembled: bool,
    assigned: bool,
    free: bool,
    capable: bool,
) -> bool {
    free && capable && away && (assigned || assembled)
}

pub(super) fn post(world: &World, map: &MapInfo, base: &Unit) -> Option<Point> {
    let center = xy(base);
    let mut patches: Vec<_> = world
        .neutral
        .values()
        .filter(|u| u.mineral_contents > 0 && distance(center, xy(u)) <= MINERAL_RADIUS as f32)
        .collect();
    patches.sort_by_key(|u| u.tag);
    let (dx, dy) = patches.iter().fold((0., 0.), |(x, y), u| {
        (x + u.x - center.0, y + u.y - center.1)
    });
    let length = dx.hypot(dy);
    if length <= 0. {
        return None;
    }
    let scale = (base.radius + ARRIVAL_RADIUS / 2.) / length;
    approach(map, (center.0 + dx * scale, center.1 + dy * scale), true)
}

pub(super) fn working_bases(world: &World) -> impl Iterator<Item = &Unit> {
    world.allies.values().filter(|u| {
        matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
            && u.progress >= 1.
            && u.health > 0.
            && !u.flying
            && !u.hallucination
            && u.assigned_harvesters > 0
            && !world.dead_units.contains(&u.tag)
    })
}

// A handful of survivors is not an army that can support a reinforcement.
// Leave the normal raid response in control when any mining base is threatened.
pub fn reassemble(front_ready: bool, threatened: bool) -> bool {
    !front_ready && !threatened
}

impl Operations {
    // Melee raids already consider worker support in cover_raids.
    // Against ranged attackers, rally mobile defenders before posting
    // idle troops at quiet mineral lines.
    fn reinforce(
        &self,
        active: &[&Unit],
        data: &UnitData,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        for &base in active {
            let center = xy(base);
            let local = |u: &Unit| distance(center, xy(u)) <= HOME_RADIUS;
            let mut need = 0.;
            let mut ranged = false;
            for e in visible
                .iter()
                .filter(|u| local(u) && !u.flying && !u.lifted())
            {
                if let Some(k) = data.units.get(&e.kind)
                    && !k.structure
                    && k.ground_range > 0.
                    && !mothman::perception::worker(e)
                {
                    need += k.food_required;
                    ranged |= k.ground_range > MELEE_RANGE;
                }
            }
            if !ranged || need <= 0. {
                continue;
            }
            // Count units already fighting here or following our route.
            // Leave combat and queued orders under their existing owner.
            let mut options = Vec::new();
            for &u in force.iter() {
                let k = &data.units[&u.kind];
                if k.ground_range <= 0. || k.food_required <= 0. || u.lifted() {
                    continue;
                }
                if in_local_combat(u, data, visible) {
                    if local(u) {
                        need -= k.food_required;
                    }
                    continue;
                }
                if self.retreat.owns_route(u)
                    && u.orders[0]
                        .point_xy()
                        .is_some_and(|p| distance(p, center) <= ARRIVAL_RADIUS)
                {
                    need -= k.food_required;
                    continue;
                }
                let gap = distance(center, xy(u)) - k.ground_range;
                if !u.orders.is_empty() || k.movement_speed <= 0. || gap > 2. * HOME_RADIUS {
                    continue;
                }
                // A simultaneous contact keeps its own local guard.
                if !local(u)
                    && active
                        .iter()
                        .any(|other| distance(xy(other), xy(u)) <= HOME_RADIUS)
                {
                    continue;
                }
                options.push((gap / k.movement_speed, u.tag, k.food_required));
            }
            // Fill the remaining supply in order of time to weapon range.
            options.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
            let mut send = vec![];
            for (_, tag, food) in options {
                if need <= 0. {
                    break;
                }
                send.push(tag);
                need -= food;
            }
            force.retain(|u| !send.contains(&u.tag));
            attack_route(external, center, send);
        }
    }

    #[cfg(test)]
    pub(super) fn watch_lines(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        let all_force = force.clone();
        self.watch_lines_with_fronts(world, data, map, visible, &all_force, force, external);
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn watch_lines_with_fronts(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        all_force: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        let prior = std::mem::take(&mut self.reserves);
        let mut bases: Vec<_> = working_bases(world).collect();
        bases.sort_by_key(|u| u.tag);
        let (active, quiet): (Vec<_>, Vec<_>) = bases.into_iter().partition(|base| {
            visible.iter().any(|e| {
                e.cloak != 1
                    && !matches!(e.kind, 87 | 137 | 138)
                    && distance(xy(base), xy(e)) <= HOME_RADIUS
            })
        });
        let threatened = !active.is_empty();
        self.reinforce(&active, data, visible, force, external);
        // Early PvT Reaper mineral-line defense (< 5:00): if an enemy Reaper (49) is spotted
        // within 20t of a working Protoss Nexus (59), anchor one nearby ranged defender
        // (Stalker 74 / Adept 311) to the mineral line post so Probes are not kited freely.
        if world.tick < 6720 {
            let reapers: Vec<&Unit> = visible
                .iter()
                .copied()
                .filter(|e| e.kind == 49 && !e.flying)
                .collect();
            if !reapers.is_empty() {
                for &base in active.iter().chain(&quiet) {
                    if base.kind != 59 {
                        continue;
                    }
                    let center = xy(base);
                    if !reapers.iter().any(|r| distance(center, xy(r)) <= 20.0) {
                        continue;
                    }
                    let already_guarded = all_force
                        .iter()
                        .any(|u| matches!(u.kind, 74 | 311) && distance(center, xy(u)) <= 10.0);
                    if already_guarded {
                        continue;
                    }
                    let Some(goal) = post(world, map, base) else {
                        continue;
                    };
                    if let Some(guard_tag) = force
                        .iter()
                        .filter(|u| {
                            matches!(u.kind, 74 | 311)
                                && !in_local_combat(u, data, visible)
                                && distance(center, xy(u)) <= 2.5 * HOME_RADIUS
                        })
                        .min_by(|a, b| {
                            distance(center, xy(a))
                                .total_cmp(&distance(center, xy(b)))
                                .then(a.tag.cmp(&b.tag))
                        })
                        .map(|u| u.tag)
                    {
                        force.retain(|u| u.tag != guard_tag);
                        self.reserves.insert(guard_tag);
                        attack_route(external, goal, vec![guard_tag]);
                    }
                }
            }
        }
        // Near-maxed armies (>= 170 supply) release quiet-base mineral guards so the full
        // army pushes out to close the game instead of stalling at 200/200.
        if world.food_used >= 170 {
            return;
        }
        let mut total_reserved = 0.0_f32;
        let max_total_reserved = DEPARTURE_SUPPLY * 1.5;
        for base in quiet {
            if total_reserved >= max_total_reserved {
                break;
            }
            let center = xy(base);
            let forward: f32 = all_force
                .iter()
                .filter(|u| distance(xy(u), center) > 2. * HOME_RADIUS)
                .map(|u| data.units[&u.kind].food_required)
                .sum();
            if reassemble(forward >= DEPARTURE_SUPPLY, threatened) {
                // Count existing guards before assigning roles. Once enough
                // units are nearby, let the next march use the whole group.
                let nearby: f32 = force
                    .iter()
                    .filter(|u| distance(xy(u), center) <= 2. * HOME_RADIUS)
                    .map(|u| data.units[&u.kind].food_required)
                    .sum();
                if nearby < DEPARTURE_SUPPLY {
                    force.retain(|u| distance(xy(u), center) > HOME_RADIUS);
                }
                continue;
            }
            if forward <= 0. || !force.iter().any(|u| distance(xy(u), center) <= HOME_RADIUS) {
                continue;
            }
            let Some(goal) = post(world, map, base) else {
                continue;
            };
            let mut rally = vec![];
            let mut needed = DEPARTURE_SUPPLY.min(max_total_reserved - total_reserved);
            // Keep the same guards first. Only fill free places with idle
            // local units, in the tag order used by the parent planner.
            for existing in [true, false] {
                force.retain(|u| {
                    if needed <= 0.
                        || prior.contains(&u.tag) != existing
                        || distance(xy(u), center) > HOME_RADIUS
                    {
                        return true;
                    }
                    let kind = &data.units[&u.kind];
                    let assigned = existing
                        && self.retreat.owns_route(u)
                        && u.orders[0]
                            .point_xy()
                            .is_some_and(|p| distance(goal, p) < 0.5);
                    let capable = kind.ground_range > 0.
                        && kind.food_required > 0.
                        && kind.movement_speed > 0.
                        && !u.lifted();
                    if !keep_reserve(
                        forward > 0.,
                        forward >= DEPARTURE_SUPPLY,
                        existing,
                        u.orders.is_empty() || assigned,
                        capable,
                    ) {
                        return true;
                    }
                    if u.orders.is_empty() && distance(xy(u), goal) > ARRIVAL_RADIUS / 2. {
                        rally.push(u.tag);
                    }
                    needed -= kind.food_required;
                    total_reserved += kind.food_required;
                    self.reserves.insert(u.tag);
                    false
                });
            }
            attack_route(external, goal, rally);
        }
    }
}
