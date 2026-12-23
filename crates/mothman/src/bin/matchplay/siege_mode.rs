//! Siege tanks hold visible ground contacts and rejoin operations after contact ends.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    perception::enemy_visible,
    scheduler::Candidate,
    world::{Unit, UnitData, World},
};
use std::{collections::BTreeMap, num::NonZeroU32};

pub(super) const SOURCE: u32 = 8;
const TANK: u32 = 33;
const SIEGED_TANK: u32 = 32;
const SIEGE: u32 = 388;
const UNSIEGE: u32 = 390;
// ResponseData provides maximum weapon range, but has no minimum-range field.
const MIN_RANGE: f32 = 2.0;
// Ride out brief breaks in vision before spending another transformation.
const CONTACT_GRACE_LOOPS: u32 = 56;
const CONFIRM_LOOPS: u32 = 56;
const RETRY_LOOPS: u32 = 16;

#[derive(Default)]
pub(super) struct SiegeMode {
    tanks: BTreeMap<u64, TankState>,
}

#[derive(Default)]
struct TankState {
    contact: Option<u32>,
    pending: Option<(u32, u32)>,
    retry_at: u32,
}

impl SiegeMode {
    /// Reserve only tanks with a proposed or observed transition, or already sieged.
    pub(super) fn propose(
        &mut self,
        world: &World,
        data: &UnitData,
        external: &mut Vec<Candidate>,
    ) -> Vec<u64> {
        let mut tanks: Vec<_> = world
            .allies
            .values()
            .filter(|unit| ready(world, unit))
            .collect();
        tanks.sort_unstable_by_key(|tank| tank.tag);
        self.tanks
            .retain(|tag, _| world.allies.get(tag).is_some_and(|u| ready(world, u)));
        if tanks.is_empty() {
            return Vec::new();
        }

        let range = data
            .units
            .get(&SIEGED_TANK)
            .map_or(0., |kind| kind.ground_range);
        let targets: Vec<_> = world
            .enemies
            .values()
            .filter(|enemy| {
                !enemy.flying
                    && !enemy.lifted()
                    && enemy.cloak != 1
                    && !world.dead_units.contains(&enemy.tag)
                    && enemy_visible(world, enemy)
            })
            .collect();
        let mut excluded = Vec::new();
        let mut siege = Vec::new();
        let mut unsiege = Vec::new();

        for tank in tanks {
            let state = self.tanks.entry(tank.tag).or_default();
            let in_range = range > MIN_RANGE
                && targets.iter().any(|enemy| {
                    let distance = (tank.x - enemy.x).hypot(tank.y - enemy.y);
                    let edges = distance - tank.radius - enemy.radius;
                    (MIN_RANGE..=range).contains(&edges)
                });
            if in_range {
                state.contact = Some(world.tick);
            }

            let transition = if tank.kind == TANK { SIEGE } else { UNSIEGE };
            if let Some((ability, sent_tick)) = state.pending {
                if ability != transition || world.tick.saturating_sub(sent_tick) >= CONFIRM_LOOPS {
                    state.pending = None;
                } else if world.action_errors.iter().any(|error| {
                    error.unit_tag == Some(tank.tag) && error.ability == Some(u64::from(ability))
                }) {
                    state.pending = None;
                    state.retry_at = world.tick.saturating_add(RETRY_LOOPS);
                }
            }
            if state.pending.is_some()
                || tank.orders.iter().any(|order| order.ability == transition)
            {
                excluded.push(tank.tag);
                continue;
            }

            if tank.kind == SIEGED_TANK {
                excluded.push(tank.tag);
            }
            if world.tick < state.retry_at || external.iter().any(|c| c.tags.contains(&tank.tag)) {
                continue;
            }
            let exposed = world.in_defender_zone(tank);
            if tank.kind == TANK && in_range && !exposed {
                excluded.push(tank.tag);
                siege.push(tank.tag);
            } else if tank.kind == SIEGED_TANK
                && (exposed
                    || state
                        .contact
                        .is_none_or(|last| world.tick.saturating_sub(last) >= CONTACT_GRACE_LOOPS))
            {
                unsiege.push(tank.tag);
            }
        }

        for (ability, tags) in [(SIEGE, siege), (UNSIEGE, unsiege)] {
            if !tags.is_empty() {
                external.push(Candidate {
                    source: SOURCE,
                    intent: Intent::Routine,
                    ability,
                    tags,
                    target: Target::None,
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }
        excluded
    }

    /// Record the exact issued tags only after a positive SC2 acknowledgement.
    pub(super) fn accepted(&mut self, tick: u32, action: &Action) {
        if let Action::UnitCommand {
            ability: ability @ (SIEGE | UNSIEGE),
            target: Target::None,
            tags,
            queue: false,
        } = action
        {
            for tag in tags {
                if let Some(state) = self.tanks.get_mut(tag) {
                    state.pending = Some((*ability, tick));
                }
            }
        }
    }
}

fn ready(world: &World, tank: &Unit) -> bool {
    matches!(tank.kind, TANK | SIEGED_TANK)
        && tank.tag != 0
        && tank.health > 0.
        && tank.progress >= 1.
        && !tank.flying
        && !tank.lifted()
        && !tank.hallucination
        && !world.dead_units.contains(&tank.tag)
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::{
        actions::{ActionError, ActionResult},
        world::{Order, UnitType},
    };

    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            health: 100.,
            progress: 1.,
            radius: 0.5,
            ..Unit::default()
        }
    }

    fn fixture() -> (World, UnitData) {
        let mut world = World::default();
        world.allies.insert(1, unit(1, TANK, 0.));
        world.allies.insert(2, unit(2, 48, 0.));
        world.allies.insert(3, unit(3, TANK, 30.));
        let mut data = UnitData::default();
        data.units.insert(
            SIEGED_TANK,
            UnitType {
                ground_range: 13.,
                ..UnitType::default()
            },
        );
        (world, data)
    }

    fn morph(ability: u32, tags: Vec<u64>) -> Action {
        Action::UnitCommand {
            ability,
            target: Target::None,
            tags,
            queue: false,
        }
    }

    #[test]
    fn deploys_only_tanks_that_can_reach_a_ground_target_and_holds_through_lost_contact() {
        let (mut world, data) = fixture();
        let mut controller = SiegeMode::default();
        let mut external = Vec::new();
        let mut flying = unit(4, 35, 6.);
        flying.flying = true;
        world.enemies.insert(4, flying);
        world.enemies.insert(5, unit(5, 48, 2.));
        world.enemies.insert(6, unit(6, 48, 14.1));
        assert!(controller.propose(&world, &data, &mut external).is_empty());
        assert!(external.is_empty());

        world.enemies.get_mut(&6).unwrap().x = 14.;
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].ability, SIEGE);
        assert_eq!(external[0].tags, [1]);
        controller.accepted(world.tick, &morph(SIEGE, vec![1]));

