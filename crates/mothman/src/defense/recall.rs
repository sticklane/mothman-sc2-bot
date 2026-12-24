//! Recall a trapped mineral line when the local defenders cannot hold.
use super::{
    Intent, NEXUS, Order, Proposal, Unit, UnitData, World, distance_sq, mineral_escape, xy,
};
use crate::{
    engagement::estimate,
    perception::{MINERAL_RADIUS, ground_range},
};

use crate::world::recall::{NEXUS_RECALL, RADIUS, WINDUP};
const ENERGY: f32 = 50.;

fn local(a: &Unit, b: &Unit) -> bool {
    distance_sq(xy(a), xy(b)) <= MINERAL_RADIUS.powi(2)
}

pub fn recall_miners(
    world: &World,
    data: &UnitData,
    vacancies: impl FnOnce() -> Vec<(u64, u32)>,
) -> Option<Proposal> {
    if world.enemies.is_empty() {
        return None;
    }
    let ready = |u: &Unit| {
        u.tag != 0
            && u.progress >= 1.
            && u.health > 0.
            && !u.lifted()
            && !u.hallucination
            && !world.dead_units.contains(&u.tag)
    };
    let mut bases: Vec<_> = world
        .allies
        .values()
        .filter(|u| u.kind == NEXUS && ready(u))
        .collect();
    if bases.len() < 2 {
        return None;
    }
    bases.sort_unstable_by_key(|b| b.tag);
    let mut threats: Vec<_> = world
        .enemies
        .values()
        .filter(|e| mineral_escape::ground_reach(world, data, e).is_some())
        .collect();
    if threats.len() < 2 {
        return None;
    }
    threats.sort_unstable_by_key(|e| e.tag);
    let mut best = TargetGroup::default();
    for &base in &bases {
        let raid: Vec<_> = threats.iter().copied().filter(|e| local(e, base)).collect();
        if raid.len() < 2
            || !raid.iter().any(|e| {
                let k = &data.units[&e.kind];
                ground_range(e, k) <= 2.
                    && distance_sq(xy(e), xy(base))
                        <= f64::from(e.radius + base.radius + k.ground_range + k.movement_speed)
                            .powi(2)
            })
        {
            continue;
        }
        let mut defenders: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                ready(u)
                    && local(u, base)
                    && data
                        .units
                        .get(&u.kind)
                        .is_some_and(|k| ground_range(u, k) > 0.)
            })
            .collect();
        defenders.sort_unstable_by_key(|u| u.tag);
        if !estimate(&defenders, &raid, data)
            .is_some_and(|e| e.first_loss < e.first_kill && e.allied_endurance < e.enemy_endurance)
        {
            continue;
        }
        let miners: Vec<_> = defenders
            .iter()
            .copied()
            .filter(|u| {
                u.kind == 84
                    && mineral_escape::mining_base(world, u, None)
                        .is_some_and(|b| b.tag == base.tag)
            })
            .collect();
        best.consider(&miners, &raid, data);
    }
    let point = best.point?;
    // An empty, depleted line strands passengers after arrival. Reuse the
    // mining controller's count of assigned and inbound workers.
    let receiver = vacancies()
        .into_iter()
        .filter(|&(_, room)| room >= mineral_escape::MIN_EVACUATION_GROUP as u32)
        .filter_map(|(tag, room)| {
            let b = bases.iter().copied().find(|b| b.tag == tag)?;
            (b.energy.is_finite()
                && b.energy >= ENERGY
                && !world.in_defender_zone(b)
                && !threats
                    .iter()
                    .any(|e| local(e, b) || super::in_reach(e, &data.units[&e.kind], b)))
            .then_some((tag, room))
        })
        .max_by(|a, b| a.1.cmp(&b.1).then(b.0.cmp(&a.0)))?
        .0;
    Some(Proposal {
        tags: vec![receiver],
        order: Order {
            ability: NEXUS_RECALL,
            point: Some(point),
            ..Order::default()
        },
        intent: Intent::Escape,
    })
}

#[derive(Default)]
struct TargetGroup {
    lead: f64,
    count: usize,
    point: Option<(f32, f32)>,
}

impl TargetGroup {
    fn consider(&mut self, miners: &[&Unit], raid: &[&Unit], data: &UnitData) {
        if miners.len() < mineral_escape::MIN_EVACUATION_GROUP {
            return;
        }
        // Once the cast starts, passengers cannot kite. Prefer groups
        // with more time before the first hostile weapon can reach them.
        let lead: Vec<_> = miners
            .iter()
            .map(|w| {
                raid.iter()
                    .map(|e| {
                        let k = &data.units[&e.kind];
                        let gap = distance_sq(xy(e), xy(w)).sqrt()
                            - f64::from(e.radius + w.radius + ground_range(e, k));
                        gap.max(0.) / f64::from(k.movement_speed)
                    })
                    .fold(f64::from(WINDUP) / 16., f64::min)
            })
            .collect();
        for (i, a) in miners.iter().enumerate() {
            for b in &miners[i..] {
                let center = ((a.x + b.x) * 0.5, (a.y + b.y) * 0.5);
                let point = (f64::from(center.0), f64::from(center.1));
                let mut size = 0;
                let mut score = 0.;
                for (w, time) in miners.iter().zip(&lead) {
                    if distance_sq(xy(w), point) <= f64::from(RADIUS + w.radius).powi(2) {
                        size += 1;
                        score += time;
                    }
                }
                if size >= mineral_escape::MIN_EVACUATION_GROUP
                    && (score > self.lead || (score == self.lead && size > self.count))
                {
                    self.count = size;
                    self.lead = score;
                    self.point = Some(center);
                }
            }
        }
    }
}
