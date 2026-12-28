//! Admit nearby reinforcements at a defended approach.
use super::*;
use mothman::{
    defense::{in_reach, weapon_range},
    engagement::estimate,
    perception::worker,
};

/// An ally can be fighting something this unit cannot hit. Keep nearby
/// escorts on the local threat they can engage, even across control groups.
/// Only idle members of the proposed strategic route may receive an order.
pub(super) fn support(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    visible: &[&Unit],
    goal: Point,
    tags: &mut Vec<u64>,
    external: &mut Vec<Candidate>,
) {
    let mut fights = BTreeMap::<u64, Vec<u64>>::new();
    tags.retain(|tag| {
        let unit = &world.allies[tag];
        if !unit.orders.is_empty() || distance(xy(unit), goal) <= 2. * ASSEMBLY_RADIUS {
            return true;
        }
        if let Some(enemy) = nearby_threat(unit, world, data, map, visible) {
            fights.entry(enemy.tag).or_default().push(*tag);
            return false;
        }
        true
    });
    for (target, members) in fights {
        attack_route(external, xy(&world.enemies[&target]), members);
    }
}

fn nearby_threat<'a>(
    unit: &Unit,
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    visible: &[&'a Unit],
) -> Option<&'a Unit> {
    let here = xy(unit);
    let ours = &data.units[&unit.kind];
    let compatible = |enemy: &Unit| weapon_range(ours, enemy) > 0.;
    // Avoid scanning allies in transit or in ordinary same-domain combat.
    if !visible
        .iter()
        .any(|e| !compatible(e) && distance(here, xy(e)) <= ARRIVAL_RADIUS + ASSEMBLY_RADIUS)
    {
        return None;
    }
    let nearest = |from: Point, a: &Unit, b: &Unit| {
        distance(from, xy(a))
            .total_cmp(&distance(from, xy(b)))
            .then_with(|| a.tag.cmp(&b.tag))
    };
    let ally = world
        .allies
        .values()
        .filter(|ally| {
            ally.tag != unit.tag
                && ally.health > 0.
                && ally.progress >= 1.
                && !ally.hallucination
                && !ally.lifted()
                && !worker(ally)
                && distance(here, xy(ally)) <= ARRIVAL_RADIUS
                && !world.dead_units.contains(&ally.tag)
                && data.units.get(&ally.kind).is_some_and(|kind| {
                    !kind.structure
                        && visible
                            .iter()
                            .any(|e| !compatible(e) && e.cloak != 1 && in_reach(ally, kind, e))
                })
        })
        .min_by(|a, b| nearest(here, a, b))?;
    visible
        .iter()
        .copied()
        .filter(|e| {
            compatible(e)
                && e.cloak != 1
                && !worker(e)
                && data
                    .units
                    .get(&e.kind)
                    .is_some_and(|k| !k.structure && weapon_range(k, ally) > 0.)
                && distance(xy(ally), xy(e)) <= ASSEMBLY_RADIUS + e.radius + ally.radius
                && (unit.flying
                    || map.walkable((unit.x.into(), unit.y.into()), (e.x.into(), e.y.into())))
        })
        .min_by(|a, b| nearest(xy(ally), a, b))
}

// Reserving an idle unit only withholds a new route. Contact or the
// estimated arrival deadline releases it without an extra command.
pub fn keep_guard(tick: u32, deadline: u32, contact: bool, idle: bool, local: bool) -> bool {
    idle && local && !contact && tick < deadline
}

