//! Send a shade past a visible screen toward workers while its Adept disengages.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    perception::{enemy_visible, ground_range, worker},
    runtime::Group,
    scheduler::Candidate,
    tactics::has_hazard,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{
    collections::{HashMap, HashSet},
    num::NonZeroU32,
};

pub(super) const SOURCE: u32 = 34;
const ADEPT: u32 = 311;
const SHADE: u32 = 801;
const SHIFT: u32 = 2544;
const CANCEL: u32 = 2594;
const MOVE: u32 = 16;
const MOVE_MOVE: u32 = 3794;
const SHADE_LIFETIME: u32 = 160;
const LANDING_CHECK: u32 = 112;
const LOOPS_PER_SECOND: f32 = 22.4;
const LANES: usize = 8;

type Point = (f32, f32);
type Ready = HashMap<u64, Vec<u32>>;

struct Transfer {
    loop_issued: u32,
    destination: Point,
    parents: Vec<u64>,
}

#[derive(Default)]
pub(super) struct Shades {
    active: Option<Transfer>,
    retreats: HashMap<u64, Point>,
    held: HashSet<u64>,
    // A successful cast starts the game cooldown even when a jump is cancelled.
    next_query: HashMap<u64, u32>,
}

fn point(unit: &Unit) -> Point {
    (unit.x, unit.y)
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn around(center: Point, radius: f32) -> impl Iterator<Item = Point> {
    (0..LANES).map(move |lane| {
        let angle = lane as f32 * std::f32::consts::TAU / LANES as f32;
        (
            center.0 + radius * angle.cos(),
            center.1 + radius * angle.sin(),
        )
    })
}

fn walkable(map: &MapInfo, from: Point, to: Point) -> bool {
    map.walkable(
        (f64::from(from.0), f64::from(from.1)),
        (f64::from(to.0), f64::from(to.1)),
    )
}

fn command(ability: u32, tags: Vec<u64>, target: Target, intent: Intent, value: u64) -> Candidate {
    Candidate {
        source: SOURCE,
        intent,
        ability,
        target,
        tags,
        value,
        events: NonZeroU32::MIN,
    }
}

struct Screen<'a> {
    targets: Vec<&'a Unit>,
    threats: Vec<(&'a Unit, f32)>,
}

impl<'a> Screen<'a> {
    fn new(world: &'a World, data: &UnitData) -> Self {
        let mut targets = Vec::new();
        let mut threats = Vec::new();
        for enemy in world.enemies.values().filter(|unit| {
            unit.health > 0. && !unit.hallucination && !unit.lifted() && enemy_visible(world, unit)
        }) {
            if worker(enemy) && !enemy.flying {
                targets.push(enemy);
            } else if let Some(kind) = data.units.get(&enemy.kind) {
                let range = ground_range(enemy, kind);
                if range > 0. {
                    threats.push((enemy, range + enemy.radius));
                }
            }
        }
        targets.sort_unstable_by_key(|unit| unit.tag);
        Self { targets, threats }
    }

    fn clearance(&self, site: Point, radius: f32) -> f32 {
        self.threats
            .iter()
            .map(|(threat, reach)| distance(point(threat), site) - reach - radius)
            .fold(f32::INFINITY, f32::min)
    }

    fn targets_in_range(&self, site: Point, reach: f32) -> bool {
        self.targets
            .iter()
            .any(|unit| distance(point(unit), site) <= reach + unit.radius)
    }

    fn bypass(&self, parent: &Unit, worker: &Unit) -> bool {
        let start = point(parent);
        let end = point(worker);
        let length = distance(start, end);
        if length <= 0. {
            return false;
        }
        let dir = ((end.0 - start.0) / length, (end.1 - start.1) / length);
        self.threats.iter().any(|(unit, reach)| {
            let dx = unit.x - start.0;
            let dy = unit.y - start.1;
            let forward = dx * dir.0 + dy * dir.1;
            forward > 0.
                && forward < length
                && (dx * dir.1 - dy * dir.0).abs() <= reach + parent.radius
        })
    }
}

fn clearance_on_retreat(
    screen: &Screen<'_>,
    map: &MapInfo,
    parent: &Unit,
    objective: Point,
    to: Point,
) -> Option<f32> {
    let from = point(parent);
    let halfway = ((from.0 + to.0) / 2., (from.1 + to.1) / 2.);
    let current = screen.clearance(from, parent.radius);
    let destination = screen.clearance(to, parent.radius);
    (destination > current
        && screen.clearance(halfway, parent.radius) >= current
        && distance(to, objective) > distance(from, objective)
        && walkable(map, from, to))
    .then_some(destination)
}

impl Shades {
    pub(super) fn keep_retreats(&self, groups: &mut [Group], orders: &mut Vec<Candidate>) {
        if self.held.is_empty() {
            return;
        }
        for group in groups {
            group.tags.retain(|tag| !self.held.contains(tag));
        }
        orders.retain_mut(|order| {
            if matches!(order.intent, Intent::Routine | Intent::Reinforce) {
                order.tags.retain(|tag| !self.held.contains(tag));
            }
            !order.tags.is_empty()
        });
    }

    pub(super) fn record(&mut self, tick: u32, action: &Action) {
        let Action::UnitCommand {
            ability,
            tags,
            target,
            ..
        } = action
        else {
            return;
        };
        if *ability == SHIFT
            && let Target::Point { x, y } = *target
        {
            self.active = Some(Transfer {
                loop_issued: tick,
                destination: (x, y),
                parents: tags.clone(),
            });
            self.next_query
                .extend(tags.iter().map(|&tag| (tag, tick + SHADE_LIFETIME)));
        } else if *ability == CANCEL
            && let Some(active) = &mut self.active
        {
            active.parents.retain(|tag| !tags.contains(tag));
        } else if *ability == MOVE
            && let Target::Point { x, y } = *target
        {
            self.retreats.extend(tags.iter().map(|&tag| (tag, (x, y))));
        }
    }

    pub(super) fn propose<E>(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        mut ready: impl FnMut(&[u64]) -> Result<Ready, E>,
        out: &mut Vec<Candidate>,
    ) -> Result<(), E> {
        self.held.clear();
        self.next_query
            .retain(|tag, _| world.allies.contains_key(tag));
        self.retreats.retain(|tag, _| {
            world.allies.contains_key(tag)
                && self
                    .active
                    .as_ref()
                    .is_some_and(|active| active.parents.contains(tag))
        });
        let mut parents: Vec<_> = world
            .allies
            .values()
            .filter(|u| u.kind == ADEPT && u.health > 0. && !u.hallucination)
            .collect();
        let Some(kind) = data.units.get(&ADEPT) else {
            return Ok(());
        };
        if parents.is_empty() {
            self.active = None;
            return Ok(());
        }
        // Independent retreats compete for the same action budget. Keep their
        // order stable across observations with different hash table layouts.
        parents.sort_unstable_by_key(|unit| unit.tag);
        let parents = parents.into_iter();
        let screen = Screen::new(world, data);
        if self.active.as_ref().is_some_and(|active| {
            world.tick.saturating_sub(active.loop_issued) >= SHADE_LIFETIME
                || active.parents.is_empty()
        }) {
            self.active = None;
        }

        if let Some(active) = &self.active {
            let age = world.tick.saturating_sub(active.loop_issued);
            let shade_positions: Vec<_> = world
                .allies
                .values()
                .filter(|unit| unit.kind == SHADE)
                .map(point)
                .collect();
            // Project only as far as this shade can still travel. Recheck the
            // projected landing and observed position while cancel is available.
            let travel = data.units.get(&SHADE).map_or(0., |s| s.movement_speed)
                * (SHADE_LIFETIME - age) as f32
                / LOOPS_PER_SECOND;
            let mut cancel = Vec::new();
            for parent in parents.filter(|unit| active.parents.contains(&unit.tag)) {
                let threatened = |p| screen.clearance(p, parent.radius) <= parent.radius;
                if age >= LANDING_CHECK
                    && (shade_positions.len() < active.parents.len()
                        || shade_positions.iter().any(|&position| {
                            let gap = distance(position, active.destination);
                            let fraction = if gap == 0. {
                                0.
                            } else {
                                (travel / gap).min(1.)
                            };
                            let to = (
                                position.0 + (active.destination.0 - position.0) * fraction,
                                position.1 + (active.destination.1 - position.1) * fraction,
                            );
                            let projected = Unit {
                                x: to.0,
                                y: to.1,
                                ..parent.clone()
                            };
                            !map.pathable(to.0, to.1)
                                || threatened(to)
                                || has_hazard(world, &projected)
                                || !screen.targets_in_range(to, kind.ground_range + parent.radius)
                        }))
                {
                    cancel.push(parent.tag);
                    continue;
                }
                if has_hazard(world, parent) {
                    continue;
                }
                let from = point(parent);
                let margin = screen.clearance(from, parent.radius);
                let reach = kind.ground_range + parent.radius;
                // Keep healthy shots and unthreatened parents in normal micro.
                if margin > kind.movement_speed || screen.targets_in_range(from, reach) {
                    continue;
                }
                let confirmed = self.retreats.get(&parent.tag).copied().filter(|&to| {
                    parent.orders.first().is_some_and(|order| {
                        matches!(order.ability, MOVE | MOVE_MOVE)
                            && order
                                .point
                                .is_some_and(|point| distance(point, to) <= 0.0625)
                    }) && distance(from, to) > parent.radius
                        && clearance_on_retreat(&screen, map, parent, active.destination, to)
                            .is_some()
                });
                if confirmed.is_some() {
                    self.held.insert(parent.tag);
                    continue;
                }
                let move_away = around(from, kind.movement_speed)
                    .filter_map(|to| {
                        let clearance =
                            clearance_on_retreat(&screen, map, parent, active.destination, to)?;
                        (clearance > margin + parent.radius).then_some((clearance, to))
                    })
                    .max_by(|a, b| a.0.total_cmp(&b.0));
                if let Some((_, (x, y))) = move_away {
                    out.push(command(
                        MOVE,
                        vec![parent.tag],
                        Target::Point { x, y },
                        Intent::Escape,
                        2,
                    ));
                }
            }
            cancel.sort_unstable();
            if !cancel.is_empty() {
                let available = ready(&cancel)?;
                cancel.retain(|tag| available.get(tag).is_some_and(|ids| ids.contains(&CANCEL)));
                if !cancel.is_empty() {
                    out.push(command(CANCEL, cancel, Target::None, Intent::Escape, 3));
                }
            }
            return Ok(());
        }

        if screen.targets.is_empty()
            || screen.threats.is_empty()
            || world.allies.values().any(|unit| unit.kind == SHADE)
        {
            return Ok(());
        }
        let max_length = data
            .units
            .get(&SHADE)
            .map_or(0., |shade| shade.movement_speed)
            * SHADE_LIFETIME as f32
            / LOOPS_PER_SECOND;
        let eligible: Vec<_> = parents
            .filter(|parent| {
                world.tick >= self.next_query.get(&parent.tag).copied().unwrap_or(0)
                    && !has_hazard(world, parent)
                    && !screen.targets_in_range(point(parent), kind.ground_range + parent.radius)
            })
            .collect();
        let mut best: Option<(Vec<u64>, Point, f32)> = None;
        for enemy in &screen.targets {
            for site in around(point(enemy), kind.ground_range * 0.75) {
                let participants: Vec<_> = eligible
                    .iter()
                    .copied()
                    .filter(|parent| {
                        let here = point(parent);
                        distance(here, site) <= max_length
                            && screen.bypass(parent, enemy)
                            && walkable(map, here, site)
                            && screen.clearance(site, parent.radius) > parent.radius
                    })
                    .collect();
                let travel: f32 = participants
                    .iter()
                    .map(|unit| distance(point(unit), site))
                    .sum();
                if !participants.is_empty()
                    && best.as_ref().is_none_or(|(tags, _, previous)| {
                        participants.len() > tags.len()
                            || (participants.len() == tags.len() && travel < *previous)
                    })
                {
                    best = Some((participants.iter().map(|u| u.tag).collect(), site, travel));
                }
            }
        }
        if let Some((mut tags, (x, y), _)) = best {
            let available = ready(&tags)?;
            self.next_query
                .extend(tags.iter().map(|&tag| (tag, world.tick + 8)));
            tags.retain(|tag| available.get(tag).is_some_and(|ids| ids.contains(&SHIFT)));
            if !tags.is_empty() {
                out.push(command(
                    SHIFT,
                    tags,
                    Target::Point { x, y },
                    Intent::Routine,
                    2,
                ));
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::UnitType;

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            radius: 0.5,
            health: 70.,
            ..Unit::default()
        }
    }

    fn battle() -> (MapInfo, UnitData, World) {
        let mut raw = vec![
            0x4a, 78, 0x22, 76, 0x12, 74, 0x08, 1, 0x12, 4, 0x08, 64, 0x10, 8, 0x1a, 64,
        ];
        raw.extend([0xff; 64]);
        let data = UnitData {
            units: [
                (
                    ADEPT,
                    UnitType {
                        ground_range: 4.,
                        movement_speed: 2.5,
                        ..Default::default()
                    },
                ),
                (
                    SHADE,
                    UnitType {
                        movement_speed: 4.,
                        ..Default::default()
                    },
                ),
                (
                    126,
                    UnitType {
                        ground_range: 5.,
                        ..Default::default()
                    },
                ),
            ]
            .into(),
        };
        let mut world = World::default();
        world.allies.insert(1, unit(1, ADEPT, 10., 4.));
        world.enemies.insert(2, unit(2, 126, 14., 4.));
        world.enemies.insert(3, unit(3, 104, 25., 4.));
        (MapInfo::decode(&raw).unwrap(), data, world)
    }

    fn propose(
        state: &mut Shades,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        abilities: &[u32],
    ) -> Vec<Candidate> {
        let mut orders = Vec::new();
        state
            .propose(
                world,
                data,
                map,
                |tags| Ok::<_, ()>(tags.iter().map(|&tag| (tag, abilities.to_vec())).collect()),
                &mut orders,
            )
            .unwrap();
        orders
    }

    #[test]
    fn accepted_shade_uses_the_normal_handoff_from_an_army_group() {
        use mothman::{
            runtime::{FrameInput, Group, Runtime},
            scheduler::{Caps, OmissionReason},
        };
        let (map, data, mut world) = battle();
        world.allies.insert(9, unit(9, ADEPT, 36., 4.));
        let orders = propose(&mut Shades::default(), &world, &data, &map, &[SHIFT]);
        assert_eq!(orders[0].tags, [1]);
        let mut groups = vec![Group {
            id: 2,
            value: 1,
            tags: vec![1, 9],
        }];
        let run = |groups: &[Group]| {
            Runtime::new(Caps {
                apm: 100.,
                epm: 100.,
                burst_apm: 120.,
            })
            .unwrap()
            .step_traced(FrameInput {
                world: &world,
                data: &data,
                map: &map,
                groups,
                external: &orders,
                camera: None,
                request_id: 1,
            })
            .unwrap()
        };
        let (blocked, trace) = run(&groups);
        assert!(
            !blocked
                .actions()
                .iter()
                .any(|a| matches!(a, Action::UnitCommand { ability: SHIFT, .. }))
        );
        assert!(trace.iter().any(|proposal| proposal.ability == SHIFT
            && proposal.omissions.iter().any(|o| {
                o.tag == Some(1) && o.reason == OmissionReason::AssignedToGroup { owner: 2 }
            })));
        super::super::release_route_claims(&mut groups, &orders, None);
        assert_eq!(groups[0].tags, [9]);
        let (admitted, _) = run(&groups);
        assert!(admitted.actions().iter().any(|action| {
            matches!(action, Action::UnitCommand { ability: SHIFT, tags, .. } if tags == &[1])
        }));
    }

    #[test]
    fn shade_branches_only_for_a_reachable_worker_beyond_a_screen() {
        let (map, data, mut world) = battle();
        let phase = |world: &World, abilities: &[u32]| {
            propose(&mut Shades::default(), world, &data, &map, abilities)
        };
        let [cast] = phase(&world, &[SHIFT])
            .try_into()
            .unwrap_or_else(|orders: Vec<Candidate>| panic!("expected one cast, got {orders:?}"));
        assert_eq!(cast.ability, SHIFT);
        let Target::Point { x, y } = cast.target else {
            panic!("{cast:?}");
        };
        assert!(x > world.enemies[&2].x && map.pathable(x, y));
        assert_eq!(cast.tags, [1]);
        assert!(phase(&world, &[]).is_empty());
        world.enemies.get_mut(&3).unwrap().x = 15.;
        assert!(phase(&world, &[SHIFT]).is_empty());
        world.enemies.remove(&3);
        assert!(phase(&world, &[SHIFT]).is_empty());
        world.enemies.insert(3, unit(3, 104, 25., 4.));
        world.enemies.get_mut(&2).unwrap().x = 2.;
        assert!(phase(&world, &[SHIFT]).is_empty());
    }

    #[test]
    fn an_accepted_shade_continues_forward_while_its_parent_moves_away() {
        let (map, data, mut world) = battle();
        let mut state = Shades::default();
        let cast = propose(&mut state, &world, &data, &map, &[SHIFT]).remove(0);
        let Target::Point { x, .. } = cast.target else {
            panic!("{cast:?}");
        };
        assert!(x > world.allies[&1].x);
        assert!(state.active.is_none());
        state.record(
            world.tick,
            &Action::UnitCommand {
                ability: cast.ability,
                tags: cast.tags,
                target: cast.target,
                queue: false,
            },
        );
        world.tick += 12;
        world.allies.insert(4, unit(4, SHADE, 12., 4.));
        let retreat = propose(&mut state, &world, &data, &map, &[SHIFT]).remove(0);
        assert_eq!(retreat.ability, MOVE);
        assert_eq!(retreat.tags, [1]);
        let Target::Point { x, .. } = retreat.target else {
            panic!("{retreat:?}");
        };
        assert!(x < world.allies[&1].x);
    }

    #[test]
    fn simultaneous_retreats_follow_stable_actor_order() {
        let (map, data, mut world) = battle();
        let mut state = Shades::default();
        for tag in [9, 7, 8] {
            let mut other = world.allies[&1].clone();
            other.tag = tag;
            world.allies.insert(tag, other);
        }
        let cast = propose(&mut state, &world, &data, &map, &[SHIFT]).remove(0);
        assert_eq!(cast.tags, [1, 7, 8, 9]);
        state.record(
            world.tick,
            &Action::UnitCommand {
                ability: cast.ability,
                tags: cast.tags,
                target: cast.target,
                queue: false,
            },
        );
        world.tick += 12;
        world.allies.insert(4, unit(4, SHADE, 12., 4.));
        let moves = propose(&mut state, &world, &data, &map, &[SHIFT]);
        let tags: Vec<_> = moves
            .iter()
            .filter(|order| order.ability == MOVE)
            .flat_map(|order| order.tags.iter().copied())
            .collect();
        assert_eq!(tags, [1, 7, 8, 9]);
    }

    #[test]
    fn a_confirmed_safe_retreat_keeps_its_waypoint_and_releases_when_screen_changes() {
        use mothman::world::Order;

        let (map, data, mut world) = battle();
        let mut state = Shades::default();
        let cast = propose(&mut state, &world, &data, &map, &[SHIFT]).remove(0);
        state.record(
            world.tick,
            &Action::UnitCommand {
                ability: cast.ability,
                tags: cast.tags,
                target: cast.target,
                queue: false,
            },
        );
        world.tick += 4;
        world.allies.insert(4, unit(4, SHADE, 12., 4.));
        let first = propose(&mut state, &world, &data, &map, &[]).remove(0);
        assert_eq!(first.ability, MOVE);
        let Target::Point { x, y } = first.target else {
            panic!("{first:?}");
        };
        state.record(
            world.tick,
            &Action::UnitCommand {
                ability: first.ability,
                tags: first.tags,
                target: first.target,
                queue: false,
            },
        );
        world.tick += 4;
        let parent = world.allies.get_mut(&1).unwrap();
        parent.x -= 0.4;
        parent.orders.push(Order {
            ability: MOVE_MOVE,
            point: Some((x, y)),
            ..Default::default()
        });
        assert!(propose(&mut state, &world, &data, &map, &[]).is_empty());
        assert_eq!(state.held, HashSet::from([1]));

        let mut groups = vec![Group {
            id: 2,
            value: 1,
            tags: vec![1, 9],
        }];
        let mut competing = vec![
            command(
                MOVE,
                vec![1, 9],
                Target::Point { x: 20., y: 4. },
                Intent::Routine,
                1,
            ),
            command(
                MOVE,
                vec![1],
                Target::Point { x: 6., y: 5. },
                Intent::Escape,
                2,
            ),
        ];
        state.keep_retreats(&mut groups, &mut competing);
        assert_eq!(groups[0].tags, [9]);
        assert_eq!(competing[0].tags, [9]);
        assert_eq!(competing[1].tags, [1]);

        world.tick += 4;
        world.enemies.insert(5, unit(5, 126, x, y));
        let renewed = propose(&mut state, &world, &data, &map, &[]);
        assert!(state.held.is_empty());
        assert!(renewed.iter().all(|order| order.target != first.target));
    }

    #[test]
    fn only_a_ready_acknowledged_cancel_ends_a_newly_exposed_transfer() {
        let (map, data, mut world) = battle();
        let mut state = Shades::default();
        let cast = propose(&mut state, &world, &data, &map, &[SHIFT]).remove(0);
        let Target::Point { x, y } = cast.target else {
            panic!("{cast:?}");
        };
        state.record(
            world.tick,
            &Action::UnitCommand {
                ability: cast.ability,
                tags: cast.tags,
                target: cast.target,
                queue: false,
            },
        );
        world.allies.insert(4, unit(4, SHADE, x, y));
        world.tick = LANDING_CHECK;
        assert!(
            !propose(&mut state, &world, &data, &map, &[CANCEL])
                .iter()
                .any(|o| o.ability == CANCEL)
        );
        world.enemies.insert(5, unit(5, 126, x, y));
        assert!(propose(&mut state, &world, &data, &map, &[]).is_empty());
        let cancel = propose(&mut state, &world, &data, &map, &[CANCEL]).remove(0);
        assert_eq!(
            (cancel.ability, cancel.target, cancel.tags.as_slice()),
            (CANCEL, Target::None, &[1][..])
        );
        assert!(!state.active.as_ref().unwrap().parents.is_empty());
        state.record(
            world.tick,
            &Action::UnitCommand {
                ability: cancel.ability,
                tags: cancel.tags,
                target: cancel.target,
                queue: false,
            },
        );
        assert!(state.active.as_ref().unwrap().parents.is_empty());
    }
}
