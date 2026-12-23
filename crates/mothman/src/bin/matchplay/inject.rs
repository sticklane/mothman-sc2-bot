//! Assign idle Queens to unbuffed local Hatcheries.
use mothman::{
    actions::Target,
    arbitration::Intent,
    scheduler::Candidate,
    world::{Unit, World},
};
use std::{collections::BTreeSet, num::NonZeroU32};

const QUEEN: u32 = 126;
const INJECT: u32 = 251; // SC2 Effect Inject Larva, lib/sc2-game-constants.rkt.
const TIMER: u32 = 11; // Queen Spawn Larva Timer, lib/sc2-protobuf-ws.rkt.
const ENERGY: f32 = 25.0;
const LOCAL_RADIUS: f32 = 4.0;
const SOURCE: u32 = 3;

pub fn propose(world: &World, queens: &[u64], external: &mut Vec<Candidate>) {
    let claimed: BTreeSet<_> = external
        .iter()
        .flat_map(|c| c.tags.iter().copied())
        .collect();
    let mut pending: BTreeSet<_> = world
        .allies
        .values()
        .flat_map(|unit| &unit.orders)
        .filter(|order| order.ability == INJECT)
        .map(|order| order.target)
        .collect();
    pending.extend(external.iter().filter_map(|c| match (c.ability, c.target) {
        (INJECT, Target::Unit(tag)) => Some(tag),
        _ => None,
    }));

    // The controlled hall is the local creep anchor. World has no creep
    // image, so stay within its immediate neighborhood and avoid known fog.
    let halls: Vec<_> = world
        .allies
        .values()
        .filter(|hall| {
            matches!(hall.kind, 86 | 100 | 101)
                && ready(world, hall)
                && !hall.buffs.contains(&TIMER)
                && !pending.contains(&hall.tag)
        })
        .collect();
    let mut eligible: Vec<_> = queens
        .iter()
        .copied()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .filter_map(|tag| world.allies.get(&tag))
        .filter(|queen| {
            queen.kind == QUEEN
                && ready(world, queen)
                && queen.energy >= ENERGY
                && queen.orders.is_empty()
                && !claimed.contains(&queen.tag)
        })
        .map(|queen| {
            let mut sites: Vec<_> = halls
                .iter()
                .filter_map(|hall| {
                    let distance = (hall.x - queen.x).hypot(hall.y - queen.y);
                    (distance <= LOCAL_RADIUS).then_some((distance, hall.tag))
                })
                .collect();
            sites.sort_unstable_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
            (queen.tag, sites)
        })
        .collect();
    // Give a Queen with fewer local options the first choice. Each target
    // belongs to at most one Queen in the emitted proposals.
    eligible.sort_unstable_by_key(|(tag, sites)| (sites.len(), *tag));
    for (queen, sites) in eligible {
        if let Some((_, hall)) = sites.into_iter().find(|&(_, tag)| pending.insert(tag)) {
            external.push(Candidate {
                source: SOURCE,
                intent: Intent::Routine,
                ability: INJECT,
                tags: vec![queen],
                target: Target::Unit(hall),
                value: 1,
                events: NonZeroU32::MIN,
            });
        }
    }
}

fn ready(world: &World, unit: &Unit) -> bool {
    unit.tag != 0
        && unit.health > 0.0
        && unit.progress >= 1.0
        && !unit.flying
        && !unit.hallucination
        && !world.dead_units.contains(&unit.tag)
        && !matches!(world.visibility(unit.x, unit.y), Some(0 | 1))
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::Order;

    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y: 2.0,
            health: 100.0,
            progress: 1.0,
            energy: 25.0,
            ..Unit::default()
        }
    }

    #[test]
    fn assigns_nearby_halls_once_and_preserves_scarce_targets() {
        let mut world = World::default();
        for entry in [
            unit(1, 126, 4.0),
            unit(2, 126, 1.0),
            unit(3, 86, 2.0),
            unit(4, 100, 7.0),
        ] {
            world.allies.insert(entry.tag, entry);
        }
        let mut commands = Vec::new();
        propose(&world, &[1, 2, 1], &mut commands);
        assert_eq!(commands.len(), 2);
        assert_eq!(commands[0].tags, [2]);
        assert_eq!(commands[0].target, Target::Unit(3));
        assert_eq!(commands[1].tags, [1]);
        assert_eq!(commands[1].target, Target::Unit(4));
        assert!(commands.iter().all(|c| c.source == 3 && c.ability == 251));
        propose(&world, &[1, 2], &mut commands);
        assert_eq!(commands.len(), 2);
    }

    #[test]
    fn skips_pending_and_buffed_halls_and_never_interrupts_orders() {
        let mut world = World::default();
        let mut busy = unit(2, 126, 3.0);
        busy.orders.extend([
            Order {
                ability: 16,
                point: Some((3.0, 3.0)),
                ..Order::default()
            },
            Order {
                ability: INJECT,
                target: 4,
                ..Order::default()
            },
        ]);
        let mut buffed = unit(3, 86, 3.0);
        buffed.buffs.push(TIMER);
        for entry in [
            unit(1, 126, 2.0),
            busy,
            buffed,
            unit(4, 101, 5.0),
            unit(5, 86, 9.0),
            Unit {
                energy: 24.9,
                ..unit(6, 126, 9.0)
            },
            Unit {
                progress: 0.9,
                ..unit(7, 126, 9.0)
            },
        ] {
            world.allies.insert(entry.tag, entry);
        }
        let mut commands = Vec::new();
        propose(&world, &[1, 2, 6, 7], &mut commands);
        assert!(commands.is_empty());
        world.allies.get_mut(&6).unwrap().energy = ENERGY;
        propose(&world, &[1, 2, 6, 7], &mut commands);
        assert_eq!(commands.len(), 1);
        assert_eq!(commands[0].tags, [6]);
        assert_eq!(commands[0].target, Target::Unit(5));
    }
}
