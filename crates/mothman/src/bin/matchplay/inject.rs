//! Assign idle Queens to unbuffed local Hatcheries.
use mothman::{
    actions::Target,
    arbitration::Intent,
    defense::pro_policy::QUEEN_INJECT_ABILITY,
    local::income::BASE_RESOURCE_RADIUS,
    scheduler::Candidate,
    world::{Unit, World},
};
use std::{collections::BTreeSet, num::NonZeroU32};

const QUEEN: u32 = 126;
const INJECT: u32 = QUEEN_INJECT_ABILITY; // SC2 Effect Inject Larva, lib/sc2-game-constants.rkt.
const MOVE: u32 = 16;
const TIMER: u32 = 11; // Queen Spawn Larva Timer, lib/sc2-protobuf-ws.rkt.
const ENERGY: f32 = 25.0;
const LOCAL_RADIUS: f32 = 4.0;
const MAX_MIGRATE_RADIUS: f32 = 64.0;

fn hall_safe(world: &World, hall: &Unit) -> bool {
    !world
        .enemies
        .values()
        .any(|u| (u.x - hall.x).hypot(u.y - hall.y) <= BASE_RESOURCE_RADIUS)
}

fn queen_available_for_inject(queen: &Unit) -> bool {
    queen.orders.is_empty() || (queen.orders.len() == 1 && queen.orders[0].ability == MOVE)
}

// An idle Queen can be displaced from the town hall by combat or
// friendly traffic. Resume at her own base only when the area is quiet.
fn local_return(world: &World, queen: &Unit, hall: &Unit, distance: f32) -> bool {
    // A Queen can stop with her center just outside the mineral line
    // after chasing a scout. Count contact with the edge of her footprint.
    distance <= BASE_RESOURCE_RADIUS + queen.radius
        && !world.enemies.values().any(|u| {
            (u.x - queen.x).hypot(u.y - queen.y) <= BASE_RESOURCE_RADIUS
                || (u.x - hall.x).hypot(u.y - hall.y) <= BASE_RESOURCE_RADIUS
        })
        && !world.allies.values().any(|other| {
            matches!(other.kind, 86 | 100 | 101)
                && ready(world, other)
                && (other.x - queen.x).hypot(other.y - queen.y) < distance
        })
}

// Only a single active buff identifies the duration as an Inject timer.
pub(super) fn arriving(world: &World, horizon: f32) -> u32 {
    const LARVA_PER_INJECT: u32 = 3;
    let timers = world.allies.values().filter(|hall| {
        matches!(hall.kind, 86 | 100 | 101)
            && ready(world, hall)
            && hall.buffs.as_slice() == [TIMER]
            && hall
                .buff_remaining
                .is_some_and(|loops| loops > 0 && loops as f32 <= horizon)
    });
    timers.count() as u32 * LARVA_PER_INJECT
}

