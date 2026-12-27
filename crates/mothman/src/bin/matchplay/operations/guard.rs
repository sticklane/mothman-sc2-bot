//! Stage a reserve using the observed second base and map start locations.
use super::{
    ARRIVAL_RADIUS, Candidate, DEPARTURE_SUPPLY, MapInfo, Operations, Point, Unit, UnitData, World,
    approach, attack_route, distance, in_local_combat, xy,
};

pub fn stage_guard(idle: bool, fighting: bool, capable: bool, arrived: bool) -> bool {
    idle && !fighting && capable && !arrived
}

pub fn release_escort(partner: bool, covered: bool) -> bool {
    partner || covered
}

// Enemy cargo is hidden. Use two consecutive sightings to check whether
// a mobile transport is on course to cross the working side of the hall.
fn inbound(from: Point, here: Point, line: Point, radius: f32) -> bool {
    let (dx, dy) = (here.0 - from.0, here.1 - from.1);
    let (x, y) = (line.0 - here.0, line.1 - here.1);
    dx * x + dy * y > 0. && (dx * y - dy * x).abs() <= radius * dx.hypot(dy)
}

// Use a point on the protected side of the Battery, clear of buildings
// and resource nodes. A move order avoids acquiring a target at the ramp.
// Normal weapon and escape proposals still take precedence.
fn cover(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    home: Point,
    goal: Point,
    enemies: &[&Unit],
) -> Option<(Point, Point)> {
    let battery = world
        .allies
        .values()
        .filter(|u| {
            u.kind == 1910
                && u.powered
                && u.progress >= 1.
                && u.health > 0.
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && distance(goal, xy(u)) <= 6.
        })
        .min_by_key(|u| u.tag)?;
    let site = xy(battery);
    let mut threats = Vec::new();
    for enemy in enemies {
        if distance(site, xy(enemy)) <= super::HOME_RADIUS
            && data
                .units
                .get(&enemy.kind)
                .is_some_and(|k| k.ground_range > 0.)
        {
            threats.push(xy(enemy));
        }
    }
    if threats.is_empty() {
        return None;
    }
    let obstacles: Vec<_> = world
        .allies
        .values()
        .filter(|u| !u.flying && data.units.get(&u.kind).is_some_and(|k| k.structure))
        .chain(
            world
                .neutral
                .values()
                .filter(|u| u.mineral_contents > 0 || u.vespene_contents > 0),
        )
        .collect();
    let mut best = None;
    for dx in -5..=5 {
        for dy in -5..=5 {
            let p = (site.0 + dx as f32, site.1 + dy as f32);
            let d = distance(p, site);
            if !(2.5..=5.).contains(&d)
                || !map.pathable(p.0, p.1)
                || map.elevation(p.0, p.1) != map.elevation(site.0, site.1)
                || obstacles.iter().any(|u| distance(xy(u), p) < u.radius + 1.)
            {
                continue;
            }
            let clearance = threats
                .iter()
                .map(|&e| distance(e, p))
                .fold(f32::INFINITY, f32::min);
            let score = clearance - distance(home, p) - 0.25 * d;
            if best.is_none_or(|(prev, _)| score > prev) {
                best = Some((score, p));
            }
        }
    }
    best.map(|(_, p)| (p, site))
}

fn rally(world: &World, map: &MapInfo, home: Point) -> Option<Point> {
    let site = world
        .allies
        .values()
        .filter(|u| {
            mothman::local::building::town_hall(u, world) && distance(home, xy(u)) > ARRIVAL_RADIUS
        })
        .min_by(|a, b| {
            distance(home, xy(a))
                .total_cmp(&distance(home, xy(b)))
                .then_with(|| a.tag.cmp(&b.tag))
        })?;
    let base = xy(site);
    let aim = map
        .start_locations
        .iter()
        .copied()
        .filter(|p| distance(home, *p) > ARRIVAL_RADIUS)
        .min_by(|&a, &b| distance(base, a).total_cmp(&distance(base, b)))?;
    let length = distance(base, aim);
    if length <= ARRIVAL_RADIUS {
        return None;
    }
    let scale = (site.radius + ARRIVAL_RADIUS) / length;
    approach(
        map,
        (
            base.0 + (aim.0 - base.0) * scale,
            base.1 + (aim.1 - base.1) * scale,
        ),
        true,
    )
}