        external.clear();
        world.tick = 4;
        world.enemies.clear();
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert!(external.is_empty());
        world.allies.get_mut(&1).unwrap().kind = SIEGED_TANK;
        world.tick = CONTACT_GRACE_LOOPS - 1;
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert!(external.is_empty());
        world.tick += 1;
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert_eq!(external[0].ability, UNSIEGE);
        controller.accepted(world.tick, &morph(UNSIEGE, vec![1]));

        external.clear();
        world.tick += 4;
        world.allies.get_mut(&1).unwrap().kind = TANK;
        assert!(controller.propose(&world, &data, &mut external).is_empty());
        assert!(external.is_empty());
    }

    #[test]
    fn leaves_an_enemy_zone_despite_ground_contact_and_cannot_redeploy_inside() {
        let (mut world, data) = fixture();
        let mut controller = SiegeMode::default();
        let mut external = vec![];
        world.enemies.insert(4, unit(4, 48, 6.));
        world.allies.get_mut(&1).unwrap().kind = SIEGED_TANK;
        world.effects.push(mothman::world::Effect {
            id: 8,
            alliance: 4,
            positions: vec![(1., 0.)],
            ..Default::default()
        });
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert_eq!(external[0].ability, UNSIEGE);
        external.clear();
        world.effects[0].id = 9;
        world.allies.get_mut(&1).unwrap().kind = TANK;
        assert!(controller.propose(&world, &data, &mut external).is_empty());
        assert!(external.is_empty());
        world.effects.clear();
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert_eq!(external[0].ability, SIEGE);
    }

    #[test]
    fn retries_unfunded_proposals_and_reconciles_a_tagged_delayed_error() {
        let (mut world, data) = fixture();
        world.enemies.insert(4, unit(4, 48, 8.));
        let mut controller = SiegeMode::default();
        let mut external = Vec::new();
        for tick in [0, 4] {
            world.tick = tick;
            external.clear();
            assert_eq!(controller.propose(&world, &data, &mut external), [1]);
            assert_eq!(external[0].ability, SIEGE);
        }
        controller.accepted(world.tick, &morph(SIEGE, vec![1]));

        world.tick = 8;
        external.clear();
        world.action_errors.push(ActionError {
            unit_tag: Some(3),
            ability: Some(u64::from(SIEGE)),
            result: Some(ActionResult(2)),
        });
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert!(external.is_empty());
        world.tick = 12;
        world.action_errors[0].unit_tag = Some(1);
        assert!(controller.propose(&world, &data, &mut external).is_empty());
        world.action_errors.clear();
        world.tick += RETRY_LOOPS;
        assert_eq!(controller.propose(&world, &data, &mut external), [1]);
        assert_eq!(external[0].ability, SIEGE);
    }

    #[test]
    fn protects_an_observed_transition_without_a_local_receipt() {
        let (mut world, data) = fixture();
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: SIEGE,
            ..Order::default()
        });
        let mut external = Vec::new();
        assert_eq!(
            SiegeMode::default().propose(&world, &data, &mut external),
            [1]
        );
        assert!(external.is_empty());
    }
}