/// Suppress `SpawnLarva (251)` inside tactical combat drills so mineral-defense Queens
/// retain their starting 50 energy for `Transfuse (1664)` during 30-40s skirmishes, while
/// leaving normal full-game injects 100% unchanged (#613/#614).
pub fn propose_with_drill(
    world: &World,
    queens: &[u64],
    is_tactical_drill: bool,
    external: &mut Vec<Candidate>,
) {
    if is_tactical_drill {
        return;
    }
    propose(world, queens, external);
}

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
        .filter_map(|order| order.target_tag())
        .collect();
    pending.extend(external.iter().filter_map(|c| match (c.ability, c.target) {
        (INJECT, Target::Unit(tag)) => Some(tag),
        _ => None,
    }));

    // The controlled hall is the local creep anchor. World has no creep
    // image, so stay within its immediate neighborhood and avoid known fog.
    let all_ready_halls: Vec<_> = world
        .allies
        .values()
        .filter(|hall| matches!(hall.kind, 86 | 100 | 101) && ready(world, hall))
        .collect();
    let halls: Vec<_> = all_ready_halls
        .iter()
        .copied()
        .filter(|hall| !hall.buffs.contains(&TIMER) && !pending.contains(&hall.tag))
        .collect();
    let ready_queens: Vec<_> = queens
        .iter()
        .copied()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .filter_map(|tag| world.allies.get(&tag))
        .filter(|queen| {
            queen.kind == QUEEN
                && ready(world, queen)
                && queen.energy >= ENERGY
                && queen_available_for_inject(queen)
                && !claimed.contains(&queen.tag)
        })
        .collect();
    let mut eligible: Vec<_> = ready_queens
        .iter()
        .copied()
        .map(|queen| {
            let mut sites: Vec<_> = halls
                .iter()
                .filter_map(|hall| {
                    let distance = (hall.x - queen.x).hypot(hall.y - queen.y);
                    (distance <= LOCAL_RADIUS || local_return(world, queen, hall, distance))
                        .then_some((distance, hall.tag))
                })
                .collect();
            sites.sort_unstable_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
            (queen.tag, sites)
        })
        .collect();
    // Give a Queen with fewer local options the first choice. Each target
    // belongs to at most one Queen in the emitted proposals.
    eligible.sort_unstable_by_key(|(tag, sites)| (sites.len(), *tag));
    let mut assigned_queens: BTreeSet<u64> = BTreeSet::new();
    for (queen, sites) in eligible {
        if let Some((_, hall)) = sites.into_iter().find(|&(_, tag)| pending.insert(tag)) {
            assigned_queens.insert(queen);
            external.push(Candidate {
                source: super::operations::QUEENS,
                intent: Intent::Routine,
                ability: INJECT,
                tags: vec![queen],
                target: Target::Unit(hall),
                value: 3,
                events: NonZeroU32::MIN,
            });
        }
    }

    // Tier 2 (Outer-Hatchery Migration, #791): in multi-base games (>= 2 completed Hatcheries),
    // assign spare idle/moving Queens to safe un-injected outer Hatcheries (e.g. Hatch #3-#5
    // with 0 local Queens) without ever stripping the sole dedicated Queen from another base.
    if all_ready_halls.len() >= 2 {
        let home_radius = BASE_RESOURCE_RADIUS + 1.0;
        let all_live_queens: Vec<_> = world
            .allies
            .values()
            .filter(|q| q.kind == QUEEN && ready(world, q))
            .collect();
        let queens_at_hall = |hall: &Unit| -> usize {
            all_live_queens
                .iter()
                .filter(|q| (q.x - hall.x).hypot(q.y - hall.y) <= home_radius)
                .count()
        };
        let mut uncovered_halls: Vec<_> = halls
            .iter()
            .copied()
            .filter(|hall| {
                !pending.contains(&hall.tag) && hall_safe(world, hall) && queens_at_hall(hall) == 0
            })
            .collect();
        uncovered_halls.sort_unstable_by_key(|h| h.tag);
        for hall in uncovered_halls {
            let best_spare = ready_queens
                .iter()
                .copied()
                .filter(|q| {
                    !assigned_queens.contains(&q.tag)
                        && !world
                            .enemies
                            .values()
                            .any(|e| (e.x - q.x).hypot(e.y - q.y) <= BASE_RESOURCE_RADIUS)
                        && !all_ready_halls.iter().any(|other| {
                            other.tag != hall.tag
                                && (q.x - other.x).hypot(q.y - other.y) <= home_radius
                                && queens_at_hall(other) <= 1
                        })
                })
                .filter_map(|q| {
                    let d = (hall.x - q.x).hypot(hall.y - q.y);
                    (d <= MAX_MIGRATE_RADIUS).then_some((d, q.tag))
                })
                .min_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
            if let Some((_, qtag)) = best_spare
                && pending.insert(hall.tag)
            {
                assigned_queens.insert(qtag);
                external.push(Candidate {
                    source: super::operations::QUEENS,
                    intent: Intent::Routine,
                    ability: INJECT,
                    tags: vec![qtag],
                    target: Target::Unit(hall.tag),
                    value: 3,
                    events: NonZeroU32::MIN,
                });
            }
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
    fn a_displaced_queen_returns_only_to_her_own_quiet_base() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, QUEEN, 20.1));
        world.allies.insert(2, unit(2, 86, 10.));
        let orders = |world: &World| {
            let mut candidates = vec![];
            propose(world, &[1], &mut candidates);
            propose(world, &[1], &mut candidates);
            candidates
        };
        let recovered = orders(&world);
        assert_eq!(recovered.len(), 1);
        assert_eq!(recovered[0].target, Target::Unit(2));
        assert_eq!(recovered[0].ability, INJECT);

        // A threat near either end of the return path vetoes the walk.
        for x in [1., 28.] {
            world.enemies.insert(3, unit(3, 48, x));
            assert!(orders(&world).is_empty());
        }
        world.enemies.clear();
        let mut home = unit(4, 100, 22.);
        home.buffs.push(TIMER);
        world.allies.insert(4, home);
        assert!(orders(&world).is_empty());
        world.allies.remove(&4);
        let queen = world.allies.get_mut(&1).unwrap();
        queen.radius = 0.5;
        queen.x = 10. + BASE_RESOURCE_RADIUS + queen.radius;
        assert_eq!(orders(&world).len(), 1);
        world.enemies.insert(3, unit(3, 48, 25.));
        assert!(orders(&world).is_empty());
        world.enemies.clear();
        world.allies.get_mut(&1).unwrap().x = 23.;
        assert!(orders(&world).is_empty());
    }

    #[test]
    fn counts_only_known_injects_due_by_delivery() {
        let mut world = World::default();
        for (tag, duration) in [(1, Some(400)), (2, Some(401)), (3, None), (4, Some(0))] {
            let mut hall = unit(tag, 86, 1.);
            hall.buffs.push(TIMER);
            hall.buff_remaining = duration;
            world.allies.insert(tag, hall);
        }
        assert_eq!(arriving(&world, 399.), 0);
        assert_eq!(arriving(&world, 400.), 3);
        assert_eq!(arriving(&world, 401.), 6);
        world.allies.get_mut(&1).unwrap().buffs.push(7);
        world.dead_units.push(2);
        assert_eq!(arriving(&world, 401.), 0);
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
        busy.orders
            .extend([Order::point(16, 3.0, 3.0), Order::unit(INJECT, 4)]);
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

    #[test]
    fn suppresses_spawn_larva_during_tactical_drills_to_preserve_transfuse_energy() {
        let mut world = World::default();
        let mut queen = unit(1, QUEEN, 2.0);
        queen.energy = 50.0;
        world.allies.insert(1, queen);
        world.allies.insert(2, unit(2, 86, 4.0));

        // Tactical drill: MUST suppress SpawnLarva so Queen keeps 50 energy for Transfuse.
        let mut drill_cmds = Vec::new();
        propose_with_drill(&world, &[1], true, &mut drill_cmds);
        assert!(
            drill_cmds.is_empty(),
            "Queens must hold starting 50 energy for Transfuse in tactical drills, got {drill_cmds:?}"
        );

        // Full game: normal SpawnLarva inject runs identically.
        let mut game_cmds = Vec::new();
        propose_with_drill(&world, &[1], false, &mut game_cmds);
        assert_eq!(game_cmds.len(), 1);
        assert_eq!(game_cmds[0].ability, INJECT);
        assert_eq!(game_cmds[0].tags, [1]);
        assert_eq!(game_cmds[0].target, Target::Unit(2));
    }

    #[test]
    fn w32_spare_queen_migrates_to_uncovered_outer_hatchery_and_moving_queen_injects() {
        let mut world = World::default();
        // Main Hatch (10) at x=10 has 2 Queens (1, 2); outer 3rd Hatch (20) at x=36 has 0 Queens.
        let mut main = unit(10, 86, 10.0);
        main.buffs.push(TIMER);
        world.allies.insert(10, main);
        world.allies.insert(20, unit(20, 86, 36.0));
        world.allies.insert(1, unit(1, QUEEN, 11.0));
        let mut spare = unit(2, QUEEN, 13.0);
        // Routine single MOVE order does not block inject assignment.
        spare.orders.push(Order::point(MOVE, 15.0, 2.0));
        world.allies.insert(2, spare);

        let mut cmds = Vec::new();
        propose(&world, &[1, 2], &mut cmds);
        assert_eq!(cmds.len(), 1);
        assert_eq!(cmds[0].ability, INJECT);
        assert_eq!(cmds[0].tags, [2]);
        assert_eq!(cmds[0].target, Target::Unit(20));

        // If only 1 Queen guards Main (10), she MUST NOT abandon Main for outer Hatch (20).
        world.allies.remove(&2);
        cmds.clear();
        propose(&world, &[1], &mut cmds);
        assert!(
            cmds.is_empty(),
            "sole Queen at Main must stay home rather than abandoning her base: {cmds:?}"
        );
    }
}
