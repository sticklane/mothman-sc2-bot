//! Spend Orbital energy to reveal artillery in range of our Tanks.
//! A raw contact can justify a point scan, never a direct attack in fog.
use super::siege_mode::{SIEGED_TANK as SIEGED, can_hit, ready};
use mothman::{
    actions::Target,
    arbitration::Intent,
    scheduler::Candidate,
    world::{UnitData, World},
};
use std::num::NonZeroU32;

pub(super) const SCAN: u32 = 399;
const ORBITAL: u32 = 132;
const ENERGY: f32 = 50.;

pub(super) fn propose(world: &World, data: &UnitData, external: &mut Vec<Candidate>) {
    let Some(artillery) = data.units.get(&SIEGED) else {
        return;
    };
    let Some(orbital) = world
        .allies
        .values()
        .filter(|u| {
            u.kind == ORBITAL
                && !u.flying
                && u.health > 0.
                && u.progress >= 1.
                && u.energy >= ENERGY
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && !external.iter().any(|c| c.tags.contains(&u.tag))
        })
        .max_by(|a, b| a.energy.total_cmp(&b.energy).then(b.tag.cmp(&a.tag)))
    else {
        return;
    };
    let target = world
        .enemies
        .values()
        .filter(|e| {
            e.kind == SIEGED
                && !e.flying
                && !e.lifted()
                && e.health > 0.
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && matches!(world.visibility(e.x, e.y), Some(0 | 1))
        })
        .filter_map(|enemy| {
            let guns = world
                .allies
                .values()
                .filter(|u| {
                    ready(world, u)
                        && !world.in_defender_zone(u)
                        && can_hit(u, enemy, artillery.ground_range)
                })
                .count();
            (guns > 0).then_some((guns, enemy))
        })
        .max_by(|(x, a), (y, b)| x.cmp(y).then(b.tag.cmp(&a.tag)));
    if let Some((_, enemy)) = target {
        external.push(Candidate {
            source: 3,
            intent: Intent::Routine,
            ability: SCAN,
            tags: vec![orbital.tag],
            target: Target::Point {
                x: enemy.x,
                y: enemy.y,
            },
            value: 2,
            events: NonZeroU32::MIN,
        });
    }
}
