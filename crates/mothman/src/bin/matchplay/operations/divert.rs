//! Leave a costly wall fight and look for builders on nearby resource lines.
use super::*;
use mothman::{
    defense::in_reach,
    engagement::{can_break_ground_defense, end_raid},
    local::building::starting_resource_lines,
    perception::worker,
    transport::game::Sc2Race,
};

pub const RAIDERS: u32 = 10;

#[derive(Clone, Copy)]
struct Route {
    wall: Point,
    post: Point,
    alternate: Option<Point>,
    started: u32,
}

#[derive(Default)]
pub struct Diversion {
    lines: Vec<Point>,
    withdrawing: BTreeMap<u64, Route>,
    patrolling: BTreeMap<u64, Route>,
}

fn melee(u: &Unit, data: &UnitData) -> bool {
    !u.flying
        && !u.lifted()
        && !u.hallucination
        && !worker(u)
        && data.units.get(&u.kind).is_some_and(|k| {
            !k.structure
                && k.movement_speed > 0.
                && k.ground_range > 0.
                && k.ground_range <= MELEE_RANGE
        })
}

// SC2 offsets a group's move destination per unit to preserve formation.
// Release the unit on a different order, a queue, or a stalled escape.
fn leaving(unit: &Unit, route: Route, tick: u32) -> bool {
    tick.saturating_sub(route.started) <= 224
        && unit.health > 0.
        && !unit.lifted()
        && distance(xy(unit), route.wall) <= ASSEMBLY_RADIUS
        && matches!(unit.orders.as_slice(), [o] if matches!(o.ability, 16 | 3794)
            && o.target == 0 && o.point.is_some_and(|p| distance(p, route.post) <= ARRIVAL_RADIUS))
}

// An acquired attack can retain either an attack-move or a move behind it.
// Only accepted, unqueued army attacks authorize replacing that follow-up.
fn building_attack(unit: &Unit, buildings: &[u64], orders: &retreat::Retreat) -> bool {
    let Some((order, tail)) = unit.orders.split_first() else {
        return false;
    };
    matches!(order.ability, ATTACK | 3674)
        && buildings.contains(&order.target)
        && (tail.is_empty()
            || matches!(tail, [route] if route.point.is_some()
            && matches!(route.ability, ATTACK | 3674 | 16 | 3794)
            && orders.may_redirect(unit)))
}

// A garrison can fire without revealing its weapons. When everyone is
// attacking buildings, compare the fraction of health and shields left
// in the pack with the weakest of its targets.
fn losing_breach(world: &World, pack: &[&Unit]) -> bool {
    let mut life = 0.;
    let mut capacity = 0.;
    let mut remaining = 1_f32;
    for u in pack {
        let Some(site) = u.orders.first().and_then(|o| world.enemies.get(&o.target)) else {
            return false;
        };
        if site.progress < 1. || site.health_max <= 0. || u.health_max <= 0. {
            return false;
        }
        life += u.health + u.shield;
        capacity += u.health_max + u.shield_max;
        remaining =
            remaining.min((site.health + site.shield) / (site.health_max + site.shield_max));
    }
    life < capacity * remaining
}

fn taking_losses(unit: &Unit, before: &World) -> bool {
    let life = unit.health + unit.shield;
    life > 0.
        && life * 2. <= unit.health_max + unit.shield_max
        && before
            .allies
            .get(&unit.tag)
            .is_some_and(|old| old.kind == unit.kind && old.health + old.shield > life)
}