// A worker pull at an unfinished expansion can draw defenders out in
// pairs. Keep idle units by the nearest mining line if even the assembled
// force would lose. Interception and local fire retain their usual owners.
pub(super) fn hold_line(
    world: &World,
    data: &UnitData,
    visible: &[&Unit],
    force: &mut Vec<&Unit>,
    until: &mut BTreeMap<u64, u32>,
) {
    until.retain(|tag, end| world.tick < *end && world.allies.contains_key(tag));
    if until.is_empty() && !visible.iter().any(|u| worker(u)) {
        return;
    }
    let bases: Vec<_> = watch::working_bases(world).collect();
    for site in world
        .allies
        .values()
        .filter(|u| u.progress < 1. && mothman::perception::town_hall(u, world))
    {
        let nearby = |u: &Unit| distance(xy(site), xy(u)) <= ASSEMBLY_RADIUS;
        let raid: Vec<_> = visible
            .iter()
            .copied()
            .filter(|e| nearby(e) && ground_fighter(e, data))
            .collect();
        if raid.iter().filter(|u| worker(u)).nth(1).is_none() {
            continue;
        }
        let nearest = |center: &Unit, a: &Unit, b: &Unit| {
            distance(xy(center), xy(a))
                .total_cmp(&distance(xy(center), xy(b)))
                .then(a.tag.cmp(&b.tag))
        };
        let Some(&base) = bases.iter().min_by(|a, b| nearest(site, a, b)) else {
            continue;
        };
        if distance(xy(site), xy(base)) > 2. * HOME_RADIUS + site.radius {
            continue;
        }
        let guards: Vec<_> = force
            .iter()
            .copied()
            .filter(|u| ground_fighter(u, data) && distance(xy(u), xy(base)) <= HOME_RADIUS)
            .collect();
        if estimate(&guards, &raid, data).is_some_and(|fight| fight.prefer_exit(true))
            && let Some(lead) = raid
                .iter()
                .filter(|u| worker(u))
                .min_by(|a, b| nearest(base, a, b))
        {
            // The expansion can lose vision on cancellation. Remember the
            // approach for one trip at the lead worker's movement speed.
            let travel = 16. * distance(xy(lead), xy(base)) / data.units[&lead.kind].movement_speed;
            let expires = world.tick.saturating_add(travel.ceil() as u32);
            let deadline = until.entry(base.tag).or_default();
            *deadline = (*deadline).max(expires);
        }
    }
    for base in bases {
        let Some(&deadline) = until.get(&base.tag) else {
            continue;
        };
        let gap = |u: &Unit| distance(xy(base), xy(u));
        let contact = visible
            .iter()
            .any(|e| ground_fighter(e, data) && gap(e) <= ASSEMBLY_RADIUS);
        force.retain(|u| {
            !keep_guard(
                world.tick,
                deadline,
                contact,
                u.orders.is_empty(),
                ground_fighter(u, data) && gap(u) <= HOME_RADIUS,
            )
        });
        if contact {
            until.remove(&base.tag);
        }
    }
}

// Waiting for the first assault must not strand a partner already facing
// enemy troops. Keep this local and leave the strategic objective untouched.
pub(super) fn reinforce(
    force: &[&Unit],
    data: &UnitData,
    map: &MapInfo,
    visible: &[&Unit],
    external: &mut Vec<Candidate>,
) {
    let contacts: Vec<_> = visible
        .iter()
        .copied()
        .filter(|e| {
            ground_fighter(e, data)
                && !worker(e)
                && force
                    .iter()
                    .any(|u| ground_fighter(u, data) && distance(xy(u), xy(e)) <= HOME_RADIUS)
        })
        .collect();
    if contacts.is_empty() {
        return;
    }
    let mut routes = BTreeMap::new();
    for &unit in force {
        if !ground_fighter(unit, data)
            || !unit.orders.is_empty()
            || in_local_combat(unit, data, visible)
        {
            continue;
        }
        let gap = |enemy: &Unit| distance(xy(unit), xy(enemy));
        if let Some(enemy) = contacts
            .iter()
            .copied()
            .filter(|e| gap(e) <= 2. * HOME_RADIUS)
            .min_by(|a, b| gap(a).total_cmp(&gap(b)).then(a.tag.cmp(&b.tag)))
        {
            routes
                .entry(enemy.tag)
                .or_insert_with(|| (xy(enemy), Vec::new()))
                .1
                .push(unit.tag);
        }
    }
    for (point, tags) in routes.into_values() {
        if let Some(goal) = approach(map, point, true) {
            attack_route(external, goal, tags);
        }
    }
}

/// Estimate equal arrival using base speeds. The exposed unit needs a clear exit.
/// Both units have already passed the mobile ground fighter check.
fn meeting(front: &Unit, ally: &Unit, data: &UnitData, map: &MapInfo) -> Option<(f32, Point)> {
    let speed = data.units[&front.kind].movement_speed;
    let combined = speed + data.units[&ally.kind].movement_speed;
    let share = speed / combined;
    let point = (
        front.x + (ally.x - front.x) * share,
        front.y + (ally.y - front.y) * share,
    );
    map.walkable(
        (front.x.into(), front.y.into()),
        (point.0.into(), point.1.into()),
    )
    .then_some((distance(xy(front), xy(ally)) / combined, point))
}

// Keep a fast ranged leader within weapon reach of the melee units on
// its own route. Only adjust the leader while the approach is clear.
fn catch_up_point(
    front: &Unit,
    force: &[&Unit],
    goal: Point,
    data: &UnitData,
    map: &MapInfo,
    retreat: &retreat::Retreat,
) -> Option<Point> {
    let gun = &data.units[&front.kind];
    if gun.ground_range <= MELEE_RANGE || !retreat.owns_route(front) {
        return None;
    }
    let ally = force
        .iter()
        .copied()
        .filter(|u| {
            ground_fighter(u, data)
                && data.units[&u.kind].ground_range <= MELEE_RANGE
                && data.units[&u.kind].movement_speed < gun.movement_speed
                && retreat.owns_route(u)
                && u.orders[0].point == front.orders[0].point
        })
        .min_by(|a, b| distance(xy(a), goal).total_cmp(&distance(xy(b), goal)))?;
    let lead = distance(xy(ally), goal) - distance(xy(front), goal);
    if lead <= gun.ground_range + front.radius + ally.radius
        || distance(xy(front), xy(ally)) > HOME_RADIUS
    {
        return None;
    }
    meeting(front, ally, data, map).map(|(_, point)| point)
}

