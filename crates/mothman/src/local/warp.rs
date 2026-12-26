//! Warp Gate production uses live ability availability and a checked point.
//! Resource and producer claims still belong to the shared ledger.
use crate::{
    books::symbols,
    economy::{CombatProduction, ProducerTag, ProductionSlot},
    owm::EnemyStructureHistory,
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use std::error::Error;

const WARP_GATE: u32 = 133;

fn online(world: &World, u: &Unit) -> bool {
    u.tag != 0
        && u.progress >= 1.
        && u.progress.is_finite()
        && u.health > 0.
        && u.health.is_finite()
        && !u.hallucination
        && !u.flying
        && !world.dead_units.contains(&u.tag)
}

fn sites(world: &World, data: &UnitData, history: &EnemyStructureHistory) -> Vec<(f32, f32)> {
    let mut pylons = world
        .allies
        .values()
        .filter(|u| matches!(u.kind, 60 | 894) && online(world, u) && !history.under_fire(data, u))
        .collect::<Vec<_>>();
    // The closest home Pylons usually give short, safe reinforcement paths.
    let home = super::building::home_hall(world);
    pylons.sort_by_key(|u| {
        (
            home.map_or(0, |h| (h.x - u.x).hypot(h.y - u.y) as u32),
            u.tag,
        )
    });
    let mut points = Vec::new();
    for p in pylons {
        for (a, b) in [
            (3., 0.),
            (-3., 0.),
            (0., 3.),
            (0., -3.),
            (2., 2.),
            (-2., 2.),
            (2., -2.),
            (-2., -2.),
        ] {
            let (x, y) = (p.x + a, p.y + b);
            // Warp placement queries can accept occupied ground. Leave room
            // for a full-sized ground unit, including around mineral lines.
            if world
                .allies
                .values()
                .chain(world.neutral.values())
                .chain(world.enemies.values())
                .any(|u| {
                    !u.flying
                        && !world.dead_units.contains(&u.tag)
                        && (x - u.x).hypot(y - u.y) < u.radius + 1.
                })
            {
                continue;
            }
            if world.enemies.values().any(|e| {
                data.units.get(&e.kind).is_some_and(|k| {
                    k.ground_range > 0.
                        && (e.x - x).hypot(e.y - y) <= k.ground_range + e.radius + 1.
                })
            }) {
                continue;
            }
            points.push((x, y));
        }
        if points.len() >= 32 {
            break;
        }
    }
    points
}

fn idle_gate(world: &World, u: &Unit) -> bool {
    u.kind == WARP_GATE && u.powered && online(world, u) && !u.contaminated() && u.orders.is_empty()
}

pub fn prepare<'a>(
    game: &mut LocalGame,
    world: &World,
    data: &UnitData,
    history: &EnemyStructureHistory,
    lines: impl Iterator<Item = &'a mut CombatProduction>,
) -> Result<(), Box<dyn Error>> {
    let mut gates: Vec<_> = world
        .allies
        .values()
        .filter(|u| idle_gate(world, u))
        .map(|u| u.tag)
        .collect();
    if gates.is_empty() {
        return Ok(());
    }
    gates.sort_unstable();
    // Ignoring resources also ignores charges on reloading Warp Gates.
    let ready = game.available_abilities(&gates, false)?;
    let mut points = None;
    for line in lines {
        if !line.prerequisites_ready() || line.open_slots().next().is_some() {
            continue;
        }
        let Some(ability) = symbols::unit(line.kind()).and_then(symbols::warp_in_command) else {
            continue;
        };
        let slots: Vec<_> = gates
            .iter()
            .copied()
            .filter(|tag| ready.get(tag).is_some_and(|a| a.contains(&ability)))
            .map(|tag| ProductionSlot {
                producer: ProducerTag(tag),
                index: 0,
            })
            .collect();
        let Some(first) = slots.first() else { continue };
        let mut points = points
            .get_or_insert_with(|| sites(world, data, history))
            .clone();
        world.placement_failures.exclude(ability, &mut points);
        let valid = game.placements(ability, first.producer.0, &points)?;
        if let Some(i) = valid.iter().position(|v| *v) {
            line.use_warp_gates(ability, points[i], slots);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        actions::{Action, Target},
        economy::{ResourceLedger, WorkerRace},
        world::{Order, UnitType},
    };

    fn unit(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            health: 100.,
            powered: true,
            progress: 1.,
            ..Default::default()
        }
    }

    #[test]
    fn deployment_avoids_occupied_ground_and_enemy_fire() {
        let mut w = World::default();
        let mut data = UnitData::default();
        let history = EnemyStructureHistory::default();
        let p = unit(1, 60);
        w.allies.insert(1, p);
        let first = sites(&w, &data, &history)[0];
        let mut blocker = unit(2, 341);
        blocker.x = first.0;
        blocker.y = first.1;
        w.neutral.insert(2, blocker);
        assert!(!sites(&w, &data, &history).contains(&first));
        w.neutral.clear();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.,
                ..Default::default()
            },
        );
        w.enemies.insert(3, unit(3, 48));
        assert!(sites(&w, &data, &history).is_empty());
        w.enemies.clear();
        w.dead_units.push(1);
        assert!(sites(&w, &data, &history).is_empty());
    }

    #[test]
    fn warp_in_uses_one_paid_slot_and_rolls_back_a_refusal() {
        let mut w = World::default();
        let mut gate = unit(7, WARP_GATE);
        assert!(idle_gate(&w, &gate));
        gate.powered = false;
        assert!(!idle_gate(&w, &gate));
        gate.powered = true;
        gate.orders.push(Order::default());
        assert!(!idle_gate(&w, &gate));
        gate.orders.clear();
        w.allies.insert(7, gate);
        let mut data = UnitData::default();
        data.units.insert(
            73,
            UnitType {
                ability: 916,
                mineral_cost: 100,
                food_required: 2.,
                ..Default::default()
            },
        );
        let plan = |w: &World| {
            let mut plan = CombatProduction::observe(w, &data, WorkerRace::Protoss).unwrap();
            let slot = ProductionSlot {
                producer: ProducerTag(7),
                index: 0,
            };
            plan.use_warp_gates(1413, (8., 9.), vec![slot]);
            plan
        };
        let warp = plan(&w);
        let price = warp.price();
        let mut ledger = ResourceLedger::new(price, warp.open_slots(), [], []);
        let order = warp.reserve(&mut ledger).unwrap();
        assert_eq!(
            order.action(),
            Action::UnitCommand {
                ability: 1413,
                tags: vec![7],
                target: Target::Point { x: 8., y: 9. },
                queue: false
            }
        );
        order.commit(false);
        assert_eq!(ledger.available(), price);
        warp.reserve(&mut ledger).unwrap().commit(true);
        assert_eq!(ledger.available(), Default::default());
        assert!(warp.reserve_idle(&mut ledger).is_none());

        w.allies.insert(8, unit(8, 62));
        let mixed = plan(&w);
        let mut ledger = ResourceLedger::new(price, mixed.open_slots(), [], []);
        assert_eq!(
            mixed.reserve(&mut ledger).unwrap().action(),
            Action::UnitCommand {
                ability: 916,
                tags: vec![8],
                target: Target::None,
                queue: false
            }
        );
    }
}