fn stalled(
    world: &World,
    before: &World,
    data: &UnitData,
    army: &[u64],
    site: Point,
    orders: &retreat::Retreat,
    casualty: bool,
) -> Vec<u64> {
    let nearby = |u: &Unit| distance(xy(u), site) <= ASSEMBLY_RADIUS;
    let pack: Vec<_> = army
        .iter()
        .filter_map(|t| world.allies.get(t))
        .filter(|u| !u.flying && u.health > 0.)
        // Before a casualty, include approaching members of this attack.
        // Otherwise a late arrival can walk into the abandoned fight alone.
        .filter(|u| {
            nearby(u)
                || (!casualty
                    && orders.owns_route(u)
                    && distance(xy(u), site) <= HOME_RADIUS
                    && u.orders[0]
                        .point
                        .is_some_and(|p| distance(p, site) <= ASSEMBLY_RADIUS))
        })
        .collect();
    if pack.is_empty() || !pack.iter().all(|u| melee(u, data)) {
        return Vec::new();
    }
    let mut buildings = Vec::new();
    for e in world.enemies.values().filter(|e| {
        nearby(e) && !e.flying && e.health > 0. && !e.hallucination && enemy_visible(world, e)
    }) {
        let structure = data.units.get(&e.kind).is_some_and(|k| k.structure);
        // Keep reachable mobile targets and breaches already half finished.
        if (!structure || (e.health + e.shield) * 2. <= e.health_max + e.shield_max)
            && pack.iter().any(|u| in_reach(u, &data.units[&u.kind], e))
        {
            return Vec::new();
        }
        if structure {
            buildings.push(e.tag);
        }
    }
    let traded = world
        .dead_units
        .iter()
        .any(|t| before.enemies.get(t).is_some_and(nearby));
    // A single armed site can hold a whole approach. Only give up on it
    // if the group loses even with focus fire and a full enemy reload.
    let mut complete = buildings
        .iter()
        .map(|tag| &world.enemies[tag])
        .filter(|b| b.progress >= 1.);
    let Some(gun) = complete.next() else {
        return Vec::new();
    };
    let wall = complete.next().is_some();
    let kind = &data.units[&gun.kind];
    let armed = (kind.race != Sc2Race::Protoss as i32 || gun.powered)
        && pack.iter().any(|u| in_reach(gun, kind, u));
    let finish = !wall && armed && can_break_ground_defense(&pack, gun, data) != Some(false);
    let tags: Vec<_> = pack
        .iter()
        .filter(|u| building_attack(u, &buildings, orders))
        .map(|u| u.tag)
        .collect();
    let at_risk = casualty || (tags.len() == pack.len() && losing_breach(world, &pack));
    if end_raid(at_risk, traded, wall || armed, finish) {
        tags
    } else {
        Vec::new()
    }
}

// A walkable cell can be sealed behind mineral fields or a wall.
// Rank patrol sites by the actual route from this pack. Keep both
// legs on the same reachable ground as the departing unit.
fn patrol(
    wall: Point,
    tick: u32,
    sites: &[Point],
    paths: &[f32],
    clear_leg: impl Fn(Point, Point) -> bool,
) -> Option<Route> {
    let reachable = sites
        .iter()
        .copied()
        .zip(paths.iter().copied())
        .filter(|(p, path)| {
            distance(wall, *p) > HOME_RADIUS
                && distance(wall, *p) < 3. * HOME_RADIUS
                && *path > 0.
                && path.is_finite()
        });
    let (post, _) = reachable.clone().min_by(|a, b| a.1.total_cmp(&b.1))?;
    let alternate = reachable
        .map(|(p, _)| p)
        .filter(|p| distance(*p, post) > ASSEMBLY_RADIUS)
        // The initial path lengths start at the fight. Check the leg between
        // patrol sites separately, before ordering an attack-move either way.
        .filter(|p| flank::clearance(post, *p, wall) > ASSEMBLY_RADIUS && clear_leg(post, *p))
        .min_by(|a, b| distance(post, *a).total_cmp(&distance(post, *b)));
    Some(Route {
        wall,
        post,
        alternate,
        started: tick,
    })
}

impl Diversion {
    // Only redirect idle raiders that would otherwise return to the same
    // wall. Keep local combat and the rest of the army on their own plans.
    pub(super) fn redirect(
        &mut self,
        world: &World,
        data: &UnitData,
        force: &mut Vec<&Unit>,
        goal: Point,
        external: &mut Vec<Candidate>,
    ) {
        if self.patrolling.is_empty() {
            return;
        }
        let supported = force.iter().any(|u| {
            data.units[&u.kind].ground_range > MELEE_RANGE && distance(xy(u), goal) <= HOME_RADIUS
        });
        self.patrolling
            .retain(|_, r| !supported && distance(r.wall, goal) < HOME_RADIUS);
        let mut routes: Vec<(Point, Vec<u64>)> = Vec::new();
        force.retain(|u| {
            let Some(&Route {
                alternate, post, ..
            }) = self.patrolling.get(&u.tag)
            else {
                return true;
            };
            if !u.orders.is_empty() {
                return true;
            }
            let next = if distance(xy(u), post) > ASSEMBLY_RADIUS {
                Some(post)
            } else {
                alternate.filter(|p| world.visibility(p.0, p.1) != Some(2))
            };
            if let Some(point) = next {
                if let Some((_, tags)) = routes.iter_mut().find(|(p, _)| *p == point) {
                    tags.push(u.tag);
                } else {
                    routes.push((point, vec![u.tag]));
                }
            }
            false
        });
        for (point, tags) in routes {
            attack_route(external, point, tags);
        }
    }
}

