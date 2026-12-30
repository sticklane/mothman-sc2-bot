use super::{ARMY, ATTACK, Point, approach, attack_route, distance, in_local_combat, xy};
use mothman::{
    actions::Target,
    arbitration::Intent,
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData},
};
use std::collections::BTreeMap;

const MOVE: u32 = 16;
const GENERIC_ATTACK: u32 = 3674;
const SPEED_RATIO: f32 = 1.15;
const LOCAL_CORE_RADIUS: f32 = 16.0;
const LEAD: f32 = 6.0;
const ADVANCE: f32 = 3.0;
const POINT_TOLERANCE: f32 = 0.25;
const ORDER_POINT_TOLERANCE: f32 = 0.01;

#[derive(Default)]
pub(super) struct Cohesion {
    routes: BTreeMap<u64, Route>,
}

#[derive(Default)]
struct Route {
    // The strategic objective and the forward waypoint selected for it.
    stage: Option<(Point, Point)>,
    proposed: Option<(Point, bool)>,
    observed: Option<(Point, bool)>,
}

impl Cohesion {
    pub(super) fn plan(
        &mut self,
        force: &[&Unit],
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        goal: Point,
        external: &mut Vec<Candidate>,
    ) {
        self.routes
            .retain(|tag, _| force.binary_search_by_key(tag, |unit| unit.tag).is_ok());
        let mut followers = BTreeMap::<u64, Vec<u64>>::new();
        let mut batches: Vec<(Point, Vec<u64>)> = Vec::new();
        for &unit in force {
            if in_local_combat(unit, data, visible) {
                continue;
            }
            let peer = forward_core(force, unit, data, goal);
            // Follow a moving ally on long approaches. Do not keep
            // spending actions on waypoints or replace active orders.
            if unit.orders.is_empty()
                && let Some(anchor) = peer
                && distance(xy(anchor), goal) > LOCAL_CORE_RADIUS
            {
                followers.entry(anchor.tag).or_default().push(unit.tag);
                continue;
            }
            let route = self.routes.entry(unit.tag).or_default();
            let staged = stage(unit, peer, map, goal, route);
            let destination = staged.unwrap_or(goal);
            route.observed = match unit.orders.as_slice() {
                [] => None,
                [order]
                    if matches!(order.ability, ATTACK | GENERIC_ATTACK)
                        && order.point_xy().is_some() =>
                {
                    route
                        .proposed
                        .into_iter()
                        .chain(route.observed)
                        .find(|(point, _)| {
                            order.point_xy().is_some_and(|observed| {
                                distance(observed, *point) <= ORDER_POINT_TOLERANCE
                            })
                        })
                }
                _ => None,
            };
            let needs_route = if unit.orders.is_empty() {
                distance(xy(unit), destination) > POINT_TOLERANCE
            } else {
                route.observed.is_some_and(|(point, was_staged)| {
                    (staged.is_some() || was_staged)
                        && distance(point, destination) > POINT_TOLERANCE
                })
            };
            if !needs_route {
                continue;
            }
            route.proposed = Some((destination, staged.is_some()));
            if let Some((_, tags)) = batches.iter_mut().find(|(point, _)| *point == destination) {
                tags.push(unit.tag);
            } else {
                batches.push((destination, vec![unit.tag]));
            }
        }
        for (tag, tags) in followers {
            external.push(Candidate {
                source: ARMY,
                intent: Intent::Routine,
                ability: MOVE,
                target: Target::Unit(tag),
                tags,
                value: 1,
                events: std::num::NonZeroU32::MIN,
            });
        }
        for (point, tags) in batches {
            attack_route(external, point, tags);
        }
    }
}

fn forward_core<'a>(
    force: &[&'a Unit],
    unit: &Unit,
    data: &UnitData,
    goal: Point,
) -> Option<&'a Unit> {
    let speed = data.units[&unit.kind].movement_speed;
    let remaining = distance(xy(unit), goal);
    force
        .iter()
        .copied()
        .filter(|peer| {
            let slower = data.units[&peer.kind].movement_speed;
            peer.flying == unit.flying
                && speed.is_finite()
                && slower > 0.0
                && speed > slower * SPEED_RATIO
                && (distance(xy(peer), goal) <= remaining
                    || distance(xy(peer), xy(unit)) <= LOCAL_CORE_RADIUS)
        })
        .min_by(|a, b| {
            distance(xy(a), goal)
                .total_cmp(&distance(xy(b), goal))
                .then_with(|| a.tag.cmp(&b.tag))
        })
}

fn stage(
    unit: &Unit,
    core: Option<&Unit>,
    map: &MapInfo,
    goal: Point,
    route: &mut Route,
) -> Option<Point> {
    let previous = route.stage.take();
    let core = xy(core?);
    let remaining = distance(core, goal);
    if remaining <= LEAD {
        return None;
    }
    if let Some((objective, waypoint)) = previous
        && distance(objective, goal) <= ADVANCE
        && remaining > distance(waypoint, goal) + ADVANCE
    {
        route.stage = previous;
        return Some(waypoint);
    }
    let waypoint = if distance(xy(unit), goal) < remaining - LEAD {
        xy(unit)
    } else {
        let fraction = LEAD / remaining;
        (
            core.0 + (goal.0 - core.0) * fraction,
            core.1 + (goal.1 - core.1) * fraction,
        )
    };
    let waypoint = approach(map, waypoint, !unit.flying)?;
    route.stage = Some((goal, waypoint));
    Some(waypoint)
}