// A march across the map may already be reinforcing a local fight.
// Include posted guards even after their tags leave the assault group.
pub(super) fn reinforcing(
    world: &World,
    data: &UnitData,
    army: &[u64],
    enemies: &[&Unit],
    enemy: &Unit,
) -> bool {
    super::watch::working_bases(world).any(|base| {
        if distance(xy(enemy), xy(base)) > super::HOME_RADIUS {
            return false;
        }
        let local: Vec<_> = army
            .iter()
            .filter_map(|tag| world.allies.get(tag))
            .filter(|u| {
                u.health > 0.
                    && !u.hallucination
                    && u.progress >= 1.
                    && !world.dead_units.contains(&u.tag)
                    && distance(xy(u), xy(base)) <= super::HOME_RADIUS
            })
            .collect();
        !local.is_empty() && contestable(base, data, &local, enemies)
    })
}

// Guards already posted at a working expansion stay there while they can
// contest it. Regroup if the visible raid is ahead by an entire wave.
pub(super) fn contestable(
    base: &Unit,
    data: &UnitData,
    force: &[&Unit],
    enemies: &[&Unit],
) -> bool {
    let nearby = |units: &[&Unit]| {
        units
            .iter()
            .filter(|u| {
                distance(xy(u), xy(base)) <= super::HOME_RADIUS && !mothman::perception::worker(u)
            })
            .filter_map(|u| data.units.get(&u.kind))
            .filter(|k| !k.structure && k.ground_range > 0.)
            .map(|k| k.food_required)
            .sum::<f32>()
    };
    nearby(enemies) < nearby(force) + DEPARTURE_SUPPLY
}

impl Operations {
    // Only accepted movement still visible in the current observation
    // can defer a shot. Expire a stalled route and never inherit a queue.
    pub(crate) fn crossing_group(&mut self, world: &World, groups: &mut Vec<super::Group>) -> bool {
        self.crossing.retain(|tag, (point, start)| {
            let Some(u) = world.allies.get(tag) else {
                return false;
            };
            let [order] = u.orders.as_slice() else {
                return false;
            };
            world.tick.saturating_sub(*start) <= 224
                && !world.dead_units.contains(tag)
                && u.health > 0.
                && !u.lifted()
                && matches!(order.ability, 16 | 3794)
                && order.target == 0
                && order.point.is_some_and(|p| distance(p, *point) < 0.01)
        });
        if self.crossing.is_empty() {
            return false;
        }
        let Some(army) = groups.iter_mut().find(|g| g.id == super::ARMY) else {
            return false;
        };
        let tags: Vec<_> = army
            .tags
            .iter()
            .copied()
            .filter(|tag| self.crossing.contains_key(tag))
            .collect();
        if tags.is_empty() {
            return false;
        }
        army.tags.retain(|t| !self.crossing.contains_key(t));
        let value = army.value;
        groups.retain(|g| !g.tags.is_empty());
        groups.push(super::Group {
            id: super::ESCORT,
            value,
            tags,
        });
        true
    }