impl Operations {
    pub fn divert(
        &mut self,
        (world, prior): (&World, Option<&World>),
        data: &UnitData,
        map: &MapInfo,
        mut path_lengths: impl FnMut(u64, &[Point]) -> Result<Vec<f32>, Box<dyn std::error::Error>>,
        groups: &mut Vec<Group>,
        external: &mut Vec<Candidate>,
    ) -> Result<bool, Box<dyn std::error::Error>> {
        let diversion = &mut self.diversion;
        let Some(before) = prior else {
            diversion.lines = starting_resource_lines(world, data)
                .into_iter()
                .filter(|p| {
                    map.pathable(p.0, p.1)
                        && map
                            .start_locations
                            .iter()
                            .all(|s| distance(*s, *p) > ASSEMBLY_RADIUS)
                })
                .collect();
            return Ok(false);
        };
        let Some(army) = groups.iter_mut().find(|g| g.id == ARMY) else {
            diversion.withdrawing.clear();
            diversion.patrolling.clear();
            return Ok(false);
        };
        // Only observed departures acquire a patrol. An unfunded proposal
        // cannot keep the unit out of the next attack.
        diversion.withdrawing.retain(|tag, r| {
            army.tags.contains(tag)
                && world
                    .allies
                    .get(tag)
                    .is_some_and(|u| leaving(u, *r, world.tick))
        });
        diversion
            .patrolling
            .retain(|tag, _| army.tags.contains(tag));
        diversion
            .patrolling
            .extend(diversion.withdrawing.iter().map(|(&t, &r)| (t, r)));
        let wounded = army
            .tags
            .iter()
            .filter_map(|t| world.allies.get(t))
            .filter(|u| taking_losses(u, before));
        for (unit, lost) in world
            .dead_units
            .iter()
            .filter_map(|t| before.allies.get(t))
            .map(|u| (u, true))
            .chain(wounded.map(|u| (u, false)))
            .filter(|(u, _)| melee(u, data))
        {
            let wall = xy(unit);
            if !home(world).is_some_and(|base| distance(wall, base) > 2. * HOME_RADIUS) {
                continue;
            }
            let mut tags = stalled(world, before, data, &army.tags, wall, &self.retreat, lost);
            let planned = tags.len();
            tags.retain(|t| {
                !diversion.withdrawing.contains_key(t)
                    && !external.iter().any(|p| p.tags.contains(t))
            });
            if tags.is_empty() || (!lost && tags.len() != planned) {
                continue;
            }
            let paths = path_lengths(tags[0], &diversion.lines)?;
            let Some(route) = patrol(wall, world.tick, &diversion.lines, &paths, |a, b| {
                let start = (a.0.into(), a.1.into());
                let end = (b.0.into(), b.1.into());
                // A ridge can block a straight line while leaving a safe
                // path around it. Check the estimated ground route too.
                map.walkable(start, end)
                    || map.approach_path(start, end, 0.).is_some_and(|path| {
                        path.into_iter()
                            .all(|(x, y)| distance((x as f32, y as f32), wall) > ASSEMBLY_RADIUS)
                    })
            }) else {
                continue;
            };
            let post = route.post;
            diversion
                .withdrawing
                .extend(tags.iter().map(|&t| (t, route)));
            external.push(Candidate {
                source: RAIDERS,
                intent: Intent::Escape,
                ability: 16,
                tags,
                target: Target::Point {
                    x: post.0,
                    y: post.1,
                },
                value: 1,
                events: NonZeroU32::MIN,
            });
        }
        if diversion.withdrawing.is_empty() {
            return Ok(false);
        }
        army.tags.retain(|t| !diversion.withdrawing.contains_key(t));
        let value = army.value;
        groups.retain(|g| !g.tags.is_empty());
        groups.push(Group {
            id: RAIDERS,
            value,
            tags: diversion.withdrawing.keys().copied().collect(),
        });
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    const WALL: Point = (50., 4.);
    const POST: Point = (34., 4.);
    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y: 4.,
            health: 40.,
            health_max: 40.,
            progress: 1.,
            ..Unit::default()
        }
    }
    fn fight() -> (World, UnitData) {
        let mut w = World::default();
        let mut data = UnitData::default();
        for (kind, range) in [(105, 1.), (110, 4.)] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range: range,
                    movement_speed: 3.,
                    ..Default::default()
                },
            );
        }
        data.units.insert(
            19,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let mut attacker = unit(1, 105, 50.);
        attacker.orders.push(Order {
            ability: ATTACK,
            target: 3,
            ..Default::default()
        });
        w.allies.insert(1, attacker);
        w.enemies.insert(3, unit(3, 19, 51.));
        w.enemies.insert(4, unit(4, 19, 53.));
        (w, data)
    }

    #[test]
    fn only_new_damage_to_a_vulnerable_raider_starts_a_review() {
        let (mut w, _) = fight();
        let before = w.clone();
        let hit = w.allies.get_mut(&1).unwrap();
        hit.shield_max = 20.;
        hit.health = 26.;
        hit.shield = 5.;
        assert!(!taking_losses(hit, &before));
        hit.shield = 4.;
        assert!(taking_losses(hit, &before));
        assert!(!taking_losses(hit, &World::default()));
        assert!(!taking_losses(&w.allies[&1], &w));
    }

    #[test]
    fn a_pack_can_leave_before_a_death_only_when_the_breach_is_behind() {
        let (mut w, data) = fight();
        let before = w.clone();
        let history = retreat::Retreat::default();
        let mut second = w.allies[&1].clone();
        second.tag = 2;
        w.allies.insert(2, second);
        w.allies.get_mut(&1).unwrap().health = 20.;
        let review = |w: &World| stalled(w, &before, &data, &[1, 2], WALL, &history, false);
        // The pair has three quarters of its original life. Keep fighting
        // on a tie or if the target has lost a larger share.
        w.enemies.get_mut(&3).unwrap().health = 30.;
        assert!(review(&w).is_empty());
        w.enemies.get_mut(&3).unwrap().health = 31.;
        assert_eq!(review(&w), [1, 2]);
        w.enemies.get_mut(&3).unwrap().progress = 0.6;
        assert!(review(&w).is_empty());
        w.enemies.get_mut(&3).unwrap().progress = 1.;
        w.allies.get_mut(&2).unwrap().orders[0].target = 4;
        w.enemies.get_mut(&4).unwrap().health = 25.;
        assert!(review(&w).is_empty());
    }

    #[test]
    fn do_not_split_a_fight_or_abandon_an_approaching_ally() {
        let (mut w, data) = fight();
        let before = w.clone();
        w.allies.get_mut(&1).unwrap().health = 16.;
        let mut history = retreat::Retreat::default();
        history.record(2, true);
        let review = |w: &World| stalled(w, &before, &data, &[1, 2], WALL, &history, false);
        let mut ally = unit(2, 105, 52.);
        ally.orders.push(Order {
            ability: ATTACK,
            target: 5,
            ..Default::default()
        });
        w.allies.insert(2, ally);
        w.enemies.insert(5, unit(5, 48, 56.));
        assert!(review(&w).is_empty());
        let ally = w.allies.get_mut(&2).unwrap();
        ally.x = WALL.0 + ASSEMBLY_RADIUS + 1.;
        ally.orders[0] = Order {
            ability: ATTACK,
            point: Some(WALL),
            ..Default::default()
        };
        assert!(review(&w).is_empty());
        w.allies.get_mut(&2).unwrap().orders[0].point = Some(POST);
        assert_eq!(review(&w), [1]);
    }

    #[test]
    fn preserve_an_open_fight_a_breach_or_local_support() {
        let (mut w, data) = fight();
        let before = w.clone();
        let history = retreat::Retreat::default();
        let choices = |w: &World| stalled(w, &before, &data, &[1, 2], WALL, &history, true);
        assert_eq!(choices(&w), [1]);
        w.allies.insert(2, unit(2, 110, 47.));
        assert!(choices(&w).is_empty());
        w.allies.get_mut(&2).unwrap().x = 12.;
        assert_eq!(choices(&w), [1]);
        w.enemies.insert(5, unit(5, 48, 50.5));
        assert!(choices(&w).is_empty());
        w.enemies.remove(&5);
        w.enemies.get_mut(&3).unwrap().health = 12.;
        assert!(choices(&w).is_empty());
        w.enemies.get_mut(&3).unwrap().health = 40.;
        w.enemies.remove(&4);
        assert!(choices(&w).is_empty());
    }

    #[test]
    fn no_withdrawal_on_a_local_trade_or_over_an_unrelated_queue() {
        let (mut w, data) = fight();
        let mut before = w.clone();
        before.enemies.insert(6, unit(6, 48, 51.));
        w.dead_units.push(6);
        let mut history = retreat::Retreat::default();
        history.record(1, true);
        assert!(stalled(&w, &before, &data, &[1], WALL, &history, true).is_empty());
        before.enemies.get_mut(&6).unwrap().x = 11.;
        let orders = &mut w.allies.get_mut(&1).unwrap().orders;
        orders.push(Order {
            ability: ATTACK,
            point: Some(WALL),
            ..Default::default()
        });
        assert_eq!(stalled(&w, &before, &data, &[1], WALL, &history, true), [1]);
        w.allies.get_mut(&1).unwrap().orders[1].ability = 16;
        assert_eq!(stalled(&w, &before, &data, &[1], WALL, &history, true), [1]);
        history.record(1, false);
        assert!(stalled(&w, &before, &data, &[1], WALL, &history, true).is_empty());
    }

    #[test]
    fn reassess_a_lone_ground_weapon_with_the_surviving_pack() {
        use mothman::world::Weapon;
        let (mut w, mut data) = fight();
        w.enemies.remove(&4);
        let weapon = |damage, range| Weapon {
            target_type: 1,
            damage,
            range,
            speed: 1.,
            attacks: 1,
            ..Default::default()
        };
        data.units
            .get_mut(&105)
            .unwrap()
            .weapons
            .push(weapon(4., 1.));
        let gun = data.units.get_mut(&19).unwrap();
        gun.ground_range = 6.;
        gun.weapons.push(weapon(8., 6.));
        let before = w.clone();
        let history = retreat::Retreat::default();
        let choices =
            |w: &World, data: &UnitData| stalled(w, &before, data, &[1, 2], WALL, &history, true);
        assert_eq!(choices(&w, &data), [1]);
        w.enemies.get_mut(&3).unwrap().health = 24.;
        assert!(choices(&w, &data).is_empty(), "within one enemy reload");
        w.enemies.get_mut(&3).unwrap().health = 25.;
        assert_eq!(choices(&w, &data), [1]);
        w.enemies.get_mut(&3).unwrap().health = 40.;
        w.allies.insert(2, unit(2, 105, 51.));
        assert!(choices(&w, &data).is_empty(), "support can finish");
        w.allies.remove(&2);
        w.enemies.get_mut(&3).unwrap().x = 57.;
        assert!(choices(&w, &data).is_empty(), "outside gun range");
        w.enemies.get_mut(&3).unwrap().x = 51.;
        data.units.get_mut(&19).unwrap().race = Sc2Race::Protoss as i32;
        assert!(choices(&w, &data).is_empty(), "unpowered");
        w.enemies.get_mut(&3).unwrap().powered = true;
        assert_eq!(choices(&w, &data), [1]);
        data.units.get_mut(&19).unwrap().weapons.clear();
        assert!(choices(&w, &data).is_empty(), "missing weapon evidence");
    }

    #[test]
    fn sc2_return_move_and_player_append_have_different_authority() {
        let (mut w, _) = fight();
        let actor = w.allies.get_mut(&1).unwrap();
        actor.orders.push(Order {
            ability: 16,
            point: Some(WALL),
            ..Default::default()
        });
        let mut ops = Operations::default();
        let command = |ability, queue| Action::UnitCommand {
            ability,
            queue,
            tags: vec![1],
            target: Target::Point {
                x: WALL.0,
                y: WALL.1,
            },
        };
        for ability in [16, ATTACK] {
            actor.orders[1].ability = ability;
            let can_leave = |ops: &Operations| building_attack(actor, &[3], &ops.retreat);
            assert!(!can_leave(&ops));
            ops.record(&command(ATTACK, false), true);
            assert!(can_leave(&ops));
            ops.record(&command(ability, true), true);
            assert!(!can_leave(&ops));
            ops.record(&command(ATTACK, false), false);
            assert!(!can_leave(&ops));
        }
    }

    #[test]
    fn group_offsets_keep_a_move_but_an_override_or_timeout_releases_it() {
        let mut u = unit(1, 105, 50.);
        let route = Route {
            wall: WALL,
            post: POST,
            alternate: Some((24., 4.)),
            started: 200,
        };
        u.orders.push(Order {
            ability: 16,
            point: Some((32.74, 3.04)),
            ..Default::default()
        });
        assert!(leaving(&u, route, 204));
        assert!(!leaving(&u, route, 428));
        u.orders[0].point = Some((20., 4.));
        assert!(!leaving(&u, route, 208));
        u.orders[0].point = Some(POST);
        u.orders.push(Order::default());
        assert!(!leaving(&u, route, 212));
    }

    #[test]
    fn patrol_skips_sealed_sites_on_both_legs_and_ranks_by_path() {
        let patrol = |wall, tick, sites: &[Point], paths: &[f32]| {
            super::patrol(wall, tick, sites, paths, |_, _| true)
        };
        let sites = [POST, (24., 4.), (30., 4.), (20., 4.)];
        let route = patrol(WALL, 200, &sites, &[0., 29., 47., 0.]).unwrap();
        assert_eq!(route.post, sites[1]);
        assert_eq!(route.alternate, None);
        let detour = patrol(WALL, 200, &sites, &[0., 0., 47., 50.]).unwrap();
        assert_eq!(detour.post, sites[2]);
        assert_eq!(detour.alternate, Some(sites[3]));
        assert!(patrol(WALL, 200, &sites, &[0.; 4]).is_none());
        assert!(patrol(WALL, 200, &[(49., 4.), (100., 4.)], &[1., 51.]).is_none());
    }

    #[test]
    fn patrol_does_not_cross_the_fight_to_reach_another_safe_site() {
        // The shortest other leg runs back through the engagement.
        let across = (66., 4.);
        let around = (26., 36.);
        let sites = [POST, across, around];
        let paths = [16., 17., 40.];
        let open = patrol(WALL, 200, &sites, &paths, |_, _| true).unwrap();
        assert_eq!(open.post, POST);
        assert_eq!(open.alternate, Some(around));
        let sealed = patrol(WALL, 200, &sites, &paths, |from, to| {
            assert_eq!(from, POST);
            to != around
        })
        .unwrap();
        assert_eq!(sealed.post, POST);
        assert_eq!(sealed.alternate, None);
    }

    #[test]
    fn a_blocked_patrol_holds_without_overwriting_local_fighting() {
        let (w, data) = fight();
        let mut plan = Diversion::default();
        let waiting = unit(1, 105, POST.0);
        let mut fighting = unit(2, 105, POST.0);
        fighting.orders.push(Order {
            ability: ATTACK,
            target: 90,
            ..Default::default()
        });
        let reinforcements = unit(3, 105, POST.0);
        for tag in [1, 2] {
            plan.patrolling.insert(
                tag,
                Route {
                    wall: WALL,
                    post: POST,
                    alternate: None,
                    started: 0,
                },
            );
        }
        let mut force = vec![&waiting, &fighting, &reinforcements];
        let mut proposals = Vec::new();
        plan.redirect(&w, &data, &mut force, WALL, &mut proposals);
        assert!(proposals.is_empty());
        assert_eq!(force.iter().map(|u| u.tag).collect::<Vec<_>>(), [2, 3]);
        plan.redirect(&w, &data, &mut vec![&waiting], (15., 40.), &mut proposals);
        assert!(plan.patrolling.is_empty());
    }

    #[test]
    fn patrol_only_until_the_wave_has_support() {
        let (w, data) = fight();
        let mut plan = Diversion {
            lines: vec![POST, (24., 4.)],
            ..Default::default()
        };
        let a = unit(1, 105, 34.);
        let b = unit(2, 105, 35.);
        let support = unit(8, 110, 45.);
        let mut force = vec![&a, &b];
        let mut proposals = Vec::new();
        for t in [1, 2] {
            plan.patrolling.insert(
                t,
                Route {
                    wall: WALL,
                    post: POST,
                    alternate: Some((24., 4.)),
                    started: 0,
                },
            );
        }
        plan.redirect(&w, &data, &mut force, WALL, &mut proposals);
        assert!(force.is_empty());
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].target, Target::Point { x: 24., y: 4. });
        assert_eq!(proposals[0].tags, [1, 2]);
        let mut force = vec![&a, &b, &support];
        plan.redirect(&w, &data, &mut force, WALL, &mut proposals);
        assert_eq!(force.len(), 3);
        assert!(plan.patrolling.is_empty());
    }
}
