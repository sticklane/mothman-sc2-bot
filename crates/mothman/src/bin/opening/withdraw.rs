//! Controlled alternative to defending. Use only currently visible threats.
//! The experiment changes the first exit decision, then leaves the move intact.
use mothman::{
    actions::Target,
    arbitration::Intent,
    runtime::Group,
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{f32::consts::TAU, num::NonZeroU32};

type Point = (f32, f32);

fn distance(p: Point, u: &Unit) -> f32 {
    (p.0 - u.x).hypot(p.1 - u.y)
}

fn destination(
    actors: &[&Unit],
    threats: &[(&Unit, f32)],
    open: impl Fn(f32, f32) -> bool,
) -> Option<Point> {
    if actors.is_empty() || threats.is_empty() {
        return None;
    }
    let origin = actors.iter().fold((0., 0.), |(x, y), u| (x + u.x, y + u.y));
    let n = actors.len() as f32;
    let origin = (origin.0 / n, origin.1 / n);
    let clearance = |p| {
        threats
            .iter()
            .map(|(u, reach)| distance(p, u) - reach - u.radius)
            .fold(f32::INFINITY, f32::min)
    };
    let mut best = clearance(origin);
    let mut goal = None;
    // Sample the route as well as the endpoint. The SC2 planner still has
    // final authority over collision resolution and actual movement.
    for i in 0..32 {
        let (dy, dx) = (i as f32 * TAU / 32.).sin_cos();
        let mut prior = clearance(origin);
        for step in 1..=24 {
            let t = step as f32 * 0.5;
            let p = (origin.0 + dx * t, origin.1 + dy * t);
            let room = clearance(p);
            if room < prior || !open(p.0, p.1) {
                break;
            }
            prior = room;
            if room <= best || t < 2.0 {
                continue;
            }
            if actors.iter().all(|u| {
                let dx = p.0 - u.x;
                let dy = p.1 - u.y;
                let steps = (2. * dx.hypot(dy)).ceil().max(1.) as usize;
                (1..=steps).all(|s| {
                    let f = s as f32 / steps as f32;
                    open(u.x + dx * f, u.y + dy * f)
                })
            }) {
                best = room;
                goal = Some(p);
            }
        }
    }
    goal
}

pub fn exit_order(
    group: &Group,
    world: &World,
    data: &UnitData,
    map: &MapInfo,
) -> Option<Candidate> {
    let actors: Vec<_> = group
        .tags
        .iter()
        .filter_map(|tag| world.allies.get(tag))
        .filter(|u| {
            u.health > 0.
                && !u.flying
                && data
                    .units
                    .get(&u.kind)
                    .is_some_and(|k| k.movement_speed > 0.)
        })
        .collect();
    let threats: Vec<_> = world
        .enemies
        .values()
        .filter_map(|u| {
            let reach = data.units.get(&u.kind)?.ground_range;
            (u.health > 0.
                && reach > 0.
                && !u.hallucination
                && u.cloak != 1
                && actors
                    .iter()
                    .any(|a| distance((a.x, a.y), u) < reach + a.radius + u.radius + 6.0))
            .then_some((u, reach))
        })
        .collect();
    let (x, y) = destination(&actors, &threats, |x, y| map.pathable(x, y))?;
    Some(Candidate {
        source: group.id,
        intent: Intent::Escape,
        ability: 16,
        target: Target::Point { x, y },
        tags: actors.iter().map(|u| u.tag).collect(),
        value: group.value,
        events: NonZeroU32::MIN,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn away_from_threats_with_pathable_approach() {
        let u = Unit::default();
        let enemy = Unit {
            x: 4.,
            ..Default::default()
        };
        let threats = [(&enemy, 5.)];
        let straight = destination(&[&u], &threats, |_, _| true).unwrap();
        assert!(straight.0 < -11.9 && straight.1.abs() < 0.01);
        let detour = destination(&[&u], &threats, |x, y| x > -2. || y.abs() > 1.).unwrap();
        assert!(detour.0 < -2. && detour.1.abs() > 1.);
        assert!(destination(&[&u], &threats, |_, _| false).is_none());
        assert!(destination(&[&u], &[], |_, _| true).is_none());
        assert!(destination(&[], &threats, |_, _| true).is_none());
    }
}