pub(super) fn screen(
    map: &MapInfo,
    data: &UnitData,
    retreat: &retreat::Retreat,
    (home, goal): (Point, Point),
    visible: &[&Unit],
    force: &mut Vec<&Unit>,
    covered: impl Fn(&Unit) -> bool,
) -> Option<Candidate> {
    let front = force
        .iter()
        .copied()
        .filter(|u| ground_fighter(u, data))
        .min_by(|a, b| distance(xy(a), goal).total_cmp(&distance(xy(b), goal)))?;
    if distance(xy(front), home) > 2. * HOME_RADIUS
        && !visible
            .iter()
            .any(|e| distance(xy(front), xy(e)) <= HOME_RADIUS)
        && let Some((x, y)) = catch_up_point(front, force, goal, data, map, retreat)
    {
        force.retain(|u| u.tag != front.tag);
        return Some(Candidate {
            source: ARMY,
            intent: Intent::Routine,
            ability: 16,
            target: Target::Point { x, y },
            tags: vec![front.tag],
            value: 1,
            events: NonZeroU32::MIN,
        });
    }
    let defender = visible
        .iter()
        .copied()
        .filter(|e| {
            ground_fighter(e, data)
                && !worker(e)
                && distance(home, xy(e)) > 2. * HOME_RADIUS
                && distance(xy(front), xy(e)) <= HOME_RADIUS
                && distance(xy(e), goal) < distance(home, goal)
        })
        .min_by(|a, b| {
            distance(xy(front), xy(a))
                .total_cmp(&distance(xy(front), xy(b)))
                .then(a.tag.cmp(&b.tag))
        })?;
    // A deployed weapon can cover the approach. Reinforcements for
    // a contested mineral line also need to keep moving toward it.
    if covered(defender) {
        return None;
    }
    let contact = xy(defender);
    let mut threats: Vec<_> = visible
        .iter()
        .copied()
        .filter(|e| {
            ground_fighter(e, data) && !worker(e) && distance(contact, xy(e)) <= ASSEMBLY_RADIUS
        })
        .collect();
    threats.sort_unstable_by_key(|e| e.tag);
    let lead = estimate(&[front], &threats, data)?;
    let arrival = |unit: &Unit| {
        threats
            .iter()
            .map(|e| {
                let gap = distance(xy(unit), xy(e))
                    - unit.radius
                    - e.radius
                    - data.units[&unit.kind].ground_range;
                gap.max(0.) / data.units[&unit.kind].movement_speed
            })
            .fold(f32::INFINITY, f32::min)
    };
    let first_contact = arrival(front);
    let support: Vec<_> = force
        .iter()
        .copied()
        .filter(|u| ground_fighter(u, data) && arrival(u) <= first_contact + lead.first_loss)
        .collect();
    if !estimate(&support, &threats, data).is_some_and(|exchange| exchange.prefer_exit(true)) {
        return None;
    }
    // The lead can lose the first exchange and still draw fire for a
    // stronger wave already approaching behind it. Keep that wave together.
    let wave: Vec<_> = force
        .iter()
        .copied()
        .filter(|u| {
            ground_fighter(u, data)
                && distance(xy(front), xy(u)) <= HOME_RADIUS
                && (u.orders.is_empty()
                    || retreat.owns_route(u)
                    || in_local_combat(u, data, visible))
        })
        .collect();
    if wave.len() > support.len()
        && estimate(&wave, &threats, data)
            .is_some_and(|exchange| exchange.allied_endurance > exchange.enemy_endurance)
    {
        return None;
    }
    let direction = (home.0 - contact.0, home.1 - contact.1);
    let length = direction.0.hypot(direction.1);
    let largest_ally = force.iter().map(|u| u.radius).fold(0., f32::max);
    let clearance = threats
        .iter()
        .map(|e| {
            distance(contact, xy(e)) + e.radius + data.units[&e.kind].ground_range + largest_ally
        })
        .fold(0., f32::max);
    // Leave space for units to gather outside the firing line.
    let scale = (clearance + ARRIVAL_RADIUS) / length;
    let mut rally = approach(
        map,
        (
            contact.0 + direction.0 * scale,
            contact.1 + direction.1 * scale,
        ),
        true,
    )?;
    // Stationary weapons cannot take part in the mobile exchange estimate,
    // but a staging point still has to clear their range.
    let near_enemy = |point, radius| {
        visible.iter().any(|e| {
            e.health > 0.
                && e.progress >= 1.
                && !e.hallucination
                && !e.lifted()
                && data.units.get(&e.kind).is_some_and(|kind| {
                    kind.ground_range > 0.
                        && distance(point, xy(e)) <= kind.ground_range + e.radius + radius
                })
        })
    };
    if near_enemy(rally, largest_ally) {
        return None;
    }
    let available = |u: &Unit| {
        distance(xy(u), contact) <= 2. * HOME_RADIUS
            && can_recall(
                u.orders.is_empty(),
                retreat.owns_route(u) && u.orders[0].point == Some(goal),
                in_local_combat(u, data, visible) || near_enemy(xy(u), u.radius),
                ground_fighter(u, data),
            )
    };
    // When nobody can help before the first loss, don't send the lead
    // closer to the defender to wait. Meet the first available ally.
    let gap = distance(xy(front), contact);
    if support.len() == 1
        && distance(rally, contact) < gap
        && available(front)
        && let Some((_, point)) = force
            .iter()
            .copied()
            .filter(|u| u.tag != front.tag && available(u))
            .filter_map(|u| meeting(front, u, data, map))
            .filter(|&(_, point)| {
                distance(point, contact) > gap && !near_enemy(point, largest_ally)
            })
            .min_by(|a, b| a.0.total_cmp(&b.0))
    {
        rally = point;
    }
    let mut staging = Vec::new();
    force.retain(|u| {
        if !available(u) {
            return true;
        }
        if distance(xy(u), rally) > ARRIVAL_RADIUS || !u.orders.is_empty() {
            staging.push(u.tag);
        }
        false
    });
    (!staging.is_empty()).then_some(Candidate {
        source: ARMY,
        intent: Intent::Routine,
        ability: 16,
        target: Target::Point {
            x: rally.0,
            y: rally.1,
        },
        tags: staging,
        value: 1,
        events: NonZeroU32::MIN,
    })
}