    // Keep a small part of the reserve with the next base. These units
    // remain in the tactical group, including during a fight en route.
    pub(super) fn escort_builder(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        force: &mut Vec<&Unit>,
        enemies: &[&Unit],
        external: &mut Vec<Candidate>,
    ) {
        let Some(site) = self.construction_site(world) else {
            return;
        };
        // While the opening force assembles, cover a builder that must
        // stay at the site. A finished warp-in needs no worker escort.
        let staging = !self.departed && enemies.is_empty();
        if staging
            && !world.allies.values().any(|u| {
                mothman::perception::worker(u)
                    && distance(xy(u), site) <= ARRIVAL_RADIUS
                    && u.orders
                        .first()
                        .is_some_and(|o| Some(o.ability) == self.build_hall)
            })
        {
            return;
        }
        let post = if staging && let Some(home) = self.home {
            // Stay on the friendly side of the foundation so the same
            // group can still turn back to cover the mineral line.
            let scale = (super::ASSEMBLY_RADIUS / distance(site, home)).min(0.5);
            (
                site.0 + (home.0 - site.0) * scale,
                site.1 + (home.1 - site.1) * scale,
            )
        } else {
            site
        };
        let Some(goal) = approach(map, post, true) else {
            return;
        };
        // Ignore passing workers. Leave larger fights to the army.
        // The other half of a departure group can still defend the natural.
        let escort = DEPARTURE_SUPPLY / 2.;
        let mut raid = 0.;
        for &u in enemies {
            let Some(k) = data.units.get(&u.kind) else {
                continue;
            };
            if !u.flying
                && !k.structure
                && k.ground_range > 0.
                && !mothman::perception::worker(u)
                && distance(goal, xy(u)) <= super::ASSEMBLY_RADIUS + k.ground_range
            {
                raid += k.food_required;
            }
        }
        if (!staging && raid <= 0.) || raid > escort {
            return;
        }
        let mut free = Vec::new();
        let mut needed = escort;
        force.retain(|&unit| {
            let k = &data.units[&unit.kind];
            if k.ground_range <= 0. || k.movement_speed <= 0. || k.food_required <= 0. {
                return true;
            }
            let gap = distance(xy(unit), goal);
            // Count an accepted march only while SC2 still shows that order.
            let inbound = self.retreat.owns_route(unit)
                && unit.orders[0]
                    .point
                    .is_some_and(|p| distance(p, goal) <= ARRIVAL_RADIUS);
            if inbound || (gap <= ARRIVAL_RADIUS && needed > 0.) {
                needed -= k.food_required;
                return false;
            }
            if (unit.orders.is_empty()
                || (self.guards.contains(&unit.tag) && self.retreat.owns_route(unit)))
                && !in_local_combat(unit, data, enemies)
                && world.allies.values().any(|b| {
                    mothman::perception::town_hall(b, world)
                        && distance(xy(b), xy(unit)) <= super::HOME_RADIUS
                })
            {
                free.push((gap, unit));
            }
            true
        });
        free.sort_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1.tag.cmp(&b.1.tag)));
        let mut tags = Vec::new();
        for (_, u) in free {
            if needed <= 0. {
                break;
            }
            tags.push(u.tag);
            needed -= data.units[&u.kind].food_required;
        }
        force.retain(|u| !tags.contains(&u.tag));
        attack_route(external, goal, tags);
    }

    fn construction_site(&self, world: &World) -> Option<Point> {
        let ability = self.build_hall?;
        // Follow the worker before a foundation exists. Once construction
        // starts the worker can lose its point order or be consumed.
        world
            .allies
            .values()
            .filter(|u| mothman::perception::worker(u) && !world.dead_units.contains(&u.tag))
            .filter_map(|u| {
                let order = u.orders.first()?;
                (order.ability == ability && order.target == 0).then_some((u.tag, order.point?))
            })
            .filter(|(_, p)| {
                !world.allies.values().any(|b| {
                    mothman::perception::town_hall(b, world)
                        && b.progress >= 1.
                        && distance(*p, xy(b)) <= ARRIVAL_RADIUS
                })
            })
            .min_by_key(|(tag, _)| *tag)
            .map(|(_, p)| p)
            .or_else(|| {
                world
                    .allies
                    .values()
                    .filter(|u| mothman::perception::town_hall(u, world) && u.progress < 1.)
                    .min_by_key(|u| u.tag)
                    .map(xy)
            })
    }

    // Outside weapon range the ordinary fire controller waits. Move
    // posted guards out to meet the blast before it reaches the miners.
    // Stop the march at the edge of the base if the attackers turn away.
    fn screen_miners(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        enemies: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        let previous = std::mem::take(&mut self.transports);
        let mut flights = Vec::new();
        let mut explosives = Vec::new();
        for &enemy in enemies {
            if mothman::defense::contact_threat(world, enemy) {
                explosives.push(enemy);
            } else if enemy.flying
                && matches!(enemy.kind, 54 | 81 | 893)
                && !world.dead_units.contains(&enemy.tag)
            {
                self.transports.insert(enemy.tag, (xy(enemy), world.tick));
                if let Some(&(from, tick)) = previous.get(&enemy.tag)
                    && matches!(world.tick.checked_sub(tick), Some(1..=8))
                {
                    flights.push((from, enemy));
                }
            }
        }
        if explosives.is_empty() && flights.is_empty() {
            return;
        }
        let mut sites: Vec<_> = super::watch::working_bases(world).collect();
        sites.sort_by_key(|b| b.tag);
        for &base in &sites {
            let gap = |e: &Unit| distance(xy(base), xy(e));
            // A blast on the ground takes precedence over a possible drop.
            let contact = explosives
                .iter()
                .copied()
                .filter(|e| gap(e) <= super::HOME_RADIUS)
                .min_by(|a, b| gap(a).total_cmp(&gap(b)).then(a.tag.cmp(&b.tag)));
            let goal = if let Some(enemy) = contact {
                if gap(enemy) <= base.radius {
                    continue;
                }
                let t = ((base.radius + ARRIVAL_RADIUS) / gap(enemy)).min(1.);
                let post = (
                    base.x + t * (enemy.x - base.x),
                    base.y + t * (enemy.y - base.y),
                );
                approach(map, post, true)
            } else if !flights.is_empty() {
                // Cover the likely landing site. Chasing an aircraft can
                // lead guards over a cliff or away from their own workers.
                super::watch::post(world, map, base)
            } else {
                None
            };
            let Some(goal) = goal else { continue };
            let exposed = |u: &Unit, range: f32| {
                if contact.is_some() {
                    return world.allies.values().any(|worker| {
                        gap(worker) <= super::HOME_RADIUS
                            && mothman::defense::shares_blast(u, worker)
                    });
                }
                flights.iter().any(|&(from, e)| {
                    let here = xy(e);
                    // Keep a firing position along the approach. Retreating to
                    // the line can give up several shots before the unload.
                    gap(e) <= super::HOME_RADIUS
                        && inbound(from, here, goal, ARRIVAL_RADIUS)
                        && !(distance(here, xy(u)) < distance(here, goal)
                            && inbound(from, here, xy(u), range + u.radius + e.radius))
                })
            };
            let mut tags = vec![];
            force.retain(|u| {
                let k = &data.units[&u.kind];
                let range = if contact.is_some() {
                    k.ground_range
                } else {
                    k.air_range
                };
                if self.guards.contains(&u.tag)
                    && gap(u) <= super::HOME_RADIUS
                    // Overlapping perimeters still have separate guards.
                    && !sites.iter().any(|other| {
                        (distance(xy(u), xy(other)), other.tag) < (gap(u), base.tag)
                    })
                    && stage_guard(
                        u.orders.is_empty(),
                        in_local_combat(u, data, enemies),
                        range >= ARRIVAL_RADIUS && k.movement_speed > 0. && !u.lifted(),
                        distance(xy(u), goal) <= u.radius,
                    )
                    && exposed(u, range)
                {
                    tags.push(u.tag);
                    return false;
                }
                true
            });
            attack_route(external, goal, tags);
        }
    }

    pub(super) fn stage_guards(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        force: &mut Vec<&Unit>,
        enemies: &[&Unit],
        external: &mut Vec<Candidate>,
    ) -> Option<(Point, f32)> {
        let Some(goal) = self.home.and_then(|home| rally(world, map, home)) else {
            self.guards.clear();
            return None;
        };
        if self.protect_growth {
            self.escort_builder(world, data, map, force, enemies, external);
        }
        self.guards
            .retain(|tag| force.binary_search_by_key(tag, |u| u.tag).is_ok());
        // Once the expansion has flexible defenders, keep ground specialists
        // available for the assault. An active raid can still call them back.
        let covered = self.protect_growth
            && force.iter().any(|u| {
                let k = &data.units[&u.kind];
                self.guards.contains(&u.tag) && k.ground_range > 0. && k.air_range > 0.
            });
        let mut supply = force
            .iter()
            .filter(|a| self.guards.contains(&a.tag))
            .map(|a| data.units[&a.kind].food_required)
            .sum::<f32>();
        if self.protect_growth && !self.guards.is_empty() {
            self.screen_miners(world, data, map, enemies, force, external);
        }
        // Reinforce a full reserve before a vacancy opens. Leave a lone
        // replacement without cover on the ordinary assignment path.
        if self.escort_battery
            && self.reserve_formed
            && let Some(home) = self.home
        {
            let available = |u: &&Unit| {
                let k = &data.units[&u.kind];
                !self.guards.contains(&u.tag)
                    && !u.flying
                    && !u.lifted()
                    && k.ground_range >= ARRIVAL_RADIUS
                    && k.movement_speed > 0.
                    && k.food_required > 0.
                    && u.orders.is_empty()
                    && distance(home, xy(u)) <= super::HOME_RADIUS
                    && !in_local_combat(u, data, enemies)
            };
            let mut tags: Vec<_> = force
                .iter()
                .filter(|u| available(u))
                .map(|u| u.tag)
                .collect();
            if !tags.is_empty()
                && let Some(((x, y), site)) = cover(world, data, map, home, goal, enemies)
            {
                // An escort that reached cover can support the next wave
                // before its attack finishes and a guard slot opens.
                let covered = force.iter().any(|u| {
                    !u.flying
                        && !u.lifted()
                        && data.units[&u.kind].ground_range >= ARRIVAL_RADIUS
                        && distance(xy(u), site) <= 6.
                });
                tags.retain(|tag| distance(xy(&world.allies[tag]), site) > 6.);
                if !tags.is_empty() && release_escort(tags.len() > 1, covered) {
                    force.retain(|u| tags.binary_search(&u.tag).is_err());
                    self.escort_goals
                        .extend(tags.iter().map(|&t| (t, ((x, y), world.tick))));
                    external.push(Candidate {
                        source: super::ARMY,
                        intent: super::Intent::Routine,
                        ability: 16,
                        target: super::Target::Point { x, y },
                        tags,
                        value: 1,
                        events: super::NonZeroU32::MIN,
                    });
                }
            }
        }
        let other_expansions: Vec<_> = super::watch::working_bases(world)
            .filter(|b| {
                self.protect_growth
                    && self
                        .home
                        .is_some_and(|home| distance(home, xy(b)) > ARRIVAL_RADIUS)
                    && distance(goal, xy(b)) > super::HOME_RADIUS
            })
            .map(|b| (xy(b), contestable(b, data, force, enemies)))
            .collect();
        let mut regroup = Vec::new();
        let mut route = Vec::new();
        let target = if self.protect_growth {
            DEPARTURE_SUPPLY * 3.
        } else {
            DEPARTURE_SUPPLY
        };
        for unit in force.iter() {
            let kind = &data.units[&unit.kind];
            let capable = (kind.ground_range >= ARRIVAL_RADIUS
                || (self.protect_growth && kind.ground_range > 0.))
                && kind.movement_speed > 0.
                && kind.food_required > 0.;
            let free = unit.orders.is_empty();
            let engaged = in_local_combat(unit, data, enemies);
            // A pause between assaults does not make the column a local
            // reserve. Leave emergency defense to the existing raid response.
            if supply < target
                && (!covered || kind.vespene_cost == 0 || kind.air_range > 0.)
                && free
                && capable
                && !engaged
                && (!self.protect_growth
                    || world.allies.values().any(|base| {
                        mothman::local::building::town_hall(base, world)
                            && distance(xy(unit), xy(base)) <= super::HOME_RADIUS
                    }))
                && self.guards.insert(unit.tag)
            {
                supply += kind.food_required;
            }
            if self.guards.contains(&unit.tag)
                && stage_guard(
                    free,
                    engaged,
                    capable,
                    distance(xy(unit), goal) <= ARRIVAL_RADIUS,
                )
            {
                let nearby = other_expansions
                    .iter()
                    .filter(|(base, _)| distance(xy(unit), *base) <= super::HOME_RADIUS)
                    .min_by(|(a, _), (b, _)| {
                        distance(xy(unit), *a)
                            .total_cmp(&distance(xy(unit), *b))
                            .then_with(|| a.0.total_cmp(&b.0))
                            .then_with(|| a.1.total_cmp(&b.1))
                    });
                match nearby {
                    Some((_, true)) => (),
                    Some((_, false)) => regroup.push(unit.tag),
                    None => route.push(unit.tag),
                }
            }
        }
        // An attack-move would immediately reacquire the larger force.
        if !regroup.is_empty() {
            external.push(Candidate {
                source: super::ARMY,
                intent: super::Intent::Routine,
                ability: 16,
                target: super::Target::Point {
                    x: goal.0,
                    y: goal.1,
                },
                tags: regroup,
                value: 1,
                events: super::NonZeroU32::MIN,
            });
        }
        self.reserve_formed |= supply >= target;
        attack_route(external, goal, route);
        force.retain(|u| !self.guards.contains(&u.tag));
        let threatened = enemies
            .iter()
            .any(|e| distance(xy(e), goal) <= super::HOME_RADIUS * 2.);
        lend_guards(self.protect_growth, supply >= target, threatened)
            .then_some((goal, supply - DEPARTURE_SUPPLY))
    }

    // Join the column as it passes the post. Leaving with the departure order
    // from the main would put the escort a base ahead of the units it covers.
    pub(super) fn escort_column(
        &self,
        world: &World,
        data: &UnitData,
        post: (Point, f32),
        goal: Point,
        tags: &mut Vec<u64>,
    ) {
        let (rally, surplus) = post;
        if distance(rally, goal) <= super::HOME_RADIUS * 2. {
            return;
        }
        let passing: f32 = self
            .outbound
            .iter()
            .filter(|(_, dest)| **dest == goal)
            .filter_map(|(tag, _)| world.allies.get(tag))
            .filter(|u| distance(xy(u), rally) <= ARRIVAL_RADIUS)
            .filter_map(|u| data.units.get(&u.kind))
            .filter(|k| k.ground_range > super::MELEE_RANGE && k.air_range == 0.)
            .map(|k| k.food_required)
            .sum();
        let mut need = passing.min(surplus);
        for tag in &self.guards {
            if need <= 0. {
                break;
            }
            let u = &world.allies[tag];
            let k = &data.units[&u.kind];
            if u.orders.is_empty()
                && distance(xy(u), rally) <= ARRIVAL_RADIUS
                && k.air_range > 0.
                && k.food_required <= need
            {
                tags.push(*tag);
                need -= k.food_required;
            }
        }
    }
}

pub fn lend_guards(expanding: bool, staffed: bool, threatened: bool) -> bool {
    expanding && staffed && !threatened
}