fn ground_fighter(unit: &Unit, data: &UnitData) -> bool {
    !unit.flying
        && !unit.lifted()
        && !unit.hallucination
        && unit.progress >= 1.
        && unit.health > 0.
        && data.units.get(&unit.kind).is_some_and(|kind| {
            !kind.structure && kind.movement_speed > 0. && kind.ground_range > 0.
        })
}

// Keep idle reinforcements out of a losing march while a new group forms.
// The tactical groups still own these units and can respond to local threats.
#[derive(Default)]
pub(super) struct Muster {
    until: u32,
    needed: f32,
}

impl Muster {
    pub(super) fn plan(
        &mut self,
        tick: u32,
        data: &UnitData,
        home: Point,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
    ) {
        let supply = |u: &&Unit| data.units[&u.kind].food_required;
        let usable = |u: &&Unit| ground_fighter(u, data) && !worker(u);
        let enemies: Vec<_> = visible.iter().copied().filter(usable).collect();
        if tick >= self.until {
            self.needed = 0.;
        }
        for foe in &enemies {
            let point = xy(foe);
            let range = distance(home, point);
            if range <= 2. * HOME_RADIUS {
                continue;
            }
            let ours: f32 = force
                .iter()
                .copied()
                .filter(usable)
                .filter(|u| distance(xy(u), point) <= HOME_RADIUS)
                .map(|u| supply(&u))
                .sum();
            if ours <= 0. {
                continue;
            }
            let theirs: f32 = enemies
                .iter()
                .filter(|u| distance(xy(u), point) <= ASSEMBLY_RADIUS)
                .map(supply)
                .sum();
            if theirs >= 2. * ours && theirs > DEPARTURE_SUPPLY && theirs >= self.needed {
                // Keep the sighting for one estimated trip to our start.
                // SC2 movement speed is per 16 simulation loops. Resolve
                // equal supply without depending on observation order.
                let travel = (16. * range / data.units[&foe.kind].movement_speed).ceil() as u32;
                let until = tick.saturating_add(travel);
                self.until = if theirs > self.needed {
                    until
                } else {
                    self.until.max(until)
                };
                self.needed = theirs;
            }
        }
        if self.needed == 0. {
            return;
        }
        let fresh = |u: &&Unit| {
            usable(u)
                && u.orders.is_empty()
                && distance(home, xy(u)) <= 2. * HOME_RADIUS
                && !in_local_combat(u, data, visible)
        };
        let ready: f32 = force.iter().filter(|u| fresh(u)).map(supply).sum();
        if ready >= self.needed {
            self.needed = 0.;
        } else {
            force.retain(|u| !fresh(u));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType, Weapon};

    const HOME: Point = (2., 4.);
    const GOAL: Point = (58., 4.);

    fn fighter(tag: u64, x: f32) -> Unit {
        Unit {
            tag,
            kind: 48,
            x,
            y: 4.,
            health: 50.,
            radius: 0.5,
            progress: 1.,
            ..Unit::default()
        }
    }

    fn setup() -> (MapInfo, UnitData) {
        let mut raw = vec![
            0x4a, 78, 0x22, 76, 0x12, 74, 0x08, 1, 0x12, 4, 0x08, 64, 0x10, 8, 0x1a, 64,
        ];
        raw.extend([0xff; 64]);
        let kind = UnitType {
            ground_range: 4.,
            movement_speed: 3.,
            weapons: vec![Weapon {
                target_type: 1,
                damage: 10.,
                speed: 1.,
                attacks: 1,
                range: 4.,
                ..Weapon::default()
            }],
            ..UnitType::default()
        };
        (
            MapInfo::decode(&raw).unwrap(),
            UnitData {
                units: [(48, kind)].into(),
            },
        )
    }

    #[test]
    fn idle_escorts_cover_the_other_domain_without_taking_over_the_ally() {
        let (map, mut data) = setup();
        let mut world = World::default();
        let mut ally = fighter(1, 6.);
        ally.kind = 126;
        data.units.insert(
            ally.kind,
            UnitType {
                air_range: 6.,
                ..Default::default()
            },
        );
        world.allies.insert(1, ally);
        for tag in 2..=4 {
            world.allies.insert(tag, fighter(tag, 4.));
        }
        world.allies.get_mut(&4).unwrap().orders.push(Order {
            ability: 16,
            target: 0,
            point: Some(HOME),
        });
        let mut air = fighter(5, 12.);
        air.flying = true;
        world.enemies.insert(5, air);
        world.enemies.insert(6, fighter(6, 13.));
        let route = |w: &World, goal| {
            let mut tags = vec![2, 3, 4];
            let mut out = Vec::new();
            let visible: Vec<_> = w.enemies.values().collect();
            support(w, &data, &map, &visible, goal, &mut tags, &mut out);
            (tags, out)
        };
        let (tags, orders) = route(&world, GOAL);
        assert_eq!(tags, [4]);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2, 3]);
        assert_eq!(orders[0].source, ARMY);
        assert_eq!(orders[0].intent, Intent::Routine);
        assert_eq!(orders[0].target, Target::Point { x: 13., y: 4. });
        assert!(route(&world, (11., 4.)).1.is_empty());
        world.enemies.get_mut(&6).unwrap().x = 30.;
        assert!(route(&world, GOAL).1.is_empty());
        world.enemies.get_mut(&6).unwrap().x = 13.;
        world.enemies.get_mut(&5).unwrap().x = 30.;
        assert!(route(&world, GOAL).1.is_empty());
        world.enemies.get_mut(&5).unwrap().x = 12.;
        world.allies.get_mut(&1).unwrap().hallucination = true;
        assert!(route(&world, GOAL).1.is_empty());
    }

    #[test]
    fn local_support_cannot_release_a_wave_or_count_as_a_recallable_route() {
        let (map, mut data) = setup();
        data.units.get_mut(&48).unwrap().food_required = 1.;
        data.units.insert(
            126,
            UnitType {
                air_range: 6.,
                ..Default::default()
            },
        );
        let mut world = World::default();
        world.allies.insert(
            1,
            Unit {
                kind: 126,
                ..fighter(1, 54.)
            },
        );
        world.allies.insert(2, fighter(2, 52.));
        world.allies.insert(3, fighter(3, 42.));
        world.enemies.insert(
            5,
            Unit {
                flying: true,
                ..fighter(5, 60.)
            },
        );
        world.enemies.insert(6, fighter(6, 61.));
        world.enemies.insert(7, fighter(7, 27.));
        let mut ops = Operations {
            home: Some(HOME),
            ..Default::default()
        };
        ops.set_wave(Some((48, 2, 0)));
        let mut proposals = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3], &mut proposals);
        let issued = |tag| {
            let order = proposals.iter().find(|c| c.tags.contains(&tag)).unwrap();
            Action::UnitCommand {
                ability: order.ability,
                target: order.target,
                tags: vec![tag],
                queue: false,
            }
        };
        assert!(!ops.is_wave_launch(&issued(2)));
        ops.record(&issued(2), true);
        assert!(!ops.outbound.contains_key(&2));
        assert!(ops.is_wave_launch(&issued(3)));
        for batch in [false, true] {
            ops.batch_waves(batch);
            ops.set_wave(Some((48, 4, 0)));
            let mut waiting = Vec::new();
            ops.plan(&world, &data, &map, &[2, 3], &mut waiting);
            assert_eq!(waiting.len(), 1);
            assert_eq!(waiting[0].tags, [2]);
            assert!(ops.assembled.is_empty());
            assert!(!ops.is_wave_launch(&issued(3)));
        }
        ops.set_wave(Some((48, 2, 0)));
        ops.plan(&world, &data, &map, &[2, 3], &mut Vec::new());
        ops.record(&issued(3), true);
        assert!(ops.wave_members.contains(&3));
        assert!(!ops.wave_members.contains(&2));
    }

    #[test]
    fn an_overwhelmed_expansion_keeps_only_idle_local_guards_until_contact_or_expiry() {
        let (_, mut data) = setup();
        data.units.insert(104, data.units[&48].clone());
        let mut world = World {
            tick: 100,
            ..Default::default()
        };
        let base = Unit {
            kind: 86,
            assigned_harvesters: 12,
            ..fighter(1, 2.)
        };
        let site = Unit {
            kind: 86,
            progress: 0.4,
            ..fighter(2, 26.)
        };
        world.allies.insert(1, base);
        world.allies.insert(2, site);
        let idle = fighter(3, 4.);
        let remote = fighter(4, 56.);
        let busy = Unit {
            orders: vec![Order {
                ability: ATTACK,
                target: 7,
                ..Default::default()
            }],
            ..fighter(5, 5.)
        };
        let opponents: Vec<_> = (6..11)
            .map(|tag| Unit {
                kind: 104,
                ..fighter(tag, 26.)
            })
            .collect();
        let raid: Vec<_> = opponents.iter().collect();
        let mut until = BTreeMap::new();
        let mut force = vec![&idle, &busy, &remote];
        hold_line(&world, &data, &raid[..1], &mut force, &mut until);
        assert!(until.is_empty());
        hold_line(&world, &data, &raid[..2], &mut force, &mut until);
        assert!(until.is_empty(), "no delay when the formation can fight");
        hold_line(&world, &data, &raid, &mut force, &mut until);
        assert_eq!(force.iter().map(|u| u.tag).collect::<Vec<_>>(), [5, 4]);
        assert_eq!(until[&1], 228);
        world.allies.remove(&2);
        world.tick = 227;
        force.push(&idle);
        hold_line(&world, &data, &[], &mut force, &mut until);
        assert_eq!(force.len(), 2);
        let mut timeout = until.clone();
        force.push(&idle);
        let incoming = fighter(100, 7.);
        hold_line(&world, &data, &[&incoming], &mut force, &mut until);
        assert!(until.is_empty());
        assert_eq!(force.len(), 3);
        world.tick = 228;
        hold_line(&world, &data, &[], &mut force, &mut timeout);
        assert!(timeout.is_empty());
        assert_eq!(force.len(), 3);
    }

    #[test]
    fn a_ranged_leader_can_meet_its_own_melee_screen_before_contact() {
        let (map, mut data) = setup();
        data.units.insert(
            73,
            UnitType {
                ground_range: 0.1,
                movement_speed: 2.,
                ..UnitType::default()
            },
        );
        let mut lead = fighter(1, 42.);
        let mut ally = fighter(2, 34.);
        ally.kind = 73;
        let mut routes = retreat::Retreat::default();
        for unit in [&mut lead, &mut ally] {
            unit.orders.push(Order {
                ability: ATTACK,
                point: Some(GOAL),
                ..Default::default()
            });
            routes.record(unit.tag, true);
        }
        let plan = |lead: &Unit, ally: &Unit, visible: &[&Unit], routes: &retreat::Retreat| {
            let mut force = vec![lead, ally];
            let order = screen(
                &map,
                &data,
                routes,
                (HOME, GOAL),
                visible,
                &mut force,
                |_| true,
            );
            if order.is_some() {
                assert_eq!(force.len(), 1);
                assert_eq!(force[0].tag, ally.tag);
            }
            order
        };
        let move_back = plan(&lead, &ally, &[], &routes).unwrap();
        assert_eq!(move_back.ability, 16);
        assert_eq!(move_back.tags, [lead.tag]);
        assert!(matches!(move_back.target,Target::Point{x,..} if x > ally.x && x < lead.x));
        // An active fight, a different objective or a queued order takes priority.
        assert!(plan(&lead, &ally, &[&fighter(3, 46.)], &routes).is_none());
        ally.orders[0].point = Some(HOME);
        assert!(plan(&lead, &ally, &[], &routes).is_none());
        ally.orders[0].point = Some(GOAL);
        ally.x = 37.; // One weapon range plus both radii.
        assert!(plan(&lead, &ally, &[], &routes).is_none());
        ally.x = 34.;
        lead.orders.push(Order::default());
        assert!(plan(&lead, &ally, &[], &routes).is_none());
        lead.orders.pop();
        routes.record(lead.tag, false);
        assert!(plan(&lead, &ally, &[], &routes).is_none());
    }

    #[test]
    fn stages_only_idle_and_owned_reinforcements_to_a_losing_contact() {
        let (map, data) = setup();
        let front = fighter(1, 39.);
        let mut owned = fighter(2, 28.);
        owned.orders.push(Order {
            ability: ATTACK,
            point: Some(GOAL),
            ..Order::default()
        });
        let unowned = Unit {
            tag: 3,
            ..owned.clone()
        };
        let mut queued = Unit {
            tag: 4,
            ..owned.clone()
        };
        queued.orders.push(Order::default());
        let idle = fighter(5, 26.);
        let distant = fighter(6, 6.);
        let enemies = [fighter(11, 42.), fighter(12, 43.), fighter(13, 44.)];
        let visible: Vec<_> = enemies.iter().collect();
        let mut retreat = retreat::Retreat::default();
        retreat.record(owned.tag, true);
        retreat.record(queued.tag, true);
        let mut force = vec![&front, &owned, &unowned, &queued, &idle, &distant];
        // Cover on the nearest defender keeps the screen intact. A gun
        // pointing into a different fight cannot justify advancing here.
        assert!(
            screen(
                &map,
                &data,
                &retreat,
                (HOME, GOAL),
                &visible,
                &mut force,
                |u| u.tag == 11
            )
            .is_none()
        );
        assert_eq!(force.len(), 6);
        let order = screen(
            &map,
            &data,
            &retreat,
            (HOME, GOAL),
            &visible,
            &mut force,
            |u| u.tag == 13,
        )
        .unwrap();

        assert_eq!(
            force.iter().map(|u| u.tag).collect::<Vec<_>>(),
            [1, 3, 4, 6]
        );
        assert_eq!(order.ability, 16);
        assert_eq!(order.tags, [2, 5]);
        assert!(matches!(order.target, Target::Point { x, y: 4. } if x < 37.));
    }

    #[test]
    fn isolated_lead_meets_available_support_before_the_mobile_screen() {
        let (map, data) = setup();
        let front = fighter(1, 36.);
        let ally = fighter(2, 20.);
        let mut other_route = fighter(3, 22.);
        other_route.orders.push(Order {
            ability: ATTACK,
            point: Some(GOAL),
            ..Order::default()
        });
        let mut force = vec![&front, &ally, &other_route];
        let defenders = [fighter(11, 48.), fighter(12, 48.5), fighter(13, 49.)];
        let order = screen(
            &map,
            &data,
            &retreat::Retreat::default(),
            (HOME, GOAL),
            &defenders.iter().collect::<Vec<_>>(),
            &mut force,
            |_| false,
        )
        .unwrap();
        assert_eq!(order.ability, 16);
        assert_eq!(order.tags, [1, 2]);
        assert_eq!(order.target, Target::Point { x: 28., y: 4. });
        assert_eq!(force.len(), 1);
        assert_eq!(force[0].tag, other_route.tag);
    }

    #[test]
    fn meeting_uses_both_speeds_and_requires_a_clear_exit() {
        let (map, mut data) = setup();
        let mut fast = data.units[&48].clone();
        fast.movement_speed = 6.;
        data.units.insert(74, fast);
        let front = fighter(1, 36.);
        let ally = Unit {
            kind: 74,
            ..fighter(2, 18.)
        };
        assert_eq!(meeting(&front, &ally, &data, &map), Some((2., (30., 4.))));
        assert_eq!(meeting(&ally, &front, &data, &map), Some((2., (30., 4.))));
        assert!(meeting(&fighter(3, -2.), &front, &data, &map).is_none());
    }

    #[test]
    fn lets_a_stronger_trailing_wave_continue() {
        let (map, data) = setup();
        let allies = [
            fighter(1, 36.),
            fighter(2, 26.),
            fighter(3, 25.),
            fighter(4, 24.),
        ];
        let enemies = [fighter(11, 42.), fighter(12, 43.)];
        let visible: Vec<_> = enemies.iter().collect();
        let mut force: Vec<_> = allies.iter().collect();
        let order = screen(
            &map,
            &data,
            &retreat::Retreat::default(),
            (HOME, GOAL),
            &visible,
            &mut force,
            |_| false,
        );
        assert!(order.is_none());
        assert_eq!(force.len(), allies.len());
    }

    #[test]
    fn avoids_staging_in_static_fire() {
        let (map, mut data) = setup();
        data.units.insert(
            66,
            UnitType {
                structure: true,
                ground_range: 7.,
                ..UnitType::default()
            },
        );
        let allies = [fighter(1, 39.), fighter(2, 23.)];
        let gun = Unit {
            kind: 66,
            ..fighter(14, 33.)
        };
        let enemies = [fighter(11, 42.), fighter(12, 43.), fighter(13, 44.), gun];
        let visible: Vec<_> = enemies.iter().collect();
        let mut force: Vec<_> = allies.iter().collect();
        let order = screen(
            &map,
            &data,
            &retreat::Retreat::default(),
            (HOME, GOAL),
            &visible,
            &mut force,
            |_| false,
        );
        assert!(order.is_none());
        assert_eq!(force.len(), allies.len());
    }

    #[test]
    fn clears_the_route_when_support_arrives_or_defenders_leave() {
        let (map, data) = setup();
        let allies = [fighter(1, 39.), fighter(2, 38.), fighter(3, 28.)];
        let enemy = fighter(11, 42.);
        for visible in [vec![&enemy], vec![]] {
            let mut force: Vec<_> = allies.iter().collect();
            let order = screen(
                &map,
                &data,
                &retreat::Retreat::default(),
                (HOME, GOAL),
                &visible,
                &mut force,
                |_| false,
            );
            assert!(order.is_none());
            assert_eq!(force.len(), allies.len());
        }
    }
    #[test]
    fn remember_a_losing_contact_only_until_reinforcements_or_expiry() {
        let (_, mut data) = setup();
        data.units.get_mut(&48).unwrap().food_required = 2.;
        let army = [
            fighter(1, 39.),
            fighter(2, 3.),
            fighter(3, 5.),
            fighter(4, 6.),
        ];
        let opponents = [fighter(8, 42.), fighter(9, 43.), fighter(10, 44.)];
        let mut m = Muster::default();
        let mut force = vec![&army[0], &army[1]];
        m.plan(
            4,
            &data,
            HOME,
            &opponents.iter().collect::<Vec<_>>(),
            &mut force,
        );
        assert_eq!(force, [&army[0]]);
        let mut fresh = vec![&army[1], &army[2]];
        m.plan(8, &data, HOME, &[], &mut fresh);
        assert!(fresh.is_empty());
        let mut wave = army[1..].iter().collect();
        m.plan(12, &data, HOME, &[], &mut wave);
        assert_eq!(wave.len(), 3);
        assert_eq!(m.needed, 0.);
        m.plan(
            16,
            &data,
            HOME,
            &opponents.iter().rev().collect::<Vec<_>>(),
            &mut force,
        );
        let deadline = m.until;
        assert_eq!(deadline, 16 + (16. * 42_f32 / 3.).ceil() as u32);
        let mut fresh = vec![&army[1]];
        m.plan(deadline, &data, HOME, &[], &mut fresh);
        assert_eq!(fresh, [&army[1]]);
    }

    #[test]
    fn local_fights_and_existing_orders_take_priority_over_waiting() {
        let (_, mut data) = setup();
        data.units.get_mut(&48).unwrap().food_required = 2.;
        let mut busy = fighter(1, 9.);
        busy.orders.push(Order::default());
        let guard = fighter(2, 3.);
        let idle = fighter(3, 20.);
        let raid = fighter(10, 5.);
        let mut force = vec![&busy, &guard, &idle];
        let mut m = Muster {
            until: 100,
            needed: 8.,
        };
        m.plan(8, &data, HOME, &[&raid], &mut force);
        assert_eq!(force, [&busy, &guard]);
        let distant = [fighter(11, 44.), fighter(12, 45.), fighter(13, 45.)];
        let mut fresh = vec![&idle];
        m.plan(
            104,
            &data,
            HOME,
            &distant.iter().collect::<Vec<_>>(),
            &mut fresh,
        );
        assert_eq!(fresh, [&idle]);
    }

    #[test]
    fn nearby_fights_get_separate_reinforcements_and_leave_distant_units_alone() {
        let (map, data) = setup();
        let left = fighter(11, 16.);
        let right = fighter(10, 44.);
        let leads = [fighter(1, 17.), fighter(2, 45.)];
        let a = fighter(3, 27.);
        let b = fighter(4, 32.);
        let mut routes = Vec::new();
        reinforce(
            &[&leads[0], &leads[1], &a, &b],
            &data,
            &map,
            &[&left, &right],
            &mut routes,
        );
        assert_eq!(routes.len(), 2);
        for (route, responder, enemy) in [(&routes[0], b.tag, &right), (&routes[1], a.tag, &left)] {
            assert_eq!(route.tags, [responder]);
            assert_eq!(
                route.target,
                Target::Point {
                    x: enemy.x,
                    y: enemy.y
                }
            );
        }
        routes.clear();
        let far = fighter(5, 56.);
        reinforce(&[&leads[0], &far], &data, &map, &[&left], &mut routes);
        assert!(routes.is_empty());
    }
}
